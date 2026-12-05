/* cache.c: the same sum over a 2048 x 2048 matrix, row by row and column by column */
#include <stdio.h>
#include <string.h>
#define N 2048
int m[N][N];                                   /* not static, so the compiler cannot reason about its contents */
int main(int argc, char **argv) {
    memset(m, argc, sizeof m);
    long s = 0;
    if (argc > 1 && argv[1][0] == 'c') { for (int j = 0; j < N; j++) for (int i = 0; i < N; i++) s += m[i][j]; }
    else                               { for (int i = 0; i < N; i++) for (int j = 0; j < N; j++) s += m[i][j]; }
    printf("%ld\n", s);
    return 0;
}
