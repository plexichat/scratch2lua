#ifndef HOST_PROJECT_H
#define HOST_PROJECT_H

#include <stddef.h>
#include <stdint.h>

/* One asset from the project archive, keyed by its md5ext filename. */
typedef struct host_asset {
    char name[160];   /* path relative to assets/, e.g. Cat/<md5ext> */
    uint8_t *data;
    size_t len;
} host_asset;

typedef struct host_costume {
    char name[128];
    char asset[160];    /* path relative to assets/, "" when there is none */
    int asset_index;    /* index into host_project.assets, -1 when absent */
    int resolution;     /* 1 or 2; bitmap target resolution */
    float cx, cy;       /* rotation centre, stage units from the costume top-left */
    float w, h;         /* logical stage-unit size, 0 when unknown */
} host_costume;

typedef struct host_sound {
    char name[128];
    char asset[160];
    int asset_index;
    double rate;        /* sample rate */
    int sample_count;
    double duration;    /* seconds */
} host_sound;

typedef struct host_target_def {
    char name[128];
    int is_stage;
    int layer;              /* project layer order, 1 = back */
    int visible;
    double x, y, direction, size;
    int rotation_style;     /* 0 all around, 1 left-right, 2 do not rotate */
    int current_costume;    /* 0-based */
    double volume;
    host_costume *costumes;
    int costume_count;
    host_sound *sounds;
    int sound_count;
} host_target_def;

typedef struct host_project {
    char name[256];
    int fps;
    double stage_w, stage_h;
    char source_path[512];  /* the .sb3 or project directory it came from */
    host_target_def *targets;   /* targets[0] is the stage */
    int target_count;
    host_asset *assets;
    int asset_count;
    void *asset_thread;
    void *asset_job;
    int asset_status;
    char asset_error[256];
} host_project;

/* Load a project from an .sb3 archive or a decompiled project directory
 * (one holding project.lua/assets). Project metadata is always read from the
 * archive's project.json or the directory's assets; both paths produce the
 * same target/costume/sound tables.
 *
 * Returns 0 on success, -1 on failure with a message in err. Missing or
 * malformed assets referenced by the project are reported here, not ignored. */
int host_project_load(const char *path, host_project *out, char *err, size_t errlen);

/* Directory loads read asset bytes on a worker thread so the engine can open
 * while the files are still coming in. Call host_project_wait_assets before
 * reading asset data; host_project_load waits before returning. */
int host_project_load_async(const char *path, host_project *out, char *err, size_t errlen);
int host_project_wait_assets(const host_project *project, char *err, size_t errlen);

/* Load a project from .sb3 bytes already in memory (a packed executable's
 * embedded archive). The bytes are borrowed for the duration of the call. */
int host_project_load_sb3_memory(const uint8_t *bytes, size_t len, host_project *out, char *err,
                                 size_t errlen);

void host_project_free(host_project *project);

const host_asset *host_project_asset(const host_project *project, const char *name);
/* Index of a target by name (the first target with that name), -1 if absent. */
int host_project_target_index(const host_project *project, const char *name);

#endif
