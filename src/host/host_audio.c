/*
 * WinMM waveOut device output and host_audio lifecycle.
 *
 * Every clip is decoded to 44.1 kHz stereo signed 16-bit, Scratch's mixing
 * rate. Clips are reference counted. A voice holds a reference for as long as
 * it plays, so host_clip_free() may be called while the clip is still
 * audible; the PCM is released when the last voice stops.
 */

#include "host_audio_internal.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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

typedef struct host_audio_prefetch_state {
    int started;
    host_audio *audio;
    HANDLE thread;
    int ok;
    char err[256];
} host_audio_prefetch_state;

static host_audio_prefetch_state g_audio_prefetch;

static DWORD WINAPI audio_prefetch_main(LPVOID param)
{
    host_audio *audio = (host_audio *)param;

    g_audio_prefetch.ok = device_open(audio, g_audio_prefetch.err, sizeof(g_audio_prefetch.err));
    return 0;
}

#endif /* _WIN32 */

void host_audio_prefetch(void)
{
#if defined(_WIN32)
    if (g_audio_prefetch.started) {
        return;
    }
    host_audio *audio = calloc(1, sizeof(*audio));
    if (audio == NULL) {
        return;
    }
    audio->device = 1;
    audio->next_id = 1;
    InitializeCriticalSection(&audio->lock);
    g_audio_prefetch.audio = audio;
    g_audio_prefetch.ok = 0;
    g_audio_prefetch.err[0] = '\0';
    g_audio_prefetch.thread = CreateThread(NULL, 0, audio_prefetch_main, audio, 0, NULL);
    if (g_audio_prefetch.thread == NULL) {
        DeleteCriticalSection(&audio->lock);
        free(audio);
        g_audio_prefetch.audio = NULL;
        return;
    }
    g_audio_prefetch.started = 1;
#endif
}

host_audio *host_audio_create(int device, char *err, size_t errlen)
{
    host_audio *audio;

    if (err != NULL && errlen > 0) {
        err[0] = '\0';
    }
#if defined(_WIN32)
    if (device != 0 && g_audio_prefetch.started) {
        audio = g_audio_prefetch.audio;
        WaitForSingleObject(g_audio_prefetch.thread, INFINITE);
        CloseHandle(g_audio_prefetch.thread);
        g_audio_prefetch.thread = NULL;
        g_audio_prefetch.audio = NULL;
        g_audio_prefetch.started = 0;
        if (!g_audio_prefetch.ok) {
            if (err != NULL && errlen > 0) {
                snprintf(err, errlen, "%s", g_audio_prefetch.err);
            }
            host_audio_destroy(audio);
            return NULL;
        }
        return audio;
    }
#endif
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
        /* A test can ask for proof that no device was opened: with
         * S2L_AUDIO_PROBE set, an opened device leaves this file behind. A
         * headless run must never create it. */
        const char *probe = getenv("S2L_AUDIO_PROBE");
        if (probe != NULL && probe[0] != '\0') {
            FILE *mark = fopen(probe, "a");
            if (mark != NULL) {
                fputs("device opened\n", mark);
                fclose(mark);
            }
        }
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
