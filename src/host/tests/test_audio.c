/*
 * test_audio - verification for host_audio.c.
 *
 * 1. decodes every .wav/.mp3 under the given asset directories;
 * 2. cross-checks decoded durations against project.lua metadata;
 * 3. renders a headless three-voice mix to ~/.capy/work/audiotest/mix.wav;
 * 4. exercises the mixer rules (silence, stop_all, loops, one-shot voices);
 * 5. times decoding of every mast3d sound;
 * 6. with --device, plays a short tone through waveOut and reports the result.
 *
 * Build from the repository root (git-bash):
 *   gcc -std=c11 -O2 -Wall -Wextra -static \
 *       -I"$(cygpath -m src/host)" -I"$(cygpath -m src/host/vendor)" \
 *       src/host/host_audio.c src/host/tests/test_audio.c \
 *       -o "$(cygpath -m /tmp/host-tests/test_audio.exe)" -lwinmm -lm
 */

#include "host_audio.h"
#include "host_project.h"

#include <ctype.h>
#include <math.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>

#if defined(_WIN32)
#include <direct.h>
#include <io.h>
#include <windows.h>
#else
#include <dirent.h>
#include <unistd.h>
#endif

#define TEST_PI 3.14159265358979323846
#define TEST_RATE 44100
#define MAX_ASSETS 512
#define MAX_META 512

/* Test hook exported by host_audio.c (not part of the public header). */
int host_clip_peak_sample(const host_clip *clip);

static int g_checks;
static int g_failures;

static void check(int cond, const char *fmt, ...)
{
    va_list ap;

    g_checks++;
    if (cond) {
        printf("  ok   ");
    } else {
        printf("  FAIL ");
        g_failures++;
    }
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    printf("\n");
    fflush(stdout);
}

static double now_seconds(void)
{
#if defined(_WIN32)
    static LARGE_INTEGER freq;
    LARGE_INTEGER counter;

    if (freq.QuadPart == 0) {
        QueryPerformanceFrequency(&freq);
    }
    QueryPerformanceCounter(&counter);
    return (double)counter.QuadPart / (double)freq.QuadPart;
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
#endif
}

/* ------------------------------------------------------------- paths */

