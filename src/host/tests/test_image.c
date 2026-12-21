/* test_image: decode every asset in the scratch2lua reference projects, report
 * per-extension throughput, dump samples as PNG, and cross-check SVG logical
 * sizes against the dimensions recorded in each project.lua. */

#include "host_image.h"
#include "vendor/stb_image_write.h"

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#ifdef _WIN32
#include <windows.h>
#endif

#define MAX_PROJECTS 8
#define MAX_ASSETS 512
#define MAX_COSTUMES 512
#define MAX_NAME 320 /* Windows d_name can reach 260 bytes incl. NUL */
#define MAX_PATH_LEN 1024

enum {
    KIND_DETAILED = 0,
    KIND_SOLID = 1,
    KIND_TRANSPARENT = 2
};

typedef struct asset {
    char name[MAX_NAME];
    char ext[16];
    long bytes;
    double decode_ms;
    int decoded;
    int expected_blank;
    int w, h;
    float logical_w, logical_h;
    int kind;
    int want_dump;
    int has_text;
    int has_image;
    char err[256];
} asset;

typedef struct project {
    char dir[MAX_PATH_LEN];
    char name[MAX_NAME];
    char assets_dir[MAX_PATH_LEN];
    asset assets[MAX_ASSETS];
    int n_assets;
    int n_images;
    int n_skipped;
    long long pixels;
    double wall_ms;
    double image_ms;
} project;

typedef struct ext_stat {
    char ext[16];
    int count;
    int failures;
    long bytes;
    long long pixels;
    double ms;
} ext_stat;

typedef struct costume {
    char asset[MAX_NAME];
    double resolution;
    double w, h;
    int has_w, has_h;
} costume;

static double now_ms(void)
{
#ifdef _WIN32
    static LARGE_INTEGER freq;
    LARGE_INTEGER counter;
    if (freq.QuadPart == 0)
        QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&counter);
    return (double)counter.QuadPart * 1000.0 / (double)freq.QuadPart;
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1000000.0;
#endif
}

static const char *base_name(const char *path)
{
    const char *slash = strrchr(path, '/');
    const char *back = strrchr(path, '\\');
    if (back != NULL && (slash == NULL || back > slash))
        slash = back;
    return slash != NULL ? slash + 1 : path;
}

static void extension_of(const char *name, char *out, size_t outlen)
{
    const char *dot = strrchr(name, '.');
    size_t i = 0;
    if (outlen == 0)
        return;
    if (dot == NULL) {
        out[0] = '\0';
        return;
    }
    dot++;
    while (dot[i] != '\0' && i + 1 < outlen) {
        out[i] = (char)tolower((unsigned char)dot[i]);
        i++;
    }
    out[i] = '\0';
}

static int is_image_ext(const char *ext)
{
    return strcmp(ext, "png") == 0 || strcmp(ext, "jpg") == 0 ||
           strcmp(ext, "jpeg") == 0 || strcmp(ext, "gif") == 0 ||
           strcmp(ext, "svg") == 0;
}

static unsigned char *read_file(const char *path, size_t *out_len)
{
    FILE *f = fopen(path, "rb");
    long size;
    unsigned char *buf;
    size_t got;

    if (f == NULL)
        return NULL;
    if (fseek(f, 0, SEEK_END) != 0) {
        fclose(f);
        return NULL;
    }
    size = ftell(f);
    if (size < 0 || fseek(f, 0, SEEK_SET) != 0) {
        fclose(f);
        return NULL;
    }
    buf = (unsigned char *)malloc((size_t)size + 1);
    if (buf == NULL) {
        fclose(f);
        return NULL;
    }
    got = fread(buf, 1, (size_t)size, f);
    fclose(f);
    if (got != (size_t)size) {
        free(buf);
        return NULL;
    }
    buf[size] = '\0';
    *out_len = (size_t)size;
    return buf;
}

static int mkdir_p(const char *path)
{
    char buf[MAX_PATH_LEN];
    size_t n = strlen(path);
    size_t i;

    if (n == 0 || n >= sizeof buf)
        return -1;
    memcpy(buf, path, n + 1);

    for (i = 1; i < n; i++) {
        if (buf[i] == '/' || buf[i] == '\\') {
            char saved = buf[i];
            buf[i] = '\0';
            (void)mkdir(buf);
            buf[i] = saved;
        }
    }
    if (mkdir(buf) != 0 && errno != EEXIST)
        return -1;
    return 0;
}

static int contains_ci(const unsigned char *hay, size_t n, const char *needle)
{
    size_t m = strlen(needle);
    size_t i;

    if (m == 0 || n < m)
        return 0;
    for (i = 0; i + m <= n; i++) {
        size_t j = 0;
        while (j < m && (unsigned char)tolower(hay[i + j]) == (unsigned char)needle[j])
            j++;
        if (j == m)
            return 1;
    }
    return 0;
}

static uint32_t pixel_at(const uint8_t *rgba, int index)
{
    const uint8_t *p = rgba + (size_t)index * 4;
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
}

static int classify_image(const host_image *img)
{
    uint32_t first;
    size_t i, count;

    if (img->rgba == NULL || img->w <= 0 || img->h <= 0)
        return KIND_TRANSPARENT;
    count = (size_t)img->w * (size_t)img->h;
    first = pixel_at(img->rgba, 0);
    for (i = 1; i < count; i++) {
        if (pixel_at(img->rgba, (int)i) != first)
            return KIND_DETAILED;
    }
    return (first >> 24) == 0 ? KIND_TRANSPARENT : KIND_SOLID;
}

