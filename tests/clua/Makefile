# Conformance suite: run every tests/clua/conformance/*.lua under both the
# reference Lua 5.4 and slc, and compare stdout and exit status.
#
#   make -C tests/clua LUA=/path/to/lua5.4
#   make -C tests/clua LUA=/path/to/lua5.4 SLC=/path/to/slc
#
# slc is looked up at c/bin/slc, which `make -C c` builds; pass SLC to copy a
# binary from somewhere else into place first.

ROOT := $(abspath $(CURDIR)/../..)
PYTHON ?= python
LUA ?=
SLC ?=

.PHONY: all conformance

all: conformance

conformance:
	@test -n "$(LUA)" || { echo "tests/clua: pass LUA=/path/to/lua5.4" >&2; exit 2; }
	@if [ -n "$(SLC)" ] && [ ! -x "$(ROOT)/c/bin/slc" ]; then \
		mkdir -p "$(ROOT)/c/bin" && cp "$(SLC)" "$(ROOT)/c/bin/slc"; \
	fi
	@test -x "$(ROOT)/c/bin/slc" || $(MAKE) -C "$(ROOT)" slc
	@cd "$(ROOT)" && LUA_REF="$(LUA)" $(PYTHON) tests/clua/run_conformance.py