static void copy_str(char *dst, size_t cap, const char *src)
{
    size_t n = strlen(src);

    if (n >= cap) {
        n = cap - 1;
    }
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static void path_join(char *out, size_t cap, const char *a, const char *b)
{
    size_t n = strlen(a);

    if (n > 0 && (a[n - 1] == '/' || a[n - 1] == '\\')) {
        snprintf(out, cap, "%s%s", a, b);
    } else {
        snprintf(out, cap, "%s/%s", a, b);
    }
}

static int dir_exists(const char *path)
{
#if defined(_WIN32)
    struct _finddata_t fd;
    intptr_t h = _findfirst(path, &fd);
    int found = 0;

    if (h == -1) {
        return 0;
    }
    do {
        if (fd.attrib & _A_SUBDIR) {
            found = 1;
            break;
        }
    } while (_findnext(h, &fd) == 0);
    _findclose(h);
    return found;
#else
    DIR *d = opendir(path);
    if (d == NULL) {
        return 0;
    }
    closedir(d);
    return 1;
#endif
}

static int file_exists(const char *path)
{
    FILE *f = fopen(path, "rb");

    if (f == NULL) {
        return 0;
    }
    fclose(f);
    return 1;
}

/* git-bash hands out MSYS paths (/tmp/..., /c/..., /home/...) to native
 * binaries; map the common ones to Windows form. */
static int msys_to_win(const char *in, char *out, size_t cap)
{
#if defined(_WIN32)
    if (in[0] != '/') {
        return 0;
    }
    if (strcmp(in, "/tmp") == 0 || strncmp(in, "/tmp/", 5) == 0) {
        const char *base = getenv("LOCALAPPDATA");
        if (base == NULL) {
            return 0;
        }
        snprintf(out, cap, "%s/Temp/%s", base, in[4] != '\0' ? in + 5 : "");
        return 1;
    }
    if (in[1] != '\0' && in[2] == '/' && isalpha((unsigned char)in[1])) {
        snprintf(out, cap, "%c:/%s", in[1], in + 3);
        return 1;
    }
#else
    (void)in;
    (void)out;
    (void)cap;
#endif
    return 0;
}

static void resolve_path(const char *in, char *out, size_t cap)
{
    char mapped[800];

    if (in == NULL) {
        out[0] = '\0';
        return;
    }
    if (dir_exists(in) || file_exists(in)) {
        copy_str(out, cap, in);
        return;
    }
    if (msys_to_win(in, mapped, sizeof(mapped)) && (dir_exists(mapped) || file_exists(mapped))) {
        copy_str(out, cap, mapped);
        return;
    }
    copy_str(out, cap, in);
}

static void mkdir_p(const char *path)
{
    char buf[800];
    size_t i;

    copy_str(buf, sizeof(buf), path);
    for (i = 1; buf[i] != '\0'; i++) {
        if (buf[i] == '/' || buf[i] == '\\') {
            char sep = buf[i];
            buf[i] = '\0';
#if defined(_WIN32)
            _mkdir(buf);
#else
            mkdir(buf, 0777);
#endif
            buf[i] = sep;
        }
    }
#if defined(_WIN32)
    _mkdir(buf);
#else
    mkdir(buf, 0777);
#endif
}

static unsigned char *read_file(const char *path, size_t *out_len)
{
    FILE *f = fopen(path, "rb");
    long size;
    unsigned char *buf;

    if (f == NULL) {
        return NULL;
    }
    if (fseek(f, 0, SEEK_END) != 0) {
        fclose(f);
        return NULL;
    }
    size = ftell(f);
    if (size < 0 || size > (long)(256u << 20)) {
        fclose(f);
        return NULL;
    }
    rewind(f);
    buf = malloc((size_t)size + 1);
    if (buf == NULL) {
        fclose(f);
        return NULL;
    }
    if (size > 0 && fread(buf, 1, (size_t)size, f) != (size_t)size) {
        free(buf);
        fclose(f);
        return NULL;
    }
    buf[size] = '\0';
    fclose(f);
    *out_len = (size_t)size;
    return buf;
}

static unsigned long long file_size(const char *path)
{
    struct stat st;

    if (stat(path, &st) != 0) {
        return 0;
    }
    return (unsigned long long)st.st_size;
}

static void parent_dir(const char *path, char *out, size_t cap)
{
    size_t n;

    copy_str(out, cap, path);
    n = strlen(out);
    while (n > 0 && (out[n - 1] == '/' || out[n - 1] == '\\')) {
        out[--n] = '\0';
    }
    while (n > 0 && out[n - 1] != '/' && out[n - 1] != '\\') {
        n--;
    }
    if (n > 0) {
        out[n - 1] = '\0';
    }
}

/* ------------------------------------------------------------- WAV out */

static void put_u16(unsigned char *p, unsigned v)
{
    p[0] = (unsigned char)(v & 0xFF);
    p[1] = (unsigned char)((v >> 8) & 0xFF);
}

static void put_u32(unsigned char *p, unsigned long v)
{
    p[0] = (unsigned char)(v & 0xFF);
    p[1] = (unsigned char)((v >> 8) & 0xFF);
    p[2] = (unsigned char)((v >> 16) & 0xFF);
    p[3] = (unsigned char)((v >> 24) & 0xFF);
}

static int write_wav_s16(const char *path, const int16_t *pcm, size_t frames, int rate, int channels)
{
    unsigned char hdr[44];
    unsigned long data_bytes = (unsigned long)(frames * (size_t)channels * 2u);
    FILE *f = fopen(path, "wb");
    int ok;

    if (f == NULL) {
        return 0;
    }
    memcpy(hdr, "RIFF", 4);
    put_u32(hdr + 4, 36ul + data_bytes);
    memcpy(hdr + 8, "WAVE", 4);
    memcpy(hdr + 12, "fmt ", 4);
    put_u32(hdr + 16, 16);
    put_u16(hdr + 20, 1);
    put_u16(hdr + 22, (unsigned)channels);
    put_u32(hdr + 24, (unsigned long)rate);
    put_u32(hdr + 28, (unsigned long)(rate * channels * 2));
    put_u16(hdr + 32, (unsigned)(channels * 2));
    put_u16(hdr + 34, 16);
    memcpy(hdr + 36, "data", 4);
    put_u32(hdr + 40, data_bytes);

    ok = fwrite(hdr, 1, sizeof(hdr), f) == sizeof(hdr) &&
         fwrite(pcm, 2, frames * (size_t)channels, f) == frames * (size_t)channels;
    fclose(f);
    return ok;
}

/* --------------------------------------------------------- synthetic WAV */

static unsigned char *make_wav(int tag, int channels, int rate, int bits, size_t frames,
                               double freq, int amp_l, int amp_r, size_t *out_len)
{
    size_t sample_bytes = (size_t)bits / 8;
    size_t block = (size_t)channels * sample_bytes;
    size_t data_bytes = frames * block;
    size_t total = 44 + data_bytes;
    unsigned char *buf = calloc(1, total);
    size_t i;
    int c;

    if (buf == NULL || block == 0) {
        free(buf);
        return NULL;
    }
    memcpy(buf, "RIFF", 4);
    put_u32(buf + 4, (unsigned long)(total - 8));
    memcpy(buf + 8, "WAVE", 4);
    memcpy(buf + 12, "fmt ", 4);
    put_u32(buf + 16, 16);
    put_u16(buf + 20, (unsigned)tag);
    put_u16(buf + 22, (unsigned)channels);
    put_u32(buf + 24, (unsigned long)rate);
    put_u32(buf + 28, (unsigned long)(rate * (int)block));
    put_u16(buf + 32, (unsigned)block);
    put_u16(buf + 34, (unsigned)bits);
    memcpy(buf + 36, "data", 4);
    put_u32(buf + 40, (unsigned long)data_bytes);

    for (i = 0; i < frames; i++) {
        double s = sin(2.0 * TEST_PI * freq * (double)i / (double)rate);
        for (c = 0; c < channels; c++) {
            int amp = (c == 0) ? amp_l : amp_r;
            unsigned char *p = buf + 44 + i * block + (size_t)c * sample_bytes;
            double v = s * (double)amp;

            if (tag == 3) {
                float f = (float)(v / 32767.0);
                memcpy(p, &f, 4);
            } else if (bits == 8) {
                long q = lrint(128.0 + v / 256.0);
                if (q < 0) {
                    q = 0;
                } else if (q > 255) {
                    q = 255;
                }
                p[0] = (unsigned char)q;
            } else if (bits == 16) {
                long q = lrint(v);
                if (q > 32767) {
                    q = 32767;
                } else if (q < -32768) {
                    q = -32768;
                }
                put_u16(p, (unsigned)(uint16_t)(int16_t)q);
            } else if (bits == 24) {
                uint32_t u = (uint32_t)(int32_t)lrint(v * 256.0);
                p[0] = (unsigned char)(u & 0xFF);
                p[1] = (unsigned char)((u >> 8) & 0xFF);
                p[2] = (unsigned char)((u >> 16) & 0xFF);
            } else if (bits == 32) {
                put_u32(p, (unsigned long)(uint32_t)(int32_t)lrint(v * 65536.0));
            }
        }
    }
    *out_len = total;
    return buf;
}

/* Rewrite a PCM WAV's 16-byte fmt chunk as a 40-byte WAVE_FORMAT_EXTENSIBLE
 * header, the form Windows writes for 24-bit and multichannel PCM. */
static unsigned char *make_extensible(const unsigned char *src, size_t len, size_t *out_len)
{
    static const unsigned char pcm_guid[16] = {
        0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
        0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71
    };
    size_t total = len + 24;
    unsigned char *dst = malloc(total);
    unsigned bps;

    if (dst == NULL) {
        return NULL;
    }
    memcpy(dst, src, 36);              /* RIFF header + fmt header + 16 bytes */
    put_u32(dst + 4, (unsigned long)(len + 24 - 8));
    put_u32(dst + 16, 40);
    put_u16(dst + 20, 0xFFFE);
    /* channels, rate, avg bytes, block align and bits are already in place */
    bps = (unsigned)dst[34];
    put_u16(dst + 36, 22);             /* cbSize */
    put_u16(dst + 38, (unsigned)bps);  /* valid bits per sample */
    put_u32(dst + 40, dst[22] == 1 ? 4u : 3u); /* channel mask */
    memcpy(dst + 44, pcm_guid, sizeof(pcm_guid));
    memcpy(dst + 60, src + 36, len - 36); /* data header + samples */
    *out_len = total;
    return dst;
}

/* --------------------------------------------------------------- scan */

typedef struct asset_file {
    char name[160];
    unsigned long long bytes;
} asset_file;

#if defined(_WIN32)
static void scan_dir_recursive(const char *root, const char *rel, const char *ext,
                               asset_file *out, int cap, int *count)
{
    char dir_path[800];
    char pattern[900];
    struct _finddata_t fd;
    intptr_t h;

    if (rel[0] != '\0')
        snprintf(dir_path, sizeof(dir_path), "%s/%s", root, rel);
    else
        snprintf(dir_path, sizeof(dir_path), "%s", root);
    snprintf(pattern, sizeof(pattern), "%s/*", dir_path);
    h = _findfirst(pattern, &fd);
    if (h == -1) {
        return;
    }
    do {
        char child_rel[800];
        size_t len, elen;

        if (strcmp(fd.name, ".") == 0 || strcmp(fd.name, "..") == 0)
            continue;
        if (rel[0] != '\0')
            snprintf(child_rel, sizeof(child_rel), "%s/%s", rel, fd.name);
        else
            snprintf(child_rel, sizeof(child_rel), "%s", fd.name);
        if (fd.attrib & _A_SUBDIR) {
            scan_dir_recursive(root, child_rel, ext, out, cap, count);
            continue;
        }
        len = strlen(fd.name);
        elen = strlen(ext);
        if (len < elen || strcmp(fd.name + len - elen, ext) != 0)
            continue;
        if (*count >= cap)
            continue;
        copy_str(out[*count].name, sizeof(out[*count].name), child_rel);
        out[*count].bytes = (unsigned long long)fd.size;
        (*count)++;
    } while (_findnext(h, &fd) == 0);
    _findclose(h);
}

static int scan_dir(const char *dir, const char *ext, asset_file *out, int cap)
{
    int count = 0;
    scan_dir_recursive(dir, "", ext, out, cap, &count);
    return count > 0 ? count : -1;
}
#else
static void scan_dir_recursive(const char *root, const char *rel, const char *ext,
                               asset_file *out, int cap, int *count)
{
    char dir_path[800];
    DIR *d;
    struct dirent *e;

    if (rel[0] != '\0')
        snprintf(dir_path, sizeof(dir_path), "%s/%s", root, rel);
    else
        snprintf(dir_path, sizeof(dir_path), "%s", root);
    d = opendir(dir_path);
    if (d == NULL) {
        return;
    }
    while ((e = readdir(d)) != NULL) {
        char child_rel[800];
        char path[900];
        struct stat st;
        size_t len, elen;

        if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0)
            continue;
        if (rel[0] != '\0')
            snprintf(child_rel, sizeof(child_rel), "%s/%s", rel, e->d_name);
        else
            snprintf(child_rel, sizeof(child_rel), "%s", e->d_name);
        path_join(path, sizeof(path), dir_path, e->d_name);
        if (stat(path, &st) != 0)
            continue;
        if (S_ISDIR(st.st_mode)) {
            scan_dir_recursive(root, child_rel, ext, out, cap, count);
            continue;
        }
        len = strlen(e->d_name);
        elen = strlen(ext);
        if (len < elen || strcmp(e->d_name + len - elen, ext) != 0)
            continue;
        if (*count >= cap)
            continue;
        copy_str(out[*count].name, sizeof(out[*count].name), child_rel);
        out[*count].bytes = (unsigned long long)st.st_size;
        (*count)++;
    }
    closedir(d);
}

