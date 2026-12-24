#include "host_gpu_internal.h"

#include <d3dcompiler.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_gpu_shaders.h"

static int compile_once(const char *entry, const char *target, ID3DBlob **out, char *err,
                        size_t errlen)
{
    ID3DBlob *errors = NULL;
    UINT flags = D3DCOMPILE_ENABLE_STRICTNESS | D3DCOMPILE_OPTIMIZATION_LEVEL3;
    int prof = getenv("S2L_PROFILE") != NULL;
    double t0 = prof ? gpu_prof_now() : 0.0;
    HRESULT hr = D3DCompile(GPU_SHADER_SOURCE, strlen(GPU_SHADER_SOURCE), "host_gpu", NULL, NULL,
                            entry, target, flags, 0, out, &errors);
    if (prof && SUCCEEDED(hr)) {
        fprintf(stderr, "gpu-profile: shader %s %.2f ms (%lu bytes)\n", entry,
                gpu_prof_now() - t0,
                (unsigned long)ID3D10Blob_GetBufferSize(*out));
    }
    if (FAILED(hr)) {
        const char *message = errors != NULL ? (const char *)ID3D10Blob_GetBufferPointer(errors)
                                             : "unknown compiler error";
        snprintf(err, errlen, "shader %s: %.400s", entry, message);
        if (errors != NULL) {
            ID3D10Blob_Release(errors);
        }
        return -1;
    }
    if (errors != NULL) {
        ID3D10Blob_Release(errors);
    }
    return 0;
}

/* Shader compilation is pure CPU work: D3DCompile does not touch the device,
 * so the six stages can compile on their own threads while the device is being
 * created. compile_stage() adopts a finished blob when one was prefetched and
 * compiles synchronously otherwise. */
typedef struct gpu_shader_job {
    const char *entry;
    const char *target;
    ID3DBlob *blob;
    char err[512];
    int status;
    int started;
    HANDLE thread;
} gpu_shader_job;

static gpu_shader_job gpu_shader_jobs[] = {
    {"VSSprite", "vs_4_0", NULL, {0}, 0, 0, NULL},
    {"PSSprite", "ps_4_0", NULL, {0}, 0, 0, NULL},
    {"VSPen", "vs_4_0", NULL, {0}, 0, 0, NULL},
    {"PSPen", "ps_4_0", NULL, {0}, 0, 0, NULL},
    {"VSFull", "vs_4_0", NULL, {0}, 0, 0, NULL},
    {"PSComposite", "ps_4_0", NULL, {0}, 0, 0, NULL},
    {"PSZoom", "ps_4_0", NULL, {0}, 0, 0, NULL},
};

static DWORD WINAPI shader_job_main(LPVOID arg)
{
    gpu_shader_job *job = (gpu_shader_job *)arg;
    job->status = compile_once(job->entry, job->target, &job->blob, job->err, sizeof(job->err));
    return 0;
}

void gpu_shaders_prefetch(void)
{
    for (size_t i = 0; i < sizeof(gpu_shader_jobs) / sizeof(gpu_shader_jobs[0]); i++) {
        gpu_shader_job *job = &gpu_shader_jobs[i];
        if (job->started) {
            continue;
        }
        memset(job->err, 0, sizeof(job->err));
        job->blob = NULL;
        job->status = -1;
        job->thread = CreateThread(NULL, 0, shader_job_main, job, 0, NULL);
        job->started = job->thread != NULL ? 1 : 0;
    }
}

void gpu_shaders_discard(void)
{
    for (size_t i = 0; i < sizeof(gpu_shader_jobs) / sizeof(gpu_shader_jobs[0]); i++) {
        gpu_shader_job *job = &gpu_shader_jobs[i];
        if (job->thread != NULL) {
            WaitForSingleObject(job->thread, INFINITE);
            CloseHandle(job->thread);
            job->thread = NULL;
        }
        if (job->blob != NULL) {
            ID3D10Blob_Release(job->blob);
            job->blob = NULL;
        }
        job->started = 0;
    }
}

static int compile_stage(const char *entry, const char *target, ID3DBlob **out, char *err,
                         size_t errlen)
{
    for (size_t i = 0; i < sizeof(gpu_shader_jobs) / sizeof(gpu_shader_jobs[0]); i++) {
        gpu_shader_job *job = &gpu_shader_jobs[i];
        if (strcmp(job->entry, entry) != 0) {
            continue;
        }
        if (!job->started) {
            break;
        }
        if (job->thread != NULL) {
            WaitForSingleObject(job->thread, INFINITE);
            CloseHandle(job->thread);
            job->thread = NULL;
        }
        job->started = 0;
        if (job->status == 0) {
            *out = job->blob;
            job->blob = NULL;
            return 0;
        }
        snprintf(err, errlen, "%s", job->err);
        return -1;
    }
    return compile_once(entry, target, out, err, errlen);
}

