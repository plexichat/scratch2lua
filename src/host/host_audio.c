/*
 * WAV/MP3 decode, s16 stereo mixing and WinMM waveOut output.
 *
 * Every clip is decoded to 44.1 kHz stereo signed 16-bit, Scratch's mixing
 * rate. Resampling happens once at load time so the mixer is a plain sum of
 * int16 samples. The resampler is linear interpolation: the inputs are short
 * sound effects, the error at 44.1 kHz sits below what the 16-bit output can
 * represent, and it keeps decode O(n) with no filter state or tables.
 *
 * Clips are reference counted. A voice holds a reference for as long as it
 * plays, so host_clip_free() may be called while the clip is still audible;
 * the PCM is released when the last voice stops.
 */

#include "host_audio.h"

#include <limits.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MINIMP3_IMPLEMENTATION
#include "vendor/minimp3.h"
#include "vendor/minimp3_ex.h"

#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <mmsystem.h>
#endif

#define HOST_AUDIO_RATE 44100
#define HOST_AUDIO_CHANNELS 2

/* Mixing is done in 256-frame chunks so the scratch accumulator stays small
 * and a stop/play from another thread never waits for a whole buffer. */
#define HOST_MIX_CHUNK 256
#define HOST_MAX_ACC (HOST_MIX_CHUNK * HOST_AUDIO_CHANNELS)

/* Device ring: four ~23 ms buffers. */
#define HOST_DEVICE_BUFFERS 4
#define HOST_DEVICE_FRAMES 1024

#define WAVE_TAG_EXTENSIBLE 0xFFFE

struct host_clip {
    int rate;
    size_t frames;
    int16_t *pcm;
    int refs;
};

typedef struct host_voice {
    int id;
    int active;
    int loop_count;        /* plays remaining: -1 loops forever, 1 = once */
    double gain;
    size_t pos;
    host_clip *clip;
    char key[96];          /* one live voice per key: retrigger restarts */
} host_voice;

#if defined(_WIN32)
typedef struct host_device_buffer {
    WAVEHDR hdr;
    int16_t pcm[HOST_DEVICE_FRAMES * HOST_AUDIO_CHANNELS];
} host_device_buffer;
#endif

struct host_audio {
    int device;
    unsigned long long clock_frames;
    int next_id;
    host_voice *voices;
    size_t count;
    size_t capacity;

#if defined(_WIN32)
    CRITICAL_SECTION lock;
    HWAVEOUT waveout;
    HANDLE done_event;
    HANDLE quit_event;
    HANDLE thread;
    host_device_buffer *buffers;
#endif
};

/* Test hook for tests/test_audio.c; not part of the public interface. */
int host_clip_peak_sample(const host_clip *clip);

static void set_err(char *err, size_t errlen, const char *fmt, ...)
{
    va_list ap;

    if (err == NULL || errlen == 0) {
        return;
    }
    va_start(ap, fmt);
    vsnprintf(err, errlen, fmt, ap);
    va_end(ap);
}

static void clip_fail(char *err, size_t errlen, const char *label, const char *fmt, ...)
{
    va_list ap;
    size_t used;

    if (err == NULL || errlen == 0) {
        return;
    }
    snprintf(err, errlen, "%s: ", label != NULL ? label : "audio");
    used = strlen(err);
    if (used + 1 < errlen) {
        va_start(ap, fmt);
        vsnprintf(err + used, errlen - used, fmt, ap);
        va_end(ap);
    }
}

static uint16_t rd16(const uint8_t *p)
{
    return (uint16_t)(p[0] | (p[1] << 8));
}

static uint32_t rd32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void lock_audio(host_audio *audio)
{
#if defined(_WIN32)
    EnterCriticalSection(&audio->lock);
#else
    (void)audio;
#endif
}

static void unlock_audio(host_audio *audio)
{
#if defined(_WIN32)
    LeaveCriticalSection(&audio->lock);
#else
    (void)audio;
#endif
}

static void clip_ref(host_clip *clip)
{
    __atomic_add_fetch(&clip->refs, 1, __ATOMIC_RELAXED);
}

static void clip_unref(host_clip *clip)
{
    if (clip == NULL) {
        return;
    }
    if (__atomic_sub_fetch(&clip->refs, 1, __ATOMIC_ACQ_REL) == 0) {
        free(clip->pcm);
        free(clip);
    }
}

