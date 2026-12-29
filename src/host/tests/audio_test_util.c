#include "audio_test_util.h"

#include <ctype.h>
#include <math.h>
#include <stdarg.h>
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
#include <time.h>
#include <unistd.h>
#endif

int g_checks;
int g_failures;

void check(int cond, const char *fmt, ...)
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

double now_seconds(void)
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

void copy_str(char *dst, size_t cap, const char *src)
{
    size_t n = strlen(src);

    if (n >= cap) {
        n = cap - 1;
    }
    memcpy(dst, src, n);
    dst[n] = '\0';
}

void path_join(char *out, size_t cap, const char *a, const char *b)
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

void resolve_path(const char *in, char *out, size_t cap)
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

void mkdir_p(const char *path)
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

unsigned char *read_file(const char *path, size_t *out_len)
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

unsigned long long file_size(const char *path)
{
    struct stat st;

    if (stat(path, &st) != 0) {
        return 0;
    }
    return (unsigned long long)st.st_size;
}

void parent_dir(const char *path, char *out, size_t cap)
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

int write_wav_s16(const char *path, const int16_t *pcm, size_t frames, int rate, int channels)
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

unsigned char *make_wav(int tag, int channels, int rate, int bits, size_t frames,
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
unsigned char *make_extensible(const unsigned char *src, size_t len, size_t *out_len)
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

int scan_dir(const char *dir, const char *ext, asset_file *out, int cap)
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

int scan_dir(const char *dir, const char *ext, asset_file *out, int cap)
{
    int count = 0;
    scan_dir_recursive(dir, "", ext, out, cap, &count);
    return count > 0 ? count : -1;
}
#endif

int name_cmp(const void *a, const void *b)
{
    return strcmp(((const asset_file *)a)->name, ((const asset_file *)b)->name);
}

/* ---------------------------------------------------------- metadata */

/* Sound metadata for the duration cross-check, read through the real project
 * loader so the test exercises the same path the runtime uses. */
int load_sound_meta(const char *project_dir, sound_meta *out, int cap)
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

decoded_asset *find_asset(dir_result *r, const char *name)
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

void analyze(const int16_t *pcm, size_t samples, double *out_rms, int *out_peak, int *out_clipped)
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

int all_zero(const int16_t *pcm, size_t samples)
{
    size_t i;

    for (i = 0; i < samples; i++) {
        if (pcm[i] != 0) {
            return 0;
        }
    }
    return 1;
}
