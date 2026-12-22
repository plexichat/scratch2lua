CC ?= cc
CFLAGS ?= -std=c11 -O2 -Wall -Wextra
SRC := $(wildcard src/*.c)
HDR := src/lua.h

ifeq ($(OS),Windows_NT)
EXE := .exe
MKDIR := if not exist bin mkdir bin
RM := del /Q bin\slc.exe 2>NUL
LDLIBS ?=
else
EXE :=
MKDIR := mkdir -p bin
RM := rm -f bin/slc
LDLIBS ?= -lm
endif

BIN := bin/slc$(EXE)

all: $(BIN)

$(BIN): $(SRC) $(HDR)
	$(MKDIR)
	$(CC) $(CFLAGS) -o $(BIN) $(SRC) $(LDLIBS)

check: $(BIN)
	$(BIN) version

clean:
	$(RM)

.PHONY: all check clean
