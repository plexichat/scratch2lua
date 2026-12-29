#include "host_project.h"
#include "host_project_internal.h"

#include <ctype.h>
#include <dirent.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#endif

#include "host_json.h"
#include "host_win32.h"
#include "host_zip.h"

/* ------------------------------------------------------------------------- */
/* Small helpers                                                              */
/* ------------------------------------------------------------------------- */

void project_set_err(char *err, size_t errlen, const char *fmt, const char *a, const char *b)
{
    if (err == NULL || errlen == 0) {
        return;
    }
    if (a == NULL) {
        snprintf(err, errlen, "%s", fmt);
    } else if (b == NULL) {
        snprintf(err, errlen, fmt, a);
    } else {
        snprintf(err, errlen, fmt, a, b);
    }
}

int project_file_exists(const char *path)
{
    struct stat st;
    return stat(path, &st) == 0 && (st.st_mode & S_IFDIR) == 0;
}

int project_dir_exists(const char *path)
{
    struct stat st;
    return stat(path, &st) == 0 && (st.st_mode & S_IFDIR) != 0;
}

int project_read_file(const char *path, uint8_t **out, size_t *out_len, char *err, size_t errlen)
{
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        project_set_err(err, errlen, "cannot open %s", path, NULL);
        return -1;
    }
    if (fseek(file, 0, SEEK_END) != 0) {
        fclose(file);
        project_set_err(err, errlen, "cannot seek %s", path, NULL);
        return -1;
    }
    long size = ftell(file);
    if (size < 0) {
        fclose(file);
        project_set_err(err, errlen, "cannot size %s", path, NULL);
        return -1;
    }
    rewind(file);
    uint8_t *data = (uint8_t *)malloc((size_t)size + 1);
    if (data == NULL) {
        fclose(file);
        project_set_err(err, errlen, "out of memory reading %s", path, NULL);
        return -1;
    }
    size_t got = fread(data, 1, (size_t)size, file);
    fclose(file);
    if (got != (size_t)size) {
        free(data);
        project_set_err(err, errlen, "short read on %s", path, NULL);
        return -1;
    }
    data[size] = 0;
    *out = data;
    if (out_len != NULL) {
        *out_len = (size_t)size;
    }
    return 0;
}

const char *project_asset_extension(const char *name)
{
    const char *dot = strrchr(name, '.');
    if (dot == NULL) {
        return NULL;
    }
    static const char *known[] = {".svg", ".png", ".jpg", ".jpeg", ".gif", ".wav", ".mp3", NULL};
    for (int i = 0; known[i] != NULL; i++) {
        if (strcasecmp(dot, known[i]) == 0) {
            return dot + 1;
        }
    }
    return NULL;
}

void project_copy_str(char *dst, size_t cap, const char *src)
{
    if (cap == 0) {
        return;
    }
    snprintf(dst, cap, "%s", src != NULL ? src : "");
}

/* ------------------------------------------------------------------------- */
/* Asset table                                                                */
/* ------------------------------------------------------------------------- */

int project_asset_add(host_project *project, const char *name, const uint8_t *data, size_t len)
{
    if (project->asset_count > 0 && (project->asset_count % 32) == 0) {
        int cap = project->asset_count + 32;
        host_asset *grown = (host_asset *)realloc(project->assets, sizeof(host_asset) * (size_t)cap);
        if (grown == NULL) {
            return -1;
        }
        project->assets = grown;
    } else if (project->asset_count == 0) {
        project->assets = (host_asset *)calloc(32, sizeof(host_asset));
        if (project->assets == NULL) {
            return -1;
        }
    }
    host_asset *asset = &project->assets[project->asset_count];
    project_copy_str(asset->name, sizeof(asset->name), name);
    asset->data = (uint8_t *)data;
    asset->len = len;
    project->asset_count++;
    return 0;
}

const char *project_asset_basename(const char *name)
{
    const char *slash = strrchr(name, '/');
    const char *back = strrchr(name, '\\');
    if (back > slash) {
        slash = back;
    }
    return slash != NULL ? slash + 1 : name;
}

