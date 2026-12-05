/* bugs.c: eight memory and undefined-behaviour bugs, one per mode, each written so the plain build runs on quietly */
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int table[4] = {1, 2, 3, 4};
void *volatile sink;                                  /* stores here keep the compiler from deleting allocations */

__attribute__((noinline)) static int heap_overflow(void) {
    int *a = malloc(4 * sizeof *a);
    for (int i = 0; i <= 4; i++) a[i] = i;          /* writes a[4], one past the end */
    int s = a[0]; free(a); return s;
}
__attribute__((noinline)) static int stack_overflow(int n) {
    int a[4] = {0, 1, 2, 3};
    return a[n];                                      /* n = 4 reads past the array */
}
__attribute__((noinline)) static int global_overflow(int n) { return table[n]; }   /* n = 4 */
__attribute__((noinline)) static int use_after_free(void) {
    char *p = malloc(32); strcpy(p, "still here?");
    free(p);
    return p[0];                                      /* read after free */
}
__attribute__((noinline)) static int double_free(void) {
    char *p = malloc(32), *q = malloc(32);
    sink = p; sink = q;
    free(p); free(q); free(p);                        /* p freed twice */
    return 0;
}
__attribute__((noinline)) static int leak(void) {
    for (int i = 0; i < 10; i++) { char *p = malloc(100); p[0] = (char)i; sink = p; }   /* never freed */
    return 0;
}
__attribute__((noinline)) static int uninit(void) {
    int *v = malloc(4 * sizeof *v);                  /* malloc does not zero */
    v[0] = 1;
    int r = v[2] > 0 ? 7 : 3;                         /* branch on an uninitialised value */
    free(v); return r;
}
__attribute__((noinline)) static int ub(int x) {
    int big = INT_MAX - 1 + x;                        /* x = 2: signed overflow */
    return big >> (x * 20);                           /* shift by 40: more than the width */
}

int main(int argc, char **argv) {
    const char *m = argc > 1 ? argv[1] : "";
    int four = argc + 2, two = argc;                  /* 4 and 2 when one argument is given, unknown to the compiler */
    int r = -1;
    if (!strcmp(m, "heap"))   r = heap_overflow();
    if (!strcmp(m, "stack"))  r = stack_overflow(four);
    if (!strcmp(m, "global")) r = global_overflow(four);
    if (!strcmp(m, "uaf"))    r = use_after_free();
    if (!strcmp(m, "double")) r = double_free();
    if (!strcmp(m, "leak"))   r = leak();
    if (!strcmp(m, "uninit")) r = uninit();
    if (!strcmp(m, "ub"))     r = ub(two);
    printf("%s: finished, result %d\n", m, r);
    return 0;
}