static int scan_dir(const char *dir, const char *ext, asset_file *out, int cap)
{
    int count = 0;
    scan_dir_recursive(dir, "", ext, out, cap, &count);
    return count > 0 ? count : -1;
}
#endif

static int name_cmp(const void *a, const void *b)
{
    return strcmp(((const asset_file *)a)->name, ((const asset_file *)b)->name);
}

/* ---------------------------------------------------------- metadata */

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

static int is_sound_name(const char *name)
{
    size_t n = strlen(name);

    if (n >= 4 && (strcmp(name + n - 4, ".wav") == 0 || strcmp(name + n - 4, ".mp3") == 0)) {
        return 1;
    }
    return 0;
}

static const char *find_between(const char *from, const char *to, const char *needle)
{
    const char *p = strstr(from, needle);
    return (p != NULL && p < to) ? p : NULL;
}

/* Sound metadata for the duration cross-check, read through the real project
 * loader so the test exercises the same path the runtime uses. */
static int load_sound_meta(const char *project_dir, sound_meta *out, int cap)
{
    host_project project;
    char err[512] = {0};
    int n = 0;

    if (host_project_load(project_dir, &project, err, sizeof err) != 0) {
        fprintf(stderr, "  %s: %s\n", project_dir, err);
        return -1;
    }
    for (int t = 0; t < project.target_count && n < cap; t++) {
        for (int s = 0; s < project.targets[t].sound_count && n < cap; s++) {
            const host_sound *hs = &project.targets[t].sounds[s];
            if (hs->rate <= 0.0 || hs->sample_count <= 0)
                continue;
            snprintf(out[n].asset, sizeof(out[n].asset), "%s", hs->asset);
            out[n].rate = (int)hs->rate;
            out[n].samples = hs->sample_count;
            n++;
        }
    }
    host_project_free(&project);
    return n;
}

static decoded_asset *find_asset(dir_result *r, const char *name)
{
    int i;
    const char *base = strrchr(name, '/');

    for (i = 0; i < r->count; i++) {
        if (strcmp(r->items[i].name, name) == 0) {
            return &r->items[i];
        }
    }
    if (base != NULL) {
        base++;
        for (i = 0; i < r->count; i++) {
            const char *item_base = strrchr(r->items[i].name, '/');
            item_base = item_base != NULL ? item_base + 1 : r->items[i].name;
            if (strcmp(item_base, base) == 0) {
                return &r->items[i];
            }
        }
    }
    return NULL;
}

/* ---------------------------------------------------------- analysis */

static void analyze(const int16_t *pcm, size_t samples, double *out_rms, int *out_peak, int *out_clipped)
{
    double sum = 0.0;
    int peak = 0;
    int clipped = 0;
    size_t i;

    for (i = 0; i < samples; i++) {
        int v = pcm[i];
        double d = (double)v;

        sum += d * d;
        if (v < 0) {
            v = -v;
        }
        if (v > peak) {
            peak = v;
        }
        if (v >= 32767) {
            clipped++;
        }
    }
    *out_rms = samples > 0 ? sqrt(sum / (double)samples) : 0.0;
    *out_peak = peak;
    *out_clipped = clipped;
}

static int all_zero(const int16_t *pcm, size_t samples)
{
    size_t i;

    for (i = 0; i < samples; i++) {
        if (pcm[i] != 0) {
            return 0;
        }
    }
    return 1;
}

/* ------------------------------------------------------- asset directory */

static void check_durations(dir_result *r)
{
    char parent[800];
    char lua[800];
    int i;
    int matched = 0;
    int within = 0;
    int over = 0;
    int unique = 0;
    int worst_idx[5];
    double worst_err[5];
    int worst_n = 0;

    printf("\n-- duration cross-check (%s, project)\n", r->label);
    parent_dir(r->dir, parent, sizeof(parent));
    r->meta_count = load_sound_meta(parent, r->meta, MAX_META);
    if (r->meta_count <= 0) {
        check(0, "no sound metadata in %s\n", parent);
        return;
    }
    for (i = 0; i < 5; i++) {
        worst_idx[i] = -1;
        worst_err[i] = -1.0;
    }

    for (i = 0; i < r->meta_count; i++) {
        sound_meta *m = &r->meta[i];
        decoded_asset *item = find_asset(r, m->asset);
        double meta_seconds;
        double err;
        int j;
        int dup = 0;

        for (j = 0; j < i; j++) {
            if (strcmp(r->meta[j].asset, m->asset) == 0) {
                dup = 1;
                break;
            }
        }
        if (!dup) {
            unique++;
        }
        if (item == NULL) {
            printf("  missing asset: %s\n", m->asset);
            continue;
        }
        matched++;
        meta_seconds = (double)m->samples / (double)m->rate;
        err = fabs(item->seconds - meta_seconds);
        if (err <= 0.05) {
            within++;
        } else {
            over++;
            if (over <= 10) {
                printf("  over 0.05s: %-44s decoded=%.4f meta=%.4f err=%.4f\n",
                       m->asset, item->seconds, meta_seconds, err);
            }
        }
        for (j = 0; j < worst_n; j++) {
            if (err > worst_err[j]) {
                int k;
                for (k = (worst_n < 5 ? worst_n : 4); k > j; k--) {
                    worst_idx[k] = worst_idx[k - 1];
                    worst_err[k] = worst_err[k - 1];
                }
                worst_idx[j] = i;
                worst_err[j] = err;
                break;
            }
        }
        if (j == worst_n && worst_n < 5) {
            worst_idx[worst_n] = i;
            worst_err[worst_n] = err;
            worst_n++;
        }
    }

    printf("  entries=%d unique=%d matched=%d within_0.05s=%d (%.1f%%) over=%d\n",
           r->meta_count, unique, matched, within,
           r->meta_count > 0 ? 100.0 * (double)within / (double)r->meta_count : 0.0, over);
    for (i = 0; i < worst_n; i++) {
        decoded_asset *item = find_asset(r, r->meta[worst_idx[i]].asset);
        double meta_seconds = (double)r->meta[worst_idx[i]].samples / (double)r->meta[worst_idx[i]].rate;
        printf("  worst %d: %-44s err=%.4fs decoded=%.4fs meta=%.4fs\n",
               i + 1, r->meta[worst_idx[i]].asset, worst_err[i],
               item != NULL ? item->seconds : 0.0, meta_seconds);
    }
    check(matched == r->meta_count, "matched %d/%d metadata entries to decoded assets", matched, r->meta_count);
    check(within * 100 >= r->meta_count * 90, "durations within 0.05s: %d/%d (%.1f%%, need 90%%)",
          within, r->meta_count,
          r->meta_count > 0 ? 100.0 * (double)within / (double)r->meta_count : 0.0);
}

