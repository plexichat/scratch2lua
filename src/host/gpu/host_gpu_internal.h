#ifndef HOST_GPU_INTERNAL_H
#define HOST_GPU_INTERNAL_H

#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <d3d11.h>
#include <d3d11_1.h>

#include "host_gpu.h"
#include "host_image.h"

/* Costume atlas. Costumes are rasterised once at the renderer's scale and
 * packed into square pages with a one-pixel replicated border, so hardware
 * bilinear sampling at a costume edge matches the software renderer's clamp. */
#define GPU_ATLAS_PAGE 4096
#define GPU_ATLAS_PAD 1

/* Decoded pixels the renderer is willing to hold in CPU memory ahead of the
 * first draw, across all preloaded targets. 8M pixels is 32 MB of RGBA. */
#define GPU_PRELOAD_PIXEL_BUDGET (8 * 1024 * 1024)

/* Instance buffers in flight. See the comment on sprite_ib in host_gpu. */
#define GPU_IB_RING 4

typedef struct gpu_atlas_page {
    ID3D11Texture2D *texture;
    ID3D11ShaderResourceView *srv;
    int shelf_x;
    int shelf_y;
    int shelf_h;
} gpu_atlas_page;

typedef struct gpu_costume {
    int asset_index;
    int loaded;                     /* uploaded to the atlas */
    int decoded;                    /* rasterised into image, waiting for a draw */
    int failed;                     /* decode failed; error holds the message */
    int is_vector;                  /* decoded from SVG: sample with smoothing */
    int page;                       /* -1 when the costume has its own texture */
    ID3D11ShaderResourceView *srv;
    float tx0, ty0, tx1, ty1;       /* costume rect in atlas texels */
    int w, h;
    host_image image;               /* decoded pixels while decoded && !loaded */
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
    float radius;                   /* coverage reach in screen pixels */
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
    ID3D11ShaderResourceView *stage_srv;
    ID3D11Texture2D *ids_tex;
    ID3D11RenderTargetView *ids_rtv;
    ID3D11Texture2D *pen_tex;
    ID3D11RenderTargetView *pen_rtv;
    ID3D11ShaderResourceView *pen_srv;
    ID3D11Texture2D *readback_tex;
    ID3D11Texture2D *ids_readback_tex;
    int ids_view_x, ids_view_y;   /* the stage's corner inside the id buffer */

    ID3D11VertexShader *sprite_vs;
    ID3D11PixelShader *sprite_ps;
    ID3D11VertexShader *pen_vs;
    ID3D11PixelShader *pen_ps;
    ID3D11VertexShader *composite_vs;
    ID3D11PixelShader *composite_ps;
    ID3D11PixelShader *zoom_ps;
    ID3D11InputLayout *sprite_layout;
    ID3D11InputLayout *pen_layout;
    ID3D11Buffer *frame_cb;
    ID3D11Buffer *quad_vb;
    /* Instance buffers are ringed: a Map(WRITE_DISCARD) on a buffer the gpu may
     * still be reading costs a rename, and the driver runs out of rename slots
     * within a couple of frames at these rates. Four slots is enough that the
     * gpu has finished with a slot long before it comes round again. */
    ID3D11Buffer *sprite_ib[GPU_IB_RING];
    int sprite_ib_cap[GPU_IB_RING];
    int sprite_ib_next;
    ID3D11Buffer *pen_ib[GPU_IB_RING];
    int pen_ib_cap[GPU_IB_RING];
    int pen_ib_next;
    ID3D11BlendState *blend;
    ID3D11BlendState *blend_pre;    /* premultiplied-over, for the pen composite */
    ID3D11RasterizerState *raster;
    ID3D11DepthStencilState *depth_off;
    ID3D11SamplerState *linear_sampler;

    gpu_atlas_page *pages;
    int page_count;
    int page_cap;
    gpu_costume *costumes;
    int costume_count;
    int costume_cap;
    /* asset_index -> index into costumes (+1), so a draw does not scan the
     * cache. Indices stay valid when the costumes array is reallocated. */
    int *costume_by_asset;
    int asset_count;

    gpu_draw_list sprites;
    /* Pen spans are written straight into the mapped ring slot, so a frame
     * with tens of thousands of spans does not copy them twice. */
    gpu_pen_instance *pen_map;
    int pen_map_count;
    int pen_map_cap;
    int pen_map_slot;
    int pen_batch_hint;

    int pen_marks;
    int ids_dirty;
    uint8_t *ids_rgba;

    /* Direct present. A swapchain on the window lets the frame go from the
     * render target to the screen without a readback, which is the difference
     * between a draw that fits in a frame and one that does not. The chain is
     * the size of the window's client area and the stage is drawn into a
     * viewport at its own origin inside it, because the client is wider than
     * the stage whenever the debug panel has a column. A stage-sized chain
     * would be stretched across that column. */
    IDXGISwapChain *swapchain;
    ID3D11Texture2D *back_tex;
    ID3D11RenderTargetView *back_rtv;
    int back_w, back_h;
    int view_x, view_y;
    double zoom;
    int zoomed;
    /* D3D11.1 context, for ClearView on a sub-rect of the client. NULL on a
     * device that does not expose one. */
    ID3D11DeviceContext1 *context1;

    /* Cached pipeline state: a frame only issues the calls that change. */
    ID3D11RenderTargetView *cur_rt0;
    ID3D11RenderTargetView *cur_rt1;
    int cur_rt_count;
    int cur_vp_valid;
    float cur_vp_x, cur_vp_y;
    float cur_vp_w, cur_vp_h;
    ID3D11InputLayout *cur_layout;
    ID3D11VertexShader *cur_vs;
    ID3D11PixelShader *cur_ps;
    ID3D11BlendState *cur_blend;
    ID3D11ShaderResourceView *cur_srv0;
    int frame_cb_dirty;

    /* Phase accumulators for S2L_PROFILE, filled by the draw module. */
    int prof;
    double prof_begin;
    double prof_flush_map;
    double prof_flush_draw;
    double prof_costume;
    double prof_null;
    int prof_builds;
};

