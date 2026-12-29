/*
 * s16 stereo voice mixing and voice lifecycle.
 *
 * Clips are reference counted. A voice holds a reference for as long as it
 * plays, so host_clip_free() may be called while the clip is still audible;
 * the PCM is released when the last voice stops.
 */

#include "host_audio_internal.h"

#include <limits.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void lock_audio(host_audio *audio)
{
#if defined(_WIN32)
    EnterCriticalSection(&audio->lock);
#else
    pthread_mutex_lock(&audio->lock);
#endif
}

void unlock_audio(host_audio *audio)
{
#if defined(_WIN32)
    LeaveCriticalSection(&audio->lock);
#else
    pthread_mutex_unlock(&audio->lock);
#endif
}

void voice_stop(host_voice *voice)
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