static int run_assets_dir(const char *dir, const char *label, int keep_clips, dir_result *r)
{
    asset_file files[MAX_ASSETS];
    int nfiles = 0;
    int nwav;
    int nmp3;
    int i;
    double total_seconds = 0.0;

    memset(r, 0, sizeof(*r));
    copy_str(r->dir, sizeof(r->dir), dir);
    snprintf(r->label, sizeof(r->label), "%s", label);

    printf("\n== assets dir (%s): %s\n", label, dir);
    nwav = scan_dir(dir, ".wav", files + nfiles, MAX_ASSETS - nfiles);
    if (nwav < 0) {
        check(0, "cannot open %s", dir);
        return 0;
    }
    nfiles += nwav;
    nmp3 = scan_dir(dir, ".mp3", files + nfiles, MAX_ASSETS - nfiles);
    if (nmp3 > 0) {
        nfiles += nmp3;
    }
    qsort(files, (size_t)nfiles, sizeof(files[0]), name_cmp);
    printf("  %d wav + %d mp3 = %d files\n", nwav, nmp3 > 0 ? nmp3 : 0, nfiles);

    for (i = 0; i < nfiles; i++) {
        char path[900];
        size_t len = 0;
        unsigned char *data;
        host_clip *clip;
        char err[256];
        decoded_asset *item = &r->items[r->count];

        path_join(path, sizeof(path), dir, files[i].name);
        data = read_file(path, &len);
        if (data == NULL) {
            printf("  FAIL %-40s read error\n", files[i].name);
            r->decode_errors++;
            continue;
        }
        err[0] = '\0';
        clip = host_clip_decode(data, len, files[i].name, err, sizeof(err));
        free(data);
        if (clip == NULL) {
            printf("  FAIL %-40s %s\n", files[i].name, err);
            r->decode_errors++;
            continue;
        }

        copy_str(item->name, sizeof(item->name), files[i].name);
        item->bytes = files[i].bytes;
        item->frames = (size_t)llround(host_clip_duration(clip) * (double)host_clip_rate(clip));
        item->seconds = host_clip_duration(clip);
        item->rate = host_clip_rate(clip);
        item->peak = host_clip_peak_sample(clip);
        item->clip = keep_clips ? clip : NULL;
        r->count++;
        total_seconds += item->seconds;
        printf("  ok   %-40s bytes=%8llu sec=%8.4f rate=%5d peak=%5d\n",
               files[i].name, item->bytes, item->seconds, item->rate, item->peak);
        if (!keep_clips) {
            host_clip_free(clip);
        }
    }
    printf("  decoded=%d errors=%d total_audio=%.3fs\n", r->count, r->decode_errors, total_seconds);
    check(r->decode_errors == 0, "decoded %d assets, %d errors", r->count, r->decode_errors);

    check_durations(r);
    return 1;
}

/* Store the per-clip RMS so the mixer test can pick audible, non-clipping
 * voices. The clip is kept alive for the mixer tests. */
static void compute_clip_rms(dir_result *r)
{
    int i;

    for (i = 0; i < r->count; i++) {
        decoded_asset *item = &r->items[i];
        int16_t *pcm;
        host_audio *mixer;

        if (item->clip == NULL || item->frames == 0) {
            continue;
        }
        pcm = malloc(item->frames * 2 * sizeof(*pcm));
        mixer = host_audio_create(0, NULL, 0);
        if (pcm == NULL || mixer == NULL) {
            free(pcm);
            host_audio_destroy(mixer);
            continue;
        }
        host_audio_play(mixer, item->clip, 100.0, 0);
        host_audio_mix(mixer, pcm, item->frames);
        {
            double rms;
            int peak;
            int clipped;
            analyze(pcm, item->frames * 2, &rms, &peak, &clipped);
            item->rms = rms;
        }
        host_audio_destroy(mixer);
        free(pcm);
    }
}

/* ------------------------------------------------------------- mixer */

static host_audio *new_mixer(void)
{
    char err[256];
    host_audio *audio = host_audio_create(0, err, sizeof(err));

    if (audio == NULL) {
        check(0, "host_audio_create(0) failed: %s", err);
    }
    return audio;
}