/* host_gpu.c */
extern float gpu_color_lut[256];
int gpu_build_instance(host_gpu *gpu, const host_target_state *target, int slot,
                       gpu_sprite_instance *out, ID3D11ShaderResourceView **out_srv,
                       char *err, size_t errlen);
int gpu_create_ids(host_gpu *gpu, int width, int height, int view_x, int view_y,
                   char *err, size_t errlen);
double gpu_prof_now(void);

/* host_gpu_pen.c */
void gpu_pen_clear(host_gpu *gpu);
int gpu_apply_pen(host_gpu *gpu, const host_frame *frame, char *err, size_t errlen);

/* host_gpu_atlas.c */
gpu_costume *gpu_costume_get(host_gpu *gpu, int asset_index, char *err, size_t errlen);
void gpu_preload_startup_costumes(host_gpu *gpu);
void gpu_atlas_destroy(host_gpu *gpu);

/* host_gpu_draw.c */
int gpu_pipelines_create(host_gpu *gpu, char *err, size_t errlen);
void gpu_pipelines_destroy(host_gpu *gpu);
void gpu_shaders_prefetch(void);
void gpu_shaders_discard(void);
void gpu_state_invalidate(host_gpu *gpu);
void gpu_state_viewport(host_gpu *gpu, int x, int y);
void gpu_state_viewport_rect(host_gpu *gpu, int x, int y, int width, int height);
void gpu_state_targets(host_gpu *gpu, ID3D11RenderTargetView *rt0, ID3D11RenderTargetView *rt1);
void gpu_state_pipeline(host_gpu *gpu, ID3D11InputLayout *layout, ID3D11VertexShader *vs,
                        ID3D11PixelShader *ps);
void gpu_state_blend(host_gpu *gpu, ID3D11BlendState *blend);
void gpu_draw_begin(host_gpu *gpu);
int gpu_draw_sprite(host_gpu *gpu, const gpu_sprite_instance *instance,
                    ID3D11ShaderResourceView *srv);
int gpu_draw_flush(host_gpu *gpu, ID3D11RenderTargetView *rt0, ID3D11RenderTargetView *rt1);
int gpu_draw_pen_begin(host_gpu *gpu, int expected, char *err, size_t errlen);
gpu_pen_instance *gpu_draw_pen_reserve(host_gpu *gpu, char *err, size_t errlen);
int gpu_draw_pen_flush(host_gpu *gpu);
void gpu_draw_composite_pen(host_gpu *gpu, ID3D11RenderTargetView *target);
void gpu_draw_present_zoom(host_gpu *gpu);

#endif
