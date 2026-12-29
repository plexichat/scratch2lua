#include "tw_username.h"

#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#else
#include "host_posix.h"
#endif

/* xorshift32. Small, seedable and good enough for picking decimal digits; the
 * point is reproducibility, not cryptographic quality. */
static unsigned g_username_state;

unsigned tw_username_seed_value(unsigned seed)
{
    /* Zero is the one state xorshift cannot leave, so map it to a constant. */
    return seed != 0 ? seed : 0x9E3779B9u;
}

void tw_username_seed(unsigned seed)
{
    g_username_state = tw_username_seed_value(seed);
}

static unsigned next_state(unsigned *state)
{
    unsigned x = *state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    *state = x;
    return x;
}

static unsigned next_digit(unsigned *state)
{
    /* The high bits of xorshift32 are the well-mixed ones; the modulo bias over
     * ten values is far below anything a username can observe. */
    return (next_state(state) >> 8) % 10u;
}

static unsigned *global_state(void)
{
    if (g_username_state == 0) {
        /* TurboWarp picks the digits with Math.random(), so two runs of the
         * same packaged project get different names. time() alone has
         * one-second resolution and would repeat within a second, so mix in a
         * millisecond clock where the platform has one. */
        unsigned seed = (unsigned)time(NULL) ^ (unsigned)(uintptr_t)&g_username_state;
#ifdef _WIN32
        seed ^= (unsigned)GetTickCount64() * 2654435761u;
#else
        seed ^= (unsigned)(host_seconds() * 1000.0) * 2654435761u;
#endif
        g_username_state = tw_username_seed_value(seed);
    }
    return &g_username_state;
}

/* Length of the UTF-8 sequence starting at s, or -1 when it is malformed.
 * Rejects overlong forms, surrogates and anything above U+10FFFF, so a name
 * that passes is safe to cut at any sequence boundary. */
static int utf8_step(const unsigned char *s, size_t remaining)
{
    unsigned char c = s[0];
    if (c < 0x80) {
        return 1;
    }
    if (c >= 0xC2 && c <= 0xDF) {
        if (remaining < 2 || (s[1] & 0xC0) != 0x80) {
            return -1;
        }
        return 2;
    }
    if (c >= 0xE0 && c <= 0xEF) {
        if (remaining < 3 || (s[1] & 0xC0) != 0x80 || (s[2] & 0xC0) != 0x80) {
            return -1;
        }
        if (c == 0xE0 && s[1] < 0xA0) {
            return -1;
        }
        if (c == 0xED && s[1] > 0x9F) {
            return -1;
        }
        return 3;
    }
    if (c >= 0xF0 && c <= 0xF4) {
        if (remaining < 4 || (s[1] & 0xC0) != 0x80 || (s[2] & 0xC0) != 0x80 ||
            (s[3] & 0xC0) != 0x80) {
            return -1;
        }
        if (c == 0xF0 && s[1] < 0x90) {
            return -1;
        }
        if (c == 0xF4 && s[1] > 0x8F) {
            return -1;
        }
        return 4;
    }
    return -1;
}

static int utf8_valid(const char *text, size_t len)
{
    const unsigned char *s = (const unsigned char *)text;
    size_t at = 0;
    while (at < len) {
        int step = utf8_step(s + at, len - at);
        if (step < 0) {
            return 0;
        }
        at += (size_t)step;
    }
    return 1;
}

size_t tw_username_copy(const char *name, char *out, size_t outlen)
{
    if (outlen == 0) {
        return 0;
    }
    if (name == NULL) {
        out[0] = '\0';
        return 0;
    }
    size_t limit = outlen - 1;
    size_t total = strlen(name);
    size_t used = 0;
    while (used < total) {
        int step = utf8_step((const unsigned char *)name + used, total - used);
        if (step < 0 || used + (size_t)step > limit) {
            break;
        }
        used += (size_t)step;
    }
    memcpy(out, name, used);
    out[used] = '\0';
    return used;
}

int tw_username_resolve_state(const char *template, unsigned *state, char *out, size_t outlen)
{
    if (outlen == 0) {
        return 0;
    }
    const char *text = (template != NULL && template[0] != '\0') ? template : TW_USERNAME_DEFAULT;
    size_t limit = outlen - 1;
    size_t total = strlen(text);
    size_t used = 0;
    size_t at = 0;
    while (at < total) {
        int step = utf8_step((const unsigned char *)text + at, total - at);
        if (step < 0 || used + (size_t)step > limit) {
            break;
        }
        if (step == 1 && text[at] == '#') {
            out[used++] = (char)('0' + next_digit(state));
        } else {
            memcpy(out + used, text + at, (size_t)step);
            used += (size_t)step;
        }
        at += (size_t)step;
    }
    out[used] = '\0';
    return (int)used;
}

int tw_username_resolve(const char *template, char *out, size_t outlen)
{
    return tw_username_resolve_state(template, global_state(), out, outlen);
}

int tw_username_validate(const char *name, char *err, size_t errlen)
{
    if (name == NULL || name[0] == '\0') {
        snprintf(err, errlen, "username is empty");
        return -1;
    }
    size_t len = strlen(name);
    if (len > TW_USERNAME_MAX) {
        snprintf(err, errlen, "username is %zu bytes, the limit is %d", len, TW_USERNAME_MAX);
        return -1;
    }
    if (!utf8_valid(name, len)) {
        snprintf(err, errlen, "username is not valid UTF-8");
        return -1;
    }
    return 0;
}
