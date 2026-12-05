#!/bin/bash
# ld.sh: a program whose library cannot be found, diagnosed with ldd and LD_DEBUG
echo "--- run it"
./hello
echo "--- ldd"
ldd ./hello | grep -E 'greet|libc'
echo "--- LD_DEBUG=libs: where the loader looked"
LD_DEBUG=libs ./hello 2>&1 | grep -E 'find library=libgreet|search path|trying file' | sed 's/^ *[0-9]*://' | cut -c1-118 | head -8
echo "--- with LD_LIBRARY_PATH=lib, and LD_DEBUG=bindings for the symbol greet"
LD_LIBRARY_PATH=lib LD_DEBUG=bindings ./hello 2>&1 | grep -E "symbol .greet.|hello," | sed 's/^ *[0-9]*://'
