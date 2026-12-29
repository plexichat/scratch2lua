#ifndef HOST_POSIX_H
#define HOST_POSIX_H

#include <stddef.h>
#include <stdint.h>

#ifndef MAX_PATH
#define MAX_PATH 4096
#endif

/* POSIX helpers for the Linux host build. Windows keeps its Win32 calls under
 * _WIN32 and never compiles this module. */

/* Absolute path of the running executable; 0 on success. */
int host_self_path(char *buf, size_t cap);
/* Directory holding the running executable, without a trailing slash. */
int host_exe_dir(char *buf, size_t cap);

/* Monotonic seconds since an arbitrary epoch. */
double host_seconds(void);
/* Wall-clock seconds since the Unix epoch. */
double host_wall_seconds(void);
void host_sleep_ms(int ms);
unsigned long host_pid(void);
/* Temporary directory with a trailing '/'. */
const char *host_tmp_dir(void);

int host_path_is_dir(const char *path);
int host_path_is_file(const char *path);
int host_mkdir(const char *path);
int host_mkdir_p(const char *path);
int host_unlink(const char *path);
int host_rmdir(const char *path);
int host_rename_replace(const char *from, const char *to);
void host_chmod_exec(const char *path);
int host_path_join(char *out, size_t cap, const char *a, const char *b);
/* Peak resident set size of this process in kilobytes (0 when unknown). */
unsigned long host_peak_memory_kb(void);

/* Directory iteration. host_dir_next returns 1 with one entry filled in,
 * 0 when the directory is exhausted and -1 on error. "." and ".." are
 * skipped. mtime is seconds since the Unix epoch. */
typedef struct host_dir host_dir;
host_dir *host_dir_open(const char *path);
int host_dir_next(host_dir *dir, char *name, size_t cap, int *is_dir, unsigned long long *size,
                  long long *mtime);
void host_dir_close(host_dir *dir);

#endif
