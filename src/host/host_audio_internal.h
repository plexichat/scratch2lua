#ifndef HOST_AUDIO_INTERNAL_H
#define HOST_AUDIO_INTERNAL_H

#include "host_audio.h"

#include <stddef.h>
#include <stdint.h>

#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <mmsystem.h>
#else
#include <alsa/asoundlib.h>
#include <pthread.h>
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
#else
typedef struct host_device_buffer {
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
#else
    pthread_mutex_t lock;
    snd_pcm_t *pcm;
    pthread_t thread;
    int thread_started;
    int quit;
    host_device_buffer *buffers;
#endif
};

/* Test hook for tests/test_audio.c; not part of the public interface. */
int host_clip_peak_sample(const host_clip *clip);

void clip_ref(host_clip *clip);
void clip_unref(host_clip *clip);
void lock_audio(host_audio *audio);
void unlock_audio(host_audio *audio);
void voice_stop(host_voice *voice);

#endif
