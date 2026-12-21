#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "tw/tw_config.h"
#include "tw/tw_settings.h"
#include "tw/tw_username.h"

/* Checks the config surface: CLI overrides, the settings file, the blob baked
 * into a packaged .exe, and finalize. The blob layout is documented in
 * tw_config.h; the round-trip here is the contract the packager relies on. */

static int failures;

static void check(int ok, const char *what)
{
    if (!ok) {
        printf("FAIL %s\n", what);
        failures++;
    }
}

static const char *TEMP_SETTINGS = "test_config_tmp.json";
static const char *TEMP_BLOB = "test_config_tmp.blob";

static int write_text(const char *path, const char *text)
{
    FILE *file = fopen(path, "wb");
    if (file == NULL) {
        return -1;
    }
    size_t len = strlen(text);
    int ok = fwrite(text, 1, len, file) == len;
    fclose(file);
    return ok ? 0 : -1;
}

static int run_cli(tw_settings *settings, int argc, const char **args, int *consumed, char *err,
                   size_t errlen)
{
    char *argv[16];
    if (argc > 16) {
        return -1;
    }
    for (int i = 0; i < argc; i++) {
        argv[i] = (char *)args[i];
    }
    return tw_config_apply_cli(settings, argc, argv, consumed, err, errlen);
}

static void test_defaults(void)
{
    tw_settings settings;
    tw_settings_defaults(&settings);
    check(strcmp(settings.username_template, "player####") == 0, "default template is player####");
    check(settings.fps == 30, "default fps is 30");
    check(settings.fencing == 1 && settings.misc_limits == 1, "default limits are on");
    check(settings.max_clones == 300, "default clone limit is 300");
    check(settings.stage_width == 480 && settings.stage_height == 360, "default stage is 480x360");
}

static void test_cli_flags(void)
{
    tw_settings settings;
    char err[256] = {0};
    int consumed = 0;

    tw_settings_defaults(&settings);
    const char *args[] = {"scratchhost", "--username", "Capybara", "--fps", "60", "--turbo",
                          "--interpolation", "--no-fencing", "--no-misc-limits", "--max-clones",
                          "100", "--stage", "640x480", "--pointerlock", "--no-debug"};
    int argc = (int)(sizeof(args) / sizeof(args[0]));
    check(run_cli(&settings, argc, args, &consumed, err, sizeof(err)) == 0, "the flag set applies");
    check(strcmp(settings.username_template, "Capybara") == 0, "--username sets the template");
    check(settings.fps == 60, "--fps sets the frame rate");
    check(settings.turbo == 1, "--turbo turns turbo on");
    check(settings.interpolation == 1, "--interpolation turns interpolation on");
    check(settings.fencing == 0, "--no-fencing turns fencing off");
    check(settings.misc_limits == 0, "--no-misc-limits turns misc limits off");
    check(settings.max_clones == 100, "--max-clones sets the clone limit");
    check(settings.stage_width == 640 && settings.stage_height == 480, "--stage sets WxH");
    check(settings.pointer_lock == 1, "--pointerlock turns pointer lock on");
    check(settings.debug == 0, "--no-debug turns the debugger off");
    check(consumed == argc - 1, "every recognised argument is counted");

    tw_settings_defaults(&settings);
    const char *off[] = {"scratchhost", "--no-turbo", "--no-interpolation", "--fencing",
                         "--misc-limits", "--debug"};
    check(run_cli(&settings, 6, off, &consumed, err, sizeof(err)) == 0, "the inverse flags apply");
    check(settings.turbo == 0 && settings.interpolation == 0, "the inverse flags clear turbo and interp");
    check(settings.fencing == 1 && settings.misc_limits == 1, "the inverse flags restore limits");
    check(settings.debug == 1, "--debug turns the debugger on");
}

static void test_cli_set(void)
{
    tw_settings settings;
    char err[256] = {0};
    int consumed = 0;
    tw_settings_defaults(&settings);
    const char *args[] = {"scratchhost", "--set", "turbo=true", "--set", "fps=45", "--set",
                          "maxClones=50", "--set", "username=player##"};
    check(run_cli(&settings, 9, args, &consumed, err, sizeof(err)) == 0, "--set applies known keys");
    check(settings.turbo == 1, "--set turbo works");
    check(settings.fps == 45, "--set fps works");
    check(settings.max_clones == 50, "--set maxClones works");
    check(strcmp(settings.username_template, "player##") == 0, "--set username works");

    tw_settings_defaults(&settings);
    const char *bad_key[] = {"scratchhost", "--set", "nope=1"};
    check(run_cli(&settings, 3, bad_key, &consumed, err, sizeof(err)) != 0, "an unknown key fails");
    check(strstr(err, "nope") != NULL, "the unknown key is named");

    const char *no_equals[] = {"scratchhost", "--set", "turbo"};
    check(run_cli(&settings, 3, no_equals, &consumed, err, sizeof(err)) != 0, "a missing = fails");
}

