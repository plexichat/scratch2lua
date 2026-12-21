CC = gcc
CFLAGS ?= -std=c11 -O2 -Wall -Wextra
MINIZ := src/common/miniz.c src/common/miniz_tdef.c src/common/miniz_tinfl.c src/common/miniz_zip.c
COMMON := $(MINIZ) src/common/cJSON.c
ENGINE_SRC := $(filter-out c/src/main.c c/src/sb3.c,$(wildcard c/src/*.c))
S2L_SRC := src/main.c src/ast_export.c src/sb3_writer.c $(ENGINE_SRC) $(COMMON)
SLC_SRC := $(wildcard c/src/*.c)

ifeq ($(OS),Windows_NT)
EXE := .exe
MKDIR := mkdir -p bin
MKDIR_SLC := mkdir -p c/bin
else
EXE :=
MKDIR := mkdir -p bin
MKDIR_SLC := mkdir -p c/bin
endif

.PHONY: all s2l slc clean

all: s2l slc

s2l: bin/s2l$(EXE)

bin/s2l$(EXE): $(S2L_SRC)
	$(MKDIR)
	$(CC) $(CFLAGS) -I src -I c/src -o $@ $(S2L_SRC)

slc: c/bin/slc$(EXE)

c/bin/slc$(EXE): $(SLC_SRC)
	$(MKDIR_SLC)
	$(CC) $(CFLAGS) -o $@ $(SLC_SRC)

clean:
	rm -f bin/s2l$(EXE) c/bin/slc$(EXE)
