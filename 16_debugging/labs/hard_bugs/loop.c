/* loop.c: a known amount of work, to measure what recording costs; with an argument, also calls strlen */
#include <stdio.h>
#include <string.h>
__attribute__((noinline)) static long work(long n) { volatile long s = 0; for (long i = 0; i < n; i++) s += i; return s; }
int main(int argc, char **argv) {
    long r = work(100000);
    if (argc > 1) r += strlen(argv[1]);
    return (int)(r & 1);
}