typedef struct membuf {
    unsigned char *data;
    int len;
} membuf;

static void membuf_write(void *ctx, void *data, int size)
{
    membuf *m = (membuf *)ctx;
    unsigned char *grown;

    if (m == NULL || size <= 0)
        return;
    grown = (unsigned char *)realloc(m->data, (size_t)m->len + (size_t)size);
    if (grown == NULL)
        return;
    memcpy(grown + m->len, data, (size_t)size);
    m->data = grown;
    m->len += size;
}

static int count_nontransparent(const host_image *img)
{
    int i, n = img->w * img->h, count = 0;

    for (i = 0; i < n; i++) {
        if (img->rgba[(size_t)i * 4 + 3] != 0)
            count++;
    }
    return count;
}

static int err_matches(const char *err, const char *name, const char *needle)
{
    size_t n = strlen(name);
    return strncmp(err, name, n) == 0 && err[n] == ':' && err[n + 1] == ' ' &&
           strstr(err, needle) != NULL;
}

static void check_one(int *checks, int *fails, int ok, const char *label)
{
    (*checks)++;
    if (!ok) {
        (*fails)++;
        printf("  FAIL %s\n", label);
    }
}

static int contract_checks(const char *dump_root, int *out_checks)
{
    static const char *pct_svg =
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100%\" height=\"100%\" "
        "viewBox=\"0 0 120 80\"><rect x=\"10\" y=\"10\" width=\"100\" height=\"60\" "
        "fill=\"#ff0000\" stroke=\"#0000ff\" stroke-width=\"2\"/></svg>";
    static const char *nested_svg =
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"40\" "
        "viewBox=\"0 0 40 40\"><defs><linearGradient id=\"g\"><stop offset=\"0\" "
        "stop-color=\"#ff0000\"/><stop offset=\"1\" stop-color=\"#0000ff\"/>"
        "</linearGradient></defs><g transform=\"translate(20,20)\" opacity=\"0.5\">"
        "<g transform=\"scale(0.5)\"><circle cx=\"0\" cy=\"0\" r=\"30\" "
        "fill=\"url(#g)\" stroke=\"#00ff00\" stroke-width=\"4\"/></g></g></svg>";
    static const char *zero_svg =
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"0\" height=\"0\" "
        "viewBox=\"0 0 0 0\"></svg>";
    static const unsigned char gif_1x1[] = {
        0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x01, 0x00, 0x01, 0x00, 0x80, 0x00, 0x00,
        0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0x21, 0xf9, 0x04, 0x01, 0x00, 0x00, 0x00,
        0x00, 0x2c, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x02, 0x02,
        0x44, 0x01, 0x00, 0x3b};
    int checks = 0, fails = 0;
    host_image img;
    float lw = 0.0f, lh = 0.0f;
    char err[256];
    int rc;

    printf("\n-- contract checks --\n");

    memset(&img, 0xaa, sizeof img);
    err[0] = '\0';
    rc = host_image_load_memory("", 0, "empty.bin", 1.0f, &img, &lw, &lh, err, sizeof err);
    check_one(&checks, &fails,
              rc == -1 && img.rgba == NULL && img.w == 0 && img.h == 0 &&
                  err_matches(err, "empty.bin", "empty input"),
              "empty input rejected with 'name: empty input'");

    rc = host_image_load_memory(NULL, 16, "null.bin", 1.0f, &img, &lw, &lh, err,
                                sizeof err);
    check_one(&checks, &fails, rc == -1 && err_matches(err, "null.bin", "empty input"),
              "NULL data rejected");

    {
        unsigned char junk[16] = {0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
                                  0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f};
        rc = host_image_load_memory(junk, sizeof junk, "junk.bin", 1.0f, &img, &lw, &lh,
                                    err, sizeof err);
        check_one(&checks, &fails,
                  rc == -1 && err_matches(err, "junk.bin", "unrecognised image data"),
                  "unrecognised data rejected");
    }

    {
        static const unsigned char png_head[8] = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1a,
                                                  '\n'};
        rc = host_image_load_memory(png_head, sizeof png_head, "short.png", 1.0f, &img,
                                    &lw, &lh, err, sizeof err);
        check_one(&checks, &fails,
                  rc == -1 && err_matches(err, "short.png", "PNG decode failed"),
                  "truncated PNG rejected with decoder reason");
    }

    rc = host_image_load_memory(zero_svg, strlen(zero_svg), "zero.svg", 1.0f, &img, &lw,
                                &lh, err, sizeof err);
    check_one(&checks, &fails,
              rc == -1 && err_matches(err, "zero.svg", "zero-size SVG"),
              "zero-size SVG rejected");

    rc = host_image_load_memory(pct_svg, strlen(pct_svg), "pct.svg", 1.0f, &img, &lw, &lh,
                                err, sizeof err);
    check_one(&checks, &fails,
              rc == 0 && lw == 120.0f && lh == 80.0f && img.w == 120 && img.h == 80 &&
                  count_nontransparent(&img) > 0,
              "percentage width/height falls back to viewBox (120x80)");
    if (rc == 0) {
        check_one(&checks, &fails, classify_image(&img) == KIND_DETAILED,
                  "synthetic SVG is detailed, not degenerate");
        host_image_free(&img);
    }

    rc = host_image_load_memory(pct_svg, strlen(pct_svg), "pct.svg", 0.0f, &img, &lw, &lh,
                                err, sizeof err);
    check_one(&checks, &fails, rc == 0 && img.w == 120 && img.h == 80,
              "scale 0 is treated as 1.0");
    if (rc == 0)
        host_image_free(&img);

    rc = host_image_load_memory(pct_svg, strlen(pct_svg), "pct.svg", 2.0f, &img, &lw, &lh,
                                err, sizeof err);
    check_one(&checks, &fails, rc == 0 && img.w == 240 && img.h == 160,
              "scale 2 doubles the raster size");
    if (rc == 0)
        host_image_free(&img);

    rc = host_image_load_memory(nested_svg, strlen(nested_svg), "nested.svg", 1.0f, &img,
                                &lw, &lh, err, sizeof err);
    check_one(&checks, &fails,
              rc == 0 && img.w == 40 && img.h == 40 && count_nontransparent(&img) > 0 &&
                  classify_image(&img) == KIND_DETAILED,
              "nested <g transform> + gradient + stroke + opacity rasterises");
    if (rc == 0)
        host_image_free(&img);

    {
        unsigned char rgb[8 * 6 * 3];
        membuf mb;
        int i, encoded;
        for (i = 0; i < (int)sizeof rgb; i++)
            rgb[i] = (unsigned char)(i * 7);
        memset(&mb, 0, sizeof mb);
        encoded = stbi_write_jpg_to_func(membuf_write, &mb, 8, 6, 3, rgb, 90);
        rc = host_image_load_memory(mb.data, (size_t)mb.len, "synth.jpg", 3.0f, &img, &lw,
                                    &lh, err, sizeof err);
        check_one(&checks, &fails,
                  encoded != 0 && rc == 0 && img.w == 8 && img.h == 6 && lw == 8.0f &&
                      lh == 6.0f,
                  "JPEG decodes at natural size and ignores scale");
        if (rc == 0)
            host_image_free(&img);
        free(mb.data);
    }

    rc = host_image_load_memory(gif_1x1, sizeof gif_1x1, "synth.gif", 1.0f, &img, &lw, &lh,
                                err, sizeof err);
    check_one(&checks, &fails, rc == 0 && img.w == 1 && img.h == 1 && lw == 1.0f,
              "GIF decodes (1x1)");
    if (rc == 0)
        host_image_free(&img);

    {
        unsigned char pattern[4 * 2 * 4];
        char path[MAX_PATH_LEN + 16];
        unsigned char *back;
        size_t back_len = 0;
        int i, write_ok;
        for (i = 0; i < (int)sizeof pattern; i++)
            pattern[i] = (unsigned char)(i * 11 + 3);
        mkdir_p(dump_root);
        snprintf(path, sizeof path, "%s/_selftest.png", dump_root);
        write_ok = host_image_write_png(path, pattern, 4, 2);
        back = read_file(path, &back_len);
        if (back != NULL) {
            rc = host_image_load_memory(back, back_len, "_selftest.png", 1.0f, &img, &lw,
                                        &lh, err, sizeof err);
            check_one(&checks, &fails,
                      write_ok == 0 && rc == 0 && img.w == 4 && img.h == 2 &&
                          memcmp(img.rgba, pattern, sizeof pattern) == 0,
                      "PNG write/read roundtrip preserves RGBA");
            if (rc == 0)
                host_image_free(&img);
            free(back);
        } else {
            check_one(&checks, &fails, 0, "PNG write/read roundtrip preserves RGBA");
        }
    }

    printf("  %d checks, %d failures\n", checks, fails);
    *out_checks = checks;
    return fails;
}

