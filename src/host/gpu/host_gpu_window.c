#include "host_gpu_internal.h"

#include <dxgi1_2.h>
#include <stdio.h>
#include <string.h>

int host_gpu_attach_window(host_gpu *gpu, void *hwnd, int client_w, int client_h, int view_x,
                           int view_y, double view_scale, char *err, size_t errlen)
{
    if (gpu == NULL) {
        snprintf(err, errlen, "gpu: no renderer");
        return -1;
    }
    int width = client_w;
    int height = client_h;
    if (hwnd == NULL) {
        /* Detach: the caller is falling back to the readback path. */
        gpu_state_targets(gpu, NULL, NULL);
        if (gpu->back_rtv != NULL) {
            ID3D11RenderTargetView_Release(gpu->back_rtv);
            gpu->back_rtv = NULL;
        }
        if (gpu->back_tex != NULL) {
            ID3D11Texture2D_Release(gpu->back_tex);
            gpu->back_tex = NULL;
        }
        if (gpu->swapchain != NULL) {
            IDXGISwapChain_Release(gpu->swapchain);
            gpu->swapchain = NULL;
        }
        gpu->back_w = gpu->back_h = 0;
        gpu->view_x = gpu->view_y = 0;
        gpu->zoom = 1.0;
        gpu->zoomed = 0;
        gpu_state_invalidate(gpu);
        gpu->frame_cb_dirty = 1;
        if (gpu_create_ids(gpu, gpu->width, gpu->height, 0, 0, err, errlen) != 0) {
            return -1;
        }
        return 0;
    }
    int zoomed = view_scale > 1.0;
    double zoom = zoomed ? view_scale : 1.0;
    if (gpu->swapchain != NULL) {
        if (gpu->back_w == width && gpu->back_h == height && gpu->view_x == view_x &&
            gpu->view_y == view_y && gpu->zoomed == zoomed && gpu->zoom == zoom) {
            return 0;
        }
        gpu_state_targets(gpu, NULL, NULL);
        if (gpu->back_rtv != NULL) {
            ID3D11RenderTargetView_Release(gpu->back_rtv);
            gpu->back_rtv = NULL;
        }
        if (gpu->back_tex != NULL) {
            ID3D11Texture2D_Release(gpu->back_tex);
            gpu->back_tex = NULL;
        }
        IDXGISwapChain_Release(gpu->swapchain);
        gpu->swapchain = NULL;
    }
    IDXGIDevice *dxgi_device = NULL;
    IDXGIAdapter *adapter = NULL;
    IDXGIFactory2 *factory = NULL;
    HRESULT hr = ID3D11Device_QueryInterface(gpu->device, &IID_IDXGIDevice, (void **)&dxgi_device);
    if (SUCCEEDED(hr)) {
        hr = IDXGIDevice_GetAdapter(dxgi_device, &adapter);
    }
    if (SUCCEEDED(hr)) {
        hr = IDXGIAdapter_GetParent(adapter, &IID_IDXGIFactory2, (void **)&factory);
    }
    if (FAILED(hr)) {
        snprintf(err, errlen, "gpu: cannot reach the dxgi factory (0x%08lx)", (unsigned long)hr);
        if (factory != NULL) IDXGIFactory2_Release(factory);
        if (adapter != NULL) IDXGIAdapter_Release(adapter);
        if (dxgi_device != NULL) IDXGIDevice_Release(dxgi_device);
        return -1;
    }
    /* Flip models are only valid through CreateSwapChainForHwnd; the older
     * CreateSwapChain silently falls back to a bitblt chain with one buffer,
     * which then has no second buffer to render into. */
    DXGI_SWAP_CHAIN_DESC1 desc;
    memset(&desc, 0, sizeof(desc));
    desc.Width = (UINT)width;
    desc.Height = (UINT)height;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    desc.BufferCount = 2;
    desc.Scaling = DXGI_SCALING_STRETCH;
    desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
    desc.AlphaMode = DXGI_ALPHA_MODE_IGNORE;
    desc.Flags = DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING;
    hr = IDXGIFactory2_CreateSwapChainForHwnd(factory, (IUnknown *)gpu->device, (HWND)hwnd, &desc,
                                             NULL, NULL, (IDXGISwapChain1 **)&gpu->swapchain);
    IDXGIFactory2_Release(factory);
    IDXGIAdapter_Release(adapter);
    IDXGIDevice_Release(dxgi_device);
    if (FAILED(hr)) {
        gpu->swapchain = NULL;
        snprintf(err, errlen, "gpu: cannot create the swap chain (0x%08lx)", (unsigned long)hr);
        return -1;
    }
    hr = IDXGISwapChain_GetBuffer(gpu->swapchain, 0, &IID_ID3D11Texture2D, (void **)&gpu->back_tex);
    if (FAILED(hr)) {
        snprintf(err, errlen, "gpu: cannot reach the swap chain back buffer (0x%08lx)",
                 (unsigned long)hr);
        return -1;
    }
    hr = ID3D11Device_CreateRenderTargetView(gpu->device, (ID3D11Resource *)gpu->back_tex, NULL,
                                             &gpu->back_rtv);
    if (FAILED(hr)) {
        snprintf(err, errlen, "gpu: cannot create the back buffer view");
        return -1;
    }
    gpu->back_w = width;
    gpu->back_h = height;
    gpu->view_x = view_x;
    gpu->view_y = view_y;
    gpu->zoom = zoom;
    gpu->zoomed = zoomed;
    gpu_state_invalidate(gpu);
    gpu->frame_cb_dirty = 1;
    /* Same draw call writes the ids, so the id buffer follows the target. A
     * zoomed frame renders the stage into its own texture and scales it in a
     * shader, so the ids stay stage-sized there. */
    if (zoomed) {
        if (gpu_create_ids(gpu, gpu->width, gpu->height, 0, 0, err, errlen) != 0) {
            return -1;
        }
    } else if (gpu_create_ids(gpu, width, height, view_x, view_y, err, errlen) != 0) {
        return -1;
    }
    return 0;
}

