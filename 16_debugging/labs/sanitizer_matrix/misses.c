/* misses.c: three bugs AddressSanitizer does not report */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
struct rec { char name[8]; int balance; };
void *volatile sink;
int main(int argc, char **argv) {
    (void)argv;
    setvbuf(stdout, NULL, _IONBF, 0);
    /* 1. overflow inside one object: name[8] runs into balance, still inside the allocation */
    struct rec *r = malloc(sizeof *r); r->balance = 100;
    memcpy(r->name, "Bartholomew", 12);
    printf("1. intra-object overflow: balance is now %d\n", r->balance);
    /* 2. a far out-of-bounds write that jumps over the red zone into another live block */
    char *a = malloc(64), *b = malloc(64); sink = a; sink = b; memset(b, 0, 64);
    long off = (long)(b - a) + argc + 2;              /* computed at run time: lands 3 bytes into b */
    a[off] = 'X';
    printf("2. stride past the red zone: b[3] is now '%c'\n", ((volatile char *)b)[3]);
    /* 3. reading uninitialised heap memory: ASan has no notion of initialisation */
    int *v = malloc(16); sink = v;
    printf("3. uninitialised read: %s\n", v[1] == 12345 ? "equal" : "not equal");
    free(r); free(a); free(b); free(v);
    return 0;
}
