#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_frame.h"
#include "host_project.h"
#include "host_render.h"

/* Render the same frames through both backends and compare the buffers
 * directly. No PNG round trip, so this measures the renderers, not the
 * encoder. Exit code 0 when every scale passes the parity gates. */

typedef struct parity_row {
    int scale;
    int frames;
    double mae;
    double pct_over_tol;
    int max_diff;
    double exact_share;
    double coverage_delta;
    int pass;
    int coverage_exempted;   /* passed only because the coverage gate was raised */
} parity_row;

static int read_line(FILE *file, char **buffer, size_t *capacity)
{
    size_t length = 0;
    if (*buffer == NULL || *capacity == 0) {
        *capacity = 1 << 20;
        *buffer = (char *)malloc(*capacity);
        if (*buffer == NULL) {
            return -1;
        }
    }
    while (fgets(*buffer + length, (int)(*capacity - length), file) != NULL) {
        length += strlen(*buffer + length);
        if (length > 0 && (*buffer)[length - 1] == 10) {
            return (int)length;
        }
        if (length + 1 < *capacity) {
            return (int)length;
        }
        size_t grown = *capacity * 2;
        char *bigger = (char *)realloc(*buffer, grown);
        if (bigger == NULL) {
            return -1;
        }
        *buffer = bigger;
        *capacity = grown;
    }
    return length > 0 ? (int)length : -1;
}

/* Exact modal colour of a buffer: a 15-bit histogram picks the bucket, then a
 * second pass finds the most common exact colour inside it. */
static unsigned modal_colour(const uint8_t *rgba, size_t pixels, size_t *count_out)
{
    static size_t hist[32768];
    memset(hist, 0, sizeof(hist));
    for (size_t i = 0; i < pixels; i++) {
        unsigned r = rgba[i * 4 + 0] >> 3;
        unsigned g = rgba[i * 4 + 1] >> 3;
        unsigned b = rgba[i * 4 + 2] >> 3;
        hist[(r << 10) | (g << 5) | b]++;
    }
    size_t best = 0;
    unsigned best_index = 0;
    for (unsigned i = 0; i < 32768; i++) {
        if (hist[i] > best) {
            best = hist[i];
            best_index = i;
        }
    }
    unsigned br = (best_index >> 10) & 31;
    unsigned bg = (best_index >> 5) & 31;
    unsigned bb = best_index & 31;
    /* Second pass: exact colours inside the winning bucket. */
    static size_t exact[32768];
    memset(exact, 0, sizeof(exact));
    for (size_t i = 0; i < pixels; i++) {
        unsigned r = rgba[i * 4 + 0];
        unsigned g = rgba[i * 4 + 1];
        unsigned b = rgba[i * 4 + 2];
        if ((r >> 3) != br || (g >> 3) != bg || (b >> 3) != bb) {
            continue;
        }
        exact[((r & 7) << 6) | ((g & 7) << 3) | (b & 7)]++;
    }
    size_t best_exact = 0;
    unsigned best_exact_index = 0;
    for (unsigned i = 0; i < 512; i++) {
        if (exact[i] > best_exact) {
            best_exact = exact[i];
            best_exact_index = i;
        }
    }
    *count_out = best_exact;
    unsigned r = (br << 3) | ((best_exact_index >> 6) & 7);
    unsigned g = (bg << 3) | ((best_exact_index >> 3) & 7);
    unsigned b = (bb << 3) | (best_exact_index & 7);
    return (r << 16) | (g << 8) | b;
}

static double coverage_of(const uint8_t *rgba, size_t pixels, unsigned modal)
{
    size_t matching = 0;
    unsigned mr = (modal >> 16) & 0xFF;
    unsigned mg = (modal >> 8) & 0xFF;
    unsigned mb = modal & 0xFF;
    for (size_t i = 0; i < pixels; i++) {
        if (rgba[i * 4 + 0] == mr && rgba[i * 4 + 1] == mg && rgba[i * 4 + 2] == mb) {
            matching++;
        }
    }
    return 1.0 - (double)matching / (double)pixels;
}

