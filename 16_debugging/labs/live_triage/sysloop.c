/* sysloop.c: 200,000 cheap system calls, to measure what tracing costs */
#include <stdio.h>
#include <unistd.h>
int main(void) { long s = 0; for (int i = 0; i < 200000; i++) s += getppid(); printf("%d\n", s > 0); return 0; }