static void test_mixer(dir_result *r)
{
    int ia = -1;
    int ib = -1;
    int ic = -1;
    double best = -1.0;
    int i;
    int j;
    int k;
    host_audio *mixer;
    size_t frames = (size_t)(2.0 * TEST_RATE + 0.5);
    int16_t *pcm;
    size_t off;
    double rms;
    int peak;
    int clipped;
    char out_path[900];
    const char *home;

    printf("\n-- three-voice headless mix (volumes 100/50/25, 2.0 s)\n");
    for (i = 0; i < r->count; i++) {
        if (r->items[i].peak <= 0 || r->items[i].rms == 0.0 || r->items[i].seconds < 2.0) {
            continue;
        }
        for (j = 0; j < r->count; j++) {
            if (j == i || r->items[j].peak <= 0 || r->items[j].seconds < 2.0) {
                continue;
            }
            for (k = 0; k < r->count; k++) {
                double peak_sum;
                double score;

                if (k == i || k == j || r->items[k].peak <= 0 || r->items[k].seconds < 2.0) {
                    continue;
                }
                peak_sum = (double)r->items[i].peak + 0.5 * (double)r->items[j].peak +
                           0.25 * (double)r->items[k].peak;
                if (peak_sum > 30000.0) {
                    continue;
                }
                score = r->items[i].rms + 0.5 * r->items[j].rms + 0.25 * r->items[k].rms;
                if (score > best) {
                    best = score;
                    ia = i;
                    ib = j;
                    ic = k;
                }
            }
        }
    }
    if (ia < 0) {
        check(0, "no non-clipping three-voice combination found");
        return;
    }
    printf("  voice1 vol=100 %-36s peak=%5d\n", r->items[ia].name, r->items[ia].peak);
    printf("  voice2 vol= 50 %-36s peak=%5d\n", r->items[ib].name, r->items[ib].peak);
    printf("  voice3 vol= 25 %-36s peak=%5d\n", r->items[ic].name, r->items[ic].peak);
    printf("  predicted peak sum=%.0f (limit 32767)\n",
           (double)r->items[ia].peak + 0.5 * (double)r->items[ib].peak + 0.25 * (double)r->items[ic].peak);

    mixer = new_mixer();
    if (mixer == NULL) {
        return;
    }
    check(host_audio_play(mixer, r->items[ia].clip, 100.0, -1) > 0 &&
              host_audio_play(mixer, r->items[ib].clip, 50.0, -1) > 0 &&
              host_audio_play(mixer, r->items[ic].clip, 25.0, -1) > 0,
          "started three looping voices");
    check(host_audio_voice_count(mixer) == 3, "voice_count=%d before mixing", host_audio_voice_count(mixer));

    pcm = malloc(frames * 2 * sizeof(*pcm));
    if (pcm == NULL) {
        check(0, "out of memory for 2.0 s mix");
        host_audio_destroy(mixer);
        return;
    }
    for (off = 0; off < frames; off += 1024) {
        size_t n = frames - off;
        if (n > 1024) {
            n = 1024;
        }
        {
            size_t active = host_audio_mix(mixer, pcm + off * 2, n);
            if (active != n) {
                check(0, "voice ended at frame %llu (active=%llu of %llu)",
                      (unsigned long long)off, (unsigned long long)active,
                      (unsigned long long)n);
            }
        }
    }
    analyze(pcm, frames * 2, &rms, &peak, &clipped);
    printf("  mix: frames=%llu rms=%.1f peak=%d clipped_samples=%d\n",
           (unsigned long long)frames, rms, peak, clipped);
    check(rms > 100.0, "mix RMS %.1f > 100", rms);
    check(clipped == 0, "no sample at +/-32767 (peak=%d)", peak);
    check(peak < 32767, "mix peak %d below full scale", peak);

    home = getenv("HOME");
    if (home == NULL || home[0] == '\0') {
        home = getenv("USERPROFILE");
    }
    if (home != NULL && home[0] != '\0') {
        char base[800];
        char dir[900];

        resolve_path(home, base, sizeof(base));
        path_join(dir, sizeof(dir), base, ".capy/work/audiotest");
        mkdir_p(dir);
        path_join(out_path, sizeof(out_path), dir, "mix.wav");
        check(write_wav_s16(out_path, pcm, frames, TEST_RATE, 2) != 0 &&
                  file_size(out_path) == 44ull + (unsigned long long)frames * 4ull,
              "wrote %s (%llu bytes)", out_path, file_size(out_path));
        {
            size_t back_len = 0;
            unsigned char *back_data = read_file(out_path, &back_len);
            host_clip *back = back_data != NULL
                                  ? host_clip_decode(back_data, back_len, "mix.wav", NULL, 0)
                                  : NULL;

            check(back != NULL && host_clip_rate(back) == TEST_RATE &&
                      fabs(host_clip_duration(back) - 2.0) < 0.0001,
                  "mix.wav round-trips (%d Hz, %.4fs)", back != NULL ? host_clip_rate(back) : 0,
                  back != NULL ? host_clip_duration(back) : 0.0);
            host_clip_free(back);
            free(back_data);
        }
    } else {
        check(0, "no HOME/USERPROFILE for mix.wav");
    }
    free(pcm);
    host_audio_destroy(mixer);

    printf("\n-- single voice at volume 100\n");
    {
        size_t clip_frames = r->items[ia].frames;
        int16_t *one = malloc(clip_frames * 2 * sizeof(*one));

        if (one != NULL && clip_frames > 0) {
            double one_rms;
            int one_peak;
            int one_clipped;
            size_t got;
            double diff;

            mixer = new_mixer();
            host_audio_play(mixer, r->items[ia].clip, 100.0, 0);
            got = host_audio_mix(mixer, one, clip_frames);
            analyze(one, clip_frames * 2, &one_rms, &one_peak, &one_clipped);
            diff = fabs((double)one_peak - (double)r->items[ia].peak);
            printf("  clip peak=%d mixed peak=%d rms=%.1f active_frames=%llu/%llu\n",
                   r->items[ia].peak, one_peak, one_rms,
                   (unsigned long long)got, (unsigned long long)clip_frames);
            check(got == clip_frames, "whole clip rendered (%llu frames)", (unsigned long long)got);
            check(diff <= 0.10 * (double)r->items[ia].peak,
                  "mixed peak %d within 10%% of clip peak %d (diff=%.1f)",
                  one_peak, r->items[ia].peak, diff);
            host_audio_destroy(mixer);
        } else {
            check(0, "out of memory for single-voice mix");
        }
        free(one);
    }
}

static void test_mixer_retrigger(dir_result *r)
{
    int16_t buf[256 * 2];
    host_audio *mixer;
    host_clip *clip = r->count > 0 ? r->items[0].clip : NULL;

    if (clip == NULL) {
        check(0, "no clip for retrigger rules");
        return;
    }
    printf("\n-- keyed retrigger: one voice per key\n");

    mixer = new_mixer();
    if (mixer == NULL) {
        return;
    }
    check(host_audio_play_keyed(mixer, clip, 100.0, 1, "3:bgmusic") > 0 &&
              host_audio_voice_count(mixer) == 1,
          "keyed voice started");
    host_audio_mix(mixer, buf, 256);
    check(host_audio_play_keyed(mixer, clip, 50.0, 1, "3:bgmusic") > 0 &&
              host_audio_voice_count(mixer) == 1,
          "retrigger of a live key restarts instead of stacking");
    host_audio_mix(mixer, buf, 256);
    check(host_audio_play_keyed(mixer, clip, 100.0, 1, "7:blip") > 0 &&
              host_audio_voice_count(mixer) == 2,
          "different key starts a second voice");
    host_audio_stop_all(mixer);
    check(host_audio_voice_count(mixer) == 0, "stop_all cleared all keyed voices");
    host_audio_destroy(mixer);
}

