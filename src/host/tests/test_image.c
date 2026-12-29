/* test_image: decode every asset in the scratch2lua reference projects, report
 * per-extension throughput, dump samples as PNG, and cross-check SVG logical
 * sizes against the dimensions recorded in each project.lua. */

#include "image_checks.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

int main(int argc, char **argv)
{
    static project projects[MAX_PROJECTS];
    int n_projects = 0;
    int i, j;
    int limit = 12;
    float scale = 1.0f;
    char dump_root[MAX_PATH_LEN];
    char default_dirs[MAX_PROJECTS][MAX_PATH_LEN];
    const char *dirs[MAX_PROJECTS];
    int n_dirs = 0;
    ext_stat ext_stats[32];
    int n_ext = 0;
    int total_images = 0, total_failures = 0, total_blank = 0;
    int total_detailed = 0, total_solid = 0, total_transparent = 0;
    int total_invalid_dims = 0;
    int svg_compared = 0, svg_ok = 0, svg_no_dims = 0, svg_missing = 0;
    int bmp_compared = 0, bmp_ok = 0;
    int dumped_ok = 0;
    int dump_failures = 0;
    int scale_checks = 0;
    int first_svg_probed = 0;
    int gate_fail = 0;
    int contract_count = 0;
    int contract_failures = 0;
    double mast_wall = -1.0;
    double mast_images_ms = -1.0;
    int mast_files = 0, mast_images = 0, mast_skipped = 0;

    for (i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-n") == 0 && i + 1 < argc) {
            limit = atoi(argv[++i]);
        } else if (strcmp(argv[i], "-s") == 0 && i + 1 < argc) {
            scale = (float)atof(argv[++i]);
        } else if (strcmp(argv[i], "-d") == 0 && i + 1 < argc) {
            snprintf(dump_root, sizeof dump_root, "%s", argv[++i]);
        } else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            printf("usage: test_image [-n limit] [-s scale] [-d dump_root] [project_dir...]\n");
            return 0;
        } else if (argv[i][0] == '-') {
            fprintf(stderr, "unknown option %s\n", argv[i]);
            return 2;
        } else if (n_dirs < MAX_PROJECTS) {
            dirs[n_dirs++] = argv[i];
        }
    }

    if (n_dirs == 0) {
        const char *tmp = getenv("TEMP");
        static const char *names[3] = {"out_2048", "out_mast3", "out_physics"};
        static const char *fallback[3] = {"game2048", "mast3d", "physics"};
        if (tmp == NULL || *tmp == '\0')
            tmp = getenv("TMP");
        if (tmp == NULL || *tmp == '\0')
            tmp = "/tmp";
        for (i = 0; i < 3; i++) {
            struct stat st;
            snprintf(default_dirs[i], MAX_PATH_LEN, "%s/%s", tmp, names[i]);
            /* CI decompiles the projects into the temp dir; a local checkout
             * keeps them under out/<project> next to the build directory. */
            if (stat(default_dirs[i], &st) != 0 || !S_ISDIR(st.st_mode)) {
                char alt[MAX_PATH_LEN];
                snprintf(alt, sizeof(alt), "../../out/%s", fallback[i]);
                if (stat(alt, &st) == 0 && S_ISDIR(st.st_mode))
                    snprintf(default_dirs[i], MAX_PATH_LEN, "%s", alt);
            }
            dirs[n_dirs++] = default_dirs[i];
        }
    }

    if (dump_root[0] == '\0') {
        const char *home = getenv("USERPROFILE");
        if (home == NULL || *home == '\0')
            home = getenv("HOME");
        if (home == NULL || *home == '\0')
            home = ".";
        snprintf(dump_root, sizeof dump_root, "%s/.capy/work/imgdump", home);
    }

    if (n_projects > MAX_PROJECTS)
        n_projects = MAX_PROJECTS;

    contract_failures = contract_checks(dump_root, &contract_count);
    if (contract_failures > 0)
        gate_fail = 1;

    memset(projects, 0, sizeof projects);
    memset(ext_stats, 0, sizeof ext_stats);

    for (i = 0; i < n_dirs; i++) {
        project *p = &projects[n_projects];
        double t0, t1;
        int dumps_for_project = 0;

        snprintf(p->dir, sizeof p->dir, "%s", dirs[i]);
        snprintf(p->name, sizeof p->name, "%s", base_name(dirs[i]));
        snprintf(p->assets_dir, sizeof p->assets_dir, "%s/assets", dirs[i]);

        if (discover_assets(p) != 0)
            return 1;

        printf("== %s (%s)\n", p->name, p->assets_dir);
        t0 = now_ms();
        for (j = 0; j < p->n_assets; j++) {
            asset *a = &p->assets[j];
            host_image img;
            float lw = 0.0f, lh = 0.0f;
            char err[256];
            char path[MAX_PATH_LEN];
            unsigned char *buf;
            size_t len = 0;
            double d0, d1;
            int rc;

            if (!is_image_ext(a->ext)) {
                p->n_skipped++;
                continue;
            }
            p->n_images++;

            snprintf(path, sizeof path, "%s/%s", p->assets_dir, a->name);
            buf = read_file(path, &len);
            if (buf == NULL) {
                snprintf(a->err, sizeof a->err, "%s: cannot read file", a->name);
                a->decode_ms = 0.0;
                continue;
            }

            err[0] = '\0';
            memset(&img, 0, sizeof img);
            d0 = now_ms();
            rc = host_image_load_memory(buf, len, a->name, scale, &img, &lw, &lh, err,
                                        sizeof err);
            d1 = now_ms();
            a->decode_ms = d1 - d0;

            if (strcmp(a->ext, "svg") == 0) {
                a->has_text = contains_ci(buf, len, "<text");
                a->has_image = contains_ci(buf, len, "<image");
            }

            if (rc != 0) {
                free(buf);
                snprintf(a->err, sizeof a->err, "%s", err);
                if (strcmp(a->ext, "svg") == 0 && strstr(a->err, "zero-size SVG") != NULL)
                    a->expected_blank = 1;
                continue;
            }

            a->decoded = 1;
            a->w = img.w;
            a->h = img.h;
            a->logical_w = lw;
            a->logical_h = lh;
            a->kind = classify_image(&img);
            p->pixels += (long long)img.w * (long long)img.h;

            if (strcmp(a->ext, "svg") == 0) {
                host_image img2;
                float lw2 = 0.0f, lh2 = 0.0f;
                char err2[256];
                float probe = first_svg_probed ? 2.0f : 0.0f;
                int e2w = (int)ceil((double)lw * (double)(probe > 0.0f ? probe : 1.0f));
                int e2h = (int)ceil((double)lh * (double)(probe > 0.0f ? probe : 1.0f));

                first_svg_probed = 1;
                err2[0] = '\0';
                memset(&img2, 0, sizeof img2);
                if (host_image_load_memory(buf, len, a->name, probe, &img2, &lw2, &lh2,
                                           err2, sizeof err2) != 0) {
                    total_invalid_dims++;
                    printf("  SCALE CHECK FAILED %s (scale %.1f): %s\n", a->name,
                           (double)probe, err2);
                } else {
                    scale_checks++;
                    /* An empty costume keeps its transparent 1x1 raster at
                     * every scale; there is no logical size to scale. */
                    if (lw <= 0.0f || lh <= 0.0f) {
                        e2w = 1;
                        e2h = 1;
                    }
                    if (img2.w != e2w || img2.h != e2h) {
                        total_invalid_dims++;
                        printf("  SCALE CHECK FAILED %s (scale %.1f): %dx%d, expected %dx%d\n",
                               a->name, (double)probe, img2.w, img2.h, e2w, e2h);
                    }
                    host_image_free(&img2);
                }
            }
            free(buf);

            if (img.w <= 0 || img.h <= 0) {
                total_invalid_dims++;
            } else if (strcmp(a->ext, "svg") == 0) {
                int expect_w = lw <= 0.0f ? 1 : (int)ceil((double)lw * (double)scale);
                int expect_h = lh <= 0.0f ? 1 : (int)ceil((double)lh * (double)scale);
                if (img.w != expect_w || img.h != expect_h) {
                    total_invalid_dims++;
                    printf("  BAD RASTER SIZE %s: %dx%d, expected %dx%d at scale %.3f\n",
                           a->name, img.w, img.h, expect_w, expect_h, (double)scale);
                }
            } else if ((double)img.w != (double)lw || (double)img.h != (double)lh) {
                total_invalid_dims++;
                printf("  BAD LOGICAL SIZE %s: %dx%d vs %.3f x %.3f\n", a->name, img.w, img.h,
                       (double)lw, (double)lh);
            }

            if (a->kind == KIND_DETAILED)
                total_detailed++;
            else if (a->kind == KIND_SOLID)
                total_solid++;
            else
                total_transparent++;

            {
                if (limit > 0 && dumps_for_project < limit) {
                    a->want_dump = 1;
                    dumps_for_project++;
                }
            }

            host_image_free(&img);
        }
        t1 = now_ms();
        p->wall_ms = t1 - t0;

        for (j = 0; j < p->n_assets; j++) {
            asset *a = &p->assets[j];
            host_image img;
            float lw = 0.0f, lh = 0.0f;
            char err[256];
            char path[MAX_PATH_LEN];
            unsigned char *buf;
            size_t len = 0;

            if (!a->want_dump)
                continue;
            snprintf(path, sizeof path, "%s/%s", p->assets_dir, a->name);
            buf = read_file(path, &len);
            if (buf == NULL) {
                dump_failures++;
                continue;
            }
            if (host_image_load_memory(buf, len, a->name, scale, &img, &lw, &lh, err,
                                       sizeof err) != 0) {
                dump_failures++;
            } else {
                if (dump_png(dump_root, p, a, &img) == 0)
                    dumped_ok++;
                else
                    dump_failures++;
                host_image_free(&img);
            }
            free(buf);
        }

        for (j = 0; j < p->n_assets; j++) {
            asset *a = &p->assets[j];
            if (!is_image_ext(a->ext))
                continue;
            p->image_ms += a->decode_ms;
            total_images++;
            if (!a->decoded) {
                if (a->expected_blank)
                    total_blank++;
                else
                    total_failures++;
            }
        }

        printf("   %d files: %d images (%d svg, %d png, %d jpg, %d gif), %d non-image\n",
               p->n_assets, p->n_images,
               count_ext(p, "svg"), count_ext(p, "png"), count_ext(p, "jpg") +
               count_ext(p, "jpeg"), count_ext(p, "gif"), p->n_skipped);
        printf("   decode %.2f ms, walk %.2f ms, %.2f MP (%.1f MP/s)\n", p->image_ms,
               p->wall_ms, (double)p->pixels / 1e6,
               p->image_ms > 0.0 ? (double)p->pixels / 1e6 / (p->image_ms / 1000.0) : 0.0);
        printf("   kinds: detailed %d, solid %d, transparent %d\n",
               count_kind(p, KIND_DETAILED), count_kind(p, KIND_SOLID),
               count_kind(p, KIND_TRANSPARENT));

        {
            int slow[5] = {-1, -1, -1, -1, -1};
            int k, s;
            for (k = 0; k < p->n_assets; k++) {
                if (!is_image_ext(p->assets[k].ext))
                    continue;
                for (s = 0; s < 5; s++) {
                    if (slow[s] < 0 || p->assets[k].decode_ms > p->assets[slow[s]].decode_ms) {
                        int t;
                        for (t = 4; t > s; t--)
                            slow[t] = slow[t - 1];
                        slow[s] = k;
                        break;
                    }
                }
            }
            printf("   slowest:");
            for (s = 0; s < 5; s++) {
                if (slow[s] < 0)
                    break;
                printf(" %s %.1fms", p->assets[slow[s]].name,
                       p->assets[slow[s]].decode_ms);
            }
            printf("\n");
        }

        if (strstr(p->name, "mast3") != NULL) {
            mast_wall = p->wall_ms;
            mast_images_ms = p->image_ms;
            mast_files = p->n_assets;
            mast_images = p->n_images;
            mast_skipped = p->n_skipped;
        }
        n_projects++;
    }

    for (i = 0; i < n_projects; i++) {
        project *p = &projects[i];
        for (j = 0; j < p->n_assets; j++) {
            asset *a = &p->assets[j];
            int k;
            if (!is_image_ext(a->ext))
                continue;
            for (k = 0; k < n_ext; k++) {
                if (strcmp(ext_stats[k].ext, a->ext) == 0)
                    break;
            }
            if (k == n_ext) {
                if (n_ext >= (int)(sizeof ext_stats / sizeof ext_stats[0]))
                    continue;
                snprintf(ext_stats[n_ext].ext, sizeof ext_stats[n_ext].ext, "%s", a->ext);
                n_ext++;
            }
            ext_stats[k].count++;
            ext_stats[k].bytes += a->bytes;
            ext_stats[k].ms += a->decode_ms;
            if (a->decoded)
                ext_stats[k].pixels += (long long)a->w * (long long)a->h;
            if (!a->decoded && !a->expected_blank)
                ext_stats[k].failures++;
        }
    }

    printf("\n-- per-extension summary --\n");
    printf("%-6s %6s %6s %12s %8s %10s %9s\n", "ext", "count", "fail", "bytes", "MP",
           "decode ms", "MP/s");
    for (i = 0; i < n_ext; i++) {
        double mp = (double)ext_stats[i].pixels / 1e6;
        double mps = ext_stats[i].ms > 0.0 ? mp / (ext_stats[i].ms / 1000.0) : 0.0;
        printf("%-6s %6d %6d %12ld %8.2f %10.2f %9.1f\n", ext_stats[i].ext,
               ext_stats[i].count, ext_stats[i].failures, ext_stats[i].bytes, mp,
               ext_stats[i].ms, mps);
    }

    printf("\n-- failures --\n");
    if (total_failures == 0) {
        printf("none\n");
    } else {
        for (i = 0; i < n_projects; i++) {
            project *p = &projects[i];
            for (j = 0; j < p->n_assets; j++) {
                asset *a = &p->assets[j];
                if (is_image_ext(a->ext) && !a->decoded && !a->expected_blank)
                    printf("  %s/%s: %s\n", p->name, a->name, a->err);
            }
        }
        gate_fail = 1;
    }

    printf("\n-- expected skips --\n");
    if (total_blank == 0) {
        printf("none\n");
    } else {
        for (i = 0; i < n_projects; i++) {
            project *p = &projects[i];
            for (j = 0; j < p->n_assets; j++) {
                asset *a = &p->assets[j];
                if (is_image_ext(a->ext) && !a->decoded && a->expected_blank)
                    printf("  %s/%s: %s\n", p->name, a->name, a->err);
            }
        }
    }

    printf("\n-- transparent outputs --\n");
    {
        int shown = 0;
        for (i = 0; i < n_projects; i++) {
            project *p = &projects[i];
            for (j = 0; j < p->n_assets; j++) {
                asset *a = &p->assets[j];
                if (!a->decoded || a->kind != KIND_TRANSPARENT)
                    continue;
                printf("  %s/%s (%.3g x %.3g)", p->name, a->name,
                       (double)a->logical_w, (double)a->logical_h);
                if (a->has_text)
                    printf(" [<text>]");
                if (a->has_image)
                    printf(" [<image>]");
                printf("\n");
                shown++;
            }
        }
        if (shown == 0)
            printf("none\n");
    }

    printf("\n-- unsupported SVG content (nanosvg ignores these) --\n");
    {
        int text_n = 0, image_n = 0, both_n = 0, text_blank = 0, image_blank = 0;
        int shown = 0;
        char gaps_path[MAX_PATH_LEN + 32];
        FILE *gaps;

        mkdir_p(dump_root);
        snprintf(gaps_path, sizeof gaps_path, "%s/nanosvg-gaps.txt", dump_root);
        gaps = fopen(gaps_path, "w");
        if (gaps != NULL) {
            fprintf(gaps, "# SVG assets whose content nanosvg cannot rasterise\n");
            fprintf(gaps, "# format: project/asset | feature | result | logical size\n");
        }
        for (i = 0; i < n_projects; i++) {
            project *p = &projects[i];
            for (j = 0; j < p->n_assets; j++) {
                asset *a = &p->assets[j];
                if (!a->decoded || strcmp(a->ext, "svg") != 0)
                    continue;
                if (!a->has_text && !a->has_image)
                    continue;
                printf("  %s/%s: ", p->name, a->name);
                if (a->has_text) {
                    printf("<text>");
                    text_n++;
                    if (a->kind == KIND_TRANSPARENT)
                        text_blank++;
                }
                if (a->has_text && a->has_image)
                    printf(" + ");
                if (a->has_image) {
                    printf("<image>");
                    image_n++;
                    if (a->kind == KIND_TRANSPARENT)
                        image_blank++;
                }
                if (a->has_text && a->has_image)
                    both_n++;
                printf(a->kind == KIND_TRANSPARENT ? " (fully transparent)\n"
                                                   : " (rendered without that content)\n");
                if (gaps != NULL) {
                    fprintf(gaps, "%s/%s | %s%s%s | %s | %.4g x %.4g\n", p->name, a->name,
                            a->has_text ? "<text>" : "",
                            (a->has_text && a->has_image) ? "+" : "",
                            a->has_image ? "<image>" : "",
                            a->kind == KIND_TRANSPARENT ? "fully transparent"
                                                        : "partial (content missing)",
                            (double)a->logical_w, (double)a->logical_h);
                }
                shown++;
            }
        }
        if (shown == 0)
            printf("none\n");
        printf("  text-bearing SVG assets: %d (%d fully transparent); image-bearing: %d "
               "(%d fully transparent); both: %d\n",
               text_n, text_blank, image_n, image_blank, both_n);
        if (gaps != NULL) {
            fprintf(gaps, "\n# other fully transparent outputs (not text/image)\n");
            for (i = 0; i < n_projects; i++) {
                project *p = &projects[i];
                for (j = 0; j < p->n_assets; j++) {
                    asset *a = &p->assets[j];
                    if (!a->decoded || a->kind != KIND_TRANSPARENT || a->has_text ||
                        a->has_image)
                        continue;
                    fprintf(gaps, "%s/%s | - | fully transparent | %.4g x %.4g\n", p->name,
                            a->name, (double)a->logical_w, (double)a->logical_h);
                }
            }
            fclose(gaps);
            printf("  gap list: %s\n", gaps_path);
        }
    }

    printf("\n-- SVG size cross-check (project w/h vs logical size) --\n");
    for (i = 0; i < n_projects; i++) {
        project *p = &projects[i];
        static costume costumes[MAX_COSTUMES];
        int n_c, k;
        int compared = 0, ok = 0, no_dims = 0, missing = 0, refs_svg = 0, refs_other = 0;

        n_c = collect_costumes(p->dir, costumes, MAX_COSTUMES);
        if (n_c < 0) {
            printf("  %s: project did not load, skipped\n", p->name);
            continue;
        }

        for (k = 0; k < n_c; k++) {
            costume *c = &costumes[k];
            asset *a = find_asset(p, c->asset);
            if (a == NULL) {
                missing++;
                continue;
            }
            if (strcmp(a->ext, "svg") != 0) {
                refs_other++;
                continue;
            }
            refs_svg++;
            if (!a->decoded)
                continue;
            if (!c->has_w || !c->has_h) {
                no_dims++;
                continue;
            }
            compared++;
            svg_compared++;
            if (fabs((double)a->logical_w - c->w) <= 1.0 &&
                fabs((double)a->logical_h - c->h) <= 1.0) {
                ok++;
                svg_ok++;
            } else {
                printf("  MISMATCH %s/%s: ours %.4f x %.4f, project.lua %.4f x %.4f\n",
                       p->name, c->asset, (double)a->logical_w, (double)a->logical_h, c->w,
                       c->h);
            }
        }
        svg_no_dims += no_dims;
        svg_missing += missing;
        printf("  %s: %d referenced SVG assets, %d compared, %d within 1.0 (%.1f%%), "
               "%d SVG without w/h, %d non-SVG costumes, %d missing asset\n",
               p->name, refs_svg, compared, ok, compared > 0 ? 100.0 * ok / compared : 100.0,
               no_dims, refs_other, missing);
    }
    printf("  overall: %d/%d SVG assets within 1.0 = %.1f%% (gate 95.0%%), %d without "
           "w/h, %d referenced but missing\n",
           svg_ok, svg_compared, svg_compared > 0 ? 100.0 * svg_ok / svg_compared : 100.0,
           svg_no_dims, svg_missing);
    if (svg_compared > 0 && 100.0 * svg_ok / svg_compared < 95.0) {
        printf("  SVG SIZE GATE FAILED\n");
        gate_fail = 1;
    }

    printf("\n-- bitmap pixel-size cross-check (w/h x resolution) --\n");
    for (i = 0; i < n_projects; i++) {
        project *p = &projects[i];
        static costume costumes[MAX_COSTUMES];
        int n_c, k;

        n_c = collect_costumes(p->dir, costumes, MAX_COSTUMES);
        if (n_c < 0)
            continue;
        for (k = 0; k < n_c; k++) {
            costume *c = &costumes[k];
            asset *a = find_asset(p, c->asset);
            double expect_w, expect_h;
            if (a == NULL || !a->decoded || strcmp(a->ext, "svg") == 0)
                continue;
            if (!c->has_w || !c->has_h)
                continue;
            expect_w = c->w * c->resolution;
            expect_h = c->h * c->resolution;
            bmp_compared++;
            if (fabs((double)a->w - expect_w) <= 1.0 &&
                fabs((double)a->h - expect_h) <= 1.0) {
                bmp_ok++;
            } else {
                printf("  MISMATCH %s/%s: pixels %dx%d, project.lua %.4f x %.4f * %.3g\n",
                       p->name, c->asset, a->w, a->h, c->w, c->h, c->resolution);
            }
        }
    }
    printf("  %d/%d bitmap assets match w/h x resolution within 1.0\n", bmp_ok, bmp_compared);

    printf("\n-- dumps --\n");
    printf("  %d PNGs written to %s, %d write failures\n", dumped_ok, dump_root,
           dump_failures);

    printf("\n-- mast3d timing (scale %.3f) --\n", (double)scale);
    if (mast_wall < 0.0) {
        printf("  mast3d project not found\n");
    } else {
        printf("  %d asset files: %d images decoded (%d non-image skipped)\n", mast_files,
               mast_images, mast_skipped);
        printf("  host_image decode total: %.2f ms (gate 2000.00 ms)\n", mast_images_ms);
        printf("  walk incl. read/classify/scale-probe: %.2f ms\n", mast_wall);
        if (mast_images_ms >= 2000.0) {
            printf("  TIMING GATE FAILED\n");
            gate_fail = 1;
        }
    }

    printf("\n-- totals --\n");
    {
        long long total_pixels = 0;
        for (i = 0; i < n_projects; i++)
            total_pixels += projects[i].pixels;
        printf("  %d image assets, %.2f MP decoded\n", total_images,
               (double)total_pixels / 1e6);
    }
    printf("  kinds: %d detailed, %d solid, %d transparent\n", total_detailed, total_solid,
           total_transparent);
    printf("  failures: %d, expected blank skips: %d, invalid dimensions: %d\n",
           total_failures, total_blank, total_invalid_dims);
    printf("  contract checks: %d with %d failures\n", contract_count, contract_failures);
    printf("  SVG scale-invariance checks: %d\n", scale_checks);
    if (total_invalid_dims > 0)
        gate_fail = 1;

    if (gate_fail) {
        printf("\nRESULT: FAIL\n");
        return 1;
    }
    printf("\nRESULT: PASS\n");
    return 0;
}