void host_clip_free(host_clip *clip)
{
    clip_unref(clip);
}

/* Linear resampler to 44.1 kHz. Takes ownership of src: the result may be the
 * same buffer when the rate already matches. */
static int16_t *resample_to_44100(const int16_t *src, size_t frames, int rate, size_t *out_frames)
{
    int16_t *dst;
    size_t out;
    size_t i;
    double step;

    if (rate == HOST_AUDIO_RATE) {
        *out_frames = frames;
        return (int16_t *)src;
    }
    out = (size_t)((double)frames * (double)HOST_AUDIO_RATE / (double)rate + 0.5);
    if (out == 0) {
        out = 1;
    }
    dst = malloc(out * HOST_AUDIO_CHANNELS * sizeof(*dst));
    if (dst == NULL) {
        return NULL;
    }
    step = (double)rate / (double)HOST_AUDIO_RATE;
    for (i = 0; i < out; i++) {
        double pos = (double)i * step;
        size_t i0 = (size_t)pos;
        size_t i1;
        double frac;
        int ch;

        if (i0 >= frames) {
            i0 = frames - 1;
        }
        i1 = (i0 + 1 < frames) ? i0 + 1 : i0;
        frac = pos - (double)i0;
        for (ch = 0; ch < HOST_AUDIO_CHANNELS; ch++) {
            double v = src[i0 * HOST_AUDIO_CHANNELS + ch] +
                       (src[i1 * HOST_AUDIO_CHANNELS + ch] - src[i0 * HOST_AUDIO_CHANNELS + ch]) * frac;
            dst[i * HOST_AUDIO_CHANNELS + ch] = (int16_t)lrint(v);
        }
    }
    *out_frames = out;
    return dst;
}

static host_clip *clip_from_pcm(int16_t *pcm, size_t frames, int rate, char *err, size_t errlen, const char *label)
{
    host_clip *clip;
    size_t out_frames = frames;
    int16_t *resampled;

    resampled = resample_to_44100(pcm, frames, rate, &out_frames);
    if (resampled == NULL) {
        free(pcm);
        clip_fail(err, errlen, label, "out of memory");
        return NULL;
    }
    if (resampled != pcm) {
        free(pcm);
    }
    if (out_frames == 0) {
        free(resampled);
        clip_fail(err, errlen, label, "no audio frames");
        return NULL;
    }
    clip = calloc(1, sizeof(*clip));
    if (clip == NULL) {
        free(resampled);
        clip_fail(err, errlen, label, "out of memory");
        return NULL;
    }
    clip->rate = HOST_AUDIO_RATE;
    clip->frames = out_frames;
    clip->pcm = resampled;
    clip->refs = 1;
    return clip;
}

int host_clip_rate(const host_clip *clip)
{
    return clip != NULL ? clip->rate : 0;
}

double host_clip_duration(const host_clip *clip)
{
    if (clip == NULL || clip->rate <= 0) {
        return 0.0;
    }
    return (double)clip->frames / (double)clip->rate;
}

int host_clip_peak_sample(const host_clip *clip)
{
    size_t i;
    int peak = 0;

    if (clip == NULL) {
        return 0;
    }
    for (i = 0; i < clip->frames * HOST_AUDIO_CHANNELS; i++) {
        int v = clip->pcm[i];
        if (v < 0) {
            v = -v;
        }
        if (v > peak) {
            peak = v;
        }
    }
    return peak;
}

/* ------------------------------------------------------------------ WAV */

typedef struct wav_info {
    int tag;
    int channels;
    int rate;
    int bits;
    int block_align;
    int samples_per_block;
    const uint8_t *data;
    size_t data_bytes;
    int have_fmt;
    int have_data;
} wav_info;

