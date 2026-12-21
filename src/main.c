/* s2l -- C command-line entry point for the Scratch <-> Lua toolchain.
 *
 * The translators are being ported from the Python oracle.  This binary
 * currently provides the shared .sb3 reader and `sb3info`; `decompile`,
 * `compile` and `run` are wired as the C translators land.
 */
#include "common/cJSON.h"
#include "common/miniz.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void usage(FILE *out) {
  fprintf(out,
          "usage: s2l <command> [options]\n"
          "  s2l version\n"
          "  s2l sb3info project.sb3\n"
          "  s2l decompile project.sb3 -o DIR\n"
          "  s2l compile project.lua -o project.sb3\n"
          "  s2l run project.lua|project.sb3 [--frames N] [--trace]\n");
}

static int read_zip_entry(const char *path, const char *entry, char **out,
                          size_t *out_size) {
  mz_zip_archive zip;
  memset(&zip, 0, sizeof(zip));
  if (!mz_zip_reader_init_file(&zip, path, 0)) {
    fprintf(stderr, "s2l: cannot open %s\n", path);
    return 0;
  }
  int index = mz_zip_reader_locate_file(&zip, entry, NULL, 0);
  if (index < 0) {
    fprintf(stderr, "s2l: %s has no %s\n", path, entry);
    mz_zip_reader_end(&zip);
    return 0;
  }
  size_t size = 0;
  void *data = mz_zip_reader_extract_to_heap(&zip, (mz_uint)index, &size, 0);
  mz_zip_reader_end(&zip);
  if (data == NULL) {
    fprintf(stderr, "s2l: cannot extract %s\n", entry);
    return 0;
  }
  *out = (char *)data;
  *out_size = size;
  return 1;
}

static int cmd_sb3info(const char *path) {
  char *json = NULL;
  size_t size = 0;
  if (!read_zip_entry(path, "project.json", &json, &size)) return 1;
  cJSON *root = cJSON_ParseWithLength(json, size);
  free(json);
  if (root == NULL) {
    fprintf(stderr, "s2l: project.json is not valid JSON\n");
    return 1;
  }
  cJSON *targets = cJSON_GetObjectItemCaseSensitive(root, "targets");
  int count = cJSON_GetArraySize(targets);
  printf("{\"targets\":%d,\"names\":[", count);
  for (int i = 0; i < count; i++) {
    cJSON *target = cJSON_GetArrayItem(targets, i);
    cJSON *name = cJSON_GetObjectItemCaseSensitive(target, "name");
    if (i) printf(",");
    printf("%s", cJSON_IsString(name) ? cJSON_GetStringValue(name) : "");
  }
  printf("]}\n");
  cJSON_Delete(root);
  return 0;
}

int main(int argc, char **argv) {
  if (argc < 2) {
    usage(stderr);
    return 2;
  }
  const char *command = argv[1];
  if (strcmp(command, "version") == 0) {
    printf("s2l 0.1.0 (C)\n");
    return 0;
  }
  if (strcmp(command, "sb3info") == 0) {
    if (argc < 3) {
      usage(stderr);
      return 2;
    }
    return cmd_sb3info(argv[2]);
  }
  if (strcmp(command, "decompile") == 0 || strcmp(command, "compile") == 0 ||
      strcmp(command, "run") == 0) {
    fprintf(stderr,
            "s2l: the C %s translator is not linked yet; the Python oracle is "
            "still the reference during the port\n",
            command);
    return 3;
  }
  usage(stderr);
  return 2;
}
