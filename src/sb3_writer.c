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
static uint32_t crc_table[8][256];
static int crc_ready = 0;
static void crc_init(void) {
  if (crc_ready) return;
  for (uint32_t i = 0; i < 256; i++) {
    uint32_t c = i;
    for (int k = 0; k < 8; k++)
      c = (c & 1) ? 0xedb88320u ^ (c >> 1) : (c >> 1);
    crc_table[0][i] = c;
  }
  for (int t = 1; t < 8; t++) {
    for (uint32_t i = 0; i < 256; i++) {
      uint32_t c = crc_table[t - 1][i];
      crc_table[t][i] = crc_table[0][c & 0xff] ^ (c >> 8);
    }
  }
  crc_ready = 1;
}
static uint32_t crc32_bytes(const unsigned char *data, size_t n) {
  crc_init();
  uint32_t c = 0xffffffffu;
  while (n >= 8) {
    uint32_t lo = (uint32_t)data[0] | ((uint32_t)data[1] << 8) |
                  ((uint32_t)data[2] << 16) | ((uint32_t)data[3] << 24);
    uint32_t hi = (uint32_t)data[4] | ((uint32_t)data[5] << 8) |
                  ((uint32_t)data[6] << 16) | ((uint32_t)data[7] << 24);
    lo ^= c;
    c = crc_table[7][lo & 0xff] ^ crc_table[6][(lo >> 8) & 0xff] ^
        crc_table[5][(lo >> 16) & 0xff] ^ crc_table[4][(lo >> 24) & 0xff] ^
        crc_table[3][hi & 0xff] ^ crc_table[2][(hi >> 8) & 0xff] ^
        crc_table[1][(hi >> 16) & 0xff] ^ crc_table[0][(hi >> 24) & 0xff];
    data += 8;
    n -= 8;
  }
  while (n--)
    c = crc_table[0][(c ^ *data++) & 0xff] ^ (c >> 8);
  return c ^ 0xffffffffu;
}
typedef struct ZipEntry {
  const char *name;
  size_t name_len;
  const unsigned char *data;
  size_t data_len;
  uint32_t crc;
  uint32_t offset;
} ZipEntry;

static unsigned char *wr16(unsigned char *p, uint16_t v) {
  p[0] = (unsigned char)(v & 0xff);
  p[1] = (unsigned char)(v >> 8);
  return p + 2;
}
static unsigned char *wr32(unsigned char *p, uint32_t v) {
  p[0] = (unsigned char)(v & 0xff);
  p[1] = (unsigned char)((v >> 8) & 0xff);
  p[2] = (unsigned char)((v >> 16) & 0xff);
  p[3] = (unsigned char)((v >> 24) & 0xff);
  return p + 4;
}

static int write_zip(const char *path, const char *json, size_t json_len,
                     Table *assets, lua_State *L) {
  int asset_count = assets ? table_len(assets) : 0;
  int count = 1 + asset_count;
  ZipEntry *entries = (ZipEntry *)calloc((size_t)count, sizeof(ZipEntry));
  if (!entries) { lua_error_msg(L, "s2l.write_sb3: out of memory"); }
  entries[0].name = "project.json";
  entries[0].name_len = strlen("project.json");
  entries[0].data = (const unsigned char *)json;
  entries[0].data_len = json_len;
  if (assets) {
    for (int i = 0; i < asset_count; i++) {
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
    unsigned char head[30];
    unsigned char *p = head;
    p = wr32(p, 0x04034b50u);
    p = wr16(p, 20);
    p = wr16(p, 0);
    p = wr16(p, 0);
    p = wr16(p, 0);
    p = wr16(p, 0);
    p = wr32(p, e->crc);
    p = wr32(p, (uint32_t)e->data_len);
    p = wr32(p, (uint32_t)e->data_len);
    p = wr16(p, (uint16_t)e->name_len);
    p = wr16(p, 0);
    if (fwrite(head, 1, sizeof(head), f) != sizeof(head) ||
        fwrite(e->name, 1, e->name_len, f) != e->name_len ||
        fwrite(e->data, 1, e->data_len, f) != e->data_len) {
      fclose(f); free(entries);
      lua_error_msg(L, "s2l.write_sb3: short write");
    }
    offset += 30u + (uint32_t)e->name_len + (uint32_t)e->data_len;
  }
  uint32_t central_offset = offset;
  for (int i = 0; i < count; i++) {
    ZipEntry *e = &entries[i];
    unsigned char head[46];
    unsigned char *p = head;
    p = wr32(p, 0x02014b50u);
    p = wr16(p, 20);
    p = wr16(p, 20);
    p = wr16(p, 0);
    p = wr16(p, 0);
    p = wr16(p, 0);
    p = wr16(p, 0);
    p = wr32(p, e->crc);
    p = wr32(p, (uint32_t)e->data_len);
    p = wr32(p, (uint32_t)e->data_len);
    p = wr16(p, (uint16_t)e->name_len);
    p = wr16(p, 0);
    p = wr16(p, 0);
    p = wr16(p, 0);
    p = wr16(p, 0);
    p = wr32(p, 0);
    p = wr32(p, e->offset);
    if (fwrite(head, 1, sizeof(head), f) != sizeof(head) ||
        fwrite(e->name, 1, e->name_len, f) != e->name_len) {
      fclose(f); free(entries);
      lua_error_msg(L, "s2l.write_sb3: short write");
    }
    offset += 46u + (uint32_t)e->name_len;
  }
  uint32_t central_size = offset - central_offset;
  unsigned char tail[22];
  unsigned char *p = tail;
  p = wr32(p, 0x06054b50u);
  p = wr16(p, 0);
  p = wr16(p, 0);
  p = wr16(p, (uint16_t)count);
  p = wr16(p, (uint16_t)count);
  p = wr32(p, central_size);
  p = wr32(p, central_offset);
  p = wr16(p, 0);
  if (fwrite(tail, 1, sizeof(tail), f) != sizeof(tail)) {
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
  return write_zip(vstr(args[0])->data, vstr(args[1])->data, vstr(args[1])->len,
                   assets, L);
}

int s2l_register_sb3_writer(lua_State *L) {
  lua_register_global(L->vm, "s2l_write_sb3", l_s2l_write_sb3);
  return 0;
}
