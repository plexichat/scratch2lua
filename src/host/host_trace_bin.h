#ifndef HOST_TRACE_BIN_H
#define HOST_TRACE_BIN_H

#include <stddef.h>
#include <stdint.h>

#include "host_frame.h"

/* Binary trace format v2 (.s2ltrace), per
 * handoffs/SCRA-3/binary-trace-spec.md: little-endian, byte-packed, every
 * multi-byte field moved through memcpy (never a pointer cast), one
 * sequential scan, versioned header. Version 2 appends the monitor snapshots
 * and the pending ask state (question, question_in_bubble) to each frame
 * record; version 1 files still read with no monitors and no question. The
 * same records serve live capture and replay; JSON stays an optional
 * human-readable export. */

#define S2L_TRACE_MAGIC "S2LT"
#define S2L_TRACE_VERSION 2u
#define S2L_TRACE_VERSION_MIN 1u

#define S2L_TRACE_FLAG_LISTS 0x1u
#define S2L_TRACE_FLAG_PEN 0x2u
#define S2L_TRACE_FLAG_EFFECTS 0x4u

/* Pen op kinds as stored on disk (s2l_pen_kind order). */
#define S2L_BIN_PEN_LINE 0
#define S2L_BIN_PEN_DOT 1
#define S2L_BIN_PEN_STAMP 2
#define S2L_BIN_PEN_CLEAR 3
#define S2L_BIN_PEN_TEXT 4

/* Value kinds for variables and list items. */
#define S2L_BIN_VAL_NUM 0
#define S2L_BIN_VAL_STR 1
#define S2L_BIN_VAL_BOOL 2

typedef struct s2l_trace_header {
    uint32_t version;     /* format version read from the file (1 or 2) */
    double stage_w, stage_h;
    uint32_t fps;
    uint32_t seed;
    uint32_t flags;
    uint32_t frame_count; /* 0 = unknown / streaming */
    char name[256];
} s2l_trace_header;

/* Writer: an append-only growable byte buffer. */
typedef struct s2l_bin_buf {
    uint8_t *data;
    size_t len;
    size_t cap;
    int failed; /* an allocation failed; every writer becomes a no-op */
} s2l_bin_buf;

void s2l_bin_buf_free(s2l_bin_buf *buf);

int s2l_bin_write_header(s2l_bin_buf *out, const s2l_trace_header *header, char *err,
                         size_t errlen);
/* Encodes one frame record; list and pen contents follow host_frame as-is. */
int s2l_bin_write_frame(s2l_bin_buf *out, const host_frame *frame, char *err, size_t errlen);

/* Reader: a cursor over a memory image of the whole file. */
typedef struct s2l_bin_cursor {
    const uint8_t *p;
    const uint8_t *end;
    uint32_t version; /* header version; 0 until s2l_bin_read_header runs */
} s2l_bin_cursor;

int s2l_bin_read_header(s2l_bin_cursor *cur, s2l_trace_header *out, char *err, size_t errlen);
/* Decodes one frame record into a fresh host_frame (owned strings); when
 * want_lists is 0, list contents are skipped without materialising items. */
int s2l_bin_read_frame(s2l_bin_cursor *cur, int want_lists, host_frame *out, char *err,
                       size_t errlen);

#endif
