/* overflow.c: "works at -O0, wrong at -O2": a check that relies on signed overflow */
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
__attribute__((noinline)) static int will_overflow(int x) { return x + 1 < x; }   /* UB when x == INT_MAX */
int main(int argc, char **argv) {
    int x = argc > 1 ? atoi(argv[1]) : INT_MAX;
    printf("will_overflow(%d) = %d\n", x, will_overflow(x));
    return 0;
}
