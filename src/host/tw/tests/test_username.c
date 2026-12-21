#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_json.h"
#include "tw/tw_username.h"

/* Checks the username resolver against the behaviour measured from TurboWarp's
 * real VM (see tools/tw-parity-username). The fixture file records what the VM
 * returned for each template; this program checks the C resolver against the
 * same expectations, so a change in either side shows up here. */

static int failures;

static void check(int ok, const char *what)
{
    if (!ok) {
        printf("FAIL %s\n", what);
        failures++;
    }
}

/* '#' in `shape` matches any decimal digit, every other byte must be equal. */
static int matches_shape(const char *value, const char *shape)
{
    size_t i = 0;
    for (; value[i] != '\0' && shape[i] != '\0'; i++) {
        if (shape[i] == '#') {
            if (value[i] < '0' || value[i] > '9') {
                return 0;
            }
        } else if (value[i] != shape[i]) {
            return 0;
        }
    }
    return value[i] == '\0' && shape[i] == '\0';
}

static int is_utf8(const char *text)
{
    const unsigned char *s = (const unsigned char *)text;
    size_t len = strlen(text);
    size_t at = 0;
    while (at < len) {
        unsigned char c = s[at];
        int step;
        if (c < 0x80) {
            step = 1;
        } else if (c >= 0xC2 && c <= 0xDF) {
            step = 2;
        } else if (c >= 0xE0 && c <= 0xEF) {
            step = 3;
        } else if (c >= 0xF0 && c <= 0xF4) {
            step = 4;
        } else {
            return 0;
        }
        if (at + (size_t)step > len) {
            return 0;
        }
        for (int i = 1; i < step; i++) {
            if ((s[at + (size_t)i] & 0xC0) != 0x80) {
                return 0;
            }
        }
        at += (size_t)step;
    }
    return 1;
}

static void test_default_template(void)
{
    char out[64];
    tw_username_seed(1);
    int len = tw_username_resolve(NULL, out, sizeof(out));
    check(len == 10, "default template resolves to 10 bytes");
    check(matches_shape(out, "player####"), "default template is player + four digits");
    check(strncmp(out, "player", 6) == 0, "default template keeps the literal prefix");

    tw_username_seed(1);
    len = tw_username_resolve("", out, sizeof(out));
    check(len == 10 && matches_shape(out, "player####"), "empty template resolves the default");
}

static void test_determinism(void)
{
    char first[64];
    char second[64];
    char other[64];
    tw_username_seed(7);
    tw_username_resolve("player####", first, sizeof(first));
    tw_username_seed(7);
    tw_username_resolve("player####", second, sizeof(second));
    check(strcmp(first, second) == 0, "the same seed reproduces the same name");

    int differed = 0;
    for (unsigned seed = 1; seed <= 8; seed++) {
        tw_username_seed(seed);
        tw_username_resolve("player####", other, sizeof(other));
        if (strcmp(other, first) != 0) {
            differed = 1;
        }
    }
    check(differed, "different seeds produce different names");

    unsigned state_a = tw_username_seed_value(42);
    unsigned state_b = tw_username_seed_value(42);
    char a[64];
    char b[64];
    tw_username_resolve_state("x####", &state_a, a, sizeof(a));
    tw_username_resolve_state("x####", &state_b, b, sizeof(b));
    check(strcmp(a, b) == 0, "explicit generator states are reproducible");
    check(state_a == state_b, "explicit generator states advance identically");
}

static void test_fixed_names(void)
{
    char out[64];
    tw_username_seed(3);
    tw_username_resolve("Capybara", out, sizeof(out));
    check(strcmp(out, "Capybara") == 0, "a name without '#' passes through unchanged");

    tw_username_resolve("user-##-x", out, sizeof(out));
    check(matches_shape(out, "user-##-x"), "only '#' becomes a digit");

    tw_username_resolve("🐹玩家", out, sizeof(out));
    check(strcmp(out, "🐹玩家") == 0, "unicode passes through unchanged");
    check(is_utf8(out), "unicode result is valid UTF-8");
}

