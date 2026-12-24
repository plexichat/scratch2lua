#ifndef HOST_RENDER_INTERNAL_H
#define HOST_RENDER_INTERNAL_H

#include "host_render.h"

#include "host_image.h"

/* Decoded pixels the renderer is willing to hold in CPU memory ahead of the
 * first draw, across all preloaded targets. 8M pixels is 32 MB of RGBA. */
#define HOST_PRELOAD_PIXEL_BUDGET (8 * 1024 * 1024)

typedef struct costume_cache_entry {
    int asset_index;
    int scale;              /* rasterisation scale for SVG assets */
    host_image image;
    int is_vector;          /* decoded from SVG; sampled with smoothing */
    int opaque;             /* every source pixel has alpha 255 */
    int loaded;
    char error[256];
} costume_cache_entry;

typedef struct pen_entry {
    float x1, y1, x2, y2;
    unsigned color;
    float size;
} pen_entry;

struct host_render {
    const host_project *project;
    host_render_options options;
    int width;
    int height;
    double scale;
    double stage_w;
    double stage_h;

    void *gpu;              /* host_gpu when the D3D11 backend is active */

    uint8_t *canvas;        /* RGBA, width*height*4 */
    uint8_t *pen;           /* RGBA, width*height*4 */
    uint16_t *ids;          /* per-pixel target slot, 0 = none */
    uint8_t *ids_rgba;      /* ids as RGBA for the comparator */

    costume_cache_entry *cache;
    int cache_count;
    int cache_cap;

    pen_entry *pen_marks;
    int pen_mark_count;
    int pen_mark_cap;

    /* scratch state of the pen we are replaying, for cumulative traces */
    int pen_cumulative_marks;

    host_missing_asset *missing;
    int missing_count;
    int missing_cap;

    /* set whenever anything is drawn into the pen layer, cleared by pen_clear;
     * an empty pen layer needs no composite pass at all */
    int pen_has_ink;

    /* pause state for the window pause/play control */
    int paused;

    /* text typed into the ask box */
    char ask_text[256];

    /* per-target bubble side state (1 = bubble on the sprite's right) */
    unsigned char *bubble_right;
    int bubble_right_cap;
};

typedef struct draw_params {
    const host_image *image;
    double origin_x, origin_y;   /* screen position of the rotation centre */
    double angle;                /* radians, clockwise */
    double step_x, step_y;       /* output pixels per source pixel */
    int mirror;
    host_effects fx;
    double alpha;
    double brightness;
    double saturation;
    double hue;
    int write_ids;
    int src_opaque;              /* costume has no translucent pixels */
    int nearest;                 /* bitmap costume: sample nearest, not bilinear */
    int slot;                    /* id written for this target */
    int clip_x0, clip_y0, clip_x1, clip_y1;
} draw_params;

uint8_t clamp_u8(double v);
double clamp_d(double v, double lo, double hi);
void blend_pixel(uint8_t *dst, const double r, const double g, const double b, const double a);
void fill_rect(uint8_t *rgba, int w, int h, int x0, int y0, int x1, int y1,
               unsigned color, double alpha);
void fill_round_rect(uint8_t *rgba, int w, int h, double x0, double y0, double x1, double y1,
                     double radius, unsigned color, double alpha);
void fill_circle(uint8_t *rgba, int w, int h, double cx, double cy, double radius,
                 unsigned color, double alpha);
void fill_triangle(uint8_t *rgba, int w, int h, double x0, double y0, double x1, double y1,
                   double x2, double y2, unsigned color, double alpha);
void draw_thick_line(uint8_t *rgba, int w, int h, double x1, double y1, double x2, double y2,
                     double thickness, unsigned color, double alpha);

void note_missing(host_render *render, const char *target, const char *costume,
                  const char *reason);
costume_cache_entry *cache_find(host_render *render, int asset_index, int scale,
                                int *asset_failed, char *err, size_t errlen);
void clear_canvas(host_render *render);
int draw_target(host_render *render, const host_frame *frame, int index, char *err,
                size_t errlen);
int target_covers_stage(host_render *render, const host_frame *frame, int index);

void apply_effects(double *r, double *g, double *b, const draw_params *p);
void source_rect_for(const draw_params *p, int x0, int y0, int x1, int y1, int *sx0,
                     int *sy0, int *sx1, int *sy1);
int image_region_opaque(const host_image *img, int x0, int y0, int x1, int y1);
void draw_bitmap(host_render *render, const draw_params *p);

#define RENDER_TEXT_MAX_LINES 48
#define RENDER_TEXT_LINE_LEN 256

typedef struct render_text_lines {
    int count;
    char lines[RENDER_TEXT_MAX_LINES][RENDER_TEXT_LINE_LEN];
} render_text_lines;

/* Greedy word wrap with explicit newlines and codepoint breaking for a word
 * wider than max_width. Used by bubbles and the ask prompt. */
void render_wrap_text(const char *text, int px, int bold, int family, int max_width,
                      render_text_lines *out);

void draw_bubbles(host_render *render, const host_frame *frame, uint8_t *canvas);
void draw_monitors(host_render *render, const host_frame *frame, uint8_t *canvas);
void draw_question(host_render *render, const host_frame *frame, uint8_t *canvas);
void draw_controls(host_render *render, uint8_t *canvas);

void pen_segment(host_render *render, double x1, double y1, double x2, double y2,
                 unsigned color, double width, double alpha);
void pen_clear(host_render *render);
void pen_record(host_render *render, const host_pen_op *op);

#endif