const host_asset *host_project_asset(const host_project *project, const char *name)
{
    if (project == NULL || name == NULL) {
        return NULL;
    }
    for (int i = 0; i < project->asset_count; i++) {
        if (strcmp(project->assets[i].name, name) == 0) {
            return &project->assets[i];
        }
    }
    const char *base = project_asset_basename(name);
    if (base != name) {
        for (int i = 0; i < project->asset_count; i++) {
            if (strcmp(project_asset_basename(project->assets[i].name), base) == 0) {
                return &project->assets[i];
            }
        }
    }
    return NULL;
}

int host_project_target_index(const host_project *project, const char *name)
{
    if (project == NULL || name == NULL) {
        return -1;
    }
    for (int i = 0; i < project->target_count; i++) {
        if (strcmp(project->targets[i].name, name) == 0) {
            return i;
        }
    }
    return -1;
}

int project_asset_index_of(const host_project *project, const char *name)
{
    if (name == NULL || name[0] == '\0') {
        return -1;
    }
    for (int i = 0; i < project->asset_count; i++) {
        if (strcmp(project->assets[i].name, name) == 0) {
            return i;
        }
    }
    const char *base = project_asset_basename(name);
    for (int i = 0; i < project->asset_count; i++) {
        if (strcmp(project_asset_basename(project->assets[i].name), base) == 0) {
            return i;
        }
    }
    return -1;
}

/* ------------------------------------------------------------------------- */
/* Directory and archive loaders                                              */
/* ------------------------------------------------------------------------- */

typedef struct asset_file {
    char *rel;
    char *path;
} asset_file;

typedef struct asset_file_list {
    asset_file *items;
    int count;
    int capacity;
} asset_file_list;

typedef struct asset_job {
    host_project *project;
    asset_file_list files;
} asset_job;

static void asset_file_list_free(asset_file_list *list)
{
    for (int i = 0; i < list->count; i++) {
        free(list->items[i].rel);
        free(list->items[i].path);
    }
    free(list->items);
    list->items = NULL;
    list->count = 0;
    list->capacity = 0;
}

static char *asset_dup_str(const char *text)
{
    size_t len = strlen(text) + 1;
    char *copy = (char *)malloc(len);
    if (copy != NULL) {
        memcpy(copy, text, len);
    }
    return copy;
}

static int asset_file_list_add(asset_file_list *list, const char *rel, const char *path,
                               char *err, size_t errlen)
{
    if (list->count == list->capacity) {
        int cap = list->capacity > 0 ? list->capacity * 2 : 64;
        asset_file *grown = (asset_file *)realloc(list->items, sizeof(*grown) * (size_t)cap);
        if (grown == NULL) {
            project_set_err(err, errlen, "out of memory", NULL, NULL);
            return -1;
        }
        list->items = grown;
        list->capacity = cap;
    }
    char *rel_copy = asset_dup_str(rel);
    char *path_copy = asset_dup_str(path);
    if (rel_copy == NULL || path_copy == NULL) {
        free(rel_copy);
        free(path_copy);
        project_set_err(err, errlen, "out of memory", NULL, NULL);
        return -1;
    }
    list->items[list->count].rel = rel_copy;
    list->items[list->count].path = path_copy;
    list->count++;
    return 0;
}