int host_gpu_has_window(const host_gpu *gpu)
{
    return gpu != NULL && gpu->swapchain != NULL;
}

int host_gpu_read_presented(host_gpu *gpu, uint8_t *rgba, int stride)
{
    if (gpu == NULL || gpu->back_tex == NULL || rgba == NULL) {
        return 1;
    }
    if (stride <= 0) {
        stride = gpu->width * 4;
    }
    int zoom = gpu->zoomed ? (int)gpu->zoom : 1;
    int src_w = gpu->width * zoom;
    int src_h = gpu->height * zoom;
    D3D11_TEXTURE2D_DESC desc;
    memset(&desc, 0, sizeof(desc));
    desc.Width = (UINT)src_w;
    desc.Height = (UINT)src_h;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_STAGING;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    ID3D11Texture2D *staging = NULL;
    if (FAILED(ID3D11Device_CreateTexture2D(gpu->device, &desc, NULL, &staging))) {
        return -1;
    }
    D3D11_BOX box;
    box.left = (UINT)gpu->view_x;
    box.top = (UINT)gpu->view_y;
    box.front = 0;
    box.right = (UINT)(gpu->view_x + src_w);
    box.bottom = (UINT)(gpu->view_y + src_h);
    box.back = 1;
    ID3D11DeviceContext_CopySubresourceRegion(gpu->context, (ID3D11Resource *)staging, 0, 0, 0, 0,
                                              (ID3D11Resource *)gpu->back_tex, 0, &box);
    D3D11_MAPPED_SUBRESOURCE mapped;
    if (FAILED(ID3D11DeviceContext_Map(gpu->context, (ID3D11Resource *)staging, 0, D3D11_MAP_READ, 0,
                                       &mapped))) {
        ID3D11Texture2D_Release(staging);
        return -1;
    }
    for (int y = 0; y < gpu->height; y++) {
        const uint8_t *src = (const uint8_t *)mapped.pData + (size_t)(y * zoom) * mapped.RowPitch;
        uint8_t *dst = rgba + (size_t)y * (size_t)stride;
        if (zoom == 1) {
            memcpy(dst, src, (size_t)gpu->width * 4);
        } else {
            for (int x = 0; x < gpu->width; x++) {
                memcpy(dst + (size_t)x * 4, src + (size_t)(x * zoom) * 4, 4);
            }
        }
    }
    ID3D11DeviceContext_Unmap(gpu->context, (ID3D11Resource *)staging, 0);
    ID3D11Texture2D_Release(staging);
    return 0;
}

int host_gpu_present(host_gpu *gpu)
{
    if (gpu == NULL || gpu->swapchain == NULL || gpu->back_tex == NULL) {
        return 1;
    }
    int prof = gpu->prof;
    double t0 = prof ? gpu_prof_now() : 0.0;
    double t_flush = 0.0;
    if (prof) {
        ID3D11DeviceContext_Flush(gpu->context);
        t_flush = gpu_prof_now() - t0;
    }
    /* SyncInterval 0 with ALLOW_TEARING: the frame is shown as soon as the
     * compositor takes it. Waiting for vblank here would cap the host at the
     * monitor's refresh rate, which is the frame loop's job, not the
     * renderer's. */
    HRESULT hr =
        IDXGISwapChain_Present(gpu->swapchain, 0, DXGI_PRESENT_ALLOW_TEARING);
    if (prof) {
        static double acc_present, acc_flush;
        static int calls;
        acc_present += gpu_prof_now() - t0 - t_flush;
        acc_flush += t_flush;
        if (++calls >= 50) {
            fprintf(stderr, "gpu-present: flush %.3f ms  present %.3f ms\n", acc_flush / calls,
                    acc_present / calls);
            acc_present = 0.0;
            acc_flush = 0.0;
            calls = 0;
        }
    }
    if (hr == DXGI_STATUS_OCCLUDED) {
        return 0;
    }
    if (FAILED(hr)) {
        return -1;
    }
    /* A flip-model Present rotates the chain and drops the context's render
     * target bindings, so the cached state in gpu_state_targets no longer
     * matches what the device has bound. Invalidate it so the next frame
     * rebinds the back buffer and id target before drawing. */
    gpu_state_invalidate(gpu);
    return 0;
}