static void test_cli_errors(void)
{
    tw_settings settings;
    char err[256] = {0};
    int consumed = 0;
    tw_settings_defaults(&settings);

    const char *bad_fps[] = {"scratchhost", "--fps", "fast"};
    check(run_cli(&settings, 3, bad_fps, &consumed, err, sizeof(err)) != 0, "a non-numeric fps fails");
    check(strstr(err, "fast") != NULL, "the bad fps value is named");

    const char *bad_stage[] = {"scratchhost", "--stage", "480"};
    check(run_cli(&settings, 3, bad_stage, &consumed, err, sizeof(err)) != 0, "a stage without H fails");

    const char *missing[] = {"scratchhost", "--fps"};
    check(run_cli(&settings, 2, missing, &consumed, err, sizeof(err)) != 0, "a missing value fails");

    const char *no_file[] = {"scratchhost", "--config", "does-not-exist.json"};
    check(run_cli(&settings, 3, no_file, &consumed, err, sizeof(err)) != 0, "a missing file fails");
}

static void test_cli_leaves_unknown(void)
{
    tw_settings settings;
    char err[256] = {0};
    int consumed = 0;
    tw_settings_defaults(&settings);
    const char *args[] = {"scratchhost", "--frames", "120", "--fps", "60", "--window"};
    check(run_cli(&settings, 5, args, &consumed, err, sizeof(err)) == 0, "unknown options are skipped");
    check(consumed == 2, "only the recognised option and its value are counted");
    check(settings.fps == 60, "the recognised option still applies");
}

static void test_settings_file(void)
{
    tw_settings settings;
    char err[256] = {0};
    int consumed = 0;
    check(write_text(TEMP_SETTINGS,
                     "{\"username\":\"file-name\",\"framerate\":120,\"turbo\":true,"
                     "\"maxClones\":42,\"stageWidth\":800,\"stageHeight\":600,"
                     "\"unknownKey\":1}") == 0,
          "the settings file is writable");
    tw_settings_defaults(&settings);
    const char *args[] = {"scratchhost", "--config", TEMP_SETTINGS};
    check(run_cli(&settings, 3, args, &consumed, err, sizeof(err)) == 0, "--config loads the file");
    check(strcmp(settings.username_template, "file-name") == 0, "the file sets the username");
    check(settings.fps == 120, "the file sets the frame rate");
    check(settings.turbo == 1, "the file sets turbo");
    check(settings.max_clones == 42, "the file sets the clone limit");
    check(settings.stage_width == 800 && settings.stage_height == 600, "the file sets the stage");

    /* Later options win, in argv order. */
    tw_settings_defaults(&settings);
    const char *after[] = {"scratchhost", "--config", TEMP_SETTINGS, "--username", "cli-name"};
    check(run_cli(&settings, 5, after, &consumed, err, sizeof(err)) == 0, "the file then the flag");
    check(strcmp(settings.username_template, "cli-name") == 0, "a later flag overrides the file");

    tw_settings_defaults(&settings);
    const char *before[] = {"scratchhost", "--username", "cli-name", "--config", TEMP_SETTINGS};
    check(run_cli(&settings, 5, before, &consumed, err, sizeof(err)) == 0, "the flag then the file");
    check(strcmp(settings.username_template, "file-name") == 0, "a later file overrides the flag");
    remove(TEMP_SETTINGS);
}

static void test_embed_round_trip(void)
{
    tw_settings source;
    tw_settings loaded;
    char blob[1024];
    char err[256] = {0};
    tw_settings_defaults(&source);
    snprintf(source.username_template, sizeof(source.username_template), "player####");
    source.fps = 60;
    source.turbo = 1;
    source.interpolation = 1;
    source.fencing = 0;
    source.misc_limits = 0;
    source.max_clones = 77;
    source.stage_width = 640;
    source.stage_height = 480;
    source.pointer_lock = 1;
    source.debug = 0;
    source.high_quality_pen = 1;
    source.warp_timer = 1;

    int len = tw_config_embed(&source, blob, sizeof(blob));
    check(len > 0, "the blob serialises");
    check(strncmp(blob, TW_CONFIG_MAGIC, TW_CONFIG_MAGIC_LEN) == 0, "the blob starts with the magic");
    check(blob[len - 1] == '\n', "the blob ends with a newline");
    check(strchr(blob, '\n') == blob + TW_CONFIG_MAGIC_LEN - 1, "the blob is one line");

    check(tw_config_embed_file(&source, TEMP_BLOB, err, sizeof(err)) == 0, "the blob writes to a file");
    tw_settings_defaults(&loaded);
    int found = tw_config_load_embedded(&loaded, TEMP_BLOB, err, sizeof(err));
    check(found == 1, "the blob is found again");
    check(strcmp(loaded.username_template, source.username_template) == 0, "the template round-trips");
    check(loaded.fps == source.fps, "fps round-trips");
    check(loaded.turbo == source.turbo, "turbo round-trips");
    check(loaded.interpolation == source.interpolation, "interpolation round-trips");
    check(loaded.fencing == source.fencing, "fencing round-trips");
    check(loaded.misc_limits == source.misc_limits, "misc limits round-trip");
    check(loaded.max_clones == source.max_clones, "the clone limit round-trips");
    check(loaded.stage_width == source.stage_width && loaded.stage_height == source.stage_height,
          "the stage size round-trips");
    check(loaded.pointer_lock == source.pointer_lock, "pointer lock round-trips");
    check(loaded.debug == source.debug, "the debugger flag round-trips");
    check(loaded.high_quality_pen == source.high_quality_pen, "the pen flag round-trips");
    check(loaded.warp_timer == source.warp_timer, "the warp timer round-trips");
    remove(TEMP_BLOB);
}