#if defined(_WIN32)
static int scan_assets_recursive(const char *root, const char *rel, asset_file_list *list,
                                 char *err, size_t errlen)
{
    char dir_path[1024];
    if (rel[0] != '\0') {
        snprintf(dir_path, sizeof(dir_path), "%s/%s", root, rel);
    } else {
        snprintf(dir_path, sizeof(dir_path), "%s", root);
    }
    char pattern[1200];
    snprintf(pattern, sizeof(pattern), "%s/*", dir_path);
    WIN32_FIND_DATAA entry;
    HANDLE find = FindFirstFileA(pattern, &entry);
    if (find == INVALID_HANDLE_VALUE) {
        project_set_err(err, errlen, "cannot list asset directory %s", dir_path, NULL);
        return -1;
    }
    do {
        if (entry.cFileName[0] == '.') {
            continue;
        }
        char child_rel[1024];
        char child_path[1024];
        if (rel[0] != '\0') {
            snprintf(child_rel, sizeof(child_rel), "%s/%s", rel, entry.cFileName);
        } else {
            snprintf(child_rel, sizeof(child_rel), "%s", entry.cFileName);
        }
        snprintf(child_path, sizeof(child_path), "%s/%s", dir_path, entry.cFileName);
        if ((entry.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
            if (scan_assets_recursive(root, child_rel, list, err, errlen) != 0) {
                FindClose(find);
                return -1;
            }
            continue;
        }
        if (project_asset_extension(entry.cFileName) == NULL) {
            continue;
        }
        if (asset_file_list_add(list, child_rel, child_path, err, errlen) != 0) {
            FindClose(find);
            return -1;
        }
    } while (FindNextFileA(find, &entry));
    FindClose(find);
    return 0;
}
#else
static int scan_assets_recursive(const char *root, const char *rel, asset_file_list *list,
                                 char *err, size_t errlen)
{
    char dir_path[1024];
    if (rel[0] != '\0') {
        snprintf(dir_path, sizeof(dir_path), "%s/%s", root, rel);
    } else {
        snprintf(dir_path, sizeof(dir_path), "%s", root);
    }
    DIR *dir = opendir(dir_path);
    if (dir == NULL) {
        project_set_err(err, errlen, "cannot list asset directory %s", dir_path, NULL);
        return -1;
    }
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        if (entry->d_name[0] == '.') {
            continue;
        }
        char child_rel[1024];
        char child_path[1024];
        if (rel[0] != '\0') {
            snprintf(child_rel, sizeof(child_rel), "%s/%s", rel, entry->d_name);
        } else {
            snprintf(child_rel, sizeof(child_rel), "%s", entry->d_name);
        }
        snprintf(child_path, sizeof(child_path), "%s/%s", dir_path, entry->d_name);
        if (project_dir_exists(child_path)) {
            if (scan_assets_recursive(root, child_rel, list, err, errlen) != 0) {
                closedir(dir);
                return -1;
            }
            continue;
        }
        if (project_asset_extension(entry->d_name) == NULL) {
            continue;
        }
        if (!project_file_exists(child_path)) {
            continue;
        }
        if (asset_file_list_add(list, child_rel, child_path, err, errlen) != 0) {
            closedir(dir);
            return -1;
        }
    }
    closedir(dir);
    return 0;
}
#endif

#if defined(_WIN32)
static DWORD WINAPI asset_read_main(LPVOID param)
#else
static void *asset_read_main(void *param)
#endif
{
    asset_job *job = (asset_job *)param;
    host_project *project = job->project;
    for (int i = 0; i < job->files.count; i++) {
        uint8_t *data = NULL;
        size_t len = 0;
        char err[256] = {0};
        if (project_read_file(job->files.items[i].path, &data, &len, err, sizeof(err)) != 0) {
            project->asset_status = -1;
            project_copy_str(project->asset_error, sizeof(project->asset_error), err);
            return 0;
        }
        project->assets[i].data = data;
        project->assets[i].len = len;
    }
    return 0;
}

int host_project_wait_assets(const host_project *project_const, char *err, size_t errlen)
{
    host_project *project = (host_project *)project_const;
    if (project == NULL) {
        return 0;
    }
#if defined(_WIN32)
    if (project->asset_thread != NULL) {
        WaitForSingleObject((HANDLE)project->asset_thread, INFINITE);
        CloseHandle((HANDLE)project->asset_thread);
        project->asset_thread = NULL;
    }
#endif
    if (project->asset_job != NULL) {
        asset_job *job = (asset_job *)project->asset_job;
        project->asset_job = NULL;
        asset_file_list_free(&job->files);
        free(job);
    }
    if (project->asset_status != 0) {
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "%s", project->asset_error);
        }
        return -1;
    }
    return 0;
}

/* Assets live under assets/<target>/, so a costume's `asset` is a path
 * relative to assets/.  A bare file name still resolves, which keeps projects
 * written before the per-target layout loadable. */
