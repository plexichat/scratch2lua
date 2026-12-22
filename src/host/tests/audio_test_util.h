#ifndef HOST_TEST_AUDIO_UTIL_H
#define HOST_TEST_AUDIO_UTIL_H

#include "host_audio.h"
#include "host_project.h"

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#define TEST_PI 3.14159265358979323846
#define TEST_RATE 44100
#define MAX_ASSETS 512
#define MAX_META 512

/* Test hook exported by host_audio_decode.c (not part of the public header). */
int host_clip_peak_sample(const host_clip *clip);

extern int g_checks;
extern int g_failures;

typedef struct asset_file {
    char name[160];
    unsigned long long bytes;
} asset_file;

typedef struct sound_meta {
    char asset[160];
    int rate;
    long long samples;
} sound_meta;

typedef struct decoded_asset {
    char name[160];
    unsigned long long bytes;
    double seconds;
    double rms;
    int rate;
    size_t frames;
    int peak;
    host_clip *clip;
} decoded_asset;

typedef struct dir_result {
    char dir[800];
    char label[64];
    decoded_asset items[MAX_ASSETS];
    int count;
    int decode_errors;
    sound_meta meta[MAX_META];
    int meta_count;
} dir_result;

void check(int cond, const char *fmt, ...);
double now_seconds(void);
void copy_str(char *dst, size_t cap, const char *src);
void path_join(char *out, size_t cap, const char *a, const char *b);
void resolve_path(const char *in, char *out, size_t cap);
void mkdir_p(const char *path);
unsigned char *read_file(const char *path, size_t *out_len);
unsigned long long file_size(const char *path);
void parent_dir(const char *path, char *out, size_t cap);
int write_wav_s16(const char *path, const int16_t *pcm, size_t frames, int rate, int channels);
unsigned char *make_wav(int tag, int channels, int rate, int bits, size_t frames,
                        double freq, int amp_l, int amp_r, size_t *out_len);
unsigned char *make_extensible(const unsigned char *src, size_t len, size_t *out_len);
void analyze(const int16_t *pcm, size_t samples, double *out_rms, int *out_peak, int *out_clipped);
int all_zero(const int16_t *pcm, size_t samples);

int scan_dir(const char *dir, const char *ext, asset_file *out, int cap);
int name_cmp(const void *a, const void *b);
int load_sound_meta(const char *project_dir, sound_meta *out, int cap);
decoded_asset *find_asset(dir_result *r, const char *name);

int run_assets_dir(const char *dir, const char *label, int keep_clips, dir_result *r);
void compute_clip_rms(dir_result *r);

host_audio *new_mixer(void);
void test_mixer(dir_result *r);
void test_mixer_retrigger(dir_result *r);
void test_mixer_rules(dir_result *r);
void test_saturation(void);
#if defined(_WIN32)
void test_thread_stress(dir_result *r);
#endif

void test_synthetic_formats(void);
void test_malformed(void);
void test_decode_timing(const char *dir, const dir_result *r);
void test_device(void);

#endif