static int wav_parse(const uint8_t *buf, size_t len, wav_info *wi)
{
    size_t pos;

    memset(wi, 0, sizeof(*wi));
    if (len < 12 || memcmp(buf, "RIFF", 4) != 0 || memcmp(buf + 8, "WAVE", 4) != 0) {
        return 0;
    }
    pos = 12;
    while (pos + 8 <= len) {
        const uint8_t *id = buf + pos;
        uint32_t size = rd32(buf + pos + 4);
        size_t payload = pos + 8;
        size_t avail = len - payload;
        size_t take = (size_t)size <= avail ? (size_t)size : avail;

        if (memcmp(id, "fmt ", 4) == 0) {
            if (take >= 16) {
                wi->tag = rd16(buf + payload);
                wi->channels = rd16(buf + payload + 2);
                wi->rate = (int)rd32(buf + payload + 4);
                wi->block_align = rd16(buf + payload + 12);
                wi->bits = rd16(buf + payload + 14);
                if (wi->tag == WAVE_TAG_EXTENSIBLE && take >= 40) {
                    wi->tag = rd16(buf + payload + 24);
                }
                if (wi->tag == 0x11 && take >= 20) {
                    wi->samples_per_block = rd16(buf + payload + 18);
                }
                wi->have_fmt = 1;
            }
        } else if (memcmp(id, "data", 4) == 0) {
            if (!wi->have_data) {
                wi->data = buf + payload;
                wi->data_bytes = take;
                wi->have_data = 1;
            }
        }
        if ((size_t)size > avail) {
            break;
        }
        pos = payload + (size_t)size + (size & 1u);
    }
    return wi->have_fmt && wi->have_data;
}

static int wav_validate(const wav_info *wi, char *err, size_t errlen, const char *label)
{
    if (wi->tag != 1 && wi->tag != 3 && wi->tag != 0x11) {
        clip_fail(err, errlen, label, "wav: unsupported format tag %d", wi->tag);
        return 0;
    }
    if (wi->channels < 1 || wi->channels > 2) {
        clip_fail(err, errlen, label, "wav: unsupported channel count %d", wi->channels);
        return 0;
    }
    if (wi->rate <= 0) {
        clip_fail(err, errlen, label, "wav: invalid sample rate %d", wi->rate);
        return 0;
    }
    if (wi->tag == 1 && wi->bits != 8 && wi->bits != 16 && wi->bits != 24 && wi->bits != 32) {
        clip_fail(err, errlen, label, "wav: unsupported PCM bit depth %d", wi->bits);
        return 0;
    }
    if (wi->tag == 3 && wi->bits != 32) {
        clip_fail(err, errlen, label, "wav: unsupported float bit depth %d", wi->bits);
        return 0;
    }
    if (wi->tag == 0x11) {
        if (wi->bits != 4) {
            clip_fail(err, errlen, label, "wav: unsupported IMA ADPCM bit depth %d", wi->bits);
            return 0;
        }
        if (wi->block_align <= 4 * wi->channels) {
            clip_fail(err, errlen, label, "wav: invalid IMA ADPCM block alignment %d", wi->block_align);
            return 0;
        }
    }
    return 1;
}

static int16_t wav_sample(const uint8_t *p, int tag, int bits)
{
    long v;

    if (tag == 3) {
        float f;
        uint32_t u = rd32(p);
        memcpy(&f, &u, sizeof(f));
        if (!isfinite(f)) {
            return 0;
        }
        if (f > 1.0f) {
            f = 1.0f;
        } else if (f < -1.0f) {
            f = -1.0f;
        }
        v = lrintf(f * 32767.0f);
        if (v > 32767) {
            v = 32767;
        } else if (v < -32768) {
            v = -32768;
        }
        return (int16_t)v;
    }
    switch (bits) {
    case 8:
        return (int16_t)(((int)p[0] - 128) * 256);
    case 16:
        return (int16_t)rd16(p);
    case 24: {
        int32_t s = (int32_t)((uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16));
        if (s & 0x800000) {
            s |= (int32_t)~0xFFFFFF;
        }
        return (int16_t)(s >> 8);
    }
    case 32:
        return (int16_t)((int32_t)rd32(p) >> 16);
    default:
        return 0;
    }
}

static const int ima_index_table[16] = {
    -1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8
};

static const int ima_step_table[89] = {
    7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
    34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
    157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658,
    724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024,
    3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
    15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
};

/* WAVE_FORMAT_IMA_ADPCM: each block starts with a 4-byte header per channel
 * (16-bit predictor, step index, reserved) holding the block's first sample,
 * followed by 4-byte groups. Within a group the nibbles are low-first and, in
 * stereo, alternate channels on every nibble. */