static int start_assets_async(const char *assets_dir, host_project *project, char *err,
                              size_t errlen)
{
    asset_file_list files;
    memset(&files, 0, sizeof(files));
    if (scan_assets_recursive(assets_dir, "", &files, err, errlen) != 0) {
        asset_file_list_free(&files);
        return -1;
    }
    if (files.count == 0) {
        asset_file_list_free(&files);
        return 0;
    }
    project->assets = (host_asset *)calloc((size_t)files.count, sizeof(host_asset));
    if (project->assets == NULL) {
        asset_file_list_free(&files);
        project_set_err(err, errlen, "out of memory", NULL, NULL);
        return -1;
    }
    project->asset_count = files.count;
    for (int i = 0; i < files.count; i++) {
        project_copy_str(project->assets[i].name, sizeof(project->assets[i].name),
                         files.items[i].rel);
    }
    asset_job *job = (asset_job *)calloc(1, sizeof(*job));
    if (job == NULL) {
        asset_file_list_free(&files);
        project_set_err(err, errlen, "out of memory", NULL, NULL);
        return -1;
    }
    job->project = project;
    job->files = files;
    project->asset_job = job;
    project->asset_status = 0;
    project->asset_error[0] = '\0';
#if defined(_WIN32)
    HANDLE thread = CreateThread(NULL, 0, asset_read_main, job, 0, NULL);
    if (thread != NULL) {
        project->asset_thread = (void *)thread;
        return 0;
    }
#endif
    asset_read_main(job);
    if (project->asset_status != 0) {
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "%s", project->asset_error);
        }
        return -1;
    }
    asset_file_list_free(&job->files);
    free(job);
    project->asset_job = NULL;
    return 0;
}

int load_assets_from_dir(const char *assets_dir, host_project *project, char *err, size_t errlen)
{
    if (start_assets_async(assets_dir, project, err, errlen) != 0) {
        return -1;
    }
    return host_project_wait_assets(project, err, errlen);
}

static int load_from_dir(const char *path, host_project *project, char *err, size_t errlen)
{
    char buffer[1024];
    int prof = getenv("S2L_PROFILE") != NULL;
    double t0 = prof ? host_window_seconds() : 0.0;
    snprintf(buffer, sizeof(buffer), "%s/assets", path);
    if (!project_dir_exists(buffer)) {
        project_set_err(err, errlen, "%s: no assets/ directory next to project.lua", path, NULL);
        return -1;
    }
    if (start_assets_async(buffer, project, err, errlen) != 0) {
        return -1;
    }
    if (prof) {
        double now = host_window_seconds();
        fprintf(stderr, "project-profile: scan %.2f ms (%d files)\n", (now - t0) * 1000.0,
                project->asset_count);
        t0 = now;
    }
    snprintf(buffer, sizeof(buffer), "%s/project.json", path);
    if (project_file_exists(buffer)) {
        uint8_t *text = NULL;
        size_t len = 0;
        if (project_read_file(buffer, &text, &len, err, errlen) != 0) {
            return -1;
        }
        hj_value *root = hj_parse((const char *)text, len, err, errlen);
        free(text);
        if (root == NULL) {
            return -1;
        }
        int rc = project_from_json(root, project, err, errlen);
        hj_free(root);
        return rc;
    }
    snprintf(buffer, sizeof(buffer), "%s/project.lua", path);
    if (project_file_exists(buffer)) {
        if (load_project_lua(buffer, project, err, errlen) != 0) {
            return -1;
        }
        for (int t = 0; t < project->target_count; t++) {
            host_target_def *target = &project->targets[t];
            for (int c = 0; c < target->costume_count; c++) {
                target->costumes[c].asset_index =
                    project_asset_index_of(project, target->costumes[c].asset);
            }
            for (int s = 0; s < target->sound_count; s++) {
                target->sounds[s].asset_index =
                    project_asset_index_of(project, target->sounds[s].asset);
            }
        }
        if (prof) {
            fprintf(stderr, "project-profile: lua %.2f ms (%d targets)\n",
                    (host_window_seconds() - t0) * 1000.0, project->target_count);
        }
        return 0;
    }
    project_set_err(err, errlen, "%s: nothing to load (no project.lua)", path, NULL);
    return -1;
}

