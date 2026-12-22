/* Filesystem and workspace helpers for the s2l CLI host. */

#include "cli_files.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#ifdef _WIN32
#include <direct.h>
#include <windows.h>
#define s2l_mkdir_one(path) _mkdir(path)
#else
#include <dirent.h>
#include <unistd.h>
#define s2l_mkdir_one(path) mkdir(path, 0777)
#endif

int path_exists(const char *path) {
  struct stat st;
  return stat(path, &st) == 0;
}

const char *path_basename(const char *path) {
  const char *slash = strrchr(path, '/');
  const char *back = strrchr(path, '\\');
  if (back > slash) slash = back;
  return slash ? slash + 1 : path;
}

char *path_copy(const char *path) {
  size_t n = strlen(path);
  char *copy = (char *)malloc(n + 1);
  if (!copy) {
    fprintf(stderr, "s2l: out of memory\n");
    exit(1);
  }
  memcpy(copy, path, n + 1);
  return copy;
}

void ensure_dirs(const char *path) {
  char *tmp = path_copy(path);
  for (char *p = tmp + 1; *p; p++) {
    if (*p == '/' || *p == '\\') {
      char sep = *p;
      *p = '\0';
      if (tmp[0] && !(strlen(tmp) == 2 && tmp[1] == ':')) s2l_mkdir_one(tmp);
      *p = sep;
    }
  }
  if (tmp[0]) s2l_mkdir_one(tmp);
  free(tmp);
}

void ensure_parent_dirs(const char *path) {
  char *tmp = path_copy(path);
  char *slash = strrchr(tmp, '/');
  char *back = strrchr(tmp, '\\');
  if (back > slash) slash = back;
  if (slash) {
    *slash = '\0';
    if (tmp[0] && !path_exists(tmp)) ensure_dirs(tmp);
  }
  free(tmp);
}

int make_temp_workspace(char *out, size_t n, const char *tag) {
#ifdef _WIN32
  char base[MAX_PATH];
  DWORD k = GetTempPathA(MAX_PATH, base);
  if (k == 0 || k >= sizeof(base)) return 0;
  snprintf(out, n, "%ss2l-%s-%lu", base, tag, (unsigned long)GetCurrentProcessId());
  CreateDirectoryA(out, NULL);
  return 1;
#else
  snprintf(out, n, "/tmp/s2l-%s-%d", tag, (int)getpid());
  s2l_mkdir_one(out);
  return 1;
#endif
}

void remove_tree_local(const char *path) {
#ifdef _WIN32
  char pattern[1200];
  WIN32_FIND_DATAA fd;
  HANDLE h;
  snprintf(pattern, sizeof(pattern), "%s\\*", path);
  h = FindFirstFileA(pattern, &fd);
  if (h == INVALID_HANDLE_VALUE) {
    RemoveDirectoryA(path);
    return;
  }
  do {
    if (strcmp(fd.cFileName, ".") == 0 || strcmp(fd.cFileName, "..") == 0) continue;
    char sub[1200];
    snprintf(sub, sizeof(sub), "%s\\%s", path, fd.cFileName);
    if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) remove_tree_local(sub);
    else DeleteFileA(sub);
  } while (FindNextFileA(h, &fd));
  FindClose(h);
  RemoveDirectoryA(path);
#else
  DIR *dir = opendir(path);
  if (dir) {
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
      if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) continue;
      char sub[1200];
      snprintf(sub, sizeof(sub), "%s/%s", path, entry->d_name);
      struct stat st;
      if (stat(sub, &st) == 0 && S_ISDIR(st.st_mode)) remove_tree_local(sub);
      else unlink(sub);
    }
    closedir(dir);
  }
  rmdir(path);
#endif
}

int copy_file_local(const char *src, const char *dst) {
  FILE *in = fopen(src, "rb");
  if (!in) return 0;
  FILE *out = fopen(dst, "wb");
  if (!out) {
    fclose(in);
    return 0;
  }
  char buf[16384];
  size_t got;
  int ok = 1;
  while ((got = fread(buf, 1, sizeof(buf), in)) > 0) {
    if (fwrite(buf, 1, got, out) != got) {
      ok = 0;
      break;
    }
  }
  fclose(in);
  if (fclose(out) != 0) ok = 0;
  return ok;
}

