/* calc.c: small functions to call, change, skip and return from */
#include <stdio.h>
#include <stdlib.h>
static int checks = 0;
static int validate(int x) { checks++; return x >= 0 && x < 100; }
static int scale(int x) { int r = x * 3; return r + 1; }
int main(int argc, char **argv) {
    int input = argc > 1 ? atoi(argv[1]) : 150;
    if (!validate(input)) { printf("rejected %d\n", input); return 1; }
    printf("scaled %d, checks %d\n", scale(input), checks);
    return 0;
}
