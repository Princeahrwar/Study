#!/bin/bash
# build.sh: the same source, five builds
set -e
B="-g -O1 -fno-omit-frame-pointer -w"
gcc   $B -o bugs bugs.c                                         # plain: for running natively, under Valgrind, with MALLOC_CHECK_
gcc   $B -fsanitize=address -o bugs_asan bugs.c                 # AddressSanitizer (LeakSanitizer included on Linux)
gcc   $B -fsanitize=undefined -o bugs_ubsan bugs.c              # UndefinedBehaviorSanitizer
clang $B -fsanitize=memory -fsanitize-memory-track-origins -o bugs_msan bugs.c   # MemorySanitizer: clang only
gcc   $B -fsanitize=address,undefined -o bugs_asan_ubsan bugs.c # the usual CI combination