static int16_t *ima_adpcm_to_pcm(const wav_info *wi, size_t *out_frames, char *err, size_t errlen, const char *label)
{
    size_t channels = (size_t)wi->channels;
    size_t block = (size_t)wi->block_align;
    size_t header = 4 * channels;
    size_t per_block = wi->samples_per_block > 0
                           ? (size_t)wi->samples_per_block
                           : (block - header) * 2 / channels + 1;
    size_t blocks = (wi->data_bytes + block - 1) / block;
    size_t capacity = blocks * per_block;
    int16_t *pcm;
    size_t frames = 0;
    size_t b;

    if (capacity == 0) {
        clip_fail(err, errlen, label, "wav: no audio frames");
        return NULL;
    }
    pcm = malloc(capacity * HOST_AUDIO_CHANNELS * sizeof(*pcm));
    if (pcm == NULL) {
        clip_fail(err, errlen, label, "out of memory");
        return NULL;
    }
    for (b = 0; b < blocks && frames < capacity; b++) {
        const uint8_t *src = wi->data + b * block;
        size_t avail = wi->data_bytes - b * block;
        size_t limit = avail < block ? avail : block;
        int pred[2] = {0, 0};
        int index[2] = {0, 0};
        size_t ch;
        size_t pos;
        size_t produced;

        if (limit < header) {
            break;
        }
        for (ch = 0; ch < channels; ch++) {
            pred[ch] = (int16_t)rd16(src + ch * 4);
            index[ch] = src[ch * 4 + 2];
            if (index[ch] > 88) {
                index[ch] = 88;
            }
            pcm[frames * 2 + ch] = (int16_t)pred[ch];
        }
        frames++;
        produced = 1;
        pos = header;
        while (pos + 4 <= limit && produced < per_block) {
            int k;
            for (k = 0; k < 8; k++) {
                int c = (channels == 2) ? (k & 1) : 0;
                int byte = src[pos + (size_t)(k / 2)];
                int nib = (k & 1) ? (byte >> 4) : (byte & 0x0F);
                int step = ima_step_table[index[c]];
                int diff = step >> 3;

                if (nib & 4) {
                    diff += step;
                }
                if (nib & 2) {
                    diff += step >> 1;
                }
                if (nib & 1) {
                    diff += step >> 2;
                }
                if (nib & 8) {
                    diff = -diff;
                }
                pred[c] += diff;
                if (pred[c] > 32767) {
                    pred[c] = 32767;
                } else if (pred[c] < -32768) {
                    pred[c] = -32768;
                }
                index[c] += ima_index_table[nib];
                if (index[c] < 0) {
                    index[c] = 0;
                } else if (index[c] > 88) {
                    index[c] = 88;
                }
                if (frames >= capacity) {
                    break;
                }
                pcm[frames * 2 + c] = (int16_t)pred[c];
                if (channels == 1 || c == 1) {
                    frames++;
                    produced++;
                }
            }
            pos += 4;
        }
    }
    if (frames == 0) {
        free(pcm);
        clip_fail(err, errlen, label, "wav: no audio frames");
        return NULL;
    }
    *out_frames = frames;
    return pcm;
}

static int16_t *wav_to_pcm(const wav_info *wi, size_t *out_frames, char *err, size_t errlen, const char *label)
{
    size_t sample_bytes = (size_t)(wi->bits / 8);
    size_t need = (size_t)wi->channels * (sample_bytes > 0 ? sample_bytes : 1);
    size_t stride;
    size_t frames;
    size_t f;
    int16_t *pcm;

    if (wi->tag == 0x11) {
        return ima_adpcm_to_pcm(wi, out_frames, err, errlen, label);
    }
    stride = wi->block_align > 0 ? (size_t)wi->block_align : need;
    if (stride < need || need == 0) {
        clip_fail(err, errlen, label, "wav: invalid block alignment %d", wi->block_align);
        return NULL;
    }
    frames = wi->data_bytes / stride;
    if (frames == 0) {
        clip_fail(err, errlen, label, "wav: no audio frames");
        return NULL;
    }
    pcm = malloc(frames * HOST_AUDIO_CHANNELS * sizeof(*pcm));
    if (pcm == NULL) {
        clip_fail(err, errlen, label, "out of memory");
        return NULL;
    }
    for (f = 0; f < frames; f++) {
        const uint8_t *p = wi->data + f * stride;
        if (wi->channels == 1) {
            int16_t v = wav_sample(p, wi->tag, wi->bits);
            pcm[f * 2] = v;
            pcm[f * 2 + 1] = v;
        } else {
            pcm[f * 2] = wav_sample(p, wi->tag, wi->bits);
            pcm[f * 2 + 1] = wav_sample(p + sample_bytes, wi->tag, wi->bits);
        }
    }
    *out_frames = frames;
    return pcm;
}

