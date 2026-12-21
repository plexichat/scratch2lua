#include <stdio.h>
#include <string.h>

#include "host_project.h"

int main(int argc, char **argv)
{
    int failures = 0;
    for (int i = 1; i < argc; i++) {
        host_project project;
        char err[512] = {0};
        if (host_project_load(argv[i], &project, err, sizeof(err)) != 0) {
            printf("FAIL %s: %s\n", argv[i], err);
            failures++;
            continue;
        }
        int costumes = 0, sounds = 0, missing = 0;
        for (int t = 0; t < project.target_count; t++) {
            costumes += project.targets[t].costume_count;
            sounds += project.targets[t].sound_count;
            for (int c = 0; c < project.targets[t].costume_count; c++) {
                if (project.targets[t].costumes[c].asset_index < 0) {
                    missing++;
                }
            }
            for (int s = 0; s < project.targets[t].sound_count; s++) {
                if (project.targets[t].sounds[s].asset_index < 0) {
                    missing++;
                }
            }
        }
        size_t bytes = 0;
        for (int a = 0; a < project.asset_count; a++) {
            bytes += project.assets[a].len;
        }
        printf("OK %s: name=%s fps=%d targets=%d costumes=%d sounds=%d assets=%d (%zu bytes) missing-assets=%d stage=%.0fx%.0f\n",
               argv[i], project.name, project.fps, project.target_count, costumes, sounds,
               project.asset_count, bytes, missing, project.stage_w, project.stage_h);
        if (argc > 2 && i == 1) {
            for (int t = 0; t < project.target_count && t < 30; t++) {
                const host_target_def *target = &project.targets[t];
                printf("  [%d] %-24s stage=%d layer=%d costumes=%d sounds=%d pos=%.1f,%.1f dir=%.1f size=%.0f rot=%d\n",
                       t, target->name, target->is_stage, target->layer, target->costume_count,
                       target->sound_count, target->x, target->y, target->direction, target->size,
                       target->rotation_style);
                for (int c = 0; c < target->costume_count && c < 4; c++) {
                    const host_costume *costume = &target->costumes[c];
                    printf("       costume %-20s asset=%-42s res=%d cx=%.2f cy=%.2f w=%.2f h=%.2f idx=%d\n",
                           costume->name, costume->asset, costume->resolution, costume->cx, costume->cy,
                           costume->w, costume->h, costume->asset_index);
                }
                for (int s = 0; s < target->sound_count && s < 3; s++) {
                    const host_sound *sound = &target->sounds[s];
                    printf("       sound   %-20s asset=%-42s rate=%.0f dur=%.3f\n", sound->name,
                           sound->asset, sound->rate, sound->duration);
                }
            }
        }
        host_project_free(&project);
    }
    printf("%s (%d failures)\n", failures == 0 ? "PASS" : "FAIL", failures);
    return failures == 0 ? 0 : 1;
}
