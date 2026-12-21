CC ?= cc
PYTHON ?= python
CFLAGS ?= -std=c11 -O2 -Wall -Wextra
MINIZ := src/common/miniz.c src/common/miniz_tdef.c src/common/miniz_tinfl.c src/common/miniz_zip.c
COMMON := $(MINIZ) src/common/cJSON.c
LUA := $(filter-out c/src/main.c c/src/sb3.c,$(wildcard c/src/*.c))
S2L_SRC := src/main.c src/ast_export.c src/sb3_writer.c $(COMMON) $(LUA)
SLC_SRC := $(wildcard c/src/*.c)

ifeq ($(OS),Windows_NT)
EXE := .exe
MKDIR := mkdir -p bin c/bin
else
EXE :=
MKDIR := mkdir -p bin c/bin
endif

.PHONY: all s2l slc check check-c clean

all: s2l slc

s2l: bin/s2l$(EXE)

bin/s2l$(EXE): $(S2L_SRC)
	$(MKDIR)
	$(CC) $(CFLAGS) -I src -I c/src -o $@ $(S2L_SRC)

slc: c/bin/slc$(EXE)

c/bin/slc$(EXE): $(SLC_SRC)
	$(MKDIR)
	$(CC) $(CFLAGS) -o $@ $(SLC_SRC)

check: s2l
	./bin/s2l$(EXE) version

check-c: s2l
	$(PYTHON) tests/c_decompiler/verify.py --no-build

clean:
	rm -f bin/s2l$(EXE) c/bin/slc$(EXE)
