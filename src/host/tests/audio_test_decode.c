#include "audio_test_util.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ------------------------------------------------------- asset directory */

static void check_durations(dir_result *r)
{
    char parent[800];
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

int run_assets_dir(const char *dir, const char *label, int keep_clips, dir_result *r)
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
void compute_clip_rms(dir_result *r)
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

/* ------------------------------------------------------------ decoding */

void test_synthetic_formats(void)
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

void test_malformed(void)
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

void test_decode_timing(const char *dir, const dir_result *r)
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

void test_device(void)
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
