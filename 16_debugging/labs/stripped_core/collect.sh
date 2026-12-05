#!/bin/sh
# collect.sh: a minimal core collector, run by the kernel for each crash (core_pattern = |collect.sh %P %e %s %t)
# The core arrives on stdin. The crashed process still exists, so /proc/PID can be read before it is reaped.
pid=$1; exe=$2; sig=$3; t=$4
dir=/tmp/crashes/$exe.$pid.$t
mkdir -p "$dir"
cat /proc/$pid/cmdline | tr '\0' ' ' > "$dir/cmdline"
cp /proc/$pid/maps "$dir/maps"
readlink /proc/$pid/exe > "$dir/exe"
echo "signal $sig" > "$dir/info"
gzip -1 > "$dir/core.gz"                      # compress the core as it streams in