static void test_embed_edges(void)
{
    tw_settings settings;
    char blob[1024];
    char err[256] = {0};
    tw_settings_defaults(&settings);

    check(tw_config_embed(&settings, blob, 8) < 0, "a buffer that is too small is rejected");
    check(tw_config_embed(&settings, NULL, 0) < 0, "a NULL buffer is rejected");

    /* A name with a quote and a backslash must survive the JSON round-trip. */
    snprintf(settings.username_template, sizeof(settings.username_template), "a\"b\\c");
    check(tw_config_embed(&settings, blob, sizeof(blob)) > 0, "an awkward name serialises");
    check(tw_config_embed_file(&settings, TEMP_BLOB, err, sizeof(err)) == 0, "and writes");
    tw_settings loaded;
    tw_settings_defaults(&loaded);
    check(tw_config_load_embedded(&loaded, TEMP_BLOB, err, sizeof(err)) == 1, "and reads back");
    check(strcmp(loaded.username_template, "a\"b\\c") == 0, "quotes and backslashes round-trip");
    remove(TEMP_BLOB);

    /* A plain file has no blob. */
    check(write_text(TEMP_BLOB, "not an executable\n") == 0, "a plain file is writable");
    tw_settings_defaults(&loaded);
    check(tw_config_load_embedded(&loaded, TEMP_BLOB, err, sizeof(err)) == 0, "a plain file has no blob");
    remove(TEMP_BLOB);

    /* Trailing bytes after the blob, as the payload footer would be. */
    check(write_text(TEMP_BLOB, "TWCFG1\n{\"fps\":90}\n0123456789abcdef") == 0, "a framed blob is writable");
    tw_settings_defaults(&loaded);
    check(tw_config_load_embedded(&loaded, TEMP_BLOB, err, sizeof(err)) == 1, "the blob is found before trailing bytes");
    check(loaded.fps == 90, "the blob before trailing bytes applies");
    remove(TEMP_BLOB);

    /* A malformed blob is an error, not a silent default. */
    check(write_text(TEMP_BLOB, "TWCFG1\n{\"fps\":\n") == 0, "a broken blob is writable");
    tw_settings_defaults(&loaded);
    check(tw_config_load_embedded(&loaded, TEMP_BLOB, err, sizeof(err)) < 0, "a broken blob is an error");
    remove(TEMP_BLOB);
}

static void test_finalize(void)
{
    tw_settings settings;
    tw_settings_defaults(&settings);
    snprintf(settings.username_template, sizeof(settings.username_template), "player####");
    tw_username_seed(9);
    tw_config_finalize(&settings);
    check(strlen(settings.username) == 10, "finalize resolves the default template");
    check(strncmp(settings.username, "player", 6) == 0, "finalize keeps the literal prefix");

    tw_settings_defaults(&settings);
    snprintf(settings.username_template, sizeof(settings.username_template), "Capybara");
    tw_config_finalize(&settings);
    check(strcmp(settings.username, "Capybara") == 0, "finalize passes a fixed name through");

    tw_settings_defaults(&settings);
    settings.username_template[0] = '\0';
    tw_config_finalize(&settings);
    check(strlen(settings.username) == 10, "finalize substitutes the default for an empty template");

    tw_settings_defaults(&settings);
    memset(settings.username_template, 'A', sizeof(settings.username_template) - 1);
    settings.username_template[sizeof(settings.username_template) - 1] = '\0';
    tw_config_finalize(&settings);
    check(strlen(settings.username) == TW_USERNAME_MAX, "finalize cuts an over-long template");

    tw_settings_defaults(&settings);
    settings.fps = 999;
    settings.max_clones = 999;
    settings.stage_width = 3;
    settings.stage_height = 3;
    tw_config_finalize(&settings);
    check(settings.fps == 250, "finalize clamps the frame rate");
    check(settings.max_clones == 300, "finalize clamps the clone limit");
    check(settings.stage_width == 2 && settings.stage_height == 2, "finalize repairs the stage size");
}

int main(void)
{
    test_defaults();
    test_cli_flags();
    test_cli_set();
    test_cli_errors();
    test_cli_leaves_unknown();
    test_settings_file();
    test_embed_round_trip();
    test_embed_edges();
    test_finalize();
    if (failures != 0) {
        printf("%d failure(s)\n", failures);
        return 1;
    }
    printf("OK config: defaults, cli, file, embed round-trip, finalize\n");
    return 0;
}