static int asset_cmp(const void *a, const void *b)
{
    const asset *x = (const asset *)a;
    const asset *y = (const asset *)b;
    return strcmp(x->name, y->name);
}

static int count_ext(const project *p, const char *ext)
{
    int i, n = 0;
    for (i = 0; i < p->n_assets; i++) {
        if (strcmp(p->assets[i].ext, ext) == 0)
            n++;
    }
    return n;
}

static int count_kind(const project *p, int kind)
{
    int i, n = 0;
    for (i = 0; i < p->n_assets; i++) {
        if (p->assets[i].decoded && p->assets[i].kind == kind)
            n++;
    }
    return n;
}

static int discover_assets(project *p)
{
    DIR *d = opendir(p->assets_dir);
    struct dirent *entry;

    if (d == NULL) {
        fprintf(stderr, "cannot open asset directory %s (errno %d)\n", p->assets_dir, errno);
        return -1;
    }
    while ((entry = readdir(d)) != NULL) {
        char full[MAX_PATH_LEN];
        struct stat st;
        asset *a;

        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0)
            continue;
        if (p->n_assets >= MAX_ASSETS) {
            fprintf(stderr, "%s: more than %d assets, ignoring the rest\n", p->assets_dir,
                    MAX_ASSETS);
            break;
        }
        snprintf(full, sizeof full, "%s/%s", p->assets_dir, entry->d_name);
        if (stat(full, &st) != 0 || S_ISDIR(st.st_mode))
            continue;
        a = &p->assets[p->n_assets++];
        memset(a, 0, sizeof *a);
        snprintf(a->name, sizeof a->name, "%s", entry->d_name);
        extension_of(a->name, a->ext, sizeof a->ext);
        a->bytes = (long)st.st_size;
    }
    closedir(d);
    qsort(p->assets, (size_t)p->n_assets, sizeof p->assets[0], asset_cmp);
    return 0;
}

