#include "image_checks.h"
#include "host_project.h"
#include "vendor/stb_image_write.h"

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <time.h>
#include <unistd.h>
#endif

double now_ms(void)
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

const char *base_name(const char *path)
{
    const char *slash = strrchr(path, '/');
    const char *back = strrchr(path, '\\');
    if (back != NULL && (slash == NULL || back > slash))
        slash = back;
    return slash != NULL ? slash + 1 : path;
}

void extension_of(const char *name, char *out, size_t outlen)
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

int is_image_ext(const char *ext)
{
    return strcmp(ext, "png") == 0 || strcmp(ext, "jpg") == 0 ||
           strcmp(ext, "jpeg") == 0 || strcmp(ext, "gif") == 0 ||
           strcmp(ext, "svg") == 0;
}

unsigned char *read_file(const char *path, size_t *out_len)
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

int mkdir_p(const char *path)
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
#ifdef _WIN32
            (void)mkdir(buf);
#else
            (void)mkdir(buf, 0755);
#endif
            buf[i] = saved;
        }
    }
#ifdef _WIN32
    if (mkdir(buf) != 0 && errno != EEXIST)
#else
    if (mkdir(buf, 0755) != 0 && errno != EEXIST)
#endif
        return -1;
    return 0;
}

int contains_ci(const unsigned char *hay, size_t n, const char *needle)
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

int classify_image(const host_image *img)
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

int contract_checks(const char *dump_root, int *out_checks)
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

    memset(&img, 0xaa, sizeof img);
    lw = lh = -1.0f;
    err[0] = '\0';
    rc = host_image_load_memory(zero_svg, strlen(zero_svg), "zero.svg", 1.0f, &img, &lw,
                                &lh, err, sizeof err);
    check_one(&checks, &fails,
              rc == 0 && img.w == 1 && img.h == 1 && img.rgba != NULL && lw == 0.0f &&
                  lh == 0.0f && count_nontransparent(&img) == 0,
              "zero-size SVG decodes to a transparent 1x1 with zero logical size");
    if (rc == 0)
        host_image_free(&img);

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

int count_ext(const project *p, const char *ext)
{
    int i, n = 0;
    for (i = 0; i < p->n_assets; i++) {
        if (strcmp(p->assets[i].ext, ext) == 0)
            n++;
    }
    return n;
}

int count_kind(const project *p, int kind)
{
    int i, n = 0;
    for (i = 0; i < p->n_assets; i++) {
        if (p->assets[i].decoded && p->assets[i].kind == kind)
            n++;
    }
    return n;
}

static int discover_assets_recursive(project *p, const char *rel)
{
    char dir_path[MAX_PATH_LEN];
    DIR *d;
    struct dirent *entry;

    if (rel[0] != '\0')
        snprintf(dir_path, sizeof dir_path, "%s/%s", p->assets_dir, rel);
    else
        snprintf(dir_path, sizeof dir_path, "%s", p->assets_dir);
    d = opendir(dir_path);
    if (d == NULL) {
        fprintf(stderr, "cannot open asset directory %s (errno %d)\n", dir_path, errno);
        return -1;
    }
    while ((entry = readdir(d)) != NULL) {
        char full[MAX_PATH_LEN];
        char child_rel[MAX_PATH_LEN];
        struct stat st;
        asset *a;

        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0)
            continue;
        snprintf(full, sizeof full, "%s/%s", dir_path, entry->d_name);
        if (stat(full, &st) != 0)
            continue;
        if (rel[0] != '\0')
            snprintf(child_rel, sizeof child_rel, "%s/%s", rel, entry->d_name);
        else
            snprintf(child_rel, sizeof child_rel, "%s", entry->d_name);
        if (S_ISDIR(st.st_mode)) {
            if (discover_assets_recursive(p, child_rel) != 0) {
                closedir(d);
                return -1;
            }
            continue;
        }
        if (p->n_assets >= MAX_ASSETS) {
            fprintf(stderr, "%s: more than %d assets, ignoring the rest\n", p->assets_dir,
                    MAX_ASSETS);
            break;
        }
        a = &p->assets[p->n_assets++];
        memset(a, 0, sizeof *a);
        snprintf(a->name, sizeof a->name, "%s", child_rel);
        extension_of(a->name, a->ext, sizeof a->ext);
        a->bytes = (long)st.st_size;
    }
    closedir(d);
    return 0;
}

int discover_assets(project *p)
{
    if (discover_assets_recursive(p, "") != 0)
        return -1;
    qsort(p->assets, (size_t)p->n_assets, sizeof p->assets[0], asset_cmp);
    return 0;
}

asset *find_asset(project *p, const char *name)
{
    int i;
    for (i = 0; i < p->n_assets; i++) {
        if (strcmp(p->assets[i].name, name) == 0)
            return &p->assets[i];
    }
    return NULL;
}

/* Costume metadata for the cross-checks, read through the real project loader
 * so the test exercises the same path the runtime uses. */
int collect_costumes(const char *dir, costume *out, int max)
{
    host_project project;
    char err[512] = {0};
    int count = 0;

    if (host_project_load(dir, &project, err, sizeof err) != 0) {
        fprintf(stderr, "  %s: %s\n", dir, err);
        return -1;
    }
    for (int t = 0; t < project.target_count && count < max; t++) {
        for (int c = 0; c < project.targets[t].costume_count && count < max; c++) {
            const host_costume *hc = &project.targets[t].costumes[c];
            costume *slot = &out[count++];
            memset(slot, 0, sizeof *slot);
            snprintf(slot->asset, sizeof slot->asset, "%s", hc->asset);
            slot->resolution = hc->resolution > 0 ? hc->resolution : 1;
            if (hc->w > 0.0f) {
                slot->w = hc->w;
                slot->has_w = 1;
            }
            if (hc->h > 0.0f) {
                slot->h = hc->h;
                slot->has_h = 1;
            }
        }
    }
    host_project_free(&project);
    return count;
}

int dump_png(const char *dump_root, const project *p, const asset *a,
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