static int create_vertex_shader(host_gpu *gpu, const char *entry, const D3D11_INPUT_ELEMENT_DESC *layout,
                                UINT layout_count, ID3D11VertexShader **shader,
                                ID3D11InputLayout **input_layout, char *err, size_t errlen)
{
    ID3DBlob *blob = NULL;
    if (compile_stage(entry, "vs_4_0", &blob, err, errlen) != 0) {
        return -1;
    }
    HRESULT hr = ID3D11Device_CreateVertexShader(gpu->device, ID3D10Blob_GetBufferPointer(blob),
                                                 ID3D10Blob_GetBufferSize(blob), NULL, shader);
    if (SUCCEEDED(hr) && input_layout != NULL) {
        hr = ID3D11Device_CreateInputLayout(gpu->device, layout, layout_count,
                                            ID3D10Blob_GetBufferPointer(blob),
                                            ID3D10Blob_GetBufferSize(blob), input_layout);
    }
    ID3D10Blob_Release(blob);
    if (FAILED(hr)) {
        snprintf(err, errlen, "shader %s: device rejected it (0x%08lx)", entry, (unsigned long)hr);
        return -1;
    }
    return 0;
}

static int create_pixel_shader(host_gpu *gpu, const char *entry, ID3D11PixelShader **shader,
                               char *err, size_t errlen)
{
    ID3DBlob *blob = NULL;
    if (compile_stage(entry, "ps_4_0", &blob, err, errlen) != 0) {
        return -1;
    }
    HRESULT hr = ID3D11Device_CreatePixelShader(gpu->device, ID3D10Blob_GetBufferPointer(blob),
                                                ID3D10Blob_GetBufferSize(blob), NULL, shader);
    ID3D10Blob_Release(blob);
    if (FAILED(hr)) {
        snprintf(err, errlen, "shader %s: device rejected it (0x%08lx)", entry, (unsigned long)hr);
        return -1;
    }
    return 0;
}

static int create_buffers(host_gpu *gpu, char *err, size_t errlen)
{
    static const float quad[12] = {0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 1.0f,
                                   1.0f, 0.0f, 1.0f, 1.0f, 0.0f, 1.0f};
    D3D11_BUFFER_DESC desc;
    memset(&desc, 0, sizeof(desc));
    desc.Usage = D3D11_USAGE_IMMUTABLE;
    desc.ByteWidth = sizeof(quad);
    desc.BindFlags = D3D11_BIND_VERTEX_BUFFER;
    D3D11_SUBRESOURCE_DATA data;
    memset(&data, 0, sizeof(data));
    data.pSysMem = quad;
    if (FAILED(ID3D11Device_CreateBuffer(gpu->device, &desc, &data, &gpu->quad_vb))) {
        snprintf(err, errlen, "gpu: cannot create the quad vertex buffer");
        return -1;
    }
    memset(&desc, 0, sizeof(desc));
    desc.Usage = D3D11_USAGE_DYNAMIC;
    desc.ByteWidth = 32;
    desc.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    if (FAILED(ID3D11Device_CreateBuffer(gpu->device, &desc, NULL, &gpu->frame_cb))) {
        snprintf(err, errlen, "gpu: cannot create the frame constant buffer");
        return -1;
    }
    return 0;
}

