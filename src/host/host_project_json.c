#include "host_project_internal.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_json.h"

static const char *costume_md5ext(const hj_value *costume, char *buf, size_t buflen)
{
    const char *md5ext = hj_str(hj_get(costume, "md5ext"), NULL);
    if (md5ext != NULL) {
        return md5ext;
    }
    const char *asset_id = hj_str(hj_get(costume, "assetId"), NULL);
    const char *format = hj_str(hj_get(costume, "dataFormat"), "png");
    if (asset_id == NULL) {
        return NULL;
    }
    snprintf(buf, buflen, "%s.%s", asset_id, format);
    return buf;
}

static int load_sounds(const hj_value *sounds, host_target_def *target, const host_project *project,
                       char *err, size_t errlen)
{
    int count = hj_count(sounds);
    if (count <= 0) {
        return 0;
    }
    target->sounds = (host_sound *)calloc((size_t)count, sizeof(host_sound));
    if (target->sounds == NULL) {
        return -1;
    }
    int made = 0;
    for (int i = 0; i < count; i++) {
        const hj_value *sound = hj_at(sounds, i);
        if (sound == NULL || sound->kind != HJ_OBJ) {
            continue;
        }
        host_sound *slot = &target->sounds[made];
        const char *name = hj_str(hj_get(sound, "name"), "");
        char buffer[80];
        const char *asset = costume_md5ext(sound, buffer, sizeof(buffer));
        project_copy_str(slot->name, sizeof(slot->name), name);
        project_copy_str(slot->asset, sizeof(slot->asset), asset);
        slot->rate = hj_num(hj_get(sound, "rate"), 48000.0);
        slot->sample_count = (int)hj_num(hj_get(sound, "sampleCount"), 0.0);
        slot->duration = hj_num(hj_get(sound, "duration"), -1.0);
        if (slot->duration <= 0.0) {
            slot->duration = slot->rate > 0.0 ? (double)slot->sample_count / slot->rate : 0.0;
        }
        slot->asset_index = project_asset_index_of(project, slot->asset);
        made++;
    }
    target->sound_count = made;
    (void)err;
    (void)errlen;
    return 0;
}

static int load_costumes(const hj_value *costumes, host_target_def *target, const host_project *project)
{
    int count = hj_count(costumes);
    if (count <= 0) {
        return 0;
    }
    target->costumes = (host_costume *)calloc((size_t)count, sizeof(host_costume));
    if (target->costumes == NULL) {
        return -1;
    }
    int made = 0;
    for (int i = 0; i < count; i++) {
        const hj_value *costume = hj_at(costumes, i);
        if (costume == NULL || costume->kind != HJ_OBJ) {
            continue;
        }
        host_costume *slot = &target->costumes[made];
        char buffer[80];
        const char *asset = costume_md5ext(costume, buffer, sizeof(buffer));
        double resolution = hj_num(hj_get(costume, "bitmapResolution"), 1.0);
        if (resolution <= 0.0) {
            resolution = 1.0;
        }
        project_copy_str(slot->name, sizeof(slot->name), hj_str(hj_get(costume, "name"), ""));
        project_copy_str(slot->asset, sizeof(slot->asset), asset);
        slot->asset_index = project_asset_index_of(project, slot->asset);
        slot->resolution = (int)(resolution + 0.5);
        slot->cx = (float)(hj_num(hj_get(costume, "rotationCenterX"), 0.0) / resolution);
        slot->cy = (float)(hj_num(hj_get(costume, "rotationCenterY"), 0.0) / resolution);
        slot->w = (float)hj_num(hj_get(costume, "w"), 0.0);
        slot->h = (float)hj_num(hj_get(costume, "h"), 0.0);
        made++;
    }
    target->costume_count = made;
    return 0;
}

int project_from_json(const hj_value *root, host_project *project, char *err, size_t errlen)
{
    const char *name = hj_str(hj_get(root, "name"), "project");
    project_copy_str(project->name, sizeof(project->name), name);
    project->fps = (int)hj_num(hj_get(root, "fps"), 30.0);
    if (project->fps <= 0) {
        project->fps = 30;
    }
    project->stage_w = 480.0;
    project->stage_h = 360.0;
    const char *stage_size = hj_str(hj_get(root, "stageSize"), NULL);
    if (stage_size != NULL) {
        double w = 0.0, h = 0.0;
        if (sscanf(stage_size, "%lfx%lf", &w, &h) == 2 && w > 0 && h > 0) {
            project->stage_w = w;
            project->stage_h = h;
        }
    }
    const hj_value *targets = hj_get(root, "targets");
    int count = hj_count(targets);
    if (count <= 0) {
        project_set_err(err, errlen, "project has no targets", NULL, NULL);
        return -1;
    }
    project->targets = (host_target_def *)calloc((size_t)count, sizeof(host_target_def));
    if (project->targets == NULL) {
        return -1;
    }
    int made = 0;
    for (int i = 0; i < count; i++) {
        const hj_value *target = hj_at(targets, i);
        if (target == NULL || target->kind != HJ_OBJ) {
            continue;
        }
        host_target_def *slot = &project->targets[made];
        project_copy_str(slot->name, sizeof(slot->name), hj_str(hj_get(target, "name"), ""));
        slot->is_stage = hj_bool(hj_get(target, "isStage"), 0);
        slot->layer = (int)hj_num(hj_get(target, "layerOrder"), (double)made);
        slot->visible = hj_bool(hj_get(target, "visible"), 1);
        slot->x = hj_num(hj_get(target, "x"), 0.0);
        slot->y = hj_num(hj_get(target, "y"), 0.0);
        slot->direction = hj_num(hj_get(target, "direction"), 90.0);
        slot->size = hj_num(hj_get(target, "size"), 100.0);
        slot->volume = hj_num(hj_get(target, "volume"), 100.0);
        slot->current_costume = (int)hj_num(hj_get(target, "currentCostume"), 0.0);
        const char *style = hj_str(hj_get(target, "rotationStyle"), "all around");
        if (strcmp(style, "left-right") == 0) {
            slot->rotation_style = 1;
        } else if (strcmp(style, "don't rotate") == 0 || strcmp(style, "dont rotate") == 0) {
            slot->rotation_style = 2;
        } else {
            slot->rotation_style = 0;
        }
        if (load_costumes(hj_get(target, "costumes"), slot, project) != 0) {
            project_set_err(err, errlen, "out of memory", NULL, NULL);
            return -1;
        }
        if (load_sounds(hj_get(target, "sounds"), slot, project, err, errlen) != 0) {
            project_set_err(err, errlen, "out of memory", NULL, NULL);
            return -1;
        }
        made++;
    }
    project->target_count = made;
    return 0;
}