static void test_mixer_rules(dir_result *r)
{
    int16_t buf[1024 * 2];
    host_audio *mixer;
    host_clip *clip = r->count > 0 ? r->items[0].clip : NULL;

    if (clip == NULL) {
        check(0, "no clip for mixer rules");
        return;
    }
    printf("\n-- mixer rules\n");

    mixer = new_mixer();
    if (mixer == NULL) {
        return;
    }
    check(host_audio_mix(mixer, buf, 1024) == 0 && all_zero(buf, 2048),
          "silent mixer returns 0 active frames and writes zeros");

    check(host_audio_play(mixer, clip, 100.0, 0) > 0 && host_audio_voice_count(mixer) == 1,
          "voice started");
    check(host_audio_mix(mixer, buf, 256) == 256, "active voice covers 256 frames");
    host_audio_stop_all(mixer);
    check(host_audio_voice_count(mixer) == 0, "stop_all cleared the voice list");
    check(host_audio_mix(mixer, buf, 1024) == 0 && all_zero(buf, 2048),
          "stop_all silenced output within one 1024-frame buffer");

    {
        /* A loops count is a play count under the current semantics:
         * loops=1 plays once and stops, loops=3 plays three passes,
         * loops=-1 loops forever. */
        double dur = host_clip_duration(clip);
        size_t one_pass = (size_t)(dur * (double)TEST_RATE) + 1024;
        size_t two_pass = (size_t)(dur * (double)TEST_RATE * 2.0);
        size_t three_pass = (size_t)(dur * (double)TEST_RATE * 3.0) + 4096;
        size_t mixed = 0;
        int silenced_after_one = 0;
        int active_after_two = 0;

        check(host_audio_play(mixer, clip, 100.0, 1) > 0, "loops=1 voice started (duration %.3fs)", dur);
        while (mixed < one_pass) {
            size_t n = one_pass - mixed;
            if (n > 1024) {
                n = 1024;
            }
            size_t active = host_audio_mix(mixer, buf, n);
            mixed += n;
            if (mixed >= one_pass - 1024 && active == 0) {
                silenced_after_one = 1;
            }
        }
        check(host_audio_voice_count(mixer) == 0,
              "loops=1 voice ended after its count");

        check(host_audio_play(mixer, clip, 100.0, 3) > 0, "loops=3 voice started");
        mixed = 0;
        while (mixed < three_pass) {
            size_t n = three_pass - mixed;
            if (n > 1024) {
                n = 1024;
            }
            size_t active = host_audio_mix(mixer, buf, n);
            mixed += n;
            if (mixed >= two_pass && mixed < three_pass && active > 0) {
                active_after_two = 1;
            }
            if (mixed >= three_pass - 1024 && active == 0) {
                active_after_two = active_after_two && 1;
            }
        }
        check(active_after_two && host_audio_voice_count(mixer) == 0,
              "loops=3 voice played its count and stopped (active_after_two=%d, voices=%d)",
              active_after_two, host_audio_voice_count(mixer));
    }

    host_audio_stop_all(mixer);
    {
        size_t clip_frames = r->items[0].frames;
        size_t off = 0;
        size_t active = 0;
        int silent_tail = 1;
        int chunk;

        check(host_audio_play(mixer, clip, 100.0, 0) > 0, "one-shot voice started");
        for (off = 0; off < clip_frames; off += 1024) {
            size_t n = clip_frames - off;
            if (n > 1024) {
                n = 1024;
            }
            host_audio_mix(mixer, buf, n);
        }
        for (chunk = 0; chunk < 4; chunk++) {
            active = host_audio_mix(mixer, buf, 1024);
            if (active != 0) {
                silent_tail = 0;
            }
            if (!all_zero(buf, 2048)) {
                silent_tail = 0;
            }
        }
        check(active == 0 && silent_tail && host_audio_voice_count(mixer) == 0,
              "one-shot voice stopped by itself after %llu frames", (unsigned long long)clip_frames);
    }

    {
        int id1 = host_audio_play(mixer, clip, 100.0, 1);
        int id2 = host_audio_play(mixer, clip, 100.0, 1);

        check(id1 > 0 && id2 > 0 && id1 != id2 && host_audio_voice_count(mixer) == 2,
              "two voices started with distinct ids (%d, %d)", id1, id2);
        host_audio_stop_voice(mixer, id1);
        check(host_audio_voice_count(mixer) == 1, "stop_voice removed one of two voices");
        host_audio_stop_voice(mixer, id2);
        check(host_audio_voice_count(mixer) == 0, "stop_voice removed the last voice");
    }

    check(host_audio_play(NULL, clip, 100.0, 0) == 0, "play(NULL) returns 0");
    check(host_audio_play(mixer, NULL, 100.0, 0) == 0, "play(clip=NULL) returns 0");
    check(host_audio_voice_count(NULL) == 0, "voice_count(NULL) returns 0");
    check(host_audio_mix(NULL, buf, 64) == 0, "mix(NULL) returns 0");
    check(host_audio_mix(mixer, NULL, 64) == 0, "mix(out=NULL) returns 0");
    host_audio_stop_all(NULL);
    host_audio_stop_voice(NULL, 1);
    host_audio_destroy(NULL);
    check(host_clip_duration(NULL) == 0.0 && host_clip_rate(NULL) == 0, "clip accessors accept NULL");
    host_clip_free(NULL);

    host_audio_destroy(mixer);
}

static void test_saturation(void)
{
    size_t len = 0;
    unsigned char *wav;
    host_clip *clip;
    char err[256];
    host_audio *mixer;
    int16_t *ref;
    int16_t *sat;
    size_t frames;
    size_t i;
    int saturated = 0;
    int mismatches = 0;

    printf("\n-- saturating sum (two voices at volume 100)\n");
    wav = make_wav(1, 1, 8000, 16, 8000, 200.0, 30000, 30000, &len);
    err[0] = '\0';
    clip = wav != NULL ? host_clip_decode(wav, len, "sat.wav", err, sizeof(err)) : NULL;
    free(wav);
    if (clip == NULL) {
        check(0, "saturation clip did not decode: %s", err);
        return;
    }
    frames = (size_t)llround(host_clip_duration(clip) * (double)TEST_RATE);
    ref = malloc(frames * 2 * sizeof(*ref));
    sat = malloc(frames * 2 * sizeof(*sat));
    if (ref == NULL || sat == NULL) {
        check(0, "out of memory for saturation test");
        free(ref);
        free(sat);
        host_clip_free(clip);
        return;
    }

    mixer = new_mixer();
    host_audio_play(mixer, clip, 100.0, 0);
    host_audio_mix(mixer, ref, frames);
    host_audio_destroy(mixer);

    mixer = new_mixer();
    host_audio_play(mixer, clip, 100.0, 0);
    host_audio_play(mixer, clip, 100.0, 0);
    host_audio_mix(mixer, sat, frames);
    host_audio_destroy(mixer);
    host_clip_free(clip);

    for (i = 0; i < frames * 2; i++) {
        long expected = 2L * (long)ref[i];
        if (expected > 32767) {
            expected = 32767;
            saturated++;
        } else if (expected < -32768) {
            expected = -32768;
            saturated++;
        }
        if ((long)sat[i] != expected) {
            mismatches++;
            if (mismatches <= 3) {
                printf("  mismatch at %llu: ref=%d sat=%d expected=%ld\n",
                       (unsigned long long)i, ref[i], sat[i], expected);
            }
        }
    }
    printf("  samples=%llu saturated=%d mismatches=%d\n",
           (unsigned long long)(frames * 2), saturated, mismatches);
    check(saturated > 0, "sum actually exceeded full scale (%d samples)", saturated);
    check(mismatches == 0, "saturated output matches clamp(2x single voice), no wrap");
    free(ref);
    free(sat);
}

#if defined(_WIN32)
typedef struct stress_ctx {
    host_audio *audio;
    host_clip *clip;
    LONG stop;
} stress_ctx;

static DWORD WINAPI stress_worker(LPVOID param)
{
    stress_ctx *ctx = (stress_ctx *)param;

    while (InterlockedCompareExchange(&ctx->stop, 0, 0) == 0) {
        int id = host_audio_play(ctx->audio, ctx->clip, 75.0, 0);

        (void)host_audio_voice_count(ctx->audio);
        if (id > 0) {
            host_audio_stop_voice(ctx->audio, id);
        }
        host_audio_play(ctx->audio, ctx->clip, 40.0, 1);
        host_audio_stop_all(ctx->audio);
        SwitchToThread();
    }
    return 0;
}

static void test_thread_stress(dir_result *r)
{
    host_audio *mixer;
    host_clip *clip = r->count > 0 ? r->items[0].clip : NULL;
    stress_ctx ctx;
    HANDLE workers[2];
    int16_t buf[1024 * 2];
    int i;
    int mixed = 0;

    printf("\n-- concurrent play/stop while mixing (2 threads)\n");
    if (clip == NULL) {
        check(0, "no clip for thread stress");
        return;
    }
    mixer = new_mixer();
    if (mixer == NULL) {
        return;
    }
    memset(&ctx, 0, sizeof(ctx));
    ctx.audio = mixer;
    ctx.clip = clip;
    for (i = 0; i < 2; i++) {
        workers[i] = CreateThread(NULL, 0, stress_worker, &ctx, 0, NULL);
    }
    for (i = 0; i < 600; i++) {
        host_audio_mix(mixer, buf, 1024);
        mixed++;
    }
    InterlockedExchange(&ctx.stop, 1);
    for (i = 0; i < 2; i++) {
        if (workers[i] != NULL) {
            WaitForSingleObject(workers[i], 5000);
            CloseHandle(workers[i]);
        }
    }
    host_audio_stop_all(mixer);
    check(host_audio_mix(mixer, buf, 1024) == 0 && all_zero(buf, 2048),
          "mixer silent after %d chunks of concurrent play/stop", mixed);
    check(host_audio_play(mixer, clip, 100.0, 0) > 0 && host_audio_mix(mixer, buf, 1024) == 1024,
          "mixer still plays after the stress run");
    host_audio_destroy(mixer);
}
#endif