static int create_states(host_gpu *gpu, char *err, size_t errlen)
{
    D3D11_BLEND_DESC blend;
    memset(&blend, 0, sizeof(blend));
    blend.IndependentBlendEnable = TRUE;
    for (int i = 0; i < 2; i++) {
        blend.RenderTarget[i].BlendEnable = TRUE;
        blend.RenderTarget[i].SrcBlend =
            i == 0 ? D3D11_BLEND_SRC_ALPHA : D3D11_BLEND_ONE;
        blend.RenderTarget[i].DestBlend = D3D11_BLEND_INV_SRC_ALPHA;
        blend.RenderTarget[i].BlendOp = D3D11_BLEND_OP_ADD;
        blend.RenderTarget[i].SrcBlendAlpha = D3D11_BLEND_ONE;
        blend.RenderTarget[i].DestBlendAlpha = D3D11_BLEND_INV_SRC_ALPHA;
        blend.RenderTarget[i].BlendOpAlpha = D3D11_BLEND_OP_ADD;
        blend.RenderTarget[i].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
    }
    if (FAILED(ID3D11Device_CreateBlendState(gpu->device, &blend, &gpu->blend))) {
        snprintf(err, errlen, "gpu: cannot create the blend state");
        return -1;
    }
    /* The pen layer accumulates premultiplied colour (the pen flush blends
     * straight source colour by SRC_ALPHA onto transparent black), so its
     * composite is premultiplied-over: source adds as ONE, not SRC_ALPHA.
     * Blending it with SRC_ALPHA squares every edge pixel's coverage. */
    D3D11_BLEND_DESC pre;
    memset(&pre, 0, sizeof(pre));
    pre.RenderTarget[0].BlendEnable = TRUE;
    pre.RenderTarget[0].SrcBlend = D3D11_BLEND_ONE;
    pre.RenderTarget[0].DestBlend = D3D11_BLEND_INV_SRC_ALPHA;
    pre.RenderTarget[0].BlendOp = D3D11_BLEND_OP_ADD;
    pre.RenderTarget[0].SrcBlendAlpha = D3D11_BLEND_ONE;
    pre.RenderTarget[0].DestBlendAlpha = D3D11_BLEND_INV_SRC_ALPHA;
    pre.RenderTarget[0].BlendOpAlpha = D3D11_BLEND_OP_ADD;
    pre.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
    if (FAILED(ID3D11Device_CreateBlendState(gpu->device, &pre, &gpu->blend_pre))) {
        snprintf(err, errlen, "gpu: cannot create the pen composite blend state");
        return -1;
    }
    D3D11_RASTERIZER_DESC raster;
    memset(&raster, 0, sizeof(raster));
    raster.FillMode = D3D11_FILL_SOLID;
    raster.CullMode = D3D11_CULL_NONE;
    raster.DepthClipEnable = FALSE;
    raster.ScissorEnable = FALSE;
    raster.MultisampleEnable = FALSE;
    raster.AntialiasedLineEnable = FALSE;
    if (FAILED(ID3D11Device_CreateRasterizerState(gpu->device, &raster, &gpu->raster))) {
        snprintf(err, errlen, "gpu: cannot create the rasterizer state");
        return -1;
    }
    D3D11_DEPTH_STENCIL_DESC depth;
    memset(&depth, 0, sizeof(depth));
    depth.DepthEnable = FALSE;
    depth.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ZERO;
    depth.DepthFunc = D3D11_COMPARISON_ALWAYS;
    depth.StencilEnable = FALSE;
    if (FAILED(ID3D11Device_CreateDepthStencilState(gpu->device, &depth, &gpu->depth_off))) {
        snprintf(err, errlen, "gpu: cannot create the depth state");
        return -1;
    }
    D3D11_SAMPLER_DESC sampler;
    memset(&sampler, 0, sizeof(sampler));
    sampler.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    sampler.AddressU = D3D11_TEXTURE_ADDRESS_CLAMP;
    sampler.AddressV = D3D11_TEXTURE_ADDRESS_CLAMP;
    sampler.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    sampler.ComparisonFunc = D3D11_COMPARISON_NEVER;
    sampler.MinLOD = 0.0f;
    sampler.MaxLOD = D3D11_FLOAT32_MAX;
    if (FAILED(ID3D11Device_CreateSamplerState(gpu->device, &sampler, &gpu->linear_sampler))) {
        snprintf(err, errlen, "gpu: cannot create the sampler state");
        return -1;
    }
    return 0;
}