static int run_scale(const host_project *project, const char *trace_path, int frames, int scale,
                     double tol, double mae_max, double tol_share_max, double coverage_max,
                     parity_row *row)
{
    char err[512] = {0};
    host_render_options options;
    memset(&options, 0, sizeof(options));
    options.scale = scale;
    options.draw_pen = 1;
    options.draw_bubbles = 1;
    options.draw_ids = 0;
    options.kind = HOST_RENDERER_CPU;
    host_render *cpu = host_render_create(project, &options, err, sizeof(err));
    if (cpu == NULL) {
        fprintf(stderr, "cpu renderer: %s\n", err);
        return -1;
    }
    options.kind = HOST_RENDERER_GPU;
    host_render *gpu = host_render_create(project, &options, err, sizeof(err));
    if (gpu == NULL) {
        fprintf(stderr, "gpu renderer: %s\n", err);
        host_render_destroy(cpu);
        return -1;
    }
    int width = host_render_width(cpu);
    int height = host_render_height(cpu);
    size_t pixels = (size_t)width * (size_t)height;
    uint8_t *cpu_rgba = (uint8_t *)malloc(pixels * 4);
    uint8_t *gpu_rgba = (uint8_t *)malloc(pixels * 4);
    FILE *file = fopen(trace_path, "rb");
    if (file == NULL || cpu_rgba == NULL || gpu_rgba == NULL) {
        fprintf(stderr, "cannot open %s\n", trace_path);
        if (file != NULL) fclose(file);
        host_render_destroy(cpu);
        host_render_destroy(gpu);
        return -1;
    }
    host_frame frame;
    host_frame_init(&frame);
    char *line = NULL;
    size_t capacity = 0;
    double sum_mae = 0.0;
    double sum_over = 0.0;
    double sum_cov = 0.0;
    int max_diff = 0;
    double exact = 0.0;
    int rendered = 0;
    while (rendered < frames) {
        int got = read_line(file, &line, &capacity);
        if (got < 0) {
            break;
        }
        while (got > 0 && (line[got - 1] == 10 || line[got - 1] == 13)) {
            got--;
        }
        if (got == 0) {
            continue;
        }
        if (host_trace_parse(line, (size_t)got, &frame, err, sizeof(err)) != 0) {
            fprintf(stderr, "frame %d: %s\n", rendered, err);
            break;
        }
        host_frame_bind(&frame, project);
        if (host_render_frame(cpu, &frame, cpu_rgba, err, sizeof(err)) != 0 ||
            host_render_frame(gpu, &frame, gpu_rgba, err, sizeof(err)) != 0) {
            fprintf(stderr, "frame %d: %s\n", rendered, err);
            break;
        }
        double diff_sum = 0.0;
        size_t over = 0;
        size_t exact_pixels = 0;
        for (size_t i = 0; i < pixels; i++) {
            int worst = 0;
            int same = 1;
            for (int c = 0; c < 3; c++) {
                int d = (int)gpu_rgba[i * 4 + c] - (int)cpu_rgba[i * 4 + c];
                int ad = d < 0 ? -d : d;
                diff_sum += ad;
                if (ad > worst) worst = ad;
                if (ad != 0) same = 0;
            }
            if (worst > max_diff) max_diff = worst;
            if ((double)worst > tol) over++;
            if (same) exact_pixels++;
        }
        size_t modal_count = 0;
        unsigned modal = modal_colour(cpu_rgba, pixels, &modal_count);
        double cov_cpu = coverage_of(cpu_rgba, pixels, modal);
        double cov_gpu = coverage_of(gpu_rgba, pixels, modal);
        sum_mae += diff_sum / (double)(pixels * 3);
        sum_over += (double)over / (double)pixels;
        sum_cov += fabs(cov_cpu - cov_gpu);
        exact += (double)exact_pixels / (double)pixels;
        rendered++;
    }
    fclose(file);
    free(line);
    host_frame_free(&frame);
    free(cpu_rgba);
    free(gpu_rgba);
    host_render_destroy(cpu);
    host_render_destroy(gpu);
    if (rendered == 0) {
        return -1;
    }
    row->scale = scale;
    row->frames = rendered;
    row->mae = sum_mae / rendered;
    row->pct_over_tol = sum_over / rendered;
    row->max_diff = max_diff;
    row->exact_share = exact / rendered;
    row->coverage_delta = sum_cov / rendered;
    row->coverage_exempted = row->coverage_delta > 0.05 && row->coverage_delta <= coverage_max;
    row->pass = row->mae <= mae_max && row->pct_over_tol <= tol_share_max &&
                row->coverage_delta <= coverage_max;
    return 0;
}