static host_clip *wav_decode(const uint8_t *buf, size_t len, char *err, size_t errlen, const char *label)
{
    wav_info wi;
    size_t frames = 0;
    int16_t *pcm;
    host_clip *clip;

    if (!wav_parse(buf, len, &wi)) {
        clip_fail(err, errlen, label, "wav: malformed RIFF header");
        return NULL;
    }
    if (!wav_validate(&wi, err, errlen, label)) {
        return NULL;
    }
    pcm = wav_to_pcm(&wi, &frames, err, errlen, label);
    if (pcm == NULL) {
        return NULL;
    }
    clip = clip_from_pcm(pcm, frames, wi.rate, err, errlen, label);
    return clip;
}

/* ------------------------------------------------------------------ MP3 */

static host_clip *mp3_decode(const uint8_t *buf, size_t len, char *err, size_t errlen, const char *label)
{
    mp3dec_t *dec;
    mp3dec_file_info_t info;
    size_t frames;
    size_t i;
    int16_t *pcm;
    int ret;

    dec = malloc(sizeof(*dec));
    if (dec == NULL) {
        clip_fail(err, errlen, label, "out of memory");
        return NULL;
    }
    memset(&info, 0, sizeof(info));
    ret = mp3dec_load_buf(dec, buf, len, &info, NULL, NULL);
    free(dec);
    if (ret != 0) {
        free(info.buffer);
        clip_fail(err, errlen, label, "mp3: decode failed (%d)", ret);
        return NULL;
    }
    if (info.buffer == NULL || info.samples == 0 || info.channels < 1 || info.hz <= 0) {
        free(info.buffer);
        clip_fail(err, errlen, label, "mp3: no audio frames");
        return NULL;
    }
    if (info.channels > 2) {
        free(info.buffer);
        clip_fail(err, errlen, label, "mp3: unsupported channel count %d", info.channels);
        return NULL;
    }
    frames = info.samples / (size_t)info.channels;
    pcm = malloc(frames * HOST_AUDIO_CHANNELS * sizeof(*pcm));
    if (pcm == NULL) {
        free(info.buffer);
        clip_fail(err, errlen, label, "out of memory");
        return NULL;
    }
    if (info.channels == 2) {
        memcpy(pcm, info.buffer, frames * HOST_AUDIO_CHANNELS * sizeof(*pcm));
    } else {
        for (i = 0; i < frames; i++) {
            pcm[i * 2] = info.buffer[i];
            pcm[i * 2 + 1] = info.buffer[i];
        }
    }
    free(info.buffer);
    return clip_from_pcm(pcm, frames, info.hz, err, errlen, label);
}

/* ----------------------------------------------------------------- clip */

host_clip *host_clip_decode(const void *data, size_t len, const char *name, char *err, size_t errlen)
{
    const uint8_t *buf = (const uint8_t *)data;
    const char *label = (name != NULL && name[0] != '\0') ? name : "audio";

    if (err != NULL && errlen > 0) {
        err[0] = '\0';
    }
    if (buf == NULL || len == 0) {
        clip_fail(err, errlen, label, "empty input");
        return NULL;
    }
    if (len >= 12 && memcmp(buf, "RIFF", 4) == 0 && memcmp(buf + 8, "WAVE", 4) == 0) {
        return wav_decode(buf, len, err, errlen, label);
    }
    return mp3_decode(buf, len, err, errlen, label);
}

/* --------------------------------------------------------------- mixing */

static void voice_stop(host_voice *voice)
{
    if (!voice->active) {
        return;
    }
    voice->active = 0;
    voice->pos = 0;
    clip_unref(voice->clip);
    voice->clip = NULL;
}

