#!/bin/bash
# build.sh: build every program of DBG 04
set -e
gcc -g -O0 -Wall -Wno-unused-result -Wno-use-after-free -Wno-infinite-recursion -o crashes crashes.c
gcc -g -O2 -Wall -o orders orders.c
mkdir -p ship debug
gcc -g -O2 -Wall -Wno-infinite-recursion -Wno-unused-result -o handler.full handler.c
objcopy --only-keep-debug handler.full debug/handler.debug
objcopy --strip-all handler.full ship/handler
gcc -g -O0 -fno-stack-protector -fno-omit-frame-pointer -o smash smash.c
gcc -g -O0 -fstack-protector-strong -o smash_ssp smash.c
mkdir -p /tmp/cores