static asset *find_asset(project *p, const char *name)
{
    int i;
    for (i = 0; i < p->n_assets; i++) {
        if (strcmp(p->assets[i].name, name) == 0)
            return &p->assets[i];
    }
    return NULL;
}

static int parse_project_lua(const char *path, costume *out, int max)
{
    size_t len = 0;
    unsigned char *text = read_file(path, &len);
    const char *p;
    int count = 0;

    if (text == NULL)
        return -1;

    p = (const char *)text;
    while ((p = strstr(p, "asset = \"")) != NULL) {
        char name[MAX_NAME];
        const char *end;
        costume *c;
        int i, dup = 0;
        size_t ni = 0;
        int have_res = 0, have_w = 0, have_h = 0;

        p += 9;
        while (*p != '\0' && *p != '"' && ni + 1 < sizeof name)
            name[ni++] = *p++;
        name[ni] = '\0';
        if (*p != '"')
            continue;
        p++;

        end = strchr(p, '}');
        if (end == NULL)
            break;

        for (i = 0; i < count; i++) {
            if (strcmp(out[i].asset, name) == 0) {
                dup = 1;
                break;
            }
        }
        if (dup || count >= max) {
            p = end;
            continue;
        }

        c = &out[count];
        memset(c, 0, sizeof *c);
        snprintf(c->asset, sizeof c->asset, "%s", name);

        {
            const char *q = strstr(p, "resolution = ");
            if (q != NULL && q < end) {
                char *ep = NULL;
                double v = strtod(q + 13, &ep);
                if (ep != q + 13) {
                    c->resolution = v;
                    have_res = 1;
                }
            }
        }
        if (!have_res)
            c->resolution = 1.0;

        {
            const char *q = strstr(p, "w = ");
            if (q != NULL && q + 4 <= end) {
                char *ep = NULL;
                double v = strtod(q + 4, &ep);
                if (ep != q + 4) {
                    c->w = v;
                    have_w = 1;
                }
            }
        }
        {
            const char *q = strstr(p, "h = ");
            if (q != NULL && q + 4 <= end) {
                char *ep = NULL;
                double v = strtod(q + 4, &ep);
                if (ep != q + 4) {
                    c->h = v;
                    have_h = 1;
                }
            }
        }
        c->has_w = have_w;
        c->has_h = have_h;
        if (c->resolution <= 0.0)
            c->resolution = 1.0;
        count++;
        p = end;
    }

    free(text);
    return count;
}

static int dump_png(const char *dump_root, const project *p, const asset *a,
                    const host_image *img)
{
    char dir[MAX_PATH_LEN + MAX_NAME + 2];
    char path[MAX_PATH_LEN + 3 * MAX_NAME + 32];
    char stem[MAX_NAME];
    char *dot;

    snprintf(dir, sizeof dir, "%s/%s", dump_root, p->name);
    if (mkdir_p(dir) != 0) {
        fprintf(stderr, "cannot create dump directory %s (errno %d)\n", dir, errno);
        return -1;
    }

    snprintf(stem, sizeof stem, "%s", a->name);
    dot = strrchr(stem, '.');
    if (dot != NULL)
        *dot = '\0';
    snprintf(path, sizeof path, "%s/%s/%s.png", dump_root, p->name, stem);
    if (host_image_write_png(path, img->rgba, img->w, img->h) != 0) {
        fprintf(stderr, "cannot write %s\n", path);
        return -1;
    }
    return 0;
}