size_t host_audio_mix(host_audio *audio, int16_t *out, size_t frames)
{
    size_t done = 0;
    size_t active_frames = 0;

    if (audio == NULL || out == NULL || frames == 0) {
        return 0;
    }
    lock_audio(audio);
    while (done < frames) {
        size_t chunk = frames - done;
        size_t covered = 0;
        int32_t acc[HOST_MAX_ACC];
        size_t vi;

        if (chunk > HOST_MIX_CHUNK) {
            chunk = HOST_MIX_CHUNK;
        }
        memset(acc, 0, chunk * HOST_AUDIO_CHANNELS * sizeof(acc[0]));

        for (vi = 0; vi < audio->count; vi++) {
            host_voice *v = &audio->voices[vi];
            const int16_t *pcm;
            size_t pos;
            size_t total;
            size_t rendered = 0;
            double gain;

            if (!v->active || v->clip == NULL) {
                continue;
            }
            pcm = v->clip->pcm;
            total = v->clip->frames;
            pos = v->pos;
            gain = v->gain;

            while (rendered < chunk) {
                if (pos >= total) {
                    if (v->loop_count < 0 || v->loop_count > 1) {
                        if (v->loop_count > 1) {
                            v->loop_count--;
                        }
                        pos = 0;
                    } else {
                        v->pos = pos;
                        voice_stop(v);
                        break;
                    }
                }
                acc[rendered * 2] += (int32_t)lrint((double)pcm[pos * 2] * gain);
                acc[rendered * 2 + 1] += (int32_t)lrint((double)pcm[pos * 2 + 1] * gain);
                pos++;
                rendered++;
            }
            if (v->active) {
                v->pos = pos;
            }
            if (rendered > covered) {
                covered = rendered;
            }
        }

        for (size_t i = 0; i < chunk; i++) {
            int c;
            for (c = 0; c < HOST_AUDIO_CHANNELS; c++) {
                int32_t s = acc[i * 2 + c];
                if (s > 32767) {
                    s = 32767;
                } else if (s < -32768) {
                    s = -32768;
                }
                out[(done + i) * 2 + c] = (int16_t)s;
            }
        }
        active_frames += covered;
        done += chunk;
    }
    audio->clock_frames += (unsigned long long)frames;
    unlock_audio(audio);
    return active_frames;
}

static int voice_start(host_audio *audio, host_voice *slot, const host_clip *clip, double volume,
                       int loops, const char *key)
{
    int id;

    id = audio->next_id;
    audio->next_id = (audio->next_id >= INT_MAX) ? 1 : audio->next_id + 1;

    memset(slot, 0, sizeof(*slot));
    slot->id = id;
    slot->active = 1;
    /* loops < 0 loops forever; 0 or 1 plays once; N > 1 plays N times. */
    slot->loop_count = loops < 0 ? -1 : (loops > 1 ? loops : 1);
    if (!(volume > 0.0)) {
        volume = 0.0;
    } else if (volume > 100.0) {
        volume = 100.0;
    }
    slot->gain = volume / 100.0;
    slot->pos = 0;
    slot->clip = (host_clip *)clip;
    clip_ref(slot->clip);
    if (key != NULL) {
        snprintf(slot->key, sizeof(slot->key), "%s", key);
    }
    return id;
}

int host_audio_play(host_audio *audio, const host_clip *clip, double volume, int loops)
{
    return host_audio_play_keyed(audio, clip, volume, loops, NULL);
}

int host_audio_play_keyed(host_audio *audio, const host_clip *clip, double volume, int loops,
                          const char *key)
{
    host_voice *slot = NULL;
    size_t i;
    int id;

    if (audio == NULL || clip == NULL || clip->frames == 0) {
        return 0;
    }
    lock_audio(audio);
    /* Restart a repeated trigger of the same key first: Scratch never stacks
     * voices for one key, and reusing the voice must not consume another
     * slot. Picking a free slot before this scan left a counted but never
     * initialised voice behind for the mixer to read. */
    if (key != NULL && key[0] != '\0') {
        for (i = 0; i < audio->count; i++) {
            if (audio->voices[i].active && strcmp(audio->voices[i].key, key) == 0) {
                voice_stop(&audio->voices[i]);
                slot = &audio->voices[i];
                break;
            }
        }
    }
    if (slot == NULL) {
        for (i = 0; i < audio->count; i++) {
            if (!audio->voices[i].active) {
                slot = &audio->voices[i];
                break;
            }
        }
        if (slot == NULL) {
            if (audio->count == audio->capacity) {
                size_t cap = audio->capacity > 0 ? audio->capacity * 2 : 8;
                host_voice *grown = realloc(audio->voices, cap * sizeof(*grown));
                if (grown == NULL) {
                    unlock_audio(audio);
                    return 0;
                }
                audio->voices = grown;
                audio->capacity = cap;
            }
            slot = &audio->voices[audio->count++];
        }
    }
    id = voice_start(audio, slot, clip, volume, loops, key);
    unlock_audio(audio);
    return id;
}

