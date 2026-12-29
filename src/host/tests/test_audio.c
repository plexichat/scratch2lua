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

#include "audio_test_util.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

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
#if defined(_WIN32)
            temp = "C:/Windows/Temp";
#else
            temp = "/tmp";
#endif
        }
        {
            static const char *names[2] = {"out_mast3/assets", "out_2048/assets"};
            static const char *fallback[2] = {"mast3d/assets", "game2048/assets"};
            char path[800];
            for (i = 0; i < 2; i++) {
                struct stat st;
                snprintf(path, sizeof(path), "%s/%s", temp, names[i]);
                /* CI decompiles the projects into the temp dir; a local
                 * checkout keeps them under out/<project> next to the build
                 * directory. */
                if (stat(path, &st) != 0 || !S_ISDIR(st.st_mode)) {
                    char alt[800];
                    snprintf(alt, sizeof(alt), "../../out/%s", fallback[i]);
                    if (stat(alt, &st) == 0 && S_ISDIR(st.st_mode)) {
                        snprintf(path, sizeof(path), "%s", alt);
                    }
                }
                resolve_path(path, dirs[ndirs], sizeof(dirs[0]));
                ndirs++;
            }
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
