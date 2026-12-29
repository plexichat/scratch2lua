#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#define trace_fseek _fseeki64
#define trace_ftell _ftelli64
#else
#include "host_posix.h"
#define trace_fseek fseeko
#define trace_ftell ftello
#endif

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_trace_source.h"

/* ------------------------------------------------------------------------- */
/* Frame sources                                                             */
/* ------------------------------------------------------------------------- */

void trace_source_close(trace_source *source)
{
#ifdef S2L_HAVE_ENGINE
    if (source->live != NULL) {
        engine_source_close(source->live);
        free(source->live);
        source->live = NULL;
    }
#endif
    if (source->file != NULL) {
        fclose(source->file);
        source->file = NULL;
    }
    free(source->owned_memory);
    source->owned_memory = NULL;
    free(source->line);
    source->line = NULL;
}

#ifdef S2L_HAVE_ENGINE
int trace_source_open_live(trace_source *source, const char *project_dir, host_project *project,
                           int fps, unsigned seed, int trace_lists, const tw_settings *tw,
                           char *err, size_t errlen)
{
    memset(source, 0, sizeof(*source));
    source->project = project;
    source->path = project_dir;
    source->live = (engine_source *)calloc(1, sizeof(engine_source));
    if (source->live == NULL) {
        snprintf(err, errlen, "out of memory for the engine source");
        return -1;
    }
    snprintf(source->live_dir, sizeof(source->live_dir), "%s", project_dir);
    source->live_fps = fps;
    source->live_seed = seed;
    source->live_lists = trace_lists;
    if (tw != NULL) {
        source->live_tw = *tw;
    }
    if (engine_source_open(source->live, project_dir, fps, seed, trace_lists,
                           tw != NULL ? &source->live_tw : NULL, err, errlen) != 0) {
        free(source->live);
        source->live = NULL;
        return -1;
    }
    return 0;
}
#endif

static int trace_source_rewind_live(trace_source *source, char *err, size_t errlen)
{
#ifdef S2L_HAVE_ENGINE
    if (source->live == NULL) {
        return 0;
    }
    engine_source_close(source->live);
    return engine_source_open(source->live, source->live_dir, source->live_fps, source->live_seed,
                              source->live_lists, &source->live_tw, err, errlen);
#else
    (void)source;
    (void)err;
    (void)errlen;
    return 0;
#endif
}

/* A decompiled project directory: project.lua plus stdlib/. */
int path_is_project_dir(const char *path)
{
#if defined(_WIN32)
    char probe[MAX_PATH];
    snprintf(probe, sizeof(probe), "%s\\project.lua", path);
    DWORD attrs = GetFileAttributesA(probe);
    return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
#else
    char probe[MAX_PATH];
    if (host_path_join(probe, sizeof(probe), path, "project.lua") != 0) {
        return 0;
    }
    return host_path_is_file(probe);
#endif
}

int trace_source_open(trace_source *source, const char *path, host_project *project,
                      char *err, size_t errlen)
{
    memset(source, 0, sizeof(*source));
    source->file = fopen(path, "rb");
    if (source->file == NULL) {
        snprintf(err, errlen, "cannot open trace %s", path);
        return -1;
    }
    source->project = project;
    source->path = path;
    /* Read the whole trace into memory: per-frame fgets over multi-megabyte
     * capture lines costs tens of milliseconds per frame, while the in-memory
     * line reader scans once. Trace captures are bounded by the recording
     * length, so the file fits comfortably. */
    if (trace_fseek(source->file, 0, SEEK_END) == 0) {
        /* long is 32-bit on MinGW: a 2 GiB+ trace overflows ftell negative,
         * the reader starts at EOF and the run reports zero frames with no
         * error. Size the file with the 64-bit call and refuse sizes that
         * cannot be true. */
        long long size = trace_ftell(source->file);
        if (size < 0) {
            snprintf(err, errlen, "cannot size trace %s (tell returned %lld)", path, size);
            fclose(source->file);
            source->file = NULL;
            return -1;
        }
        if (size > 0 && trace_fseek(source->file, 0, SEEK_SET) == 0) {
            uint8_t *data = (uint8_t *)malloc((size_t)size);
            if (data != NULL) {
                size_t total = 0;
                while (total < (size_t)size) {
                    size_t got = fread(data + total, 1, (size_t)size - total, source->file);
                    if (got == 0) {
                        break;
                    }
                    total += got;
                }
                fclose(source->file);
                source->file = NULL;
                source->owned_memory = data;
                source->memory = data;
                source->memory_len = total;
                source->memory_pos = 0;
                /* Sniff the magic: a .s2ltrace binary decodes straight from
                 * the memory image; anything else is a JSON line trace. */
                if (total >= 8 && memcmp(data, S2L_TRACE_MAGIC, 4) == 0) {
                    s2l_bin_cursor cursor = {data, data + total, 0};
                    s2l_trace_header header;
                    if (s2l_bin_read_header(&cursor, &header, err, errlen) == 0) {
                        source->is_bin = 1;
                        source->bin_start = cursor.p;
                        source->bin = cursor;
                    } else {
                        fprintf(stderr, "scratchhost: %s\n", err);
                    }
                }
            }
        }
    }
    return 0;
}

