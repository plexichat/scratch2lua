#include "host_gpu_internal.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_image.h"

static double atlas_now(void)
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

static gpu_atlas_page *atlas_new_page(host_gpu *gpu)
{
    if (gpu->page_count == gpu->page_cap) {
        int cap = gpu->page_cap > 0 ? gpu->page_cap * 2 : 4;
        gpu_atlas_page *pages =
            (gpu_atlas_page *)realloc(gpu->pages, sizeof(*pages) * (size_t)cap);
        if (pages == NULL) {
            return NULL;
        }
        gpu->pages = pages;
        gpu->page_cap = cap;
    }
    gpu_atlas_page *page = &gpu->pages[gpu->page_count];
    memset(page, 0, sizeof(*page));
    D3D11_TEXTURE2D_DESC desc;
    memset(&desc, 0, sizeof(desc));
    desc.Width = GPU_ATLAS_PAGE;
    desc.Height = GPU_ATLAS_PAGE;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    if (FAILED(ID3D11Device_CreateTexture2D(gpu->device, &desc, NULL, &page->texture))) {
        return NULL;
    }
    D3D11_SHADER_RESOURCE_VIEW_DESC view;
    memset(&view, 0, sizeof(view));
    view.Format = desc.Format;
    view.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
    view.Texture2D.MipLevels = 1;
    if (FAILED(ID3D11Device_CreateShaderResourceView(gpu->device, (ID3D11Resource *)page->texture,
                                                     &view, &page->srv))) {
        ID3D11Texture2D_Release(page->texture);
        page->texture = NULL;
        return NULL;
    }
    gpu->page_count++;
    return page;
}

/* 0 = packed into a page, 1 = needs its own texture, -1 = out of memory. */
static int atlas_alloc(host_gpu *gpu, int w, int h, int *page_index, int *x, int *y)
{
    int pw = w + 2 * GPU_ATLAS_PAD;
    int ph = h + 2 * GPU_ATLAS_PAD;
    if (pw > GPU_ATLAS_PAGE || ph > GPU_ATLAS_PAGE) {
        return 1;
    }
    for (int i = 0; i < gpu->page_count; i++) {
        gpu_atlas_page *page = &gpu->pages[i];
        if (page->shelf_x + pw > GPU_ATLAS_PAGE) {
            page->shelf_y += page->shelf_h;
            page->shelf_x = 0;
            page->shelf_h = 0;
        }
        if (page->shelf_y + ph > GPU_ATLAS_PAGE) {
            continue;
        }
        *page_index = i;
        *x = page->shelf_x;
        *y = page->shelf_y;
        page->shelf_x += pw;
        if (ph > page->shelf_h) {
            page->shelf_h = ph;
        }
        return 0;
    }
    gpu_atlas_page *page = atlas_new_page(gpu);
    if (page == NULL) {
        return -1;
    }
    *page_index = gpu->page_count - 1;
    *x = 0;
    *y = 0;
    page->shelf_x = pw;
    page->shelf_h = ph;
    return 0;
}

/* Copy the costume into a one-pixel replicated border so hardware bilinear
 * sampling at the costume edge matches the software renderer's clamp. */
static uint8_t *pad_image(const host_image *image, int *out_w, int *out_h)
{
    int w = image->w;
    int h = image->h;
    int pw = w + 2 * GPU_ATLAS_PAD;
    int ph = h + 2 * GPU_ATLAS_PAD;
    uint8_t *padded = (uint8_t *)malloc((size_t)pw * (size_t)ph * 4);
    if (padded == NULL) {
        return NULL;
    }
    for (int y = 0; y < ph; y++) {
        int sy = y - GPU_ATLAS_PAD;
        if (sy < 0) sy = 0;
        if (sy >= h) sy = h - 1;
        const uint8_t *src = image->rgba + (size_t)sy * (size_t)w * 4;
        uint8_t *dst = padded + (size_t)y * (size_t)pw * 4;
        for (int x = 0; x < GPU_ATLAS_PAD; x++) {
            memcpy(dst + (size_t)x * 4, src, 4);
        }
        memcpy(dst + (size_t)GPU_ATLAS_PAD * 4, src, (size_t)w * 4);
        for (int x = 0; x < GPU_ATLAS_PAD; x++) {
            memcpy(dst + (size_t)(GPU_ATLAS_PAD + w + x) * 4, src + (size_t)(w - 1) * 4, 4);
        }
    }
    *out_w = pw;
    *out_h = ph;
    return padded;
}

