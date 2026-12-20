CC ?= cc
CFLAGS ?= -std=c11 -O2 -Wall -Wextra
MINIZ := src/common/miniz.c src/common/miniz_tdef.c src/common/miniz_tinfl.c src/common/miniz_zip.c
COMMON := $(MINIZ) src/common/cJSON.c
S2L_SRC := src/main.c $(COMMON)
SLC_SRC := $(wildcard c/src/*.c)

ifeq ($(OS),Windows_NT)
EXE := .exe
MKDIR := if not exist bin mkdir bin
else
EXE :=
MKDIR := mkdir -p bin
endif

.PHONY: all s2l slc clean

all: s2l slc

s2l: bin/s2l$(EXE)

bin/s2l$(EXE): $(S2L_SRC)
	$(MKDIR)
	$(CC) $(CFLAGS) -I src -o $@ $(S2L_SRC)

slc: c/bin/slc$(EXE)

c/bin/slc$(EXE): $(SLC_SRC)
	$(CC) $(CFLAGS) -o $@ $(SLC_SRC)

clean:
	rm -f bin/s2l$(EXE) c/bin/slc$(EXE)
