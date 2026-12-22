#ifndef HOST_PROJECT_INTERNAL_H
#define HOST_PROJECT_INTERNAL_H

#include "host_project.h"
#include "host_json.h"

#include <stddef.h>
#include <stdint.h>

void project_set_err(char *err, size_t errlen, const char *fmt, const char *a, const char *b);
int project_file_exists(const char *path);
int project_dir_exists(const char *path);
int project_read_file(const char *path, uint8_t **out, size_t *out_len, char *err, size_t errlen);
const char *project_asset_extension(const char *name);
void project_copy_str(char *dst, size_t cap, const char *src);
const char *project_asset_basename(const char *name);
int project_asset_add(host_project *project, const char *name, const uint8_t *data, size_t len);
int project_asset_index_of(const host_project *project, const char *name);

int project_from_json(const hj_value *root, host_project *project, char *err, size_t errlen);
int load_project_lua(const char *path, host_project *project, char *err, size_t errlen);
int load_assets_from_dir(const char *assets_dir, host_project *project, char *err, size_t errlen);
int project_from_sb3_bytes(const uint8_t *bytes, size_t len, host_project *project,
                           char *err, size_t errlen);

#endif
