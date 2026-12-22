CC ?= cc
LUA ?= lua
# ucontext, mmap, setenv, readlink and fseeko are POSIX, which -std=c11 hides
# without a feature-test macro; define it for every translation unit.
POSIX_CFLAGS := -D_GNU_SOURCE
CFLAGS ?= -std=c11 -O2 -Wall -Wextra
CFLAGS += $(POSIX_CFLAGS)
MINIZ := src/common/miniz.c src/common/miniz_tdef.c src/common/miniz_tinfl.c src/common/miniz_zip.c
COMMON := $(MINIZ) src/common/cJSON.c
# Engine backend embedded by s2l and compile-host: slc (the custom C interpreter),
# lua54 (vendored stock Lua 5.4) or luajit (vendored LuaJIT 2.1), all behind the
# same host_engine.h contract. slc itself always uses the custom interpreter: it
# is the differential oracle.
ENGINE_BACKEND ?= slc
ifeq ($(ENGINE_BACKEND),lua54)
LUA := $(wildcard c/vendor/lua54/*.c) $(wildcard c/lua54/*.c)
ENGINE_INC := -I c/vendor/lua54 -I c/lua54
ENGINE_LDLIBS :=
else ifeq ($(ENGINE_BACKEND),luajit)
LUAJIT_SRC := c/vendor/luajit/src
LUAJIT_LIB := $(LUAJIT_SRC)/libluajit.a
LUA := $(wildcard c/lua54/*.c)
ENGINE_INC := -I $(LUAJIT_SRC) -I c/lua54
ENGINE_LDLIBS := $(LUAJIT_LIB)
else
LUA := $(filter-out c/src/main.c c/src/sb3.c,$(wildcard c/src/*.c))
ENGINE_INC :=
ENGINE_LDLIBS :=
endif
S2L_SRC := src/main.c src/cli_files.c src/ast_export.c src/sb3_writer.c $(COMMON) $(LUA)
SLC_SRC := $(wildcard c/src/*.c)
COMPILE_HOST_SRC := tests/c/compile_host.c src/ast_export.c src/sb3_writer.c $(COMMON) $(LUA)

ifeq ($(OS),Windows_NT)
EXE := .exe
MKDIR := mkdir -p bin c/bin
LDLIBS ?=
else
EXE :=
MKDIR := mkdir -p bin c/bin
LDLIBS ?= -lm
endif

ifeq ($(ENGINE_BACKEND),luajit)
ifneq ($(OS),Windows_NT)
ENGINE_LDLIBS += -ldl
endif

$(LUAJIT_LIB):
	$(MAKE) -C $(LUAJIT_SRC) BUILDMODE=static libluajit.a
endif

.PHONY: all s2l slc compile-host check check-c clean

all: s2l slc

s2l: bin/s2l$(EXE)

bin/s2l$(EXE): $(S2L_SRC) $(LUAJIT_LIB)
	$(MKDIR)
	$(CC) $(CFLAGS) -I src $(ENGINE_INC) -I c/src -o $@ $(S2L_SRC) $(ENGINE_LDLIBS) $(LDLIBS)

slc: c/bin/slc$(EXE)

c/bin/slc$(EXE): $(SLC_SRC)
	$(MKDIR)
	$(CC) $(CFLAGS) -o $@ $(SLC_SRC) $(LDLIBS)

compile-host: tests/c/compile_host$(EXE)

tests/c/compile_host$(EXE): $(COMPILE_HOST_SRC) $(LUAJIT_LIB)
	$(CC) $(CFLAGS) -I src $(ENGINE_INC) -I c/src -o $@ $(COMPILE_HOST_SRC) $(ENGINE_LDLIBS) $(LDLIBS)

check: s2l
	./bin/s2l$(EXE) version

check-c: s2l
	$(LUA) tests/fixtures/verify.lua

clean:
	rm -f bin/s2l$(EXE) c/bin/slc$(EXE)