/* ------------------------------------------------------------ decoding */

static void test_synthetic_formats(void)
{
    struct {
        int tag;
        int channels;
        int rate;
        int bits;
        const char *label;
    } cases[] = {
        {1, 1, 8000, 8, "pcm8 mono 8kHz"},
        {1, 2, 32000, 16, "pcm16 stereo 32kHz"},
        {1, 1, 48000, 24, "pcm24 mono 48kHz"},
        {1, 2, 22050, 32, "pcm32 stereo 22.05kHz"},
        {3, 1, 44100, 32, "float32 mono 44.1kHz"},
        {1, 2, 44100, 16, "pcm16 stereo 44.1kHz"},
    };
    size_t c;

    printf("\n-- synthetic WAV format coverage\n");
    for (c = 0; c < sizeof(cases) / sizeof(cases[0]); c++) {
        size_t frames = (size_t)cases[c].rate / 4;
        size_t len = 0;
        unsigned char *wav = make_wav(cases[c].tag, cases[c].channels, cases[c].rate, cases[c].bits,
                                      frames, 1000.0, 12000, 6000, &len);
        host_clip *clip;
        char err[256];

        if (wav == NULL) {
            check(0, "%s: cannot build WAV", cases[c].label);
            continue;
        }
        err[0] = '\0';
        clip = host_clip_decode(wav, len, cases[c].label, err, sizeof(err));
        free(wav);
        if (clip == NULL) {
            check(0, "%s: decode failed: %s", cases[c].label, err);
            continue;
        }
        {
            double want = (double)frames / (double)cases[c].rate;
            int peak = host_clip_peak_sample(clip);
            int tol = (cases[c].bits == 8 && cases[c].tag != 3) ? 300 : 60;

            check(host_clip_rate(clip) == TEST_RATE, "%s: rate=%d", cases[c].label, host_clip_rate(clip));
            check(fabs(host_clip_duration(clip) - want) < 0.002,
                  "%s: duration %.4fs (want %.4fs)", cases[c].label, host_clip_duration(clip), want);
            check(abs(peak - 12000) <= tol, "%s: peak=%d (want 12000)", cases[c].label, peak);
        }
        host_clip_free(clip);
    }

    printf("\n-- WAVE_FORMAT_EXTENSIBLE (Windows-style fmt chunk)\n");
    {
        size_t len = 0;
        size_t elen = 0;
        unsigned char *plain = make_wav(1, 2, 44100, 16, 4410, 1000.0, 12000, 6000, &len);
        unsigned char *ext = plain != NULL ? make_extensible(plain, len, &elen) : NULL;
        host_clip *clip;
        char err[256];

        free(plain);
        err[0] = '\0';
        clip = ext != NULL ? host_clip_decode(ext, elen, "extensible.wav", err, sizeof(err)) : NULL;
        free(ext);
        if (clip == NULL) {
            check(0, "extensible WAV rejected: %s", err);
        } else {
            check(host_clip_rate(clip) == TEST_RATE &&
                      fabs(host_clip_duration(clip) - 0.1) < 0.002 &&
                      abs(host_clip_peak_sample(clip) - 12000) <= 60,
                  "extensible 16-bit stereo decodes (%.4fs, peak=%d)",
                  host_clip_duration(clip), host_clip_peak_sample(clip));
            host_clip_free(clip);
        }
    }

    printf("\n-- WAV channel mapping (stereo, right channel silent)\n");
    {
        size_t len = 0;
        unsigned char *wav = make_wav(1, 2, 44100, 16, 11025, 1000.0, 12000, 0, &len);
        host_clip *clip = wav != NULL ? host_clip_decode(wav, len, "stereo-map.wav", NULL, 0) : NULL;
        free(wav);
        if (clip == NULL) {
            check(0, "stereo mapping clip did not decode");
        } else {
            /* No public sample accessor: mix the whole clip and check that
             * every right-channel sample is silent. */
            size_t frames = (size_t)llround(host_clip_duration(clip) * (double)TEST_RATE);
            int16_t *pcm = malloc(frames * 2 * sizeof(*pcm));
            host_audio *mixer = new_mixer();
            int right_ok = 1;
            size_t i;

            if (pcm != NULL && mixer != NULL) {
                host_audio_play(mixer, clip, 100.0, 0);
                host_audio_mix(mixer, pcm, frames);
                for (i = 0; i < frames; i++) {
                    if (pcm[i * 2 + 1] != 0) {
                        right_ok = 0;
                        break;
                    }
                }
                check(right_ok, "right channel stays silent over %llu frames",
                      (unsigned long long)frames);
            }
            host_audio_destroy(mixer);
            free(pcm);
            host_clip_free(clip);
        }
    }
}

static void test_malformed(void)
{
    unsigned char garbage[1000];
    unsigned char *wav;
    size_t len = 0;
    char err[256];

    printf("\n-- malformed inputs\n");
    memset(garbage, 0x55, sizeof(garbage));
    err[0] = '\0';
    check(host_clip_decode(garbage, sizeof(garbage), "garbage.mp3", err, sizeof(err)) == NULL &&
              err[0] != '\0',
          "garbage rejected: %s", err);

    check(host_clip_decode("RIFF", 4, "tiny.wav", err, sizeof(err)) == NULL && err[0] != '\0',
          "4-byte input rejected: %s", err);

    wav = make_wav(1, 2, 44100, 16, 4410, 440.0, 8000, 8000, &len);
    if (wav != NULL) {
        host_clip *clip;

        err[0] = '\0';
        clip = host_clip_decode(wav, 30, "truncated.wav", err, sizeof(err));
        check(clip == NULL && err[0] != '\0', "truncated WAV rejected: %s", err);
        host_clip_free(clip);
        free(wav);
    }

    wav = make_wav(6, 2, 44100, 16, 4410, 440.0, 8000, 8000, &len);
    if (wav != NULL) {
        host_clip *clip;

        err[0] = '\0';
        clip = host_clip_decode(wav, len, "alaw.wav", err, sizeof(err));
        check(clip == NULL && err[0] != '\0', "unsupported fmt tag rejected: %s", err);
        host_clip_free(clip);
        free(wav);
    }

    wav = make_wav(1, 2, 44100, 16, 4410, 440.0, 8000, 8000, &len);
    if (wav != NULL) {
        host_clip *clip;

        /* zero the channel count in the fmt chunk (offset 22) */
        wav[22] = 0;
        wav[23] = 0;
        err[0] = '\0';
        clip = host_clip_decode(wav, len, "zeroch.wav", err, sizeof(err));
        check(clip == NULL && err[0] != '\0', "zero channel count rejected: %s", err);
        host_clip_free(clip);
        free(wav);
    }
}