static int upload_dedicated(host_gpu *gpu, gpu_costume *entry, const host_image *image)
{
    D3D11_TEXTURE2D_DESC desc;
    memset(&desc, 0, sizeof(desc));
    desc.Width = (UINT)image->w;
    desc.Height = (UINT)image->h;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    D3D11_SUBRESOURCE_DATA data;
    memset(&data, 0, sizeof(data));
    data.pSysMem = image->rgba;
    data.SysMemPitch = (UINT)(image->w * 4);
    ID3D11Texture2D *texture = NULL;
    if (FAILED(ID3D11Device_CreateTexture2D(gpu->device, &desc, &data, &texture))) {
        return -1;
    }
    D3D11_SHADER_RESOURCE_VIEW_DESC view;
    memset(&view, 0, sizeof(view));
    view.Format = desc.Format;
    view.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
    view.Texture2D.MipLevels = 1;
    HRESULT hr = ID3D11Device_CreateShaderResourceView(gpu->device, (ID3D11Resource *)texture,
                                                       &view, &entry->srv);
    ID3D11Texture2D_Release(texture);
    if (FAILED(hr)) {
        return -1;
    }
    entry->page = -1;
    entry->tx0 = 0.0f;
    entry->ty0 = 0.0f;
    entry->tx1 = (float)image->w;
    entry->ty1 = (float)image->h;
    return 0;
}

static int atlas_upload(host_gpu *gpu, gpu_costume *entry, const host_image *image)
{
    int page_index = -1;
    int x = 0;
    int y = 0;
    int rc = atlas_alloc(gpu, image->w, image->h, &page_index, &x, &y);
    if (rc < 0) {
        return -1;
    }
    if (rc == 1) {
        return upload_dedicated(gpu, entry, image);
    }
    int pw = 0;
    int ph = 0;
    uint8_t *padded = pad_image(image, &pw, &ph);
    if (padded == NULL) {
        return -1;
    }
    D3D11_BOX box;
    box.left = (UINT)x;
    box.top = (UINT)y;
    box.front = 0;
    box.right = (UINT)(x + pw);
    box.bottom = (UINT)(y + ph);
    box.back = 1;
    ID3D11DeviceContext_UpdateSubresource(gpu->context,
                                          (ID3D11Resource *)gpu->pages[page_index].texture, 0, &box,
                                          padded, (UINT)(pw * 4), 0);
    free(padded);
    entry->page = page_index;
    entry->srv = gpu->pages[page_index].srv;
    entry->tx0 = (float)(x + GPU_ATLAS_PAD);
    entry->ty0 = (float)(y + GPU_ATLAS_PAD);
    entry->tx1 = (float)(x + GPU_ATLAS_PAD + image->w);
    entry->ty1 = (float)(y + GPU_ATLAS_PAD + image->h);
    return 0;
}

static gpu_costume *costume_entry(host_gpu *gpu, int asset_index, int *out_index, char *err,
                                  size_t errlen)
{
    if (gpu->costume_count == gpu->costume_cap) {
        int cap = gpu->costume_cap > 0 ? gpu->costume_cap * 2 : 64;
        gpu_costume *grown =
            (gpu_costume *)realloc(gpu->costumes, sizeof(*grown) * (size_t)cap);
        if (grown == NULL) {
            snprintf(err, errlen, "out of memory growing the costume cache");
            return NULL;
        }
        gpu->costumes = grown;
        gpu->costume_cap = cap;
    }
    int index = gpu->costume_count++;
    gpu_costume *entry = &gpu->costumes[index];
    memset(entry, 0, sizeof(*entry));
    entry->asset_index = asset_index;
    entry->page = -1;
    *out_index = index;
    return entry;
}

/* Rasterise one costume into CPU memory. The atlas upload happens on the first
 * draw, so the page layout follows the order the project draws its costumes. */
static int costume_decode(host_gpu *gpu, gpu_costume *entry, char *err, size_t errlen)
{
    const host_asset *asset = &gpu->project->assets[entry->asset_index];
    host_image image;
    memset(&image, 0, sizeof(image));
    float logical_w = 0.0f;
    float logical_h = 0.0f;
    char image_err[256] = {0};
    int prof = getenv("S2L_PROFILE") != NULL;
    double t0 = prof ? atlas_now() : 0.0;
    if (host_image_load_memory(asset->data, asset->len, asset->name, (float)gpu->scale, &image,
                               &logical_w, &logical_h, image_err, sizeof(image_err)) != 0) {
        snprintf(entry->error, sizeof(entry->error), "%s", image_err);
        entry->failed = 1;
        snprintf(err, errlen, "%s", entry->error);
        return -1;
    }
    if (prof) {
        double t1 = atlas_now();
        fprintf(stderr, "gpu-costume: %s %dx%d load %.3f ms\n", asset->name, image.w, image.h,
                t1 - t0);
        gpu->prof_costume += t1 - t0;
    }
    entry->image = image;
    entry->w = image.w;
    entry->h = image.h;
    entry->is_vector = image.is_vector;
    entry->decoded = 1;
    return 0;
}