static void test_long_names(void)
{
    char name[128];
    char out[64];
    char err[128];
    memset(name, 'A', 100);
    name[100] = '\0';

    tw_username_seed(5);
    int len = tw_username_resolve(name, out, sizeof(out));
    check(len == TW_USERNAME_MAX, "a 100-byte name is cut to the field size");
    check(strlen(out) == TW_USERNAME_MAX, "the cut name is NUL terminated in range");
    check(tw_username_validate(name, err, sizeof(err)) != 0, "a 100-byte name fails validation");
    check(strstr(err, "100") != NULL, "the validation message reports the length");
    check(tw_username_validate(out, err, sizeof(err)) == 0, "the cut name validates");

    /* Twenty 4-byte emoji are 80 bytes; the cut must land on a boundary. */
    char emoji[128];
    size_t at = 0;
    for (int i = 0; i < 20; i++) {
        memcpy(emoji + at, "🐹", 4);
        at += 4;
    }
    emoji[at] = '\0';
    len = tw_username_resolve(emoji, out, sizeof(out));
    check(len == 60, "an 80-byte unicode name is cut to 60 bytes");
    check(is_utf8(out), "the cut lands on a UTF-8 boundary");
    check(tw_username_validate(out, err, sizeof(err)) == 0, "the cut unicode name validates");
}

static void test_validator(void)
{
    char err[128];
    char name[80];
    check(tw_username_validate(NULL, err, sizeof(err)) != 0, "NULL fails validation");
    check(tw_username_validate("", err, sizeof(err)) != 0, "the empty name fails validation");
    check(strstr(err, "empty") != NULL, "the empty message says so");

    memset(name, 'b', TW_USERNAME_MAX);
    name[TW_USERNAME_MAX] = '\0';
    check(tw_username_validate(name, err, sizeof(err)) == 0, "a name at the limit validates");

    name[TW_USERNAME_MAX] = 'b';
    name[TW_USERNAME_MAX + 1] = '\0';
    check(tw_username_validate(name, err, sizeof(err)) != 0, "a name one byte over fails");

    check(tw_username_validate("\xC3\x28", err, sizeof(err)) != 0, "a broken UTF-8 name fails");
    check(tw_username_validate("\xED\xA0\x80", err, sizeof(err)) != 0, "a surrogate fails");
    check(tw_username_validate("\xC0\xAF", err, sizeof(err)) != 0, "an overlong form fails");
}

static void test_copy(void)
{
    char out[8];
    check(tw_username_copy("abc", out, sizeof(out)) == 3 && strcmp(out, "abc") == 0,
          "copy keeps a short name");
    check(tw_username_copy("abcdefghij", out, sizeof(out)) == 7 && strcmp(out, "abcdefg") == 0,
          "copy cuts to outlen - 1");
    check(tw_username_copy("🐹🐹", out, sizeof(out)) == 4, "copy cuts on a UTF-8 boundary");
    check(tw_username_copy("", out, sizeof(out)) == 0 && out[0] == '\0', "copy of empty is empty");
}

static char *read_file(const char *path, size_t *out_len)
{
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        return NULL;
    }
    fseek(file, 0, SEEK_END);
    long size = ftell(file);
    rewind(file);
    if (size < 0) {
        fclose(file);
        return NULL;
    }
    char *data = (char *)malloc((size_t)size + 1);
    if (data == NULL) {
        fclose(file);
        return NULL;
    }
    size_t got = fread(data, 1, (size_t)size, file);
    fclose(file);
    data[got] = '\0';
    *out_len = got;
    return data;
}

