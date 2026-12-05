/* spin.c: a loop that never touches the watched variable */
#include <stdio.h>
#include <stdlib.h>
int flag;
int main(int argc, char **argv) {
    long n = argc > 1 ? atol(argv[1]) : 20000, s = 0;
    for (long i = 0; i < n; i++) s += i ^ (i >> 3);
    printf("s=%ld flag=%d\n", s, flag);
    return 0;
}