int project_from_sb3_bytes(const uint8_t *bytes, size_t len, host_project *project,
                           char *err, size_t errlen)
{
    host_zip *zip = host_zip_open_memory(bytes, len, err, errlen);
    if (zip == NULL) {
        return -1;
    }
    uint8_t *json_text = NULL;
    size_t json_len = 0;
    if (host_zip_read_name(zip, "project.json", &json_text, &json_len, err, errlen) != 0) {
        host_zip_close(zip);
        return -1;
    }
    hj_value *root = hj_parse((const char *)json_text, json_len, err, errlen);
    free(json_text);
    if (root == NULL) {
        host_zip_close(zip);
        return -1;
    }
    for (int i = 0; i < host_zip_count(zip); i++) {
        const char *name = host_zip_name(zip, i);
        if (name == NULL || project_asset_extension(name) == NULL || strchr(name, '/') != NULL) {
            continue;
        }
        uint8_t *data = NULL;
        size_t data_len = 0;
        if (host_zip_read(zip, i, &data, &data_len, err, errlen) != 0) {
            hj_free(root);
            host_zip_close(zip);
            return -1;
        }
        if (project_asset_add(project, name, data, data_len) != 0) {
            free(data);
            hj_free(root);
            host_zip_close(zip);
            project_set_err(err, errlen, "out of memory", NULL, NULL);
            return -1;
        }
    }
    int rc = project_from_json(root, project, err, errlen);
    hj_free(root);
    host_zip_close(zip);
    return rc;
}

int host_project_load_sb3_memory(const uint8_t *bytes, size_t len, host_project *out, char *err,
                                 size_t errlen)
{
    memset(out, 0, sizeof(*out));
    project_copy_str(out->source_path, sizeof(out->source_path), "<embedded>");
    if (project_from_sb3_bytes(bytes, len, out, err, errlen) != 0) {
        host_project_free(out);
        return -1;
    }
    return 0;
}

static int load_from_sb3(const char *path, host_project *project, char *err, size_t errlen)
{
    uint8_t *bytes = NULL;
    size_t len = 0;
    if (project_read_file(path, &bytes, &len, err, errlen) != 0) {
        return -1;
    }
    int rc = project_from_sb3_bytes(bytes, len, project, err, errlen);
    free(bytes);
    return rc;
}

int host_project_load_async(const char *path, host_project *out, char *err, size_t errlen)
{
    memset(out, 0, sizeof(*out));
    if (path == NULL) {
        project_set_err(err, errlen, "no project path", NULL, NULL);
        return -1;
    }
    project_copy_str(out->source_path, sizeof(out->source_path), path);
    int rc;
    if (project_dir_exists(path)) {
        rc = load_from_dir(path, out, err, errlen);
    } else if (project_file_exists(path)) {
        rc = load_from_sb3(path, out, err, errlen);
    } else {
        project_set_err(err, errlen, "%s: not found", path, NULL);
        return -1;
    }
    if (rc != 0) {
        host_project_free(out);
        return -1;
    }
    return 0;
}

int host_project_load(const char *path, host_project *out, char *err, size_t errlen)
{
    if (host_project_load_async(path, out, err, errlen) != 0) {
        return -1;
    }
    if (host_project_wait_assets(out, err, errlen) != 0) {
        host_project_free(out);
        return -1;
    }
    return 0;
}

void host_project_free(host_project *project)
{
    if (project == NULL) {
        return;
    }
    host_project_wait_assets(project, NULL, 0);
    for (int i = 0; i < project->target_count; i++) {
        free(project->targets[i].costumes);
        free(project->targets[i].sounds);
    }
    for (int i = 0; i < project->asset_count; i++) {
        free(project->assets[i].data);
    }
    free(project->targets);
    free(project->assets);
    memset(project, 0, sizeof(*project));
}
