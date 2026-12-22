#include "host_gpu_internal.h"

#include <dxgi1_2.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int gpu_prof_on(void);
double gpu_prof_now(void);
static int gpu_prepare(host_gpu *gpu, char *err, size_t errlen);

typedef struct gpu_prefetch {
    host_gpu *gpu;
    HANDLE thread;
    HANDLE done;
    char err[512];
    int status;
    int started;
} gpu_prefetch;

static gpu_prefetch g_prefetch;

/* Channel value 0..255 -> 0..1, so a pen span does not divide three times. */
static float gpu_color_lut[256];

static int gpu_create_device(host_gpu *gpu, char *err, size_t errlen)
{
    static const D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_1,
                                               D3D_FEATURE_LEVEL_10_0};
    /* The device and pipelines are built on a prefetch worker thread and then
     * used from the main thread, so the device stays thread-safe. */
    UINT flags = 0;
    HRESULT hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, flags, levels,
                                   (UINT)(sizeof(levels) / sizeof(levels[0])), D3D11_SDK_VERSION,
                                   &gpu->device, &gpu->feature_level, &gpu->context);
    const char *driver = "hardware";
    if (FAILED(hr)) {
        hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_WARP, NULL, flags, levels,
                               (UINT)(sizeof(levels) / sizeof(levels[0])), D3D11_SDK_VERSION,
                               &gpu->device, &gpu->feature_level, &gpu->context);
        driver = "warp";
    }
    if (FAILED(hr)) {
        snprintf(err, errlen, "D3D11 device creation failed (0x%08lx)", (unsigned long)hr);
        return -1;
    }
    char adapter[128] = "unknown adapter";
    IDXGIDevice *dxgi_device = NULL;
    if (SUCCEEDED(ID3D11Device_QueryInterface(gpu->device, &IID_IDXGIDevice,
                                              (void **)&dxgi_device))) {
        IDXGIAdapter *dxgi_adapter = NULL;
        if (SUCCEEDED(IDXGIDevice_GetAdapter(dxgi_device, &dxgi_adapter))) {
            DXGI_ADAPTER_DESC desc;
            if (SUCCEEDED(IDXGIAdapter_GetDesc(dxgi_adapter, &desc))) {
                WideCharToMultiByte(CP_UTF8, 0, desc.Description, -1, adapter, sizeof(adapter),
                                    NULL, NULL);
            }
            IDXGIAdapter_Release(dxgi_adapter);
        }
        IDXGIDevice_Release(dxgi_device);
    }
    snprintf(gpu->description, sizeof(gpu->description), "d3d11 %s (%s)", driver, adapter);
    return 0;
}

static ID3D11Texture2D *gpu_make_texture(host_gpu *gpu, int width, int height, UINT bind,
                                         DXGI_FORMAT format)
{
    D3D11_TEXTURE2D_DESC desc;
    memset(&desc, 0, sizeof(desc));
    desc.Width = (UINT)width;
    desc.Height = (UINT)height;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = format;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = bind;
    ID3D11Texture2D *texture = NULL;
    if (FAILED(ID3D11Device_CreateTexture2D(gpu->device, &desc, NULL, &texture))) {
        return NULL;
    }
    return texture;
}

static ID3D11Texture2D *gpu_make_staging(host_gpu *gpu, int width, int height)
{
    D3D11_TEXTURE2D_DESC desc;
    memset(&desc, 0, sizeof(desc));
    desc.Width = (UINT)width;
    desc.Height = (UINT)height;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_STAGING;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    ID3D11Texture2D *texture = NULL;
    if (FAILED(ID3D11Device_CreateTexture2D(gpu->device, &desc, NULL, &texture))) {
        return NULL;
    }
    return texture;
}

/* The id buffer shares a draw call with the colour target, so it has to be the
 * same size as whatever that is: the stage normally, the window's client area
 * when the frame goes straight to a swap chain. */
static void gpu_destroy_ids(host_gpu *gpu)
{
    if (gpu->ids_rtv != NULL) ID3D11RenderTargetView_Release(gpu->ids_rtv);
    if (gpu->ids_tex != NULL) ID3D11Texture2D_Release(gpu->ids_tex);
    if (gpu->ids_readback_tex != NULL) ID3D11Texture2D_Release(gpu->ids_readback_tex);
    gpu->ids_rtv = NULL;
    gpu->ids_tex = NULL;
    gpu->ids_readback_tex = NULL;
}

int gpu_create_ids(host_gpu *gpu, int width, int height, int view_x, int view_y,
                   char *err, size_t errlen)
{
    gpu_destroy_ids(gpu);
    gpu->ids_tex = gpu_make_texture(gpu, width, height, D3D11_BIND_RENDER_TARGET,
                                    DXGI_FORMAT_R8G8B8A8_UNORM);
    gpu->ids_readback_tex = gpu_make_staging(gpu, width, height);
    if (gpu->ids_tex == NULL || gpu->ids_readback_tex == NULL) {
        snprintf(err, errlen, "gpu: cannot create the %dx%d id buffer", width, height);
        return -1;
    }
    if (FAILED(ID3D11Device_CreateRenderTargetView(gpu->device, (ID3D11Resource *)gpu->ids_tex,
                                                   NULL, &gpu->ids_rtv))) {
        snprintf(err, errlen, "gpu: cannot create the id buffer view");
        return -1;
    }
    gpu->ids_view_x = view_x;
    gpu->ids_view_y = view_y;
    return 0;
}

