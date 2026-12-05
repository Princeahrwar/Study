/* hits.c: a function called many times; we want to log calls, not stop at each */
#include <stdio.h>
#include <stdlib.h>
static int score(int id, int weight) { return id * 7 % 11 + weight; }
int main(int argc, char **argv) {
    long n = argc > 1 ? atol(argv[1]) : 1000000;
    long total = 0;
    for (int i = 0; i < n; i++) total += score(i, i % 3);
    printf("total %ld\n", total);
    return 0;
}
