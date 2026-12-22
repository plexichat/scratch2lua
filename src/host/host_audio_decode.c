/*
 * WAV/MP3 decode and resampling to 44.1 kHz stereo s16.
 *
 * Every clip is decoded to 44.1 kHz stereo signed 16-bit, Scratch's mixing
 * rate. Resampling happens once at load time so the mixer is a plain sum of
 * int16 samples. The resampler is linear interpolation: the inputs are short
 * sound effects, the error at 44.1 kHz sits below what the 16-bit output can
 * represent, and it keeps decode O(n) with no filter state or tables.
 */

#include "host_audio_internal.h"

#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MINIMP3_IMPLEMENTATION
#include "vendor/minimp3.h"
#include "vendor/minimp3_ex.h"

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

void clip_ref(host_clip *clip)
{
    __atomic_add_fetch(&clip->refs, 1, __ATOMIC_RELAXED);
}

void clip_unref(host_clip *clip)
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
