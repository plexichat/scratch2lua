#ifndef SLC_GC_INTERNAL_H
#define SLC_GC_INTERNAL_H

#include "lua.h"

#define GC_RECENT_MAX 16

void gc_oom(void);
void free_object(VM *vm, GCObject *o);
void intern_remove(VM *vm, TString *s);
void objset_insert(VM *vm, void *p);
int objset_has(VM *vm, void *p);
void objset_remove(VM *vm, void *p);
void objset_reset(VM *vm);
extern GCObject *g_recent[GC_RECENT_MAX];
extern unsigned g_recent_next;
extern uintptr_t g_addr_lo;
extern uintptr_t g_addr_hi;

#endif
