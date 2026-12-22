#ifndef S2L_CLI_FILES_H
#define S2L_CLI_FILES_H

#include <stddef.h>

int path_exists(const char *path);
const char *path_basename(const char *path);
char *path_copy(const char *path);
void ensure_dirs(const char *path);
void ensure_parent_dirs(const char *path);

int make_temp_workspace(char *out, size_t n, const char *tag);
void remove_tree_local(const char *path);
int copy_file_local(const char *src, const char *dst);
int copy_tree_local(const char *src, const char *dst);
int find_root_from_local(const char *start, char *out, size_t n);
int locate_root(char *out, size_t n, int argc, char **argv);
void copy_stdlib_into(const char *out_dir, int argc, char **argv);

#endif
