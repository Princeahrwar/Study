/* deep.c: four calls deep, then a NULL write; used to compare unwinding with and without CFI and frame pointers */
#include <stdio.h>
#include <stdlib.h>
__attribute__((noinline)) void level4(int *p, int n) { volatile int t[8]; t[0] = n; *p = t[0]; }
__attribute__((noinline)) void level3(int *p, int n) { volatile int t[8]; t[1] = n; level4(p, t[1] + 1); t[2] = 0; }
__attribute__((noinline)) void level2(int *p, int n) { volatile int t[8]; t[1] = n; level3(p, t[1] + 1); t[2] = 0; }
__attribute__((noinline)) void level1(int *p, int n) { volatile int t[8]; t[1] = n; level2(p, t[1] + 1); t[2] = 0; }
int main(int argc, char **argv) { (void)argv; level1(argc > 5 ? malloc(4) : NULL, 1); puts("unreachable"); return 0; }
