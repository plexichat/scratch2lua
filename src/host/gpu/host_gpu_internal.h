#ifndef HOST_GPU_INTERNAL_H
#define HOST_GPU_INTERNAL_H

#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <d3d11.h>

#include "host_gpu.h"
#include "host_pen_ops.h"

/* Costume atlas. Costumes are rasterised once at the renderer's scale and
 * packed into square pages with a one-pixel replicated border, so hardware
 * bilinear sampling at a costume edge matches the software renderer's clamp. */
#define GPU_ATLAS_PAGE 4096
#define GPU_ATLAS_PAD 1

typedef struct gpu_atlas_page {
    ID3D11Texture2D *texture;
    ID3D11ShaderResourceView *srv;
    int shelf_x;
    int shelf_y;
    int shelf_h;
} gpu_atlas_page;

typedef struct gpu_costume {
    int asset_index;
    int loaded;
    int page;                       /* -1 when the costume has its own texture */
    ID3D11ShaderResourceView *srv;
    float tx0, ty0, tx1, ty1;       /* costume rect in atlas texels */
    int w, h;
    float logical_w, logical_h;     /* costume size in stage units */
    char error[256];
} gpu_costume;

/* One sprite quad. Mirrors draw_params in host_render.c: the quad is the
 * costume bitmap scaled, rotated about its centre and mirrored in x, with the
 * centre placed so the costume's rotation centre lands on the target. */
typedef struct gpu_sprite_instance {
    float centre[2];
    float half[2];
    float rot[2];                   /* cos, sin of the screen-space angle */
    float uv[4];                    /* texel coords: x0, y0, x1, y1 in the atlas */
    float fx[4];                    /* hue, saturation, brightness 0..1, alpha */
    float misc[4];                  /* id slot, mirror (+1/-1), needs colour, 0 */
    float rect[4];                  /* costume texel rect: x, y, w, h for clamping */
} gpu_sprite_instance;

/* One pen span: a capsule from seg.xy to seg.zw, or a dot when they are equal.
 * box is the screen-space bounding quad the vertex shader expands. */
typedef struct gpu_pen_instance {
    float seg[4];
    float box[4];
    float color[4];                 /* r, g, b, alpha */
    float radius[4];                /* radius, reach, 0, 0 */
} gpu_pen_instance;

typedef struct gpu_draw_list {
    gpu_sprite_instance *items;
    ID3D11ShaderResourceView **srvs;
    int count;
    int cap;
} gpu_draw_list;

struct host_gpu {
    const host_project *project;
    host_render_options options;
    int width, height, scale;
    double stage_w, stage_h;

    ID3D11Device *device;
    ID3D11DeviceContext *context;
    D3D_FEATURE_LEVEL feature_level;
    char description[160];

    ID3D11Texture2D *stage_tex;
    ID3D11RenderTargetView *stage_rtv;
    ID3D11Texture2D *ids_tex;
    ID3D11RenderTargetView *ids_rtv;
    ID3D11Texture2D *pen_tex;
    ID3D11RenderTargetView *pen_rtv;
    ID3D11ShaderResourceView *pen_srv;
    ID3D11Texture2D *readback_tex;
    ID3D11Texture2D *ids_readback_tex;

    ID3D11VertexShader *sprite_vs;
    ID3D11PixelShader *sprite_ps;
    ID3D11VertexShader *pen_vs;
    ID3D11PixelShader *pen_ps;
    ID3D11VertexShader *composite_vs;
    ID3D11PixelShader *composite_ps;
    ID3D11InputLayout *sprite_layout;
    ID3D11InputLayout *pen_layout;
    ID3D11Buffer *frame_cb;
    ID3D11Buffer *quad_vb;
    ID3D11Buffer *sprite_ib;
    ID3D11Buffer *pen_ib;
    int sprite_ib_cap;
    int pen_ib_cap;
    ID3D11BlendState *blend;
    ID3D11RasterizerState *raster;
    ID3D11DepthStencilState *depth_off;
    ID3D11SamplerState *linear_sampler;

    gpu_atlas_page *pages;
    int page_count;
    int page_cap;
    gpu_costume *costumes;
    int costume_count;
    int costume_cap;

    gpu_draw_list sprites;
    gpu_pen_instance *pen_items;
    int pen_count;
    int pen_cap;

    int pen_marks;
    /* the stroke list the pen target currently holds, for traces that resend
     * the whole layer every frame */
    host_pen_op *pen_applied;
    int pen_applied_count;
    int pen_applied_cap;
    int pen_applied_known;   /* 0 when a delta frame left the target untracked */
    int ids_dirty;
    uint8_t *ids_rgba;
};

/* host_gpu_atlas.c */
gpu_costume *gpu_costume_get(host_gpu *gpu, int asset_index, char *err, size_t errlen);
void gpu_atlas_destroy(host_gpu *gpu);

/* host_gpu_draw.c */
int gpu_pipelines_create(host_gpu *gpu, char *err, size_t errlen);
void gpu_pipelines_destroy(host_gpu *gpu);
void gpu_draw_begin(host_gpu *gpu);
int gpu_draw_sprite(host_gpu *gpu, const gpu_sprite_instance *instance,
                    ID3D11ShaderResourceView *srv);
int gpu_draw_flush(host_gpu *gpu, ID3D11RenderTargetView *rt0, ID3D11RenderTargetView *rt1);
int gpu_draw_pen(host_gpu *gpu, const gpu_pen_instance *instance);
int gpu_draw_pen_flush(host_gpu *gpu);
void gpu_draw_composite_pen(host_gpu *gpu);

#endif