static int costume_upload(host_gpu *gpu, gpu_costume *entry, char *err, size_t errlen)
{
    if (!entry->decoded && costume_decode(gpu, entry, err, errlen) != 0) {
        return -1;
    }
    int prof = getenv("S2L_PROFILE") != NULL;
    double t0 = prof ? atlas_now() : 0.0;
    int rc = atlas_upload(gpu, entry, &entry->image);
    if (prof) {
        double t1 = atlas_now();
        const host_asset *asset = &gpu->project->assets[entry->asset_index];
        fprintf(stderr, "gpu-costume: %s %dx%d upload %.3f ms\n", asset->name, entry->image.w,
                entry->image.h, t1 - t0);
        gpu->prof_costume += t1 - t0;
    }
    host_image_free(&entry->image);
    entry->decoded = 0;
    if (rc != 0) {
        const host_asset *asset = &gpu->project->assets[entry->asset_index];
        snprintf(entry->error, sizeof(entry->error), "cannot upload costume %s to the gpu",
                 asset->name);
        entry->failed = 1;
        snprintf(err, errlen, "%s", entry->error);
        return -1;
    }
    entry->loaded = 1;
    return 0;
}

gpu_costume *gpu_costume_preload(host_gpu *gpu, int asset_index, char *err, size_t errlen)
{
    if (asset_index < 0 || asset_index >= gpu->asset_count) {
        snprintf(err, errlen, "costume asset index %d is out of range", asset_index);
        return NULL;
    }
    if (gpu->costume_by_asset[asset_index] > 0) {
        gpu_costume *entry = &gpu->costumes[gpu->costume_by_asset[asset_index] - 1];
        if (entry->failed) {
            snprintf(err, errlen, "%s", entry->error);
            return NULL;
        }
        return entry;
    }
    for (int i = 0; i < gpu->costume_count; i++) {
        if (gpu->costumes[i].asset_index == asset_index) {
            if (gpu->costumes[i].failed) {
                snprintf(err, errlen, "%s", gpu->costumes[i].error);
                return NULL;
            }
            gpu->costume_by_asset[asset_index] = i + 1;
            return &gpu->costumes[i];
        }
    }
    int index = 0;
    gpu_costume *entry = costume_entry(gpu, asset_index, &index, err, errlen);
    if (entry == NULL) {
        return NULL;
    }
    if (costume_decode(gpu, entry, err, errlen) != 0) {
        return NULL;
    }
    gpu->costume_by_asset[asset_index] = index + 1;
    return entry;
}

gpu_costume *gpu_costume_get(host_gpu *gpu, int asset_index, char *err, size_t errlen)
{
    if (asset_index < 0 || asset_index >= gpu->asset_count) {
        snprintf(err, errlen, "costume asset index %d is out of range", asset_index);
        return NULL;
    }
    if (gpu->costume_by_asset[asset_index] > 0) {
        gpu_costume *entry = &gpu->costumes[gpu->costume_by_asset[asset_index] - 1];
        if (entry->failed) {
            snprintf(err, errlen, "%s", entry->error);
            return NULL;
        }
        if (!entry->loaded && costume_upload(gpu, entry, err, errlen) != 0) {
            return NULL;
        }
        return entry;
    }
    for (int i = 0; i < gpu->costume_count; i++) {
        if (gpu->costumes[i].asset_index == asset_index) {
            gpu_costume *entry = &gpu->costumes[i];
            if (entry->failed) {
                snprintf(err, errlen, "%s", entry->error);
                return NULL;
            }
            if (!entry->loaded && costume_upload(gpu, entry, err, errlen) != 0) {
                return NULL;
            }
            gpu->costume_by_asset[asset_index] = i + 1;
            return entry;
        }
    }
    int index = 0;
    gpu_costume *entry = costume_entry(gpu, asset_index, &index, err, errlen);
    if (entry == NULL) {
        return NULL;
    }
    if (costume_upload(gpu, entry, err, errlen) != 0) {
        return NULL;
    }
    gpu->costume_by_asset[asset_index] = index + 1;
    return entry;
}

void gpu_atlas_destroy(host_gpu *gpu)
{
    for (int i = 0; i < gpu->costume_count; i++) {
        if (gpu->costumes[i].page < 0 && gpu->costumes[i].srv != NULL) {
            ID3D11ShaderResourceView_Release(gpu->costumes[i].srv);
        }
        host_image_free(&gpu->costumes[i].image);
    }
    free(gpu->costumes);
    gpu->costumes = NULL;
    for (int i = 0; i < gpu->page_count; i++) {
        if (gpu->pages[i].srv != NULL) ID3D11ShaderResourceView_Release(gpu->pages[i].srv);
        if (gpu->pages[i].texture != NULL) ID3D11Texture2D_Release(gpu->pages[i].texture);
    }
    free(gpu->pages);
    gpu->pages = NULL;
    gpu->page_count = 0;
    gpu->page_cap = 0;
}
