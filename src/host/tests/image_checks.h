#ifndef HOST_TEST_IMAGE_CHECKS_H
#define HOST_TEST_IMAGE_CHECKS_H

#include "host_image.h"

#include <stddef.h>
#include <stdint.h>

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

double now_ms(void);
const char *base_name(const char *path);
void extension_of(const char *name, char *out, size_t outlen);
int is_image_ext(const char *ext);
unsigned char *read_file(const char *path, size_t *out_len);
int mkdir_p(const char *path);
int contains_ci(const unsigned char *hay, size_t n, const char *needle);
int classify_image(const host_image *img);
int contract_checks(const char *dump_root, int *out_checks);
int discover_assets(project *p);
asset *find_asset(project *p, const char *name);
int collect_costumes(const char *dir, costume *out, int max);
int dump_png(const char *dump_root, const project *p, const asset *a, const host_image *img);
int count_ext(const project *p, const char *ext);
int count_kind(const project *p, int kind);

#endif