static int gpu_create_targets(host_gpu *gpu, char *err, size_t errlen)
{
    gpu->stage_tex = gpu_make_texture(gpu, gpu->width, gpu->height, D3D11_BIND_RENDER_TARGET,
                                      DXGI_FORMAT_R8G8B8A8_UNORM);
    if (gpu_create_ids(gpu, gpu->width, gpu->height, 0, 0, err, errlen) != 0) {
        return -1;
    }
    gpu->pen_tex = gpu_make_texture(gpu, gpu->width, gpu->height,
                                    D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE,
                                    DXGI_FORMAT_R8G8B8A8_UNORM);
    gpu->readback_tex = gpu_make_staging(gpu, gpu->width, gpu->height);
    if (gpu->stage_tex == NULL || gpu->pen_tex == NULL || gpu->readback_tex == NULL) {
        snprintf(err, errlen, "gpu: cannot create the %dx%d render targets", gpu->width,
                 gpu->height);
        return -1;
    }
    if (FAILED(ID3D11Device_CreateRenderTargetView(gpu->device, (ID3D11Resource *)gpu->stage_tex,
                                                   NULL, &gpu->stage_rtv)) ||
        FAILED(ID3D11Device_CreateRenderTargetView(gpu->device, (ID3D11Resource *)gpu->pen_tex,
                                                   NULL, &gpu->pen_rtv))) {
        snprintf(err, errlen, "gpu: cannot create the render target views");
        return -1;
    }
    D3D11_SHADER_RESOURCE_VIEW_DESC view;
    memset(&view, 0, sizeof(view));
    view.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    view.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
    view.Texture2D.MipLevels = 1;
    if (FAILED(ID3D11Device_CreateShaderResourceView(gpu->device, (ID3D11Resource *)gpu->pen_tex,
                                                     &view, &gpu->pen_srv))) {
        snprintf(err, errlen, "gpu: cannot create the pen layer view");
        return -1;
    }
    /* The pen layer is composited only once it holds ink, so it has to start
     * transparent rather than however the driver left the new texture. */
    float transparent[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    ID3D11DeviceContext_ClearRenderTargetView(gpu->context, gpu->pen_rtv, transparent);
    return 0;
}

/* Rasterise the costumes the project can show straight away — the stage and
 * every target that starts visible — into CPU memory, so the first frame that
 * shows one only has to upload its page. The upload itself stays lazy and in
 * draw order, so the atlas is packed exactly as it would be on first use. A
 * target beyond the decoded-pixel budget, and hidden targets, decode on
 * demand. A costume that fails to decode keeps its error on the cache entry
 * and is reported if it is ever drawn; preloading never fails creation. */
static void gpu_preload_costumes(host_gpu *gpu)
{
    long long budget = GPU_PRELOAD_PIXEL_BUDGET;
    char local[256];
    for (int t = 0; t < gpu->project->target_count && budget > 0; t++) {
        const host_target_def *def = &gpu->project->targets[t];
        if (!def->is_stage && !def->visible) {
            continue;
        }
        for (int c = 0; c < def->costume_count && budget > 0; c++) {
            int asset_index = def->costumes[c].asset_index;
            if (asset_index < 0 || asset_index >= gpu->project->asset_count) {
                continue;
            }
            gpu_costume *entry = gpu_costume_preload(gpu, asset_index, local, sizeof(local));
            if (entry != NULL) {
                budget -= (long long)entry->w * (long long)entry->h;
            }
        }
    }
}

static int gpu_prepare(host_gpu *gpu, char *err, size_t errlen)
{
    int prof = gpu_prof_on();
    double t0 = prof ? gpu_prof_now() : 0.0;
    clock_t c0 = prof ? clock() : 0;
    if (gpu_create_device(gpu, err, errlen) != 0) {
        return -1;
    }
    if (prof) {
        double now = gpu_prof_now();
        fprintf(stderr, "gpu-profile: device %.2f ms (cpu %.2f ms)\n", now - t0,
                (double)(clock() - c0) * 1000.0 / (double)CLOCKS_PER_SEC);
        t0 = now;
    }
    /* Optional: a sub-rect clear of the client needs D3D11.1. Without it the
     * direct path clears the whole client white instead. */
    ID3D11Device_QueryInterface(gpu->device, &IID_ID3D11DeviceContext1, (void **)&gpu->context1);
    if (gpu_pipelines_create(gpu, err, errlen) != 0) {
        return -1;
    }
    if (prof) {
        fprintf(stderr, "gpu-profile: pipelines %.2f ms\n", gpu_prof_now() - t0);
    }
    return 0;
}

static DWORD WINAPI gpu_prefetch_main(LPVOID arg)
{
    (void)arg;
    g_prefetch.status = gpu_prepare(g_prefetch.gpu, g_prefetch.err, sizeof(g_prefetch.err));
    SetEvent(g_prefetch.done);
    return 0;
}

void host_gpu_prefetch(void)
{
    if (g_prefetch.started) {
        return;
    }
    host_gpu *gpu = (host_gpu *)calloc(1, sizeof(host_gpu));
    if (gpu == NULL) {
        return;
    }
    g_prefetch.gpu = gpu;
    g_prefetch.done = CreateEventA(NULL, TRUE, FALSE, NULL);
    if (g_prefetch.done == NULL) {
        free(gpu);
        g_prefetch.gpu = NULL;
        return;
    }
    gpu_shaders_prefetch();
    g_prefetch.thread = CreateThread(NULL, 0, gpu_prefetch_main, NULL, 0, NULL);
    if (g_prefetch.thread == NULL) {
        CloseHandle(g_prefetch.done);
        g_prefetch.done = NULL;
        gpu_shaders_discard();
        free(gpu);
        g_prefetch.gpu = NULL;
        return;
    }
    g_prefetch.started = 1;
}

host_gpu *host_gpu_create(const host_project *project, const host_render_options *options,
                          char *err, size_t errlen)
{
    if (project == NULL) {
        snprintf(err, errlen, "renderer: no project");
        return NULL;
    }
    host_gpu *gpu = NULL;
    int prefetched = 0;
    if (g_prefetch.started) {
        gpu = g_prefetch.gpu;
        g_prefetch.gpu = NULL;
        g_prefetch.started = 0;
        prefetched = 1;
    }
    if (gpu == NULL) {
        gpu = (host_gpu *)calloc(1, sizeof(host_gpu));
        if (gpu == NULL) {
            snprintf(err, errlen, "renderer: out of memory");
            return NULL;
        }
    }
    gpu->project = project;
    gpu->options = *options;
    gpu->prof = getenv("S2L_PROFILE") != NULL;
    for (int i = 0; i < 256; i++) {
        gpu_color_lut[i] = (float)i / 255.0f;
    }
    if (gpu->options.scale < 1) {
        gpu->options.scale = 1;
    }
    gpu->scale = gpu->options.scale;
    gpu->stage_w = project->stage_w > 0 ? project->stage_w : 480.0;
    gpu->stage_h = project->stage_h > 0 ? project->stage_h : 360.0;
    gpu->width = (int)lround(gpu->stage_w * (double)gpu->scale);
    gpu->height = (int)lround(gpu->stage_h * (double)gpu->scale);
    gpu->ids_rgba = (uint8_t *)calloc((size_t)gpu->width * (size_t)gpu->height * 4, 1);
    if (gpu->ids_rgba == NULL) {
        snprintf(err, errlen, "renderer: out of memory for a %dx%d stage", gpu->width, gpu->height);
        host_gpu_destroy(gpu);
        return NULL;
    }
    gpu->asset_count = project->asset_count > 0 ? project->asset_count : 0;
    if (gpu->asset_count > 0) {
        gpu->costume_by_asset =
            (int *)calloc((size_t)gpu->asset_count, sizeof(*gpu->costume_by_asset));
        if (gpu->costume_by_asset == NULL) {
            snprintf(err, errlen, "renderer: out of memory for the costume index");
            host_gpu_destroy(gpu);
            return NULL;
        }
    }
    int gpu_prof = gpu_prof_on();
    double gpu_t0 = gpu_prof ? gpu_prof_now() : 0.0;
    if (prefetched) {
        /* Decoding the startup costumes is CPU work and does not need the
         * device, so it runs on this thread while the worker finishes the
         * device and pipelines. */
        gpu_preload_costumes(gpu);
        if (gpu_prof) {
            double now = gpu_prof_now();
            fprintf(stderr, "gpu-profile: preload %.2f ms\n", now - gpu_t0);
            gpu_t0 = now;
        }
        WaitForSingleObject(g_prefetch.done, INFINITE);
        CloseHandle(g_prefetch.thread);
        CloseHandle(g_prefetch.done);
        g_prefetch.thread = NULL;
        g_prefetch.done = NULL;
        if (g_prefetch.status != 0) {
            snprintf(err, errlen, "%s", g_prefetch.err);
            host_gpu_destroy(gpu);
            return NULL;
        }
        if (gpu_prof) {
            double now = gpu_prof_now();
            fprintf(stderr, "gpu-profile: prefetch wait %.2f ms\n", now - gpu_t0);
            gpu_t0 = now;
        }
    } else {
        if (gpu_prepare(gpu, err, errlen) != 0) {
            host_gpu_destroy(gpu);
            return NULL;
        }
        gpu_preload_costumes(gpu);
        if (gpu_prof) {
            double now = gpu_prof_now();
            fprintf(stderr, "gpu-profile: preload %.2f ms\n", now - gpu_t0);
            gpu_t0 = now;
        }
    }
    if (gpu_create_targets(gpu, err, errlen) != 0) {
        host_gpu_destroy(gpu);
        return NULL;
    }
    if (gpu_prof) {
        fprintf(stderr, "gpu-profile: targets %.2f ms\n", gpu_prof_now() - gpu_t0);
    }
    return gpu;
}

void host_gpu_destroy(host_gpu *gpu)
{
    if (gpu == NULL) {
        return;
    }
    gpu_atlas_destroy(gpu);
    gpu_pipelines_destroy(gpu);
    if (gpu->back_rtv != NULL) ID3D11RenderTargetView_Release(gpu->back_rtv);
    if (gpu->back_tex != NULL) ID3D11Texture2D_Release(gpu->back_tex);
    if (gpu->swapchain != NULL) IDXGISwapChain_Release(gpu->swapchain);
    if (gpu->context1 != NULL) ID3D11DeviceContext1_Release(gpu->context1);
    if (gpu->stage_rtv != NULL) ID3D11RenderTargetView_Release(gpu->stage_rtv);
    if (gpu->ids_rtv != NULL) ID3D11RenderTargetView_Release(gpu->ids_rtv);
    if (gpu->pen_rtv != NULL) ID3D11RenderTargetView_Release(gpu->pen_rtv);
    if (gpu->pen_srv != NULL) ID3D11ShaderResourceView_Release(gpu->pen_srv);
    if (gpu->stage_tex != NULL) ID3D11Texture2D_Release(gpu->stage_tex);
    if (gpu->ids_tex != NULL) ID3D11Texture2D_Release(gpu->ids_tex);
    if (gpu->pen_tex != NULL) ID3D11Texture2D_Release(gpu->pen_tex);
    if (gpu->readback_tex != NULL) ID3D11Texture2D_Release(gpu->readback_tex);
    if (gpu->ids_readback_tex != NULL) ID3D11Texture2D_Release(gpu->ids_readback_tex);
    if (gpu->context != NULL) {
        ID3D11DeviceContext_ClearState(gpu->context);
        ID3D11DeviceContext_Release(gpu->context);
    }
    if (gpu->device != NULL) ID3D11Device_Release(gpu->device);
    free(gpu->sprites.items);
    free(gpu->sprites.srvs);
    free(gpu->ids_rgba);
    free(gpu->costume_by_asset);
    free(gpu);
}

/* Build the sprite quad for one target, exactly as draw_target in
 * host_render.c does: same rotation styles, same rotation-centre offset, same
 * effect parameters. `slot` is the id written for click-select (0 = none). */
static int gpu_build_instance(host_gpu *gpu, const host_target_state *target, int slot,
                              gpu_sprite_instance *out, ID3D11ShaderResourceView **out_srv,
                              char *err, size_t errlen)
{
    if (target->def_index < 0 || target->def_index >= gpu->project->target_count) {
        snprintf(err, errlen, "target \"%s\" is not declared by the project",
                 target->name != NULL ? target->name : "?");
        return -1;
    }
    const host_target_def *def = &gpu->project->targets[target->def_index];
    int costume_index = target->costume - 1;
    if (costume_index < 0 || costume_index >= def->costume_count) {
        snprintf(err, errlen, "target \"%s\" costume %d is out of range (%d costumes)", def->name,
                 target->costume, def->costume_count);
        return -1;
    }
    const host_costume *costume = &def->costumes[costume_index];
    if (costume->asset_index < 0 || costume->asset_index >= gpu->project->asset_count) {
        snprintf(err, errlen, "target \"%s\" costume \"%s\" has no asset (%s)", def->name,
                 costume->name, costume->asset);
        return -1;
    }
    gpu_costume *texture = gpu_costume_get(gpu, costume->asset_index, err, errlen);
    if (texture == NULL) {
        return -1;
    }
    gpu->prof_builds++;
    double logical_w =
        costume->w > 0.0f ? (double)costume->w : (double)texture->w / (double)costume->resolution;
    double logical_h =
        costume->h > 0.0f ? (double)costume->h : (double)texture->h / (double)costume->resolution;
    if (logical_w <= 0.0 || logical_h <= 0.0) {
        snprintf(err, errlen, "target \"%s\" costume \"%s\" has zero size", def->name,
                 costume->name);
        return -1;
    }
    double size_factor = target->size / 100.0;
    double draw_w = logical_w * size_factor * (double)gpu->scale;
    double draw_h = logical_h * size_factor * (double)gpu->scale;
    double direction = target->direction;
    if (direction > 180.0) {
        direction -= 360.0;
    } else if (direction < -180.0) {
        direction += 360.0;
    }
    int mirror = 0;
    double angle = 0.0;
    switch (def->rotation_style) {
    case 1:
        mirror = direction < 0.0;
        angle = 0.0;
        break;
    case 2:
        angle = 0.0;
        break;
    default:
        angle = (direction - 90.0) * 3.14159265358979323846 / 180.0;
        break;
    }
    int is_stage = target->def_index == 0 && def->is_stage;
    if (is_stage) {
        angle = 0.0;
        mirror = 0;
    }
    double origin_x = (gpu->stage_w * 0.5 + target->x) * (double)gpu->scale;
    double origin_y = (gpu->stage_h * 0.5 - target->y) * (double)gpu->scale;
    double delta_x = (costume->cx - logical_w * 0.5) * size_factor * (double)gpu->scale;
    double delta_y = (costume->cy - logical_h * 0.5) * size_factor * (double)gpu->scale;
    double rot_dx = delta_x * cos(angle) - delta_y * sin(angle);
    double rot_dy = delta_x * sin(angle) + delta_y * cos(angle);
    double centre_x = origin_x - rot_dx;
    double centre_y = origin_y - rot_dy;
    if (mirror) {
        centre_x = origin_x + rot_dx;
    }
    memset(out, 0, sizeof(*out));
    out->centre[0] = (float)centre_x;
    out->centre[1] = (float)centre_y;
    /* The software renderer samples one source pixel past the costume edge
     * (it clamps there), so the quad is expanded by one source pixel and the
     * shader discards samples outside [-1, w). */
    double step_x = draw_w / (double)texture->w;
    double step_y = draw_h / (double)texture->h;
    out->half[0] = (float)(draw_w * 0.5 + step_x);
    out->half[1] = (float)(draw_h * 0.5 + step_y);
    out->rot[0] = (float)cos(angle);
    out->rot[1] = (float)sin(angle);
    out->uv[0] = texture->tx0 - 1.0f;
    out->uv[1] = texture->ty0 - 1.0f;
    out->uv[2] = texture->tx1 + 1.0f;
    out->uv[3] = texture->ty1 + 1.0f;
    out->rect[0] = texture->tx0;
    out->rect[1] = texture->ty0;
    out->rect[2] = (float)texture->w;
    out->rect[3] = (float)texture->h;
    double alpha = 1.0;
    if (target->fx.have & HOST_FX_GHOST) {
        alpha = 1.0 - target->fx.ghost / 100.0;
        if (alpha < 0.0) alpha = 0.0;
        if (alpha > 1.0) alpha = 1.0;
    }
    double brightness = (target->fx.have & HOST_FX_BRIGHTNESS) ? target->fx.brightness * 2.55 : 0.0;
    double saturation = 1.0;
    if (target->fx.have & HOST_FX_SATURATION) {
        saturation = 1.0 + target->fx.saturation / 100.0;
        if (saturation < 0.0) saturation = 0.0;
        if (saturation > 3.0) saturation = 3.0;
    }
    double hue = (target->fx.have & HOST_FX_COLOR) ? target->fx.color * 0.005 : 0.0;
    int needs_color = (target->fx.have & (HOST_FX_COLOR | HOST_FX_SATURATION)) != 0 &&
                      (hue != 0.0 || saturation != 1.0);
    out->fx[0] = (float)hue;
    out->fx[1] = (float)saturation;
    out->fx[2] = (float)(brightness / 255.0);
    out->fx[3] = (float)alpha;
    out->misc[0] = (float)slot;
    out->misc[1] = mirror ? -1.0f : 1.0f;
    out->misc[2] = needs_color ? 1.0f : 0.0f;
    out->misc[3] = texture->is_vector ? 0.0f : 1.0f;
    *out_srv = texture->srv;
    return 1;
}

static int gpu_draw_target(host_gpu *gpu, const host_frame *frame, int index,
                           const host_target_state *target, char *err, size_t errlen)
{
    (void)frame;
    if (!target->visible) {
        return 0;
    }
    gpu_sprite_instance instance;
    ID3D11ShaderResourceView *srv = NULL;
    int rc = gpu_build_instance(gpu, target, index + 1, &instance, &srv, err, errlen);
    if (rc <= 0) {
        return rc;
    }
    if (gpu_draw_sprite(gpu, &instance, srv) != 0) {
        snprintf(err, errlen, "gpu: out of memory batching a sprite");
        return -1;
    }
    return 1;
}

static void gpu_pen_clear(host_gpu *gpu)
{
    float zero[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    ID3D11DeviceContext_ClearRenderTargetView(gpu->context, gpu->pen_rtv, zero);
    gpu->pen_marks = 0;
}

static int gpu_pen_span(host_gpu *gpu, double x1, double y1, double x2, double y2,
                        double width, unsigned color, double alpha, char *err, size_t errlen)
{
    /* Same model as pen_segment in host_render.c: the diameter 1/3 snap in
     * stage units, then the pen shader's coverage in stage units. */
    double snap = (width == 1.0 || width == 3.0) ? 0.5 : 0.0;
    double sx1 = (gpu->stage_w * 0.5 + x1 + snap) * (double)gpu->scale;
    double sy1 = (gpu->stage_h * 0.5 - y1 - snap) * (double)gpu->scale;
    double sx2 = (gpu->stage_w * 0.5 + x2 + snap) * (double)gpu->scale;
    double sy2 = (gpu->stage_h * 0.5 - y2 - snap) * (double)gpu->scale;
    /* Same capsule as pen_segment: the ink reaches diameter/2 + 0.5 stage
     * units from the centreline. */
    double reach = (width * 0.5 + 0.5) * (double)gpu->scale;
    double pad = reach + 0.5;
    double min_x = (sx1 < sx2 ? sx1 : sx2) - pad;
    double max_x = (sx1 > sx2 ? sx1 : sx2) + pad;
    double min_y = (sy1 < sy2 ? sy1 : sy2) - pad;
    double max_y = (sy1 > sy2 ? sy1 : sy2) + pad;
    if (max_x <= 0.0 || max_y <= 0.0 || min_x >= (double)gpu->width ||
        min_y >= (double)gpu->height) {
        return 0;
    }
    if (min_x < 0.0) min_x = 0.0;
    if (min_y < 0.0) min_y = 0.0;
    if (max_x > (double)gpu->width) max_x = (double)gpu->width;
    if (max_y > (double)gpu->height) max_y = (double)gpu->height;
    gpu_pen_instance *instance;
    if (gpu->pen_map != NULL && gpu->pen_map_count < gpu->pen_map_cap) {
        instance = &gpu->pen_map[gpu->pen_map_count++];
    } else {
        instance = gpu_draw_pen_reserve(gpu, err, errlen);
        if (instance == NULL) {
            return -1;
        }
    }
    instance->seg[0] = (float)sx1;
    instance->seg[1] = (float)sy1;
    instance->seg[2] = (float)sx2;
    instance->seg[3] = (float)sy2;
    instance->box[0] = (float)min_x;
    instance->box[1] = (float)min_y;
    instance->box[2] = (float)max_x;
    instance->box[3] = (float)max_y;
    instance->color[0] = gpu_color_lut[(color >> 16) & 0xFF];
    instance->color[1] = gpu_color_lut[(color >> 8) & 0xFF];
    instance->color[2] = gpu_color_lut[color & 0xFF];
    instance->color[3] = (float)alpha;
    /* The coverage reach in screen pixels. */
    instance->radius = (float)reach;
    gpu->pen_marks++;
    return 0;
}

static int gpu_pen_op(host_gpu *gpu, const host_frame *frame, const host_pen_op *op, char *err,
                      size_t errlen)
{
    switch (op->kind) {
    case HOST_PEN_CLEAR:
        gpu_pen_clear(gpu);
        break;
    case HOST_PEN_STAMP: {
        if (gpu_draw_pen_flush(gpu) != 0) {
            snprintf(err, errlen, "gpu: out of memory batching pen spans");
            return -1;
        }
        int index = op->target;
        if (index < 0 || index >= frame->target_count) {
            break;
        }
        host_target_state stamp = frame->targets[index];
        stamp.x = op->x1;
        stamp.y = op->y1;
        stamp.size = op->stamp_size;
        stamp.direction = op->direction;
        stamp.visible = 1;
        if (op->costume > 0) {
            stamp.costume = op->costume;
        }
        gpu_sprite_instance instance;
        ID3D11ShaderResourceView *srv = NULL;
        int rc = gpu_build_instance(gpu, &stamp, 0, &instance, &srv, err, errlen);
        if (rc < 0) {
            return -1;
        }
        if (rc > 0) {
            if (gpu_draw_sprite(gpu, &instance, srv) != 0 ||
                gpu_draw_flush(gpu, gpu->pen_rtv, NULL) != 0) {
                snprintf(err, errlen, "gpu: cannot draw a pen stamp");
                return -1;
            }
        }
        gpu->pen_marks++;
        break;
    }
    default:
        break;
    }
    return 0;
}

static int gpu_apply_pen(host_gpu *gpu, const host_frame *frame, char *err, size_t errlen)
{
    if (frame->pen_cumulative) {
        gpu_pen_clear(gpu);
    }
    if (frame->pen_count > 0 && gpu_draw_pen_begin(gpu, frame->pen_count, err, errlen) != 0) {
        return -1;
    }
    for (int i = 0; i < frame->pen_count; i++) {
        const host_pen_op *op = &frame->pen[i];
        if (op->kind == HOST_PEN_LINE || op->kind == HOST_PEN_DOT) {
            double x2 = op->kind == HOST_PEN_DOT ? op->x1 : op->x2;
            double y2 = op->kind == HOST_PEN_DOT ? op->y1 : op->y2;
            if (gpu_pen_span(gpu, op->x1, op->y1, x2, y2, op->size, op->color, op->alpha, err,
                             errlen) != 0) {
                return -1;
            }
            continue;
        }
        if (gpu_pen_op(gpu, frame, op, err, errlen) != 0) {
            return -1;
        }
    }
    if (gpu_draw_pen_flush(gpu) != 0) {
        snprintf(err, errlen, "gpu: out of memory batching pen spans");
        return -1;
    }
    return 0;
}

/* Internal phase profiling, active when S2L_PROFILE is set in the
 * environment: prints one averaged summary line every 50 frames. */
static int gpu_prof_on(void)
{
    static int on = -1;
    if (on < 0) {
        on = getenv("S2L_PROFILE") != NULL;
    }
    return on;
}

double gpu_prof_now(void)
{
    static LARGE_INTEGER freq;
    static int have_freq = 0;
    LARGE_INTEGER counter;
    if (!have_freq) {
        QueryPerformanceFrequency(&freq);
        have_freq = 1;
    }
    QueryPerformanceCounter(&counter);
    return (double)counter.QuadPart * 1000.0 / (double)freq.QuadPart;
}

static void gpu_prof_report(double clear, double build, double flush1, double flush2, double copy,
                            double map, double rows, double begin, double fmap, double fdraw,
                            int builds, double costume, double null_ms, int costumes)
{
    static double acc_clear, acc_build, acc_flush1, acc_flush2, acc_copy, acc_map, acc_rows;
    static double acc_begin, acc_fmap, acc_fdraw;
    static int acc_builds;
    static double acc_costume;
    static double acc_null;
    static int gpu_costume_count;
    static int calls;
    static int warmup = -1;
    /* The first frames of a run rasterise and upload every costume and warm the
     * driver up; averaging them in reports the startup, not the frame. */
    if (warmup < 0) {
        const char *env = getenv("S2L_PROFILE_WARMUP");
        warmup = env != NULL ? atoi(env) : 10;
        if (warmup < 0) {
            warmup = 0;
        }
    }
    if (warmup > 0) {
        warmup--;
        return;
    }
    acc_clear += clear;
    acc_build += build;
    acc_flush1 += flush1;
    acc_flush2 += flush2;
    acc_copy += copy;
    acc_map += map;
    acc_rows += rows;
    acc_begin += begin;
    acc_builds += builds;
    acc_costume += costume;
    acc_null += null_ms;
    gpu_costume_count = costumes;
    acc_fmap += fmap;
    acc_fdraw += fdraw;
    if (++calls < 50) {
        return;
    }
    fprintf(stderr,
            "gpu-frame: %d frames | clear %.3f  build %.3f  flush1 %.3f  flush2 %.3f"
            "  copy %.3f  map %.3f  rows %.3f  total %.3f ms\n",
            calls, acc_clear / calls, acc_build / calls, acc_flush1 / calls, acc_flush2 / calls,
            acc_copy / calls, acc_map / calls, acc_rows / calls,
            (acc_clear + acc_build + acc_flush1 + acc_flush2 + acc_copy + acc_map + acc_rows) /
                calls);
    fprintf(stderr,
            "gpu-detail: begin %.3f  flush-map %.3f  flush-draw %.3f  builds/frame %.2f"
            "  costume %.3f  null %.3f  costumes %d ms\n",
            acc_begin / calls, acc_fmap / calls, acc_fdraw / calls, (double)acc_builds / calls,
            acc_costume / calls, acc_null / calls, gpu_costume_count);
    {
        LARGE_INTEGER q0, q1, qf;
        QueryPerformanceFrequency(&qf);
        QueryPerformanceCounter(&q0);
        for (int i = 0; i < 1000; i++) {
            QueryPerformanceCounter(&q1);
        }
        QueryPerformanceCounter(&q1);
        fprintf(stderr, "gpu-clock: %.1f ns per QueryPerformanceCounter\n",
                (double)(q1.QuadPart - q0.QuadPart) * 1e9 / (double)qf.QuadPart / 1000.0);
    }
    acc_clear = acc_build = acc_flush1 = acc_flush2 = 0.0;
    acc_copy = acc_map = acc_rows = 0.0;
    acc_begin = acc_fmap = acc_fdraw = 0.0;
    acc_builds = 0;
    acc_costume = 0.0;
    acc_null = 0.0;
    calls = 0;
}

static void gpu_readback(host_gpu *gpu, uint8_t *rgba, int stride, int from_back, double *copy_ms,
                         double *map_ms, double *rows_ms)
{
    ID3D11DeviceContext *context = gpu->context;
    static int skip_map = -1;
    if (skip_map < 0) {
        skip_map = getenv("S2L_GPU_SKIP_MAP") != NULL;
    }
    if (skip_map) {
        *copy_ms = *map_ms = *rows_ms = 0.0;
        return;
    }
    if (stride <= 0) {
        stride = gpu->width * 4;
    }
    double t0 = gpu_prof_now();
    if (from_back) {
        /* The windowed path renders into the swap chain's back buffer so the
         * colour and id targets share the client size; copy the stage's
         * rectangle out of it into the stage-sized staging texture. */
        D3D11_BOX box;
        box.left = (UINT)gpu->view_x;
        box.top = (UINT)gpu->view_y;
        box.front = 0;
        box.right = (UINT)(gpu->view_x + gpu->width);
        box.bottom = (UINT)(gpu->view_y + gpu->height);
        box.back = 1;
        ID3D11DeviceContext_CopySubresourceRegion(context, (ID3D11Resource *)gpu->readback_tex, 0,
                                                  0, 0, 0, (ID3D11Resource *)gpu->back_tex, 0,
                                                  &box);
    } else {
        ID3D11DeviceContext_CopyResource(context, (ID3D11Resource *)gpu->readback_tex,
                                         (ID3D11Resource *)gpu->stage_tex);
    }
    double t1 = gpu_prof_now();
    D3D11_MAPPED_SUBRESOURCE mapped;
    if (FAILED(ID3D11DeviceContext_Map(context, (ID3D11Resource *)gpu->readback_tex, 0,
                                       D3D11_MAP_READ, 0, &mapped))) {
        return;
    }
    double t2 = gpu_prof_now();
    for (int y = 0; y < gpu->height; y++) {
        memcpy(rgba + (size_t)y * (size_t)stride,
               (const uint8_t *)mapped.pData + (size_t)y * mapped.RowPitch,
               (size_t)gpu->width * 4);
    }
    ID3D11DeviceContext_Unmap(context, (ID3D11Resource *)gpu->readback_tex, 0);
    double t3 = gpu_prof_now();
    *copy_ms = t1 - t0;
    *map_ms = t2 - t1;
    *rows_ms = t3 - t2;
}

int host_gpu_frame(host_gpu *gpu, const host_frame *frame, uint8_t *rgba, int stride, char *err,
                   size_t errlen)
{
    if (gpu == NULL || frame == NULL) {
        snprintf(err, errlen, "renderer: null argument");
        return -1;
    }
    gpu->ids_dirty = 1;
    gpu->sprites.count = 0;
    gpu->prof_begin = gpu->prof_flush_map = gpu->prof_flush_draw = 0.0;
    gpu->prof_builds = 0;
    gpu->prof_costume = 0.0;
    gpu->prof_null = 0.0;
    int prof = gpu->prof;
    double prof_clear = 0.0, prof_build = 0.0, prof_flush1 = 0.0, prof_flush2 = 0.0;
    double prof_copy = 0.0, prof_map = 0.0, prof_rows = 0.0;
    double prof_t0 = prof ? gpu_prof_now() : 0.0;
    float white[4] = {1.0f, 1.0f, 1.0f, 1.0f};
    float zero[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    /* With a window attached both paths draw into the chain's back buffer,
     * inside a viewport that puts the stage where the window wants it. The id
     * buffer is client-sized too, so the two render targets match; drawing
     * into the stage-sized texture instead would bind mismatched targets and
     * D3D11 drops the sprite draw. The rest of the client is cleared black,
     * which is what the readback path leaves there too. */
    int attached = gpu->back_rtv != NULL;
    ID3D11RenderTargetView *target_rtv = attached ? gpu->back_rtv : gpu->stage_rtv;
    if (attached) {
        /* Black everywhere the readback path would leave untouched, then white
         * over the stage, which is what the software renderer starts from.
         * When the stage covers the whole client the black pass is entirely
         * overwritten by the white one, so it is skipped. */
        int covers = gpu->view_x == 0 && gpu->view_y == 0 && gpu->width == gpu->back_w &&
                     gpu->height == gpu->back_h;
        if (!covers) {
            float black[4] = {0.0f, 0.0f, 0.0f, 1.0f};
            ID3D11DeviceContext_ClearRenderTargetView(gpu->context, target_rtv, black);
        }
        D3D11_RECT stage = {gpu->view_x, gpu->view_y, gpu->view_x + gpu->width,
                            gpu->view_y + gpu->height};
        if (gpu->context1 != NULL) {
            ID3D11DeviceContext1_ClearView(gpu->context1, (ID3D11View *)target_rtv, white, &stage,
                                           1);
        } else {
            ID3D11DeviceContext_ClearRenderTargetView(gpu->context, target_rtv, white);
        }
    } else {
        ID3D11DeviceContext_ClearRenderTargetView(gpu->context, target_rtv, white);
    }
    ID3D11DeviceContext_ClearRenderTargetView(gpu->context, gpu->ids_rtv, zero);
    gpu_draw_begin(gpu);
    if (frame->target_count > 0) {
        if (gpu_draw_target(gpu, frame, 0, &frame->targets[0], err, errlen) < 0) {
            return -1;
        }
    }
    if (prof) {
        prof_clear = gpu_prof_now() - prof_t0;
        prof_t0 = gpu_prof_now();
    }
    /* The pen layer sits between the backdrop and the sprites. Only a frame
     * with pen work (or ink already on the layer) needs the backdrop flushed
     * first; otherwise backdrop and sprites go out in one batch. */
    int pen_phase = gpu->options.draw_pen &&
                    (frame->pen_count > 0 || frame->pen_cumulative || gpu->pen_marks > 0);
    if (pen_phase) {
        if (gpu_draw_flush(gpu, target_rtv, gpu->ids_rtv) != 0) {
            snprintf(err, errlen, "gpu: cannot draw the backdrop");
            return -1;
        }
        if (prof) {
            prof_flush1 = gpu_prof_now() - prof_t0;
            prof_t0 = gpu_prof_now();
        }
        if (gpu_apply_pen(gpu, frame, err, errlen) != 0) {
            return -1;
        }
        /* An untouched pen layer is fully transparent, so compositing it is a
         * full-stage blend that cannot change a pixel. The software renderer
         * already skips it; this path used to run it every frame. */
        if (gpu->pen_marks > 0) {
            gpu_draw_composite_pen(gpu, target_rtv);
        }
    }
    for (int i = 1; i < frame->target_count; i++) {
        if (gpu_draw_target(gpu, frame, i, &frame->targets[i], err, errlen) < 0) {
            return -1;
        }
    }
    if (prof) {
        prof_build = gpu_prof_now() - prof_t0;
        prof_t0 = gpu_prof_now();
    }
    if (gpu_draw_flush(gpu, target_rtv, gpu->ids_rtv) != 0) {
        snprintf(err, errlen, "gpu: cannot draw the sprites");
        return -1;
    }
    if (prof) {
        prof_flush2 = gpu_prof_now() - prof_t0;
    }
    if (rgba != NULL) {
        gpu_readback(gpu, rgba, stride, attached, &prof_copy, &prof_map, &prof_rows);
    }
    if (prof) {
        gpu_prof_report(prof_clear, prof_build, prof_flush1, prof_flush2, prof_copy, prof_map,
                        prof_rows, gpu->prof_begin, gpu->prof_flush_map, gpu->prof_flush_draw,
                        gpu->prof_builds, gpu->prof_costume, gpu->prof_null, gpu->costume_count);
    }
    return 0;
}

const uint8_t *host_gpu_ids(host_gpu *gpu)
{
    if (gpu == NULL) {
        return NULL;
    }
    if (!gpu->ids_dirty) {
        return gpu->ids_rgba;
    }
    ID3D11DeviceContext *context = gpu->context;
    ID3D11DeviceContext_CopyResource(context, (ID3D11Resource *)gpu->ids_readback_tex,
                                     (ID3D11Resource *)gpu->ids_tex);
    D3D11_MAPPED_SUBRESOURCE mapped;
    if (SUCCEEDED(ID3D11DeviceContext_Map(context, (ID3D11Resource *)gpu->ids_readback_tex, 0,
                                          D3D11_MAP_READ, 0, &mapped))) {
        for (int y = 0; y < gpu->height; y++) {
            const uint8_t *src = (const uint8_t *)mapped.pData +
                                 (size_t)(y + gpu->ids_view_y) * mapped.RowPitch +
                                 (size_t)gpu->ids_view_x * 4;
            uint8_t *dst = gpu->ids_rgba + (size_t)y * (size_t)gpu->width * 4;
            for (int x = 0; x < gpu->width; x++) {
                dst[x * 4 + 0] = src[x * 4 + 0];
                dst[x * 4 + 1] = 0;
                dst[x * 4 + 2] = 0;
                dst[x * 4 + 3] = 255;
            }
        }
        ID3D11DeviceContext_Unmap(context, (ID3D11Resource *)gpu->ids_readback_tex, 0);
        gpu->ids_dirty = 0;
    }
    return gpu->ids_rgba;
}

void host_gpu_reset_pen(host_gpu *gpu)
{
    if (gpu != NULL) {
        gpu_pen_clear(gpu);
    }
}

int host_gpu_pen_marks(const host_gpu *gpu)
{
    return gpu != NULL ? gpu->pen_marks : 0;
}

int host_gpu_width(const host_gpu *gpu)
{
    return gpu->width;
}

int host_gpu_height(const host_gpu *gpu)
{
    return gpu->height;
}

int host_gpu_scale(const host_gpu *gpu)
{
    return gpu->scale;
}

const char *host_gpu_description(const host_gpu *gpu)
{
    return gpu != NULL ? gpu->description : "";
}
