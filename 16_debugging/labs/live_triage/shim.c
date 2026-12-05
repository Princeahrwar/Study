/* shim.c: an LD_PRELOAD library that wraps fsync: counts and times every call, and can make it fail on demand */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
static int (*real_fsync)(int);
static long calls, total_us;
static int fail_every;
static double now_us(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e6 + t.tv_nsec / 1e3; }
__attribute__((constructor)) static void init(void) {
    real_fsync = dlsym(RTLD_NEXT, "fsync");                 /* the next fsync in search order: libc's */
    fail_every = getenv("SHIM_FAIL_EVERY") ? atoi(getenv("SHIM_FAIL_EVERY")) : 0;
}
int fsync(int fd) {
    calls++;
    if (fail_every && calls % fail_every == 0) { errno = EIO; return -1; }   /* fault injection */
    double t = now_us(); int r = real_fsync(fd); total_us += (long)(now_us() - t);
    return r;
}
__attribute__((destructor)) static void report(void) {
    fprintf(stderr, "[shim] fsync called %ld times, %ld us in total\n", calls, total_us);
}
