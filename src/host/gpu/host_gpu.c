#include "host_gpu_internal.h"

#include <dxgi.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int gpu_create_device(host_gpu *gpu, char *err, size_t errlen)
{
    static const D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_1,
                                               D3D_FEATURE_LEVEL_10_0};
    UINT flags = D3D11_CREATE_DEVICE_SINGLETHREADED;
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

static int gpu_create_targets(host_gpu *gpu, char *err, size_t errlen)
{
    gpu->stage_tex = gpu_make_texture(gpu, gpu->width, gpu->height, D3D11_BIND_RENDER_TARGET,
                                      DXGI_FORMAT_R8G8B8A8_UNORM);
    gpu->ids_tex = gpu_make_texture(gpu, gpu->width, gpu->height, D3D11_BIND_RENDER_TARGET,
                                    DXGI_FORMAT_R8G8B8A8_UNORM);
    gpu->pen_tex = gpu_make_texture(gpu, gpu->width, gpu->height,
                                    D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE,
                                    DXGI_FORMAT_R8G8B8A8_UNORM);
    gpu->readback_tex = gpu_make_staging(gpu, gpu->width, gpu->height);
    gpu->ids_readback_tex = gpu_make_staging(gpu, gpu->width, gpu->height);
    if (gpu->stage_tex == NULL || gpu->ids_tex == NULL || gpu->pen_tex == NULL ||
        gpu->readback_tex == NULL || gpu->ids_readback_tex == NULL) {
        snprintf(err, errlen, "gpu: cannot create the %dx%d render targets", gpu->width,
                 gpu->height);
        return -1;
    }
    if (FAILED(ID3D11Device_CreateRenderTargetView(gpu->device, (ID3D11Resource *)gpu->stage_tex,
                                                   NULL, &gpu->stage_rtv)) ||
        FAILED(ID3D11Device_CreateRenderTargetView(gpu->device, (ID3D11Resource *)gpu->ids_tex,
                                                   NULL, &gpu->ids_rtv)) ||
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
    return 0;
}

host_gpu *host_gpu_create(const host_project *project, const host_render_options *options,
                          char *err, size_t errlen)
{
    if (project == NULL) {
        snprintf(err, errlen, "renderer: no project");
        return NULL;
    }
    host_gpu *gpu = (host_gpu *)calloc(1, sizeof(host_gpu));
    if (gpu == NULL) {
        snprintf(err, errlen, "renderer: out of memory");
        return NULL;
    }
    gpu->project = project;
    gpu->options = *options;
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
    if (gpu_create_device(gpu, err, errlen) != 0) {
        host_gpu_destroy(gpu);
        return NULL;
    }
    if (gpu_create_targets(gpu, err, errlen) != 0) {
        host_gpu_destroy(gpu);
        return NULL;
    }
    if (gpu_pipelines_create(gpu, err, errlen) != 0) {
        host_gpu_destroy(gpu);
        return NULL;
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
    free(gpu->pen_items);
    free(gpu->pen_applied);
    free(gpu->ids_rgba);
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
    double logical_w = costume->w > 0.0f ? (double)costume->w
                       : texture->logical_w > 0.0f
                           ? (double)texture->logical_w
                           : (double)texture->w / ((double)costume->resolution * (double)gpu->scale);
    double logical_h = costume->h > 0.0f ? (double)costume->h
                       : texture->logical_h > 0.0f
                           ? (double)texture->logical_h
                           : (double)texture->h / ((double)costume->resolution * (double)gpu->scale);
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
    out->misc[3] = 0.0f;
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
    gpu->pen_applied_count = 0;
    gpu->pen_applied_known = 1;
}

/* Remember the stroke list the pen target now holds, so the next frame can
 * tell which of its ops are already drawn. */
static void gpu_pen_remember(host_gpu *gpu, const host_pen_op *ops, int count)
{
    if (count > gpu->pen_applied_cap) {
        int cap = gpu->pen_applied_cap > 0 ? gpu->pen_applied_cap : 256;
        while (cap < count) {
            cap *= 2;
        }
        host_pen_op *grown =
            (host_pen_op *)realloc(gpu->pen_applied, sizeof(host_pen_op) * (size_t)cap);
        if (grown == NULL) {
            gpu->pen_applied_count = 0;
            return;
        }
        gpu->pen_applied = grown;
        gpu->pen_applied_cap = cap;
    }
    if (count > 0) {
        memcpy(gpu->pen_applied, ops, sizeof(host_pen_op) * (size_t)count);
    }
    gpu->pen_applied_count = count;
    gpu->pen_applied_known = 1;
    gpu->pen_marks = count;
}

static void gpu_pen_span(host_gpu *gpu, double sx1, double sy1, double sx2, double sy2,
                         double radius, double reach, unsigned color, double alpha, int dot)
{
    double pad = dot ? radius + 1.0 : reach;
    double min_x = (sx1 < sx2 ? sx1 : sx2) - pad;
    double max_x = (sx1 > sx2 ? sx1 : sx2) + pad;
    double min_y = (sy1 < sy2 ? sy1 : sy2) - pad;
    double max_y = (sy1 > sy2 ? sy1 : sy2) + pad;
    if (max_x <= 0.0 || max_y <= 0.0 || min_x >= (double)gpu->width ||
        min_y >= (double)gpu->height) {
        return;
    }
    if (min_x < 0.0) min_x = 0.0;
    if (min_y < 0.0) min_y = 0.0;
    if (max_x > (double)gpu->width) max_x = (double)gpu->width;
    if (max_y > (double)gpu->height) max_y = (double)gpu->height;
    gpu_pen_instance instance;
    memset(&instance, 0, sizeof(instance));
    instance.seg[0] = (float)sx1;
    instance.seg[1] = (float)sy1;
    instance.seg[2] = (float)sx2;
    instance.seg[3] = (float)sy2;
    instance.box[0] = (float)min_x;
    instance.box[1] = (float)min_y;
    instance.box[2] = (float)max_x;
    instance.box[3] = (float)max_y;
    instance.color[0] = (float)((color >> 16) & 0xFF) / 255.0f;
    instance.color[1] = (float)((color >> 8) & 0xFF) / 255.0f;
    instance.color[2] = (float)(color & 0xFF) / 255.0f;
    instance.color[3] = (float)alpha;
    instance.radius[0] = (float)radius;
    instance.radius[1] = (float)reach;
    gpu_draw_pen(gpu, &instance);
    gpu->pen_marks++;
}

static int gpu_pen_op(host_gpu *gpu, const host_frame *frame, const host_pen_op *op, char *err,
                      size_t errlen)
{
    switch (op->kind) {
    case HOST_PEN_CLEAR:
        gpu_pen_clear(gpu);
        break;
    case HOST_PEN_LINE: {
        double sx1 = (gpu->stage_w * 0.5 + op->x1) * (double)gpu->scale;
        double sy1 = (gpu->stage_h * 0.5 - op->y1) * (double)gpu->scale;
        double sx2 = (gpu->stage_w * 0.5 + op->x2) * (double)gpu->scale;
        double sy2 = (gpu->stage_h * 0.5 - op->y2) * (double)gpu->scale;
        /* Odd-width strokes take the reference's half-stage-unit snap; the y
         * flip turns it into a negative screen offset. */
        double snap = (op->size == 1.0 || op->size == 3.0) ? 0.5 * (double)gpu->scale : 0.0;
        sx1 += snap;
        sy1 -= snap;
        sx2 += snap;
        sy2 -= snap;
        double radius = op->size * 0.5 * (double)gpu->scale;
        if (radius < 0.5) {
            radius = 0.5;
        }
        gpu_pen_span(gpu, sx1, sy1, sx2, sy2, radius, radius + 0.5, op->color, op->alpha, 0);
        break;
    }
    case HOST_PEN_DOT: {
        double cx = (gpu->stage_w * 0.5 + op->x1) * (double)gpu->scale;
        double cy = (gpu->stage_h * 0.5 - op->y1) * (double)gpu->scale;
        double snap = (op->size == 1.0 || op->size == 3.0) ? 0.5 * (double)gpu->scale : 0.0;
        cx += snap;
        cy -= snap;
        double radius = op->size * 0.5 * (double)gpu->scale;
        gpu_pen_span(gpu, cx, cy, cx, cy, radius, radius + 0.5, op->color, op->alpha, 1);
        break;
    }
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
    const host_pen_op *ops = frame->pen;
    int count = frame->pen_count;
    int base = 0;          /* ops[base..count) is the layer's whole content */
    int whole_layer = 0;
    if (frame->pen_cumulative) {
        whole_layer = 1;
    } else if (count > 0 && ops[0].kind == HOST_PEN_CLEAR) {
        int later_clear = 0;
        for (int i = 1; i < count; i++) {
            if (ops[i].kind == HOST_PEN_CLEAR) {
                later_clear = 1;
                break;
            }
        }
        if (!later_clear) {
            whole_layer = 1;
            base = 1;
        }
    }
    int start = base;
    if (whole_layer) {
        if (!gpu->pen_applied_known) {
            gpu_pen_clear(gpu);
        } else {
            int keep = host_pen_common_prefix(ops + base, count - base, gpu->pen_applied,
                                              gpu->pen_applied_count);
            if (keep == gpu->pen_applied_count) {
                start = base + keep;
            } else {
                gpu_pen_clear(gpu);
            }
        }
    }
    for (int i = start; i < count; i++) {
        if (gpu_pen_op(gpu, frame, &ops[i], err, errlen) != 0) {
            return -1;
        }
    }
    if (whole_layer) {
        gpu_pen_remember(gpu, ops + base, count - base);
    } else {
        gpu->pen_applied_known = 0;
    }
    if (gpu_draw_pen_flush(gpu) != 0) {
        snprintf(err, errlen, "gpu: out of memory batching pen spans");
        return -1;
    }
    return 0;
}

static void gpu_readback(host_gpu *gpu, uint8_t *rgba)
{
    ID3D11DeviceContext *context = gpu->context;
    ID3D11DeviceContext_CopyResource(context, (ID3D11Resource *)gpu->readback_tex,
                                     (ID3D11Resource *)gpu->stage_tex);
    D3D11_MAPPED_SUBRESOURCE mapped;
    if (FAILED(ID3D11DeviceContext_Map(context, (ID3D11Resource *)gpu->readback_tex, 0,
                                       D3D11_MAP_READ, 0, &mapped))) {
        return;
    }
    for (int y = 0; y < gpu->height; y++) {
        memcpy(rgba + (size_t)y * (size_t)gpu->width * 4,
               (const uint8_t *)mapped.pData + (size_t)y * mapped.RowPitch,
               (size_t)gpu->width * 4);
    }
    ID3D11DeviceContext_Unmap(context, (ID3D11Resource *)gpu->readback_tex, 0);
}

int host_gpu_frame(host_gpu *gpu, const host_frame *frame, uint8_t *rgba, char *err, size_t errlen)
{
    if (gpu == NULL || frame == NULL || rgba == NULL) {
        snprintf(err, errlen, "renderer: null argument");
        return -1;
    }
    gpu->ids_dirty = 1;
    gpu->sprites.count = 0;
    gpu->pen_count = 0;
    float white[4] = {1.0f, 1.0f, 1.0f, 1.0f};
    float zero[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    ID3D11DeviceContext_ClearRenderTargetView(gpu->context, gpu->stage_rtv, white);
    ID3D11DeviceContext_ClearRenderTargetView(gpu->context, gpu->ids_rtv, zero);
    gpu_draw_begin(gpu);
    if (frame->target_count > 0) {
        if (gpu_draw_target(gpu, frame, 0, &frame->targets[0], err, errlen) < 0) {
            return -1;
        }
    }
    if (gpu_draw_flush(gpu, gpu->stage_rtv, gpu->ids_rtv) != 0) {
        snprintf(err, errlen, "gpu: cannot draw the backdrop");
        return -1;
    }
    if (gpu->options.draw_pen) {
        if (gpu_apply_pen(gpu, frame, err, errlen) != 0) {
            return -1;
        }
        gpu_draw_composite_pen(gpu);
    }
    for (int i = 1; i < frame->target_count; i++) {
        if (gpu_draw_target(gpu, frame, i, &frame->targets[i], err, errlen) < 0) {
            return -1;
        }
    }
    if (gpu_draw_flush(gpu, gpu->stage_rtv, gpu->ids_rtv) != 0) {
        snprintf(err, errlen, "gpu: cannot draw the sprites");
        return -1;
    }
    gpu_readback(gpu, rgba);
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
            const uint8_t *src = (const uint8_t *)mapped.pData + (size_t)y * mapped.RowPitch;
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