static void test_decode_timing(const char *dir, const dir_result *r)
{
    double total = 0.0;
    double wav_total = 0.0;
    double mp3_total = 0.0;
    double audio_seconds = 0.0;
    double slowest = 0.0;
    char slowest_name[160];
    int wav_n = 0;
    int mp3_n = 0;
    int failures = 0;
    int i;

    printf("\n-- decode timing (%s, %d sound entries)\n", r->label, r->meta_count);
    slowest_name[0] = '\0';
    for (i = 0; i < r->meta_count; i++) {
        char path[900];
        size_t len = 0;
        unsigned char *data;
        host_clip *clip;
        char err[256];
        double t0;
        double dt;
        int is_mp3 = strstr(r->meta[i].asset, ".mp3") != NULL;

        path_join(path, sizeof(path), dir, r->meta[i].asset);
        data = read_file(path, &len);
        if (data == NULL) {
            failures++;
            continue;
        }
        err[0] = '\0';
        t0 = now_seconds();
        clip = host_clip_decode(data, len, r->meta[i].asset, err, sizeof(err));
        dt = now_seconds() - t0;
        free(data);
        if (clip == NULL) {
            printf("  decode failed: %s: %s\n", r->meta[i].asset, err);
            failures++;
            continue;
        }
        total += dt;
        if (is_mp3) {
            mp3_total += dt;
            mp3_n++;
        } else {
            wav_total += dt;
            wav_n++;
        }
        audio_seconds += host_clip_duration(clip);
        if (dt > slowest) {
            slowest = dt;
            snprintf(slowest_name, sizeof(slowest_name), "%s", r->meta[i].asset);
        }
        host_clip_free(clip);
    }
    printf("  decoded=%d failures=%d total=%.2f ms avg=%.2f ms\n",
           wav_n + mp3_n, failures, total * 1000.0,
           (wav_n + mp3_n) > 0 ? total * 1000.0 / (double)(wav_n + mp3_n) : 0.0);
    printf("  wav: n=%d total=%.2f ms avg=%.2f ms\n", wav_n, wav_total * 1000.0,
           wav_n > 0 ? wav_total * 1000.0 / (double)wav_n : 0.0);
    printf("  mp3: n=%d total=%.2f ms avg=%.2f ms\n", mp3_n, mp3_total * 1000.0,
           mp3_n > 0 ? mp3_total * 1000.0 / (double)mp3_n : 0.0);
    printf("  audio=%.1f s, wall=%.2f ms, speed=%.0fx realtime, slowest=%s %.2f ms\n",
           audio_seconds, total * 1000.0, total > 0.0 ? audio_seconds / total : 0.0,
           slowest_name, slowest * 1000.0);
    check(failures == 0, "timed %d decodes, %d failures", wav_n + mp3_n, failures);
}

static void test_device(void)
{
    size_t len = 0;
    unsigned char *wav;
    host_clip *clip;
    host_audio *audio;
    char err[256];
    int id;
    int active;

    printf("\n-- WinMM device (--device)\n");
    wav = make_wav(1, 2, TEST_RATE, 16, (size_t)(0.3 * TEST_RATE), 440.0, 6000, 6000, &len);
    if (wav == NULL) {
        check(0, "cannot build tone");
        return;
    }
    clip = host_clip_decode(wav, len, "tone.wav", err, sizeof(err));
    free(wav);
    if (clip == NULL) {
        check(0, "tone decode failed: %s", err);
        return;
    }
    err[0] = '\0';
    audio = host_audio_create(1, err, sizeof(err));
    if (audio == NULL) {
        printf("  device: UNAVAILABLE (%s)\n", err);
        printf("  device status: no waveOut device opened; not counted as a failure\n");
        host_clip_free(clip);
        return;
    }
    printf("  device: opened waveOut at %d Hz / 16-bit / 2 channels\n", TEST_RATE);
    id = host_audio_play(audio, clip, 60.0, 0);
    check(id > 0, "tone voice started (id=%d)", id);
    host_audio_tick(audio, 0.15);
    active = host_audio_voice_count(audio);
    printf("  device: voice active after 150 ms: %s\n", active > 0 ? "yes" : "no");
    host_audio_tick(audio, 0.30);
    printf("  device: 300 ms voice auto-stopped after 450 ms: %s (device thread mixed %s)\n",
           host_audio_voice_count(audio) == 0 ? "yes" : "no",
           host_audio_voice_count(audio) == 0 ? "past the clip end" : "not yet");
    host_audio_stop_all(audio);
    host_audio_destroy(audio);
    host_clip_free(clip);
    printf("  device status: opened, played a 300 ms 440 Hz tone through waveOut\n");
}

/* ---------------------------------------------------------------- main */

static void usage(const char *argv0)
{
    printf("usage: %s [--device] [--dir ASSETS_DIR]...\n", argv0);
    printf("  --device   also open a WinMM waveOut device and play a 300 ms tone\n");
    printf("  --dir DIR  asset directory to check (repeatable);\n");
    printf("             defaults to %%TEMP%%/out_mast3/assets and %%TEMP%%/out_2048/assets\n");
}

int main(int argc, char **argv)
{
    char dirs[4][800];
    int ndirs = 0;
    int want_device = 0;
    int i;
    static dir_result results[4];
    const char *temp;

    for (i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--device") == 0) {
            want_device = 1;
        } else if (strcmp(argv[i], "--dir") == 0 && i + 1 < argc) {
            if (ndirs < 4) {
                resolve_path(argv[++i], dirs[ndirs], sizeof(dirs[0]));
                ndirs++;
            }
        } else if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
            usage(argv[0]);
            return 0;
        } else {
            printf("unknown argument: %s\n", argv[i]);
            usage(argv[0]);
            return 2;
        }
    }
    if (ndirs == 0) {
        temp = getenv("TEMP");
        if (temp == NULL || temp[0] == '\0') {
            temp = getenv("TMP");
        }
        if (temp == NULL || temp[0] == '\0') {
            temp = "C:/Windows/Temp";
        }
        {
            char path[800];
            snprintf(path, sizeof(path), "%s/out_mast3/assets", temp);
            resolve_path(path, dirs[ndirs], sizeof(dirs[0]));
            ndirs++;
            snprintf(path, sizeof(path), "%s/out_2048/assets", temp);
            resolve_path(path, dirs[ndirs], sizeof(dirs[0]));
            ndirs++;
        }
    }

    printf("test_audio: %d asset dir(s)%s\n", ndirs, want_device ? ", device self-test" : "");
    for (i = 0; i < ndirs && i < 4; i++) {
        printf("  dir[%d] = %s\n", i, dirs[i]);
    }

    test_synthetic_formats();
    test_malformed();

    for (i = 0; i < ndirs && i < 4; i++) {
        const char *label = (i == 0) ? "mast3" : (i == 1 ? "2048" : "extra");
        if (!run_assets_dir(dirs[i], label, i == 0, &results[i])) {
            g_failures++;
        }
    }

    if (ndirs > 0 && results[0].count > 0) {
        compute_clip_rms(&results[0]);
        test_mixer(&results[0]);
        test_mixer_rules(&results[0]);
        test_mixer_retrigger(&results[0]);
        test_saturation();
#if defined(_WIN32)
        test_thread_stress(&results[0]);
#endif
        test_decode_timing(results[0].dir, &results[0]);
    }

    if (want_device) {
        test_device();
    }

    printf("\n%d checks, %d failed\n", g_checks, g_failures);
    printf("%s\n", g_failures == 0 ? "PASS" : "FAIL");
    return g_failures == 0 ? 0 : 1;
}