int main(int argc, char **argv)
{
    static project projects[MAX_PROJECTS];
    int n_projects = 0;
    int i, j;
    int limit = 12;
    float scale = 1.0f;
    char dump_root[MAX_PATH_LEN];
    char default_dirs[MAX_PROJECTS][MAX_PATH_LEN];
    const char *dirs[MAX_PROJECTS];
    int n_dirs = 0;
    ext_stat ext_stats[32];
    int n_ext = 0;
    int total_images = 0, total_failures = 0, total_blank = 0;
    int total_detailed = 0, total_solid = 0, total_transparent = 0;
    int total_invalid_dims = 0;
    int svg_compared = 0, svg_ok = 0, svg_no_dims = 0, svg_missing = 0;
    int bmp_compared = 0, bmp_ok = 0;
    int dumped_ok = 0;
    int dump_failures = 0;
    int scale_checks = 0;
    int first_svg_probed = 0;
    int gate_fail = 0;
    int contract_count = 0;
    int contract_failures = 0;
    double mast_wall = -1.0;
    double mast_images_ms = -1.0;
    int mast_files = 0, mast_images = 0, mast_skipped = 0;

    for (i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-n") == 0 && i + 1 < argc) {
            limit = atoi(argv[++i]);
        } else if (strcmp(argv[i], "-s") == 0 && i + 1 < argc) {
            scale = (float)atof(argv[++i]);
        } else if (strcmp(argv[i], "-d") == 0 && i + 1 < argc) {
            snprintf(dump_root, sizeof dump_root, "%s", argv[++i]);
        } else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            printf("usage: test_image [-n limit] [-s scale] [-d dump_root] [project_dir...]\n");
            return 0;
        } else if (argv[i][0] == '-') {
            fprintf(stderr, "unknown option %s\n", argv[i]);
            return 2;
        } else if (n_dirs < MAX_PROJECTS) {
            dirs[n_dirs++] = argv[i];
        }
    }

    if (n_dirs == 0) {
        const char *tmp = getenv("TEMP");
        if (tmp == NULL || *tmp == '\0')
            tmp = getenv("TMP");
        if (tmp == NULL || *tmp == '\0')
            tmp = "/tmp";
        snprintf(default_dirs[0], MAX_PATH_LEN, "%s/out_2048", tmp);
        snprintf(default_dirs[1], MAX_PATH_LEN, "%s/out_mast3", tmp);
        snprintf(default_dirs[2], MAX_PATH_LEN, "%s/out_physics", tmp);
        for (i = 0; i < 3; i++)
            dirs[n_dirs++] = default_dirs[i];
    }

    if (dump_root[0] == '\0') {
        const char *home = getenv("USERPROFILE");
        if (home == NULL || *home == '\0')
            home = getenv("HOME");
        if (home == NULL || *home == '\0')
            home = ".";
        snprintf(dump_root, sizeof dump_root, "%s/.capy/work/imgdump", home);
    }

    if (n_projects > MAX_PROJECTS)
        n_projects = MAX_PROJECTS;

    contract_failures = contract_checks(dump_root, &contract_count);
    if (contract_failures > 0)
        gate_fail = 1;

    memset(projects, 0, sizeof projects);
    memset(ext_stats, 0, sizeof ext_stats);

    for (i = 0; i < n_dirs; i++) {
        project *p = &projects[n_projects];
        double t0, t1;
        int dumps_for_project = 0;

        snprintf(p->dir, sizeof p->dir, "%s", dirs[i]);
        snprintf(p->name, sizeof p->name, "%s", base_name(dirs[i]));
        snprintf(p->assets_dir, sizeof p->assets_dir, "%s/assets", dirs[i]);

        if (discover_assets(p) != 0)
            return 1;

        printf("== %s (%s)\n", p->name, p->assets_dir);
        t0 = now_ms();
        for (j = 0; j < p->n_assets; j++) {
            asset *a = &p->assets[j];
            host_image img;
            float lw = 0.0f, lh = 0.0f;
            char err[256];
            char path[MAX_PATH_LEN];
            unsigned char *buf;
            size_t len = 0;
            double d0, d1;
            int rc;

            if (!is_image_ext(a->ext)) {
                p->n_skipped++;
                continue;
            }
            p->n_images++;

            snprintf(path, sizeof path, "%s/%s", p->assets_dir, a->name);
            buf = read_file(path, &len);
            if (buf == NULL) {
                snprintf(a->err, sizeof a->err, "%s: cannot read file", a->name);
                a->decode_ms = 0.0;
                continue;
            }

            err[0] = '\0';
            memset(&img, 0, sizeof img);
            d0 = now_ms();
            rc = host_image_load_memory(buf, len, a->name, scale, &img, &lw, &lh, err,
                                        sizeof err);
            d1 = now_ms();
            a->decode_ms = d1 - d0;

            if (strcmp(a->ext, "svg") == 0) {
                a->has_text = contains_ci(buf, len, "<text");
                a->has_image = contains_ci(buf, len, "<image");
            }

            if (rc != 0) {
                free(buf);
                snprintf(a->err, sizeof a->err, "%s", err);
                if (strcmp(a->ext, "svg") == 0 && strstr(a->err, "zero-size SVG") != NULL)
                    a->expected_blank = 1;
                continue;
            }

            a->decoded = 1;
            a->w = img.w;
            a->h = img.h;
            a->logical_w = lw;
            a->logical_h = lh;
            a->kind = classify_image(&img);
            p->pixels += (long long)img.w * (long long)img.h;

            if (strcmp(a->ext, "svg") == 0) {
                host_image img2;
                float lw2 = 0.0f, lh2 = 0.0f;
                char err2[256];
                float probe = first_svg_probed ? 2.0f : 0.0f;
                int e2w = (int)ceil((double)lw * (double)(probe > 0.0f ? probe : 1.0f));
                int e2h = (int)ceil((double)lh * (double)(probe > 0.0f ? probe : 1.0f));

                first_svg_probed = 1;
                err2[0] = '\0';
                memset(&img2, 0, sizeof img2);
                if (host_image_load_memory(buf, len, a->name, probe, &img2, &lw2, &lh2,
                                           err2, sizeof err2) != 0) {
                    total_invalid_dims++;
                    printf("  SCALE CHECK FAILED %s (scale %.1f): %s\n", a->name,
                           (double)probe, err2);
                } else {
                    scale_checks++;
                    if (img2.w != e2w || img2.h != e2h) {
                        total_invalid_dims++;
                        printf("  SCALE CHECK FAILED %s (scale %.1f): %dx%d, expected %dx%d\n",
                               a->name, (double)probe, img2.w, img2.h, e2w, e2h);
                    }
                    host_image_free(&img2);
                }
            }
            free(buf);

            if (img.w <= 0 || img.h <= 0) {
                total_invalid_dims++;
            } else if (strcmp(a->ext, "svg") == 0) {
                int expect_w = (int)ceil((double)lw * (double)scale);
                int expect_h = (int)ceil((double)lh * (double)scale);
                if (img.w != expect_w || img.h != expect_h) {
                    total_invalid_dims++;
                    printf("  BAD RASTER SIZE %s: %dx%d, expected %dx%d at scale %.3f\n",
                           a->name, img.w, img.h, expect_w, expect_h, (double)scale);
                }
            } else if ((double)img.w != (double)lw || (double)img.h != (double)lh) {
                total_invalid_dims++;
                printf("  BAD LOGICAL SIZE %s: %dx%d vs %.3f x %.3f\n", a->name, img.w, img.h,
                       (double)lw, (double)lh);
            }

            if (a->kind == KIND_DETAILED)
                total_detailed++;
            else if (a->kind == KIND_SOLID)
                total_solid++;
            else
                total_transparent++;

            {
                if (limit > 0 && dumps_for_project < limit) {
                    a->want_dump = 1;
                    dumps_for_project++;
                }
            }

            host_image_free(&img);
        }
        t1 = now_ms();
        p->wall_ms = t1 - t0;

        for (j = 0; j < p->n_assets; j++) {
            asset *a = &p->assets[j];
            host_image img;
            float lw = 0.0f, lh = 0.0f;
            char err[256];
            char path[MAX_PATH_LEN];
            unsigned char *buf;
            size_t len = 0;

            if (!a->want_dump)
                continue;
            snprintf(path, sizeof path, "%s/%s", p->assets_dir, a->name);
            buf = read_file(path, &len);
            if (buf == NULL) {
                dump_failures++;
                continue;
            }
            if (host_image_load_memory(buf, len, a->name, scale, &img, &lw, &lh, err,
                                       sizeof err) != 0) {
                dump_failures++;
            } else {
                if (dump_png(dump_root, p, a, &img) == 0)
                    dumped_ok++;
                else
                    dump_failures++;
                host_image_free(&img);
            }
            free(buf);
        }

        for (j = 0; j < p->n_assets; j++) {
            asset *a = &p->assets[j];
            if (!is_image_ext(a->ext))
                continue;
            p->image_ms += a->decode_ms;
            total_images++;
            if (!a->decoded) {
                if (a->expected_blank)
                    total_blank++;
                else
                    total_failures++;
            }
        }

        printf("   %d files: %d images (%d svg, %d png, %d jpg, %d gif), %d non-image\n",
               p->n_assets, p->n_images,
               count_ext(p, "svg"), count_ext(p, "png"), count_ext(p, "jpg") +
               count_ext(p, "jpeg"), count_ext(p, "gif"), p->n_skipped);
        printf("   decode %.2f ms, walk %.2f ms, %.2f MP (%.1f MP/s)\n", p->image_ms,
               p->wall_ms, (double)p->pixels / 1e6,
               p->image_ms > 0.0 ? (double)p->pixels / 1e6 / (p->image_ms / 1000.0) : 0.0);
        printf("   kinds: detailed %d, solid %d, transparent %d\n",
               count_kind(p, KIND_DETAILED), count_kind(p, KIND_SOLID),
               count_kind(p, KIND_TRANSPARENT));

        {
            int slow[5] = {-1, -1, -1, -1, -1};
            int k, s;
            for (k = 0; k < p->n_assets; k++) {
                if (!is_image_ext(p->assets[k].ext))
                    continue;
                for (s = 0; s < 5; s++) {
                    if (slow[s] < 0 || p->assets[k].decode_ms > p->assets[slow[s]].decode_ms) {
                        int t;
                        for (t = 4; t > s; t--)
                            slow[t] = slow[t - 1];
                        slow[s] = k;
                        break;
                    }
                }
            }
            printf("   slowest:");
            for (s = 0; s < 5; s++) {
                if (slow[s] < 0)
                    break;
                printf(" %s %.1fms", p->assets[slow[s]].name,
                       p->assets[slow[s]].decode_ms);
            }
            printf("\n");
        }

        if (strstr(p->name, "mast3") != NULL) {
            mast_wall = p->wall_ms;
            mast_images_ms = p->image_ms;
            mast_files = p->n_assets;
            mast_images = p->n_images;
            mast_skipped = p->n_skipped;
        }
        n_projects++;
    }

    for (i = 0; i < n_projects; i++) {
        project *p = &projects[i];
        for (j = 0; j < p->n_assets; j++) {
            asset *a = &p->assets[j];
            int k;
            if (!is_image_ext(a->ext))
                continue;
            for (k = 0; k < n_ext; k++) {
                if (strcmp(ext_stats[k].ext, a->ext) == 0)
                    break;
            }
            if (k == n_ext) {
                if (n_ext >= (int)(sizeof ext_stats / sizeof ext_stats[0]))
                    continue;
                snprintf(ext_stats[n_ext].ext, sizeof ext_stats[n_ext].ext, "%s", a->ext);
                n_ext++;
            }
            ext_stats[k].count++;
            ext_stats[k].bytes += a->bytes;
            ext_stats[k].ms += a->decode_ms;
            if (a->decoded)
                ext_stats[k].pixels += (long long)a->w * (long long)a->h;
            if (!a->decoded && !a->expected_blank)
                ext_stats[k].failures++;
        }
    }

    printf("\n-- per-extension summary --\n");
    printf("%-6s %6s %6s %12s %8s %10s %9s\n", "ext", "count", "fail", "bytes", "MP",
           "decode ms", "MP/s");
    for (i = 0; i < n_ext; i++) {
        double mp = (double)ext_stats[i].pixels / 1e6;
        double mps = ext_stats[i].ms > 0.0 ? mp / (ext_stats[i].ms / 1000.0) : 0.0;
        printf("%-6s %6d %6d %12ld %8.2f %10.2f %9.1f\n", ext_stats[i].ext,
               ext_stats[i].count, ext_stats[i].failures, ext_stats[i].bytes, mp,
               ext_stats[i].ms, mps);
    }

    printf("\n-- failures --\n");
    if (total_failures == 0) {
        printf("none\n");
    } else {
        for (i = 0; i < n_projects; i++) {
            project *p = &projects[i];
            for (j = 0; j < p->n_assets; j++) {
                asset *a = &p->assets[j];
                if (is_image_ext(a->ext) && !a->decoded && !a->expected_blank)
                    printf("  %s/%s: %s\n", p->name, a->name, a->err);
            }
        }
        gate_fail = 1;
    }

    printf("\n-- expected skips --\n");
    if (total_blank == 0) {
        printf("none\n");
    } else {
        for (i = 0; i < n_projects; i++) {
            project *p = &projects[i];
            for (j = 0; j < p->n_assets; j++) {
                asset *a = &p->assets[j];
                if (is_image_ext(a->ext) && !a->decoded && a->expected_blank)
                    printf("  %s/%s: %s\n", p->name, a->name, a->err);
            }
        }
    }

    printf("\n-- transparent outputs --\n");
    {
        int shown = 0;
        for (i = 0; i < n_projects; i++) {
            project *p = &projects[i];
            for (j = 0; j < p->n_assets; j++) {
                asset *a = &p->assets[j];
                if (!a->decoded || a->kind != KIND_TRANSPARENT)
                    continue;
                printf("  %s/%s (%.3g x %.3g)", p->name, a->name,
                       (double)a->logical_w, (double)a->logical_h);
                if (a->has_text)
                    printf(" [<text>]");
                if (a->has_image)
                    printf(" [<image>]");
                printf("\n");
                shown++;
            }
        }
        if (shown == 0)
            printf("none\n");
    }

    printf("\n-- unsupported SVG content (nanosvg ignores these) --\n");
    {
        int text_n = 0, image_n = 0, both_n = 0, text_blank = 0, image_blank = 0;
        int shown = 0;
        char gaps_path[MAX_PATH_LEN + 32];
        FILE *gaps;

        mkdir_p(dump_root);
        snprintf(gaps_path, sizeof gaps_path, "%s/nanosvg-gaps.txt", dump_root);
        gaps = fopen(gaps_path, "w");
        if (gaps != NULL) {
            fprintf(gaps, "# SVG assets whose content nanosvg cannot rasterise\n");
            fprintf(gaps, "# format: project/asset | feature | result | logical size\n");
        }
        for (i = 0; i < n_projects; i++) {
            project *p = &projects[i];
            for (j = 0; j < p->n_assets; j++) {
                asset *a = &p->assets[j];
                if (!a->decoded || strcmp(a->ext, "svg") != 0)
                    continue;
                if (!a->has_text && !a->has_image)
                    continue;
                printf("  %s/%s: ", p->name, a->name);
                if (a->has_text) {
                    printf("<text>");
                    text_n++;
                    if (a->kind == KIND_TRANSPARENT)
                        text_blank++;
                }
                if (a->has_text && a->has_image)
                    printf(" + ");
                if (a->has_image) {
                    printf("<image>");
                    image_n++;
                    if (a->kind == KIND_TRANSPARENT)
                        image_blank++;
                }
                if (a->has_text && a->has_image)
                    both_n++;
                printf(a->kind == KIND_TRANSPARENT ? " (fully transparent)\n"
                                                   : " (rendered without that content)\n");
                if (gaps != NULL) {
                    fprintf(gaps, "%s/%s | %s%s%s | %s | %.4g x %.4g\n", p->name, a->name,
                            a->has_text ? "<text>" : "",
                            (a->has_text && a->has_image) ? "+" : "",
                            a->has_image ? "<image>" : "",
                            a->kind == KIND_TRANSPARENT ? "fully transparent"
                                                        : "partial (content missing)",
                            (double)a->logical_w, (double)a->logical_h);
                }
                shown++;
            }
        }
        if (shown == 0)
            printf("none\n");
        printf("  text-bearing SVG assets: %d (%d fully transparent); image-bearing: %d "
               "(%d fully transparent); both: %d\n",
               text_n, text_blank, image_n, image_blank, both_n);
        if (gaps != NULL) {
            fprintf(gaps, "\n# other fully transparent outputs (not text/image)\n");
            for (i = 0; i < n_projects; i++) {
                project *p = &projects[i];
                for (j = 0; j < p->n_assets; j++) {
                    asset *a = &p->assets[j];
                    if (!a->decoded || a->kind != KIND_TRANSPARENT || a->has_text ||
                        a->has_image)
                        continue;
                    fprintf(gaps, "%s/%s | - | fully transparent | %.4g x %.4g\n", p->name,
                            a->name, (double)a->logical_w, (double)a->logical_h);
                }
            }
            fclose(gaps);
            printf("  gap list: %s\n", gaps_path);
        }
    }

    printf("\n-- SVG size cross-check (project.lua w/h vs logical size) --\n");
    for (i = 0; i < n_projects; i++) {
        project *p = &projects[i];
        static costume costumes[MAX_COSTUMES];
        char lua_path[MAX_PATH_LEN];
        int n_c, k;
        int compared = 0, ok = 0, no_dims = 0, missing = 0, refs_svg = 0, refs_other = 0;

        snprintf(lua_path, sizeof lua_path, "%s/project.lua", p->dir);
        n_c = parse_project_lua(lua_path, costumes, MAX_COSTUMES);
        if (n_c < 0) {
            printf("  %s: no project.lua (%s), skipped\n", p->name, lua_path);
            continue;
        }

        for (k = 0; k < n_c; k++) {
            costume *c = &costumes[k];
            asset *a = find_asset(p, c->asset);
            if (a == NULL) {
                missing++;
                continue;
            }
            if (strcmp(a->ext, "svg") != 0) {
                refs_other++;
                continue;
            }
            refs_svg++;
            if (!a->decoded)
                continue;
            if (!c->has_w || !c->has_h) {
                no_dims++;
                continue;
            }
            compared++;
            svg_compared++;
            if (fabs((double)a->logical_w - c->w) <= 1.0 &&
                fabs((double)a->logical_h - c->h) <= 1.0) {
                ok++;
                svg_ok++;
            } else {
                printf("  MISMATCH %s/%s: ours %.4f x %.4f, project.lua %.4f x %.4f\n",
                       p->name, c->asset, (double)a->logical_w, (double)a->logical_h, c->w,
                       c->h);
            }
        }
        svg_no_dims += no_dims;
        svg_missing += missing;
        printf("  %s: %d referenced SVG assets, %d compared, %d within 1.0 (%.1f%%), "
               "%d SVG without w/h, %d non-SVG costumes, %d missing asset\n",
               p->name, refs_svg, compared, ok, compared > 0 ? 100.0 * ok / compared : 100.0,
               no_dims, refs_other, missing);
    }
    printf("  overall: %d/%d SVG assets within 1.0 = %.1f%% (gate 95.0%%), %d without "
           "w/h, %d referenced but missing\n",
           svg_ok, svg_compared, svg_compared > 0 ? 100.0 * svg_ok / svg_compared : 100.0,
           svg_no_dims, svg_missing);
    if (svg_compared > 0 && 100.0 * svg_ok / svg_compared < 95.0) {
        printf("  SVG SIZE GATE FAILED\n");
        gate_fail = 1;
    }

    printf("\n-- bitmap pixel-size cross-check (w/h x resolution) --\n");
    for (i = 0; i < n_projects; i++) {
        project *p = &projects[i];
        static costume costumes[MAX_COSTUMES];
        char lua_path[MAX_PATH_LEN];
        int n_c, k;

        snprintf(lua_path, sizeof lua_path, "%s/project.lua", p->dir);
        n_c = parse_project_lua(lua_path, costumes, MAX_COSTUMES);
        if (n_c < 0)
            continue;
        for (k = 0; k < n_c; k++) {
            costume *c = &costumes[k];
            asset *a = find_asset(p, c->asset);
            double expect_w, expect_h;
            if (a == NULL || !a->decoded || strcmp(a->ext, "svg") == 0)
                continue;
            if (!c->has_w || !c->has_h)
                continue;
            expect_w = c->w * c->resolution;
            expect_h = c->h * c->resolution;
            bmp_compared++;
            if (fabs((double)a->w - expect_w) <= 1.0 &&
                fabs((double)a->h - expect_h) <= 1.0) {
                bmp_ok++;
            } else {
                printf("  MISMATCH %s/%s: pixels %dx%d, project.lua %.4f x %.4f * %.3g\n",
                       p->name, c->asset, a->w, a->h, c->w, c->h, c->resolution);
            }
        }
    }
    printf("  %d/%d bitmap assets match w/h x resolution within 1.0\n", bmp_ok, bmp_compared);

    printf("\n-- dumps --\n");
    printf("  %d PNGs written to %s, %d write failures\n", dumped_ok, dump_root,
           dump_failures);

    printf("\n-- mast3d timing (scale %.3f) --\n", (double)scale);
    if (mast_wall < 0.0) {
        printf("  mast3d project not found\n");
    } else {
        printf("  %d asset files: %d images decoded (%d non-image skipped)\n", mast_files,
               mast_images, mast_skipped);
        printf("  host_image decode total: %.2f ms (gate 2000.00 ms)\n", mast_images_ms);
        printf("  walk incl. read/classify/scale-probe: %.2f ms\n", mast_wall);
        if (mast_images_ms >= 2000.0) {
            printf("  TIMING GATE FAILED\n");
            gate_fail = 1;
        }
    }

    printf("\n-- totals --\n");
    {
        long long total_pixels = 0;
        for (i = 0; i < n_projects; i++)
            total_pixels += projects[i].pixels;
        printf("  %d image assets, %.2f MP decoded\n", total_images,
               (double)total_pixels / 1e6);
    }
    printf("  kinds: %d detailed, %d solid, %d transparent\n", total_detailed, total_solid,
           total_transparent);
    printf("  failures: %d, expected blank skips: %d, invalid dimensions: %d\n",
           total_failures, total_blank, total_invalid_dims);
    printf("  contract checks: %d with %d failures\n", contract_count, contract_failures);
    printf("  SVG scale-invariance checks: %d\n", scale_checks);
    if (total_invalid_dims > 0)
        gate_fail = 1;

    if (gate_fail) {
        printf("\nRESULT: FAIL\n");
        return 1;
    }
    printf("\nRESULT: PASS\n");
    return 0;
}