int copy_tree_local(const char *src, const char *dst) {
  s2l_mkdir_one(dst);
#ifdef _WIN32
  char pattern[1200];
  WIN32_FIND_DATAA fd;
  snprintf(pattern, sizeof(pattern), "%s\\*", src);
  HANDLE h = FindFirstFileA(pattern, &fd);
  if (h == INVALID_HANDLE_VALUE) return 0;
  do {
    if (strcmp(fd.cFileName, ".") == 0 || strcmp(fd.cFileName, "..") == 0) continue;
    char from[1200], to[1200];
    snprintf(from, sizeof(from), "%s\\%s", src, fd.cFileName);
    snprintf(to, sizeof(to), "%s\\%s", dst, fd.cFileName);
    if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) copy_tree_local(from, to);
    else copy_file_local(from, to);
  } while (FindNextFileA(h, &fd));
  FindClose(h);
  return 1;
#else
  DIR *dir = opendir(src);
  if (!dir) return 0;
  struct dirent *entry;
  while ((entry = readdir(dir)) != NULL) {
    if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) continue;
    char from[1200], to[1200];
    snprintf(from, sizeof(from), "%s/%s", src, entry->d_name);
    snprintf(to, sizeof(to), "%s/%s", dst, entry->d_name);
    struct stat st;
    if (stat(from, &st) == 0 && S_ISDIR(st.st_mode)) copy_tree_local(from, to);
    else copy_file_local(from, to);
  }
  closedir(dir);
  return 1;
#endif
}

int locate_root(char *out, size_t n, int argc, char **argv) {
  char cwd[1024];
  if (getcwd(cwd, sizeof(cwd)) && find_root_from_local(cwd, out, n)) return 1;
  char exe[4096];
  exe[0] = '\0';
#ifdef _WIN32
  DWORD k = GetModuleFileNameA(NULL, exe, sizeof(exe));
  if (k == 0 || k >= sizeof(exe)) exe[0] = '\0';
#else
  ssize_t k = readlink("/proc/self/exe", exe, sizeof(exe) - 1);
  if (k > 0) exe[k] = '\0';
  else exe[0] = '\0';
#endif
  if (exe[0]) {
    char *slash = strrchr(exe, '/');
    char *back = strrchr(exe, '\\');
    if (back > slash) slash = back;
    if (slash) {
      *slash = '\0';
      if (find_root_from_local(exe, out, n)) return 1;
    }
  }
  (void)argc;
  (void)argv;
  return 0;
}

void copy_stdlib_into(const char *out_dir, int argc, char **argv) {
  if (!out_dir || !*out_dir) return;
  char root[1024];
  if (!locate_root(root, sizeof(root), argc, argv)) {
    fprintf(stderr, "s2l: warning: could not locate stdlib/ to copy\n");
    return;
  }
  char src[1200], dst[1200];
  snprintf(src, sizeof(src), "%s/stdlib", root);
  snprintf(dst, sizeof(dst), "%s/stdlib", out_dir);
  if (!path_exists(src)) {
    fprintf(stderr, "s2l: warning: %s not found, output needs stdlib/ to run\n", src);
    return;
  }
  if (!copy_tree_local(src, dst)) fprintf(stderr, "s2l: warning: failed to copy stdlib/ into %s\n", out_dir);
}

int find_root_from_local(const char *start, char *out, size_t n) {
  char cur[1024];
  snprintf(cur, sizeof(cur), "%s", start);
  for (int i = 0; i < 12; i++) {
    char probe[1200];
    snprintf(probe, sizeof(probe), "%s/src/lua/s2l.lua", cur);
    if (path_exists(probe)) {
      snprintf(out, n, "%s", cur);
      return 1;
    }
    char *slash = strrchr(cur, '/');
    char *bs = strrchr(cur, '\\');
    if (bs > slash) slash = bs;
    if (!slash) break;
    *slash = '\0';
  }
  return 0;
}
