#include "audio_test_util.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#include <windows.h>
#endif

/* ------------------------------------------------------------- mixer */

host_audio *new_mixer(void)
{
    char err[256];
    host_audio *audio = host_audio_create(0, err, sizeof(err));

    if (audio == NULL) {
        check(0, "host_audio_create(0) failed: %s", err);
    }
    return audio;
}

void test_mixer(dir_result *r)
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

void test_mixer_retrigger(dir_result *r)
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

void test_mixer_rules(dir_result *r)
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

void test_saturation(void)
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

void test_thread_stress(dir_result *r)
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
