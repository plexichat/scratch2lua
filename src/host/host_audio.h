#ifndef HOST_AUDIO_H
#define HOST_AUDIO_H

#include <stddef.h>
#include <stdint.h>

/* Decoded PCM, 44.1 kHz stereo signed 16-bit interleaved. */
typedef struct host_clip host_clip;

/* A mixer. Created with device=0 it never touches WinMM, so it can be used
 * headlessly to render a deterministic mix for tests. */
typedef struct host_audio host_audio;

/* Decode WAV (PCM 8/16/24/32-bit and IEEE float) or MP3 asset bytes.
 * Returns NULL with a message in err on failure. */
host_clip *host_clip_decode(const void *data, size_t len, const char *name,
                            char *err, size_t errlen);
void host_clip_free(host_clip *clip);
double host_clip_duration(const host_clip *clip);
int host_clip_rate(const host_clip *clip);

/* device != 0 opens a WinMM waveOut device and mixes on a timer; the host
 * must still call host_audio_mix() to advance the offline/test clock, or rely
 * on host_audio_pump() when the device drives playback. In headless builds
 * the device is never opened. */
host_audio *host_audio_create(int device, char *err, size_t errlen);
/* Start opening the WinMM device on a worker thread so the next
 * host_audio_create(1) can adopt it instead of blocking startup. */
void host_audio_prefetch(void);
void host_audio_destroy(host_audio *audio);

/* Start a clip. volume is Scratch volume (0..100). loops repeats forever.
 * Returns a voice id > 0, or 0 on failure. */
int host_audio_play(host_audio *audio, const host_clip *clip, double volume, int loops);

/* Keyed start: at most one live voice per key. A retrigger of a key that is
 * already playing restarts that voice instead of stacking a new one. Pass
 * NULL for plain behaviour. */
int host_audio_play_keyed(host_audio *audio, const host_clip *clip, double volume, int loops,
                          const char *key);
void host_audio_stop_all(host_audio *audio);
void host_audio_stop_voice(host_audio *audio, int voice_id);
int host_audio_voice_count(host_audio *audio);

/* Mix `frames` frames of s16 stereo interleaved output. Advances the mixer
 * clock, so consecutive calls produce a continuous stream. Returns the number
 * of frames that had any active voice (0 when silent). */
size_t host_audio_mix(host_audio *audio, int16_t *out, size_t frames);

/* Live device pump: moves wall-clock time forward; used when a device exists. */
void host_audio_tick(host_audio *audio, double seconds);

#endif
