#ifndef TW_CONFIG_H
#define TW_CONFIG_H

#include <stddef.h>

#include "tw_settings.h"

/* The config surface for the C host and the packaged .exe.
 *
 * Three sources feed one tw_settings, applied in this order:
 *
 *   1. build-time defaults embedded in a packaged .exe (tw_config_load_embedded)
 *   2. a settings file named on the command line (tw_config_load)
 *   3. command-line overrides (tw_config_apply_cli)
 *
 * tw_config_finalize() then validates the result and resolves the username.
 * Nothing here reads the clock or the environment, so a run is reproducible
 * from its inputs alone. */

/* Read a settings file into `settings`. Delegates to tw_settings_load, so the
 * file is a JSON object using either the packager's camelCase option names or
 * snake_case; unknown keys are ignored. Returns 0 on success, -1 with a
 * message in `err`. */
int tw_config_load(tw_settings *settings, const char *path, char *err, size_t errlen);

/* Apply the options this module owns from argv[1..argc-1], in order, so a
 * later option overrides an earlier one. Recognised:
 *
 *   --config FILE          load FILE (same as tw_config_load)
 *   --set key=value        one tw_settings_set override, repeatable
 *   --username NAME        the username template, '#' expands to a digit
 *   --fps N                frame rate; 0 means the display refresh rate
 *   --turbo / --no-turbo
 *   --interpolation / --no-interpolation
 *   --fencing / --no-fencing
 *   --misc-limits / --no-misc-limits
 *   --max-clones N
 *   --stage WxH            stage size, for example 480x360
 *   --pointerlock
 *   --debug / --no-debug
 *
 * Anything else is left untouched, so the caller can parse its own options
 * from the same argv. `*consumed` receives the number of argv entries this
 * function recognised, counting each option and its value; the caller can use
 * it to reject leftovers. Returns 0 on success, -1 with a message in `err`. */
int tw_config_apply_cli(tw_settings *settings, int argc, char **argv, int *consumed, char *err,
                        size_t errlen);

/* ------------------------------------------------------------------------- */
/* Build-time defaults for a packaged .exe                                   */
/* ------------------------------------------------------------------------- */

/* A packaged executable is the host image, then the payload, then host_pack's
 * 16-byte footer ("S2LHOST1"). The packager appends the config blob to the
 * payload bytes, immediately before that footer, and includes it in the
 * footer's payload length:
 *
 *   host.exe | payload.zip | TWCFG1\n{...}\n | <payload length><"S2LHOST1">
 *
 * host_zip finds the archive's end-of-central-directory by scanning backwards,
 * so the trailing blob does not disturb the archive, and a host built without
 * this module still runs the same .exe.
 *
 * The blob itself is one line:
 *
 *   "TWCFG1\n" <json> "\n"
 *
 * where <json> is a compact JSON object using the same keys tw_settings_load
 * accepts. The magic lets tw_config_load_embedded find the blob by scanning
 * the tail of the executable, which is why the blob must stay within
 * TW_CONFIG_SCAN bytes of the end. */

#define TW_CONFIG_MAGIC "TWCFG1\n"
#define TW_CONFIG_MAGIC_LEN 7
#define TW_CONFIG_SCAN 65536

/* Serialise `settings` to the blob described above. Returns the blob length in
 * bytes, excluding the terminating NUL, or -1 when `buflen` is too small. */
int tw_config_embed(const tw_settings *settings, char *buffer, size_t buflen);

/* Write the blob to `path` so the packager can append it to an executable.
 * Returns 0 on success, -1 with a message in `err`. */
int tw_config_embed_file(const tw_settings *settings, const char *path, char *err, size_t errlen);

/* Read the blob back and apply it to `settings`. `path` NULL means the running
 * executable. Returns 1 when a blob was found and applied, 0 when there is
 * none, -1 on a malformed blob or an unreadable file. */
int tw_config_load_embedded(tw_settings *settings, const char *path, char *err, size_t errlen);

/* Validate the settings and resolve the username template into the value
 * `sensing_username` reports. Call once, after every source has been applied. */
void tw_config_finalize(tw_settings *settings);

#endif
