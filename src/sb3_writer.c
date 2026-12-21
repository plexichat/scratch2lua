#include "lua.h"

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int s2l_register_sb3_writer(lua_State *L);

/* ------------------------------------------------------------------------- */
/* Deterministic store-only ZIP writer                                       */
/* ------------------------------------------------------------------------- */
static uint32_t crc_table[256];
static int crc_ready = 0;
static void crc_init(void) {
  if (crc_ready) return;
  for (uint32_t i = 0; i < 256; i++) {
    uint32_t c = i;
    for (int k = 0; k < 8; k++)
      c = (c & 1) ? 0xedb88320u ^ (c >> 1) : (c >> 1);
    crc_table[i] = c;
  }
  crc_ready = 1;
}
static uint32_t crc32_bytes(const unsigned char *data, size_t n) {
  crc_init();
  uint32_t c = 0xffffffffu;
  for (size_t i = 0; i < n; i++)
    c = crc_table[(c ^ data[i]) & 0xff] ^ (c >> 8);
  return c ^ 0xffffffffu;
}
static int put_u16(FILE *f, uint16_t v) {
  unsigned char b[2] = {(unsigned char)(v & 0xff), (unsigned char)(v >> 8)};
  return fwrite(b, 1, 2, f) == 2;
}
static int put_u32(FILE *f, uint32_t v) {
  unsigned char b[4] = {(unsigned char)(v & 0xff), (unsigned char)((v >> 8) & 0xff),
                        (unsigned char)((v >> 16) & 0xff),
                        (unsigned char)((v >> 24) & 0xff)};
  return fwrite(b, 1, 4, f) == 4;
}
typedef struct ZipEntry {
  const char *name;
  size_t name_len;
  const unsigned char *data;
  size_t data_len;
  uint32_t crc;
  uint32_t offset;
} ZipEntry;
static int write_zip(const char *path, const char *json,
                     Table *assets, lua_State *L) {
  int count = 1 + (assets ? table_len(assets) : 0);
  ZipEntry *entries = (ZipEntry *)calloc((size_t)count, sizeof(ZipEntry));
  if (!entries) { lua_error_msg(L, "s2l.write_sb3: out of memory"); }
  entries[0].name = "project.json";
  entries[0].name_len = strlen("project.json");
  entries[0].data = (const unsigned char *)json;
  entries[0].data_len = strlen(json);
  if (assets) {
    for (int i = 0; i < table_len(assets); i++) {
      TValue item = table_get(assets, tv_int(i + 1));
      if (item.tt != TV_TABLE) {
        free(entries);
        lua_error_msg(L, "s2l.write_sb3: assets must be an array of {name,data}");
      }
      Table *a = vtable(item);
      TValue name = table_getstr(L->vm, a, "name");
      TValue data = table_getstr(L->vm, a, "data");
      if (name.tt != TV_STR || data.tt != TV_STR) {
        free(entries);
        lua_error_msg(L, "s2l.write_sb3: asset entry needs string name and data");
      }
      entries[i + 1].name = vstr(name)->data;
      entries[i + 1].name_len = vstr(name)->len;
      entries[i + 1].data = (const unsigned char *)vstr(data)->data;
      entries[i + 1].data_len = vstr(data)->len;
    }
  }
  for (int i = 0; i < count; i++)
    entries[i].crc = crc32_bytes(entries[i].data, entries[i].data_len);
  FILE *f = fopen(path, "wb");
  if (!f) {
    char msg[1200];
    snprintf(msg, sizeof(msg), "s2l.write_sb3: cannot write %s: %s", path,
             strerror(errno));
    free(entries);
    lua_error_msg(L, msg);
  }
  uint32_t offset = 0;
  for (int i = 0; i < count; i++) {
    ZipEntry *e = &entries[i];
    e->offset = offset;
    if (!put_u32(f, 0x04034b50u) || !put_u16(f, 20) || !put_u16(f, 0) ||
        !put_u16(f, 0) || !put_u16(f, 0) || !put_u16(f, 0) ||
        !put_u32(f, e->crc) || !put_u32(f, (uint32_t)e->data_len) ||
        !put_u32(f, (uint32_t)e->data_len) || !put_u16(f, (uint16_t)e->name_len) ||
        !put_u16(f, 0)) {
      fclose(f); free(entries);
      lua_error_msg(L, "s2l.write_sb3: short write");
    }
    if (fwrite(e->name, 1, e->name_len, f) != e->name_len ||
        fwrite(e->data, 1, e->data_len, f) != e->data_len) {
      fclose(f); free(entries);
      lua_error_msg(L, "s2l.write_sb3: short write");
    }
    offset += 30u + (uint32_t)e->name_len + (uint32_t)e->data_len;
  }
  uint32_t central_offset = offset;
  for (int i = 0; i < count; i++) {
    ZipEntry *e = &entries[i];
    if (!put_u32(f, 0x02014b50u) || !put_u16(f, 20) || !put_u16(f, 20) ||
        !put_u16(f, 0) || !put_u16(f, 0) || !put_u16(f, 0) || !put_u16(f, 0) ||
        !put_u32(f, e->crc) || !put_u32(f, (uint32_t)e->data_len) ||
        !put_u32(f, (uint32_t)e->data_len) || !put_u16(f, (uint16_t)e->name_len) ||
        !put_u16(f, 0) || !put_u16(f, 0) || !put_u16(f, 0) || !put_u16(f, 0) ||
        !put_u32(f, 0) || !put_u32(f, e->offset)) {
      fclose(f); free(entries);
      lua_error_msg(L, "s2l.write_sb3: short write");
    }
    if (fwrite(e->name, 1, e->name_len, f) != e->name_len) {
      fclose(f); free(entries);
      lua_error_msg(L, "s2l.write_sb3: short write");
    }
    offset += 46u + (uint32_t)e->name_len;
  }
  uint32_t central_size = offset - central_offset;
  if (!put_u32(f, 0x06054b50u) || !put_u16(f, 0) || !put_u16(f, 0) ||
      !put_u16(f, (uint16_t)count) || !put_u16(f, (uint16_t)count) ||
      !put_u32(f, central_size) || !put_u32(f, central_offset) || !put_u16(f, 0)) {
    fclose(f); free(entries);
    lua_error_msg(L, "s2l.write_sb3: short write");
  }
  if (fclose(f) != 0) {
    free(entries);
    lua_error_msg(L, "s2l.write_sb3: close failed");
  }
  free(entries);
  lua_ts_push(L, tv_bool(1));
  return 1;
}
static int l_s2l_write_sb3(lua_State *L, TValue *args, int nargs) {
  if (nargs < 2 || args[0].tt != TV_STR || args[1].tt != TV_STR)
    lua_error_msg(L, "s2l.write_sb3(path, json, assets)");
  Table *assets = nargs >= 3 && args[2].tt == TV_TABLE ? vtable(args[2]) : NULL;
  return write_zip(vstr(args[0])->data, vstr(args[1])->data, assets, L);
}

int s2l_register_sb3_writer(lua_State *L) {
  lua_register_global(L->vm, "s2l_write_sb3", l_s2l_write_sb3);
  return 0;
}