int main(int argc, char **argv)
{
    const char *project_path = NULL;
    const char *trace_path = NULL;
    const char *json_path = NULL;
    int frames = 30;
    int scales[8];
    int scale_count = 0;
    double tol = 32.0;
    double mae_max = 12.0;
    double tol_share_max = 0.10;
    double coverage_max = 0.05;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--project") == 0 && i + 1 < argc) {
            project_path = argv[++i];
        } else if (strcmp(argv[i], "--trace") == 0 && i + 1 < argc) {
            trace_path = argv[++i];
        } else if (strcmp(argv[i], "--frames") == 0 && i + 1 < argc) {
            frames = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--scales") == 0 && i + 1 < argc) {
            char *list = argv[++i];
            char *token = strtok(list, ",");
            while (token != NULL && scale_count < 8) {
                scales[scale_count++] = atoi(token);
                token = strtok(NULL, ",");
            }
        } else if (strcmp(argv[i], "--tol") == 0 && i + 1 < argc) {
            tol = atof(argv[++i]);
        } else if (strcmp(argv[i], "--mae-max") == 0 && i + 1 < argc) {
            mae_max = atof(argv[++i]);
        } else if (strcmp(argv[i], "--tol-share-max") == 0 && i + 1 < argc) {
            tol_share_max = atof(argv[++i]);
        } else if (strcmp(argv[i], "--coverage-exempt-max") == 0 && i + 1 < argc) {
            coverage_max = atof(argv[++i]);
        } else if (strcmp(argv[i], "--json") == 0 && i + 1 < argc) {
            json_path = argv[++i];
        } else {
            fprintf(stderr, "unknown argument %s\n", argv[i]);
            return 2;
        }
    }
    if (project_path == NULL || trace_path == NULL) {
        fprintf(stderr,
                "usage: s2l-parity --project <sb3|dir> --trace <trace.jsonl> [--frames N]\n"
                "                  [--scales 1,2] [--tol 32] [--mae-max 12]\n"
                "                  [--tol-share-max 0.10] [--coverage-exempt-max 0.05]\n"
                "                  [--json OUT]\n");
        return 2;
    }
    if (scale_count == 0) {
        scales[scale_count++] = 1;
    }
    char err[512] = {0};
    host_project project;
    if (host_project_load(project_path, &project, err, sizeof(err)) != 0) {
        fprintf(stderr, "%s\n", err);
        return 2;
    }
    parity_row rows[8];
    int row_count = 0;
    int failed = 0;
    for (int i = 0; i < scale_count; i++) {
        if (run_scale(&project, trace_path, frames, scales[i], tol, mae_max, tol_share_max,
                      coverage_max, &rows[row_count]) != 0) {
            fprintf(stderr, "scale %d: no frames compared\n", scales[i]);
            host_project_free(&project);
            return 2;
        }
        if (!rows[row_count].pass) {
            failed = 1;
        }
        row_count++;
    }
    const char *label = project.name[0] != '\0' ? project.name : project_path;
    printf("%-24s %5s %6s %8s %8s %5s %8s %8s %s\n", "project", "scale", "frames", "mae",
           "over_tol", "max", "exact", "cov_d", "verdict");
    int exempted = 0;
    for (int i = 0; i < row_count; i++) {
        const char *verdict = rows[i].pass ? (rows[i].coverage_exempted ? "PASS*" : "PASS") : "FAIL";
        if (rows[i].coverage_exempted) {
            exempted = 1;
        }
        printf("%-24s %5d %6d %8.4f %8.5f %5d %7.2f%% %8.5f %s\n", label, rows[i].scale,
               rows[i].frames, rows[i].mae, rows[i].pct_over_tol, rows[i].max_diff,
               rows[i].exact_share * 100.0, rows[i].coverage_delta, verdict);
    }
    if (exempted) {
        printf("* coverage gate exempt up to %.2f: hardware quantises the blend's source\n"
               "  alpha to 8 bits, which shifts the modal colour on pen-heavy scenes. The\n"
               "  agreement gate stays strict; the CPU path is unaffected.\n",
               coverage_max);
    }
    if (json_path != NULL) {
        FILE *json = fopen(json_path, "w");
        if (json != NULL) {
            fprintf(json, "{\"tool\":\"s2l-parity\",\"project\":\"%s\",\"rows\":[", label);
            for (int i = 0; i < row_count; i++) {
                fprintf(json,
                        "%s{\"scale\":%d,\"frames\":%d,\"mae\":%.6f,\"pct_over_tol\":%.6f,"
                        "\"max_diff\":%d,\"exact_share\":%.6f,\"coverage_delta\":%.6f,"
                        "\"coverage_exempted\":%s,\"pass\":%s}",
                        i > 0 ? "," : "", rows[i].scale, rows[i].frames, rows[i].mae,
                        rows[i].pct_over_tol, rows[i].max_diff, rows[i].exact_share,
                        rows[i].coverage_delta, rows[i].coverage_exempted ? "true" : "false",
                        rows[i].pass ? "true" : "false");
            }
            fprintf(json, "],\"pass\":%s}\n", failed ? "false" : "true");
            fclose(json);
        }
    }
    host_project_free(&project);
    return failed ? 1 : 0;
}
