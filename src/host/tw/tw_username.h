#ifndef TW_USERNAME_H
#define TW_USERNAME_H

#include <stddef.h>

/* The value `sensing_username` reports.
 *
 * Reference: TurboWarp/packager src/packager/packager.js:1492
 *
 *   scaffolding.setUsername(<username>.replace(/#/g, () => Math.floor(Math.random() * 10)));
 *
 * and TurboWarp/scratch-vm src/io/userData.js, which stores whatever string is
 * posted to it and returns it unchanged from getUsername(). The VM itself does
 * no expansion, no validation and no defaulting: an empty string posted to it
 * stays empty, and a 100-byte name stays 100 bytes.
 *
 * So the only transformation TurboWarp performs is the packager's: every '#'
 * becomes one random decimal digit and every other byte passes through. That
 * is exactly what tw_username_resolve() does. The host adds two policies on
 * top, because the value lives in the fixed-size tw_settings.username field:
 *
 *   - an empty template resolves to the packager's default "player####";
 *   - a template longer than TW_USERNAME_MAX bytes is cut on a UTF-8 boundary
 *     instead of being kept whole (see tw_username_validate, which reports the
 *     over-long name so the caller can warn).
 *
 * Both are deliberate divergences from TurboWarp and are covered by the parity
 * harness in tools/tw-parity-username. */

#define TW_USERNAME_MAX 63
#define TW_USERNAME_DEFAULT "player####"

/* Seed the process-wide generator tw_username_resolve() uses. The same seed
 * reproduces the same digits, which is what the tests and the parity harness
 * rely on. Without a seed the generator starts from the clock, so two runs of
 * a packaged .exe get different names the way TurboWarp's do. */
void tw_username_seed(unsigned seed);

/* Turn any seed into a usable generator state (zero is not a valid state). */
unsigned tw_username_seed_value(unsigned seed);

/* Expand every '#' in `template` to a random digit and write the result to
 * `out`. A NULL or empty template resolves TW_USERNAME_DEFAULT. The result is
 * cut on a UTF-8 boundary when it does not fit. Returns the number of bytes
 * written, which is never more than outlen - 1. */
int tw_username_resolve(const char *template, char *out, size_t outlen);

/* Same, but with a caller-owned generator state, so a test can resolve several
 * templates without touching the process-wide seed. `*state` must be non-zero;
 * tw_username_seed_value() turns any seed into one. */
int tw_username_resolve_state(const char *template, unsigned *state, char *out, size_t outlen);

/* Check a resolved name: non-empty, at most TW_USERNAME_MAX bytes, and valid
 * UTF-8. Returns 0 when the name is usable, -1 with a message otherwise. */
int tw_username_validate(const char *name, char *err, size_t errlen);

/* Copy `name` into `out`, cutting on a UTF-8 boundary when it does not fit.
 * Returns the number of bytes written. */
size_t tw_username_copy(const char *name, char *out, size_t outlen);

#endif
