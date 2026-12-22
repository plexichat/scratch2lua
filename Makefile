CC ?= cc
LUA ?= lua
# ucontext, mmap, setenv, readlink and fseeko are POSIX, which -std=c11 hides
# without a feature-test macro; define it for every translation unit.
POSIX_CFLAGS := -D_GNU_SOURCE
CFLAGS ?= -std=c11 -O2 -Wall -Wextra
CFLAGS += $(POSIX_CFLAGS)
MINIZ := src/common/miniz.c src/common/miniz_tdef.c src/common/miniz_tinfl.c src/common/miniz_zip.c
COMMON := $(MINIZ) src/common/cJSON.c
LUA := $(filter-out c/src/main.c c/src/sb3.c,$(wildcard c/src/*.c))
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

.PHONY: all s2l slc compile-host check check-c clean

all: s2l slc

s2l: bin/s2l$(EXE)

bin/s2l$(EXE): $(S2L_SRC)
	$(MKDIR)
	$(CC) $(CFLAGS) -I src -I c/src -o $@ $(S2L_SRC) $(LDLIBS)

slc: c/bin/slc$(EXE)

c/bin/slc$(EXE): $(SLC_SRC)
	$(MKDIR)
	$(CC) $(CFLAGS) -o $@ $(SLC_SRC) $(LDLIBS)

compile-host: tests/c/compile_host$(EXE)

tests/c/compile_host$(EXE): $(COMPILE_HOST_SRC)
	$(CC) $(CFLAGS) -I src -I c/src -o $@ $(COMPILE_HOST_SRC) $(LDLIBS)

check: s2l
	./bin/s2l$(EXE) version

check-c: s2l
	$(LUA) tests/fixtures/verify.lua

clean:
	rm -f bin/s2l$(EXE) c/bin/slc$(EXE)