int gpu_pipelines_create(host_gpu *gpu, char *err, size_t errlen)
{
    static const D3D11_INPUT_ELEMENT_DESC sprite_layout[] = {
        {"POSITION", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 0, D3D11_INPUT_PER_VERTEX_DATA, 0},
        {"TEXCOORD", 0, DXGI_FORMAT_R32G32_FLOAT, 1, 0, D3D11_INPUT_PER_INSTANCE_DATA, 1},
        {"TEXCOORD", 1, DXGI_FORMAT_R32G32_FLOAT, 1, 8, D3D11_INPUT_PER_INSTANCE_DATA, 1},
        {"TEXCOORD", 2, DXGI_FORMAT_R32G32_FLOAT, 1, 16, D3D11_INPUT_PER_INSTANCE_DATA, 1},
        {"TEXCOORD", 3, DXGI_FORMAT_R32G32B32A32_FLOAT, 1, 24, D3D11_INPUT_PER_INSTANCE_DATA, 1},
        {"TEXCOORD", 4, DXGI_FORMAT_R32G32B32A32_FLOAT, 1, 40, D3D11_INPUT_PER_INSTANCE_DATA, 1},
        {"TEXCOORD", 5, DXGI_FORMAT_R32G32B32A32_FLOAT, 1, 56, D3D11_INPUT_PER_INSTANCE_DATA, 1},
        {"TEXCOORD", 6, DXGI_FORMAT_R32G32B32A32_FLOAT, 1, 72, D3D11_INPUT_PER_INSTANCE_DATA, 1},
    };
    static const D3D11_INPUT_ELEMENT_DESC pen_layout[] = {
        {"POSITION", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 0, D3D11_INPUT_PER_VERTEX_DATA, 0},
        {"TEXCOORD", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 1, 0, D3D11_INPUT_PER_INSTANCE_DATA, 1},
        {"TEXCOORD", 1, DXGI_FORMAT_R32G32B32A32_FLOAT, 1, 16, D3D11_INPUT_PER_INSTANCE_DATA, 1},
        {"TEXCOORD", 2, DXGI_FORMAT_R32G32B32A32_FLOAT, 1, 32, D3D11_INPUT_PER_INSTANCE_DATA, 1},
        {"TEXCOORD", 3, DXGI_FORMAT_R32_FLOAT, 1, 48, D3D11_INPUT_PER_INSTANCE_DATA, 1},
    };
    if (create_vertex_shader(gpu, "VSSprite", sprite_layout,
                             (UINT)(sizeof(sprite_layout) / sizeof(sprite_layout[0])), &gpu->sprite_vs,
                             &gpu->sprite_layout, err, errlen) != 0) {
        return -1;
    }
    if (create_pixel_shader(gpu, "PSSprite", &gpu->sprite_ps, err, errlen) != 0) {
        return -1;
    }
    if (create_vertex_shader(gpu, "VSPen", pen_layout,
                             (UINT)(sizeof(pen_layout) / sizeof(pen_layout[0])), &gpu->pen_vs,
                             &gpu->pen_layout, err, errlen) != 0) {
        return -1;
    }
    if (create_pixel_shader(gpu, "PSPen", &gpu->pen_ps, err, errlen) != 0) {
        return -1;
    }
    if (create_vertex_shader(gpu, "VSFull", NULL, 0, &gpu->composite_vs, NULL, err, errlen) != 0) {
        return -1;
    }
    if (create_pixel_shader(gpu, "PSComposite", &gpu->composite_ps, err, errlen) != 0) {
        return -1;
    }
    if (create_pixel_shader(gpu, "PSZoom", &gpu->zoom_ps, err, errlen) != 0) {
        return -1;
    }
    if (create_buffers(gpu, err, errlen) != 0) {
        return -1;
    }
    if (create_states(gpu, err, errlen) != 0) {
        return -1;
    }
    /* State that never changes over the life of the renderer: the rasterizer,
     * depth, default blend, sampler, quad vertex buffer, constant buffers and
     * topology are bound once here so each frame only touches what varies. */
    ID3D11DeviceContext *context = gpu->context;
    ID3D11DeviceContext_RSSetState(context, gpu->raster);
    ID3D11DeviceContext_OMSetDepthStencilState(context, gpu->depth_off, 0);
    ID3D11DeviceContext_OMSetBlendState(context, gpu->blend, NULL, 0xFFFFFFFF);
    ID3D11DeviceContext_IASetPrimitiveTopology(context, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ID3D11DeviceContext_PSSetSamplers(context, 0, 1, &gpu->linear_sampler);
    ID3D11DeviceContext_VSSetConstantBuffers(context, 0, 1, &gpu->frame_cb);
    ID3D11DeviceContext_PSSetConstantBuffers(context, 0, 1, &gpu->frame_cb);
    UINT stride = sizeof(float) * 2;
    UINT offset = 0;
    ID3D11DeviceContext_IASetVertexBuffers(context, 0, 1, &gpu->quad_vb, &stride, &offset);
    gpu->cur_blend = gpu->blend;
    gpu->frame_cb_dirty = 1;
    return 0;
}

void gpu_pipelines_destroy(host_gpu *gpu)
{
    gpu_shaders_discard();
    if (gpu->sprite_vs != NULL) ID3D11VertexShader_Release(gpu->sprite_vs);
    if (gpu->sprite_ps != NULL) ID3D11PixelShader_Release(gpu->sprite_ps);
    if (gpu->pen_vs != NULL) ID3D11VertexShader_Release(gpu->pen_vs);
    if (gpu->pen_ps != NULL) ID3D11PixelShader_Release(gpu->pen_ps);
    if (gpu->composite_vs != NULL) ID3D11VertexShader_Release(gpu->composite_vs);
    if (gpu->composite_ps != NULL) ID3D11PixelShader_Release(gpu->composite_ps);
    if (gpu->zoom_ps != NULL) ID3D11PixelShader_Release(gpu->zoom_ps);
    if (gpu->sprite_layout != NULL) ID3D11InputLayout_Release(gpu->sprite_layout);
    if (gpu->pen_layout != NULL) ID3D11InputLayout_Release(gpu->pen_layout);
    if (gpu->frame_cb != NULL) ID3D11Buffer_Release(gpu->frame_cb);
    if (gpu->quad_vb != NULL) ID3D11Buffer_Release(gpu->quad_vb);
    for (int i = 0; i < GPU_IB_RING; i++) {
        if (gpu->sprite_ib[i] != NULL) ID3D11Buffer_Release(gpu->sprite_ib[i]);
        if (gpu->pen_ib[i] != NULL) ID3D11Buffer_Release(gpu->pen_ib[i]);
    }
    if (gpu->blend != NULL) ID3D11BlendState_Release(gpu->blend);
    if (gpu->blend_pre != NULL) ID3D11BlendState_Release(gpu->blend_pre);
    if (gpu->raster != NULL) ID3D11RasterizerState_Release(gpu->raster);
    if (gpu->depth_off != NULL) ID3D11DepthStencilState_Release(gpu->depth_off);
    if (gpu->linear_sampler != NULL) ID3D11SamplerState_Release(gpu->linear_sampler);
}

void gpu_state_invalidate(host_gpu *gpu)
{
    gpu->cur_rt0 = NULL;
    gpu->cur_rt1 = NULL;
    gpu->cur_rt_count = -1;
    gpu->cur_vp_valid = 0;
    gpu->cur_layout = NULL;
    gpu->cur_vs = NULL;
    gpu->cur_ps = NULL;
    gpu->cur_srv0 = NULL;
    gpu->cur_blend = gpu->blend;
}

void gpu_state_viewport_rect(host_gpu *gpu, int x, int y, int width, int height)
{
    if (gpu->cur_vp_valid && gpu->cur_vp_x == (float)x && gpu->cur_vp_y == (float)y &&
        gpu->cur_vp_w == (float)width && gpu->cur_vp_h == (float)height) {
        return;
    }
    D3D11_VIEWPORT viewport;
    memset(&viewport, 0, sizeof(viewport));
    /* The stage sits at view_x/view_y inside the target: the origin when the
     * renderer owns its own buffer, and the stage's place in the window's
     * client area when it is drawing straight into the swap chain. */
    viewport.TopLeftX = (float)x;
    viewport.TopLeftY = (float)y;
    viewport.Width = (float)width;
    viewport.Height = (float)height;
    viewport.MaxDepth = 1.0f;
    ID3D11DeviceContext_RSSetViewports(gpu->context, 1, &viewport);
    gpu->cur_vp_valid = 1;
    gpu->cur_vp_x = (float)x;
    gpu->cur_vp_y = (float)y;
    gpu->cur_vp_w = (float)width;
    gpu->cur_vp_h = (float)height;
}

void gpu_state_viewport(host_gpu *gpu, int x, int y)
{
    gpu_state_viewport_rect(gpu, x, y, gpu->width, gpu->height);
}

void gpu_state_targets(host_gpu *gpu, ID3D11RenderTargetView *rt0, ID3D11RenderTargetView *rt1)
{
    int count = rt1 != NULL ? 2 : 1;
    if (rt0 == NULL) {
        count = 0;
    }
    if (gpu->cur_rt_count == count && gpu->cur_rt0 == rt0 && gpu->cur_rt1 == rt1) {
        return;
    }
    ID3D11RenderTargetView *targets[2] = {rt0, rt1};
    ID3D11DeviceContext_OMSetRenderTargets(gpu->context, (UINT)count, targets, NULL);
    gpu->cur_rt_count = count;
    gpu->cur_rt0 = rt0;
    gpu->cur_rt1 = rt1;
}

void gpu_state_pipeline(host_gpu *gpu, ID3D11InputLayout *layout, ID3D11VertexShader *vs,
                        ID3D11PixelShader *ps)
{
    ID3D11DeviceContext *context = gpu->context;
    if (gpu->cur_layout != layout) {
        ID3D11DeviceContext_IASetInputLayout(context, layout);
        gpu->cur_layout = layout;
    }
    if (gpu->cur_vs != vs) {
        ID3D11DeviceContext_VSSetShader(context, vs, NULL, 0);
        gpu->cur_vs = vs;
    }
    if (gpu->cur_ps != ps) {
        ID3D11DeviceContext_PSSetShader(context, ps, NULL, 0);
        gpu->cur_ps = ps;
    }
}

void gpu_state_blend(host_gpu *gpu, ID3D11BlendState *blend)
{
    if (gpu->cur_blend == blend) {
        return;
    }
    ID3D11DeviceContext_OMSetBlendState(gpu->context, blend, NULL, 0xFFFFFFFF);
    gpu->cur_blend = blend;
}

void gpu_draw_begin(host_gpu *gpu)
{
    ID3D11DeviceContext *context = gpu->context;
    LARGE_INTEGER t0, t1, freq;
    if (gpu->prof) {
        QueryPerformanceCounter(&t0);
    }
    if (gpu->frame_cb_dirty) {
        D3D11_MAPPED_SUBRESOURCE mapped;
        if (SUCCEEDED(ID3D11DeviceContext_Map(context, (ID3D11Resource *)gpu->frame_cb, 0,
                                              D3D11_MAP_WRITE_DISCARD, 0, &mapped))) {
            float *data = (float *)mapped.pData;
            data[0] = (float)gpu->width;
            data[1] = (float)gpu->height;
            data[2] = (float)(gpu->zoomed ? 0 : gpu->view_x);
            data[3] = (float)(gpu->zoomed ? 0 : gpu->view_y);
            data[4] = (float)gpu->view_x;
            data[5] = (float)gpu->view_y;
            data[6] = (float)gpu->zoom;
            data[7] = 0.0f;
            ID3D11DeviceContext_Unmap(context, (ID3D11Resource *)gpu->frame_cb, 0);
        }
        gpu->frame_cb_dirty = 0;
    }
    gpu_state_viewport(gpu, gpu->zoomed ? 0 : gpu->view_x, gpu->zoomed ? 0 : gpu->view_y);
    gpu_state_pipeline(gpu, gpu->sprite_layout, gpu->sprite_vs, gpu->sprite_ps);
    gpu_state_blend(gpu, gpu->blend);
    if (gpu->prof) {
        QueryPerformanceCounter(&t1);
        QueryPerformanceFrequency(&freq);
        gpu->prof_begin += (double)(t1.QuadPart - t0.QuadPart) * 1000.0 / (double)freq.QuadPart;
    }
}

static int grow_instance_buffer(host_gpu *gpu, ID3D11Buffer **buffer, int *capacity, int needed,
                                UINT stride, char *err, size_t errlen)
{
    if (needed <= *capacity) {
        return 0;
    }
    int cap = *capacity > 0 ? *capacity : 256;
    while (cap < needed) {
        cap *= 2;
    }
    if (*buffer != NULL) {
        ID3D11Buffer_Release(*buffer);
        *buffer = NULL;
    }
    D3D11_BUFFER_DESC desc;
    memset(&desc, 0, sizeof(desc));
    desc.Usage = D3D11_USAGE_DYNAMIC;
    desc.ByteWidth = (UINT)((size_t)cap * stride);
    desc.BindFlags = D3D11_BIND_VERTEX_BUFFER;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    if (FAILED(ID3D11Device_CreateBuffer(gpu->device, &desc, NULL, buffer))) {
        snprintf(err, errlen, "gpu: cannot grow the instance buffer to %d", cap);
        *capacity = 0;
        return -1;
    }
    *capacity = cap;
    return 0;
}

/* Fill the next ring slot and bind it. Returns the slot index, or -1. */
static int instance_buffer_upload(host_gpu *gpu, ID3D11Buffer **ring, int *caps, int *next,
                                  const void *items, int count, size_t item_size, UINT stride,
                                  char *err, size_t errlen)
{
    int slot = *next;
    if (grow_instance_buffer(gpu, &ring[slot], &caps[slot], count, stride, err, errlen) != 0) {
        return -1;
    }
    ID3D11DeviceContext *context = gpu->context;
    D3D11_MAPPED_SUBRESOURCE mapped;
    if (FAILED(ID3D11DeviceContext_Map(context, (ID3D11Resource *)ring[slot], 0,
                                       D3D11_MAP_WRITE_DISCARD, 0, &mapped))) {
        return -1;
    }
    memcpy(mapped.pData, items, item_size * (size_t)count);
    ID3D11DeviceContext_Unmap(context, (ID3D11Resource *)ring[slot], 0);
    UINT offset = 0;
    ID3D11DeviceContext_IASetVertexBuffers(context, 1, 1, &ring[slot], &stride, &offset);
    *next = (slot + 1) % GPU_IB_RING;
    return slot;
}

int gpu_draw_sprite(host_gpu *gpu, const gpu_sprite_instance *instance,
                    ID3D11ShaderResourceView *srv)
{
    if (gpu->sprites.count == gpu->sprites.cap) {
        int cap = gpu->sprites.cap > 0 ? gpu->sprites.cap * 2 : 64;
        gpu_sprite_instance *items =
            (gpu_sprite_instance *)realloc(gpu->sprites.items, sizeof(*items) * (size_t)cap);
        if (items == NULL) {
            return -1;
        }
        gpu->sprites.items = items;
        ID3D11ShaderResourceView **srvs = (ID3D11ShaderResourceView **)realloc(
            gpu->sprites.srvs, sizeof(*srvs) * (size_t)cap);
        if (srvs == NULL) {
            return -1;
        }
        gpu->sprites.srvs = srvs;
        gpu->sprites.cap = cap;
    }
    gpu->sprites.items[gpu->sprites.count] = *instance;
    gpu->sprites.srvs[gpu->sprites.count] = srv;
    gpu->sprites.count++;
    return 0;
}

int gpu_draw_flush(host_gpu *gpu, ID3D11RenderTargetView *rt0, ID3D11RenderTargetView *rt1)
{
    int count = gpu->sprites.count;
    if (count == 0) {
        return 0;
    }
    char err[256] = {0};
    ID3D11DeviceContext *context = gpu->context;
    LARGE_INTEGER t0, t1, freq;
    if (gpu->prof) {
        QueryPerformanceCounter(&t0);
    }
    /* Pen stamps go straight to the pen layer, which is stage-anchored whatever
     * the colour target is doing. */
    if (rt0 == gpu->pen_rtv || gpu->zoomed) {
        gpu_state_viewport(gpu, 0, 0);
    } else {
        gpu_state_viewport(gpu, gpu->view_x, gpu->view_y);
    }
    gpu_state_targets(gpu, rt0, rt1);
    gpu_state_pipeline(gpu, gpu->sprite_layout, gpu->sprite_vs, gpu->sprite_ps);
    gpu_state_blend(gpu, gpu->blend);
    if (instance_buffer_upload(gpu, gpu->sprite_ib, gpu->sprite_ib_cap, &gpu->sprite_ib_next,
                               gpu->sprites.items, count, sizeof(gpu_sprite_instance),
                               sizeof(gpu_sprite_instance), err, sizeof(err)) < 0) {
        gpu->sprites.count = 0;
        return -1;
    }
    if (gpu->prof) {
        QueryPerformanceCounter(&t1);
        QueryPerformanceFrequency(&freq);
        gpu->prof_flush_map += (double)(t1.QuadPart - t0.QuadPart) * 1000.0 / (double)freq.QuadPart;
        QueryPerformanceCounter(&t0);
    }
    int start = 0;
    while (start < count) {
        int end = start + 1;
        while (end < count && gpu->sprites.srvs[end] == gpu->sprites.srvs[start]) {
            end++;
        }
        ID3D11ShaderResourceView *srv = gpu->sprites.srvs[start];
        if (gpu->cur_srv0 != srv) {
            ID3D11DeviceContext_PSSetShaderResources(context, 0, 1, &srv);
            gpu->cur_srv0 = srv;
        }
        ID3D11DeviceContext_DrawInstanced(context, 6, (UINT)(end - start), 0, (UINT)start);
        start = end;
    }
    if (gpu->prof) {
        QueryPerformanceCounter(&t1);
        gpu->prof_flush_draw += (double)(t1.QuadPart - t0.QuadPart) * 1000.0 / (double)freq.QuadPart;
    }
    gpu->sprites.count = 0;
    return 0;
}

static int pen_batch_open(host_gpu *gpu, int min_cap, char *err, size_t errlen)
{
    int slot = gpu->pen_ib_next;
    if (grow_instance_buffer(gpu, &gpu->pen_ib[slot], &gpu->pen_ib_cap[slot], min_cap,
                             sizeof(gpu_pen_instance), err, errlen) != 0) {
        return -1;
    }
    D3D11_MAPPED_SUBRESOURCE mapped;
    if (FAILED(ID3D11DeviceContext_Map(gpu->context, (ID3D11Resource *)gpu->pen_ib[slot], 0,
                                       D3D11_MAP_WRITE_DISCARD, 0, &mapped))) {
        snprintf(err, errlen, "gpu: cannot map the pen instance buffer");
        return -1;
    }
    gpu->pen_map = (gpu_pen_instance *)mapped.pData;
    gpu->pen_map_count = 0;
    gpu->pen_map_cap = gpu->pen_ib_cap[slot];
    gpu->pen_map_slot = slot;
    gpu->pen_ib_next = (slot + 1) % GPU_IB_RING;
    return 0;
}

int gpu_draw_pen_begin(host_gpu *gpu, int expected, char *err, size_t errlen)
{
    if (expected < 256) {
        expected = 256;
    }
    gpu->pen_batch_hint = expected;
    if (gpu->pen_map != NULL) {
        return 0;
    }
    return pen_batch_open(gpu, expected, err, errlen);
}

gpu_pen_instance *gpu_draw_pen_reserve(host_gpu *gpu, char *err, size_t errlen)
{
    if (gpu->pen_map == NULL) {
        int cap = gpu->pen_batch_hint > 0 ? gpu->pen_batch_hint : 256;
        if (pen_batch_open(gpu, cap, err, errlen) != 0) {
            return NULL;
        }
    } else if (gpu->pen_map_count == gpu->pen_map_cap) {
        int cap = gpu->pen_map_cap > 0 ? gpu->pen_map_cap * 2 : 256;
        if (gpu_draw_pen_flush(gpu) != 0) {
            return NULL;
        }
        if (pen_batch_open(gpu, cap, err, errlen) != 0) {
            return NULL;
        }
    }
    return &gpu->pen_map[gpu->pen_map_count++];
}

int gpu_draw_pen_flush(host_gpu *gpu)
{
    if (gpu->pen_map == NULL) {
        return 0;
    }
    int count = gpu->pen_map_count;
    int slot = gpu->pen_map_slot;
    ID3D11DeviceContext *context = gpu->context;
    ID3D11DeviceContext_Unmap(context, (ID3D11Resource *)gpu->pen_ib[slot], 0);
    gpu->pen_map = NULL;
    gpu->pen_map_count = 0;
    if (count == 0) {
        return 0;
    }
    /* The pen layer is always stage-sized and anchored at its own origin, even
     * when the colour target is the larger client area. */
    gpu_state_viewport(gpu, 0, 0);
    gpu_state_targets(gpu, gpu->pen_rtv, NULL);
    gpu_state_pipeline(gpu, gpu->pen_layout, gpu->pen_vs, gpu->pen_ps);
    UINT stride = sizeof(gpu_pen_instance);
    UINT offset = 0;
    ID3D11DeviceContext_IASetVertexBuffers(context, 1, 1, &gpu->pen_ib[slot], &stride, &offset);
    ID3D11DeviceContext_DrawInstanced(context, 6, (UINT)count, 0, 0);
    return 0;
}

void gpu_draw_composite_pen(host_gpu *gpu, ID3D11RenderTargetView *target)
{
    ID3D11DeviceContext *context = gpu->context;
    /* The pen flush left the stage-local viewport in place; the composite has
     * to cover the stage's place in the colour target. */
    gpu_state_viewport(gpu, gpu->zoomed ? 0 : gpu->view_x, gpu->zoomed ? 0 : gpu->view_y);
    gpu_state_targets(gpu, target, NULL);
    gpu_state_blend(gpu, gpu->blend_pre);
    gpu_state_pipeline(gpu, NULL, gpu->composite_vs, gpu->composite_ps);
    ID3D11DeviceContext_PSSetShaderResources(context, 1, 1, &gpu->pen_srv);
    ID3D11DeviceContext_Draw(context, 3, 0);
    gpu_state_blend(gpu, gpu->blend);
    ID3D11ShaderResourceView *none = NULL;
    ID3D11DeviceContext_PSSetShaderResources(context, 1, 1, &none);
}

void gpu_draw_present_zoom(host_gpu *gpu)
{
    ID3D11DeviceContext *context = gpu->context;
    float black[4] = {0.0f, 0.0f, 0.0f, 1.0f};
    gpu_state_targets(gpu, gpu->back_rtv, NULL);
    ID3D11DeviceContext_ClearRenderTargetView(context, gpu->back_rtv, black);
    int width = (int)(gpu->width * gpu->zoom);
    int height = (int)(gpu->height * gpu->zoom);
    gpu_state_viewport_rect(gpu, gpu->view_x, gpu->view_y, width, height);
    gpu_state_blend(gpu, NULL);
    gpu_state_pipeline(gpu, NULL, gpu->composite_vs, gpu->zoom_ps);
    ID3D11DeviceContext_PSSetShaderResources(context, 2, 1, &gpu->stage_srv);
    ID3D11DeviceContext_Draw(context, 3, 0);
    ID3D11ShaderResourceView *none = NULL;
    ID3D11DeviceContext_PSSetShaderResources(context, 2, 1, &none);
    gpu_state_blend(gpu, gpu->blend);
}