void host_audio_stop_all(host_audio *audio)
{
    size_t i;

    if (audio == NULL) {
        return;
    }
    lock_audio(audio);
    for (i = 0; i < audio->count; i++) {
        voice_stop(&audio->voices[i]);
    }
    audio->count = 0;
    unlock_audio(audio);
}

void host_audio_stop_voice(host_audio *audio, int voice_id)
{
    size_t i;

    if (audio == NULL) {
        return;
    }
    lock_audio(audio);
    for (i = 0; i < audio->count; i++) {
        if (audio->voices[i].active && audio->voices[i].id == voice_id) {
            voice_stop(&audio->voices[i]);
            break;
        }
    }
    unlock_audio(audio);
}

int host_audio_voice_count(host_audio *audio)
{
    int count = 0;
    size_t i;

    if (audio == NULL) {
        return 0;
    }
    lock_audio(audio);
    for (i = 0; i < audio->count; i++) {
        if (audio->voices[i].active) {
            count++;
        }
    }
    unlock_audio(audio);
    return count;
}

/* --------------------------------------------------------------- WinMM */

#if defined(_WIN32)

static const char *mm_text(MMRESULT code, char *buf, size_t buflen)
{
    if (waveOutGetErrorTextA(code, buf, (UINT)buflen) != MMSYSERR_NOERROR) {
        snprintf(buf, buflen, "error %u", (unsigned)code);
    }
    return buf;
}

static DWORD WINAPI device_thread_main(LPVOID param)
{
    host_audio *audio = (host_audio *)param;
    int primed = 0;

    for (;;) {
        int i;

        if (primed) {
            HANDLE handles[2];
            DWORD wait;

            handles[0] = audio->quit_event;
            handles[1] = audio->done_event;
            wait = WaitForMultipleObjects(2, handles, FALSE, 1000);
            if (wait == WAIT_OBJECT_0) {
                break;
            }
        }
        for (i = 0; i < HOST_DEVICE_BUFFERS; i++) {
            host_device_buffer *b = &audio->buffers[i];
            MMRESULT mr;

            if (!primed && (b->hdr.dwFlags & WHDR_INQUEUE)) {
                continue;
            }
            if (primed && !(b->hdr.dwFlags & WHDR_DONE)) {
                continue;
            }
            b->hdr.dwFlags &= ~WHDR_DONE;
            b->hdr.dwBufferLength = (DWORD)sizeof(b->pcm);
            host_audio_mix(audio, b->pcm, HOST_DEVICE_FRAMES);
            mr = waveOutWrite(audio->waveout, &b->hdr, sizeof(WAVEHDR));
            if (mr != MMSYSERR_NOERROR) {
                b->hdr.dwFlags |= WHDR_DONE; /* retry on the next pass */
            }
        }
        primed = 1;
    }
    return 0;
}