static void run_fixture(const char *path)
{
    size_t len = 0;
    char *text = read_file(path, &len);
    if (text == NULL) {
        printf("FAIL cannot read fixture %s\n", path);
        failures++;
        return;
    }
    char err[256] = {0};
    hj_value *root = hj_parse(text, len, err, sizeof(err));
    free(text);
    if (root == NULL) {
        printf("FAIL fixture %s: %s\n", path, err);
        failures++;
        return;
    }
    const hj_value *cases = hj_get(root, "cases");
    int count = hj_count(cases);
    check(count > 0, "the fixture has cases");
    for (int i = 0; i < count; i++) {
        const hj_value *item = hj_at(cases, i);
        const char *name = hj_str(hj_get(item, "name"), "?");
        const char *template = hj_str(hj_get(item, "template"), "");
        const char *kind = hj_str(hj_get(item, "kind"), "");
        const char *shape = hj_str(hj_get(item, "shape"), NULL);
        const char *expected = hj_str(hj_get(item, "expected"), NULL);
        char out[64];
        char label[160];
        tw_username_seed(11);
        int got = tw_username_resolve(template, out, sizeof(out));
        if (strcmp(kind, "fixed") == 0) {
            snprintf(label, sizeof(label), "fixture %s: fixed name is identical", name);
            check(expected != NULL && strcmp(out, expected) == 0, label);
        } else if (strcmp(kind, "digits") == 0 || strcmp(kind, "default") == 0) {
            snprintf(label, sizeof(label), "fixture %s: matches the VM shape", name);
            check(shape != NULL && matches_shape(out, shape), label);
        } else if (strcmp(kind, "too_long") == 0) {
            snprintf(label, sizeof(label), "fixture %s: over-long name is cut and rejected", name);
            check(got == TW_USERNAME_MAX, label);
            check(tw_username_validate(template, err, sizeof(err)) != 0, label);
        } else {
            snprintf(label, sizeof(label), "fixture %s: unknown kind %s", name, kind);
            check(0, label);
        }
    }
    hj_free(root);
}

static void emit_fixture(const char *path)
{
    size_t len = 0;
    char *text = read_file(path, &len);
    if (text == NULL) {
        printf("cannot read fixture %s\n", path);
        return;
    }
    char err[256] = {0};
    hj_value *root = hj_parse(text, len, err, sizeof(err));
    free(text);
    if (root == NULL) {
        printf("fixture %s: %s\n", path, err);
        return;
    }
    const hj_value *cases = hj_get(root, "cases");
    for (int i = 0; i < hj_count(cases); i++) {
        const hj_value *item = hj_at(cases, i);
        const char *name = hj_str(hj_get(item, "name"), "?");
        const char *template = hj_str(hj_get(item, "template"), "");
        char out[64];
        tw_username_seed(11);
        tw_username_resolve(template, out, sizeof(out));
        printf("%s\t%s\n", name, out);
    }
    hj_free(root);
}

static void usage(void)
{
    printf("test_username [--fixtures PATH] [--emit PATH] [--resolve TEMPLATE [--seed N]]\n");
}

int main(int argc, char **argv)
{
    const char *fixture = NULL;
    const char *emit = NULL;
    const char *resolve = NULL;
    unsigned seed = 0;
    int have_seed = 0;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--fixtures") == 0 && i + 1 < argc) {
            fixture = argv[++i];
        } else if (strcmp(argv[i], "--emit") == 0 && i + 1 < argc) {
            emit = argv[++i];
        } else if (strcmp(argv[i], "--resolve") == 0 && i + 1 < argc) {
            resolve = argv[++i];
        } else if (strcmp(argv[i], "--seed") == 0 && i + 1 < argc) {
            seed = (unsigned)strtoul(argv[++i], NULL, 10);
            have_seed = 1;
        } else {
            usage();
            return 2;
        }
    }
    if (emit != NULL) {
        emit_fixture(emit);
        return 0;
    }
    if (resolve != NULL) {
        char out[64];
        if (have_seed) {
            tw_username_seed(seed);
        }
        tw_username_resolve(resolve, out, sizeof(out));
        printf("%s\n", out);
        return 0;
    }

    test_default_template();
    test_determinism();
    test_fixed_names();
    test_long_names();
    test_validator();
    test_copy();
    if (fixture != NULL) {
        run_fixture(fixture);
    } else {
        printf("note: no --fixtures path, skipping the recorded VM cases\n");
    }
    if (failures != 0) {
        printf("%d failure(s)\n", failures);
        return 1;
    }
    printf("OK username: default, determinism, fixed, long, unicode, validator\n");
    return 0;
}