int trace_source_open_memory(trace_source *source, const uint8_t *data, size_t len,
                             host_project *project)
{
    memset(source, 0, sizeof(*source));
    source->memory = data;
    source->memory_len = len;
    source->memory_pos = 0;
    source->project = project;
    source->path = "<embedded trace>";
    return 0;
}

void trace_source_rewind(trace_source *source)
{
#ifdef S2L_HAVE_ENGINE
    if (source->live != NULL) {
        char err[256] = {0};
        if (trace_source_rewind_live(source, err, sizeof(err)) != 0) {
            fprintf(stderr, "scratchhost: cannot restart the engine: %s\n", err);
        }
        return;
    }
#endif
    if (source->file != NULL) {
        rewind(source->file);
    }
    if (source->is_bin) {
        source->bin.p = source->bin_start;
    }
    source->memory_pos = 0;
}

/* Read one line, growing the buffer as needed. Returns the length or -1.
 *
 * fgets is character-at-a-time on this platform's C runtime, which costs
 * ~15 ms on a multi-megabyte trace line — more than parsing it. Read in
 * blocks and find the newline with memchr instead, pushing back whatever the
 * block read past it. */
static long read_line(FILE *file, char **buffer, size_t *capacity)
{
    size_t length = 0;
    if (*buffer == NULL || *capacity == 0) {
        *capacity = 65536;
        *buffer = (char *)malloc(*capacity);
        if (*buffer == NULL) {
            return -1;
        }
    }
    for (;;) {
        if (length + 1 >= *capacity) {
            size_t grown = *capacity * 2;
            char *bigger = (char *)realloc(*buffer, grown);
            if (bigger == NULL) {
                return -1;
            }
            *buffer = bigger;
            *capacity = grown;
        }
        size_t want = *capacity - length - 1;
        size_t got = fread(*buffer + length, 1, want, file);
        if (got == 0) {
            if (length == 0) {
                return -1;
            }
            (*buffer)[length] = '\0';
            return (long)length;
        }
        char *newline = (char *)memchr(*buffer + length, '\n', got);
        length += got;
        if (newline != NULL) {
            size_t past = (size_t)((*buffer + length) - (newline + 1));
            if (past > 0) {
                fseek(file, -(long)past, SEEK_CUR);
            }
            length = (size_t)(newline - *buffer) + 1;
            (*buffer)[length] = '\0';
            return (long)length;
        }
    }
}

/* Returns 1 on a frame, 0 at end of trace, -1 on error. */
/* Read one line from an in-memory trace buffer. */
static long read_line_memory(trace_source *source)
{
    if (source->memory_pos >= source->memory_len) {
        return -1;
    }
    size_t start = source->memory_pos;
    size_t end = start;
    while (end < source->memory_len && source->memory[end] != 10) {
        end++;
    }
    size_t length = end - start;
    if (length + 1 > source->capacity) {
        size_t grown = length + 1;
        char *bigger = (char *)realloc(source->line, grown);
        if (bigger == NULL) {
            return -1;
        }
        source->line = bigger;
        source->capacity = grown;
    }
    memcpy(source->line, source->memory + start, length);
    source->line[length] = 0;
    source->memory_pos = end < source->memory_len ? end + 1 : end;
    return (long)length;
}

int trace_source_next(trace_source *source, host_frame *frame, char *err, size_t errlen)
{
#ifdef S2L_HAVE_ENGINE
    if (source->live != NULL) {
        if (source->pending.valid || source->pending.answer[0] != '\0') {
            s2l_input in;
            memset(&in, 0, sizeof(in));
            in.keys_down = source->pending.keys_down;
            in.click = source->pending.click;
            in.mouse_down = source->pending.mouse_down;
            in.mouse_x = source->pending.mouse_x;
            in.mouse_y = source->pending.mouse_y;
            in.answer = source->pending.answer[0] != '\0' ? source->pending.answer : NULL;
            in.username = source->live_tw.username[0] != '\0' ? source->live_tw.username : NULL;
            engine_source_input(source->live, &in);
            source->pending.valid = 0;
            source->pending.answer[0] = '\0';
        }
        int rc = engine_source_step(source->live, frame, err, errlen);
        if (rc <= 0) {
            return rc;
        }
        host_frame_bind(frame, source->project);
        return 1;
    }
#endif
    long got;
    if (source->file == NULL && source->memory == NULL) {
        return 0;
    }
    if (source->is_bin) {
        if (source->bin.p >= source->bin.end) {
            return 0;
        }
        if (s2l_bin_read_frame(&source->bin, source->want_lists, frame, err, errlen) != 0) {
            return -1;
        }
        host_frame_bind(frame, source->project);
        return 1;
    }
    if (source->memory != NULL) {
        got = read_line_memory(source);
    } else {
        got = read_line(source->file, &source->line, &source->capacity);
    }
    if (got < 0) {
        return 0;
    }
    while (got > 0 && (source->line[got - 1] == 10 || source->line[got - 1] == 13)) {
        got--;
    }
    if (got == 0) {
        return trace_source_next(source, frame, err, errlen);
    }
    if (host_trace_parse_opts(source->line, (size_t)got, source->want_lists, frame, err,
                              errlen) != 0) {
        return -1;
    }
    host_frame_bind(frame, source->project);
    return 1;
}