static int device_open(host_audio *audio, char *err, size_t errlen)
{
    WAVEFORMATEX wf;
    MMRESULT mr;
    char text[128];
    int i;

    audio->done_event = CreateEventA(NULL, FALSE, FALSE, NULL);
    audio->quit_event = CreateEventA(NULL, TRUE, FALSE, NULL);
    if (audio->done_event == NULL || audio->quit_event == NULL) {
        set_err(err, errlen, "audio: CreateEvent failed");
        return 0;
    }

    memset(&wf, 0, sizeof(wf));
    wf.wFormatTag = WAVE_FORMAT_PCM;
    wf.nChannels = HOST_AUDIO_CHANNELS;
    wf.nSamplesPerSec = HOST_AUDIO_RATE;
    wf.wBitsPerSample = 16;
    wf.nBlockAlign = (WORD)(HOST_AUDIO_CHANNELS * 2);
    wf.nAvgBytesPerSec = (DWORD)HOST_AUDIO_RATE * wf.nBlockAlign;
    wf.cbSize = 0;

    mr = waveOutOpen(&audio->waveout, WAVE_MAPPER, &wf, (DWORD_PTR)audio->done_event, 0, CALLBACK_EVENT);
    if (mr != MMSYSERR_NOERROR) {
        set_err(err, errlen, "audio: waveOutOpen failed (%u): %s", (unsigned)mr,
                mm_text(mr, text, sizeof(text)));
        return 0;
    }

    audio->buffers = calloc(HOST_DEVICE_BUFFERS, sizeof(*audio->buffers));
    if (audio->buffers == NULL) {
        set_err(err, errlen, "audio: out of memory");
        return 0;
    }
    for (i = 0; i < HOST_DEVICE_BUFFERS; i++) {
        WAVEHDR *hdr = &audio->buffers[i].hdr;
        memset(hdr, 0, sizeof(*hdr));
        hdr->lpData = (LPSTR)audio->buffers[i].pcm;
        hdr->dwBufferLength = (DWORD)sizeof(audio->buffers[i].pcm);
        mr = waveOutPrepareHeader(audio->waveout, hdr, sizeof(*hdr));
        if (mr != MMSYSERR_NOERROR) {
            set_err(err, errlen, "audio: waveOutPrepareHeader failed (%u): %s", (unsigned)mr,
                    mm_text(mr, text, sizeof(text)));
            return 0;
        }
    }

    audio->thread = CreateThread(NULL, 0, device_thread_main, audio, 0, NULL);
    if (audio->thread == NULL) {
        set_err(err, errlen, "audio: CreateThread failed");
        return 0;
    }
    return 1;
}

static void device_close(host_audio *audio)
{
    int i;

    if (audio->quit_event != NULL) {
        SetEvent(audio->quit_event);
    }
    if (audio->thread != NULL) {
        WaitForSingleObject(audio->thread, 5000);
        CloseHandle(audio->thread);
        audio->thread = NULL;
    }
    if (audio->waveout != NULL) {
        waveOutReset(audio->waveout);
        Sleep(10); /* let the driver mark pending buffers done before unpreparing */
        if (audio->buffers != NULL) {
            for (i = 0; i < HOST_DEVICE_BUFFERS; i++) {
                WAVEHDR *hdr = &audio->buffers[i].hdr;
                if (hdr->dwFlags & WHDR_PREPARED) {
                    waveOutUnprepareHeader(audio->waveout, hdr, sizeof(*hdr));
                }
            }
        }
        waveOutClose(audio->waveout);
        audio->waveout = NULL;
    }
    if (audio->done_event != NULL) {
        CloseHandle(audio->done_event);
        audio->done_event = NULL;
    }
    if (audio->quit_event != NULL) {
        CloseHandle(audio->quit_event);
        audio->quit_event = NULL;
    }
    free(audio->buffers);
    audio->buffers = NULL;
}

#endif /* _WIN32 */

host_audio *host_audio_create(int device, char *err, size_t errlen)
{
    host_audio *audio;

    if (err != NULL && errlen > 0) {
        err[0] = '\0';
    }
    audio = calloc(1, sizeof(*audio));
    if (audio == NULL) {
        set_err(err, errlen, "audio: out of memory");
        return NULL;
    }
    audio->device = device != 0;
    audio->next_id = 1;
#if defined(_WIN32)
    InitializeCriticalSection(&audio->lock);
#endif
    if (audio->device) {
#if defined(_WIN32)
        if (!device_open(audio, err, errlen)) {
            host_audio_destroy(audio);
            return NULL;
        }
#else
        set_err(err, errlen, "audio: waveOut output is only available on Windows");
        host_audio_destroy(audio);
        return NULL;
#endif
    }
    return audio;
}

void host_audio_destroy(host_audio *audio)
{
    size_t i;

    if (audio == NULL) {
        return;
    }
#if defined(_WIN32)
    if (audio->device) {
        device_close(audio);
    }
    DeleteCriticalSection(&audio->lock);
#endif
    for (i = 0; i < audio->count; i++) {
        voice_stop(&audio->voices[i]);
    }
    free(audio->voices);
    free(audio);
}

void host_audio_tick(host_audio *audio, double seconds)
{
    if (audio == NULL || seconds <= 0.0) {
        return;
    }
#if defined(_WIN32)
    if (audio->device) {
        double ms = seconds * 1000.0;
        if (ms > 2147483.0) {
            ms = 2147483.0;
        }
        Sleep((DWORD)(ms + 0.5));
    }
#else
    (void)audio;
#endif
}
