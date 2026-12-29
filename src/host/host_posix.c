#include "host_posix.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

int host_self_path(char *buf, size_t cap)
{
    if (buf == NULL || cap == 0) {
        return -1;
    }
    ssize_t got = readlink("/proc/self/exe", buf, cap - 1);
    if (got <= 0 || (size_t)got >= cap) {
        buf[0] = '\0';
        return -1;
    }
    buf[got] = '\0';
    return 0;
}

int host_exe_dir(char *buf, size_t cap)
{
    if (host_self_path(buf, cap) != 0) {
        return -1;
    }
    char *slash = strrchr(buf, '/');
    if (slash == NULL) {
        snprintf(buf, cap, ".");
        return 0;
    }
    if (slash == buf) {
        slash[1] = '\0';
    } else {
        *slash = '\0';
    }
    return 0;
}

double host_seconds(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

double host_wall_seconds(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

void host_sleep_ms(int ms)
{
    if (ms <= 0) {
        return;
    }
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (long)(ms % 1000) * 1000000L;
    while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {
    }
}

unsigned long host_pid(void)
{
    return (unsigned long)getpid();
}

const char *host_tmp_dir(void)
{
    static char path[1024];
    if (path[0] != '\0') {
        return path;
    }
    const char *tmp = getenv("TMPDIR");
    if (tmp == NULL || tmp[0] == '\0') {
        tmp = "/tmp";
    }
    snprintf(path, sizeof(path), "%s", tmp);
    size_t len = strlen(path);
    if (len > 0 && path[len - 1] != '/') {
        if (len + 1 < sizeof(path)) {
            path[len] = '/';
            path[len + 1] = '\0';
        }
    }
    return path;
}

int host_path_is_dir(const char *path)
{
    struct stat st;
    return path != NULL && stat(path, &st) == 0 && S_ISDIR(st.st_mode);
}

int host_path_is_file(const char *path)
{
    struct stat st;
    return path != NULL && stat(path, &st) == 0 && !S_ISDIR(st.st_mode);
}

int host_mkdir(const char *path)
{
    if (mkdir(path, 0755) == 0) {
        return 0;
    }
    return errno == EEXIST ? 0 : -1;
}

int host_mkdir_p(const char *path)
{
    char copy[MAX_PATH];
    if (path == NULL || snprintf(copy, sizeof(copy), "%s", path) >= (int)sizeof(copy)) {
        return -1;
    }
    size_t len = strlen(copy);
    while (len > 1 && copy[len - 1] == '/') {
        copy[--len] = '\0';
    }
    for (size_t i = 1; i <= len; i++) {
        if (copy[i] == '/' || copy[i] == '\0') {
            char saved = copy[i];
            copy[i] = '\0';
            if (host_mkdir(copy) != 0) {
                return -1;
            }
            copy[i] = saved;
        }
    }
    return 0;
}

int host_unlink(const char *path)
{
    return unlink(path);
}

int host_rmdir(const char *path)
{
    return rmdir(path);
}

int host_rename_replace(const char *from, const char *to)
{
    return rename(from, to);
}

void host_chmod_exec(const char *path)
{
    chmod(path, 0755);
}

int host_path_join(char *out, size_t cap, const char *a, const char *b)
{
    if (a == NULL || b == NULL) {
        return -1;
    }
    size_t alen = strlen(a);
    if (alen > 0 && a[alen - 1] == '/') {
        return snprintf(out, cap, "%s%s", a, b) >= (int)cap ? -1 : 0;
    }
    return snprintf(out, cap, "%s/%s", a, b) >= (int)cap ? -1 : 0;
}

unsigned long host_peak_memory_kb(void)
{
    FILE *file = fopen("/proc/self/status", "r");
    if (file == NULL) {
        return 0;
    }
    char line[256];
    unsigned long kb = 0;
    while (fgets(line, sizeof(line), file) != NULL) {
        if (strncmp(line, "VmHWM:", 6) == 0) {
            kb = strtoul(line + 6, NULL, 10);
            break;
        }
    }
    fclose(file);
    return kb;
}

struct host_dir {
    DIR *dir;
    char root[MAX_PATH];
};

host_dir *host_dir_open(const char *path)
{
    DIR *dir = opendir(path);
    if (dir == NULL) {
        return NULL;
    }
    host_dir *handle = (host_dir *)calloc(1, sizeof(*handle));
    if (handle == NULL) {
        closedir(dir);
        return NULL;
    }
    handle->dir = dir;
    snprintf(handle->root, sizeof(handle->root), "%s", path);
    return handle;
}

int host_dir_next(host_dir *handle, char *name, size_t cap, int *is_dir, unsigned long long *size,
                  long long *mtime)
{
    if (handle == NULL || handle->dir == NULL) {
        return -1;
    }
    struct dirent *entry;
    while ((entry = readdir(handle->dir)) != NULL) {
        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) {
            continue;
        }
        if (name != NULL && cap > 0) {
            snprintf(name, cap, "%s", entry->d_name);
        }
        if (is_dir != NULL || size != NULL || mtime != NULL) {
            char path[MAX_PATH];
            host_path_join(path, sizeof(path), handle->root, entry->d_name);
            struct stat st;
            if (stat(path, &st) != 0) {
                if (is_dir != NULL) {
                    *is_dir = 0;
                }
                if (size != NULL) {
                    *size = 0;
                }
                if (mtime != NULL) {
                    *mtime = 0;
                }
            } else {
                if (is_dir != NULL) {
                    *is_dir = S_ISDIR(st.st_mode) ? 1 : 0;
                }
                if (size != NULL) {
                    *size = (unsigned long long)st.st_size;
                }
                if (mtime != NULL) {
                    *mtime = (long long)st.st_mtime;
                }
            }
        }
        return 1;
    }
    return 0;
}

void host_dir_close(host_dir *handle)
{
    if (handle == NULL) {
        return;
    }
    if (handle->dir != NULL) {
        closedir(handle->dir);
    }
    free(handle);
}
