/* crashes.c: one way to get each of the signals that end a program with a core dump */
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

static int depth(int n) { volatile char pad[512]; pad[0] = (char)n; return depth(n + 1) + pad[0]; }

int main(int argc, char **argv) {
    const char *m = argc > 1 ? argv[1] : "segv";
    if (!strcmp(m, "segv"))  { int *p = NULL; return *p; }                 /* read through NULL */
    if (!strcmp(m, "wild"))  { int *p = (int *)0xdeadbeef0; *p = 1; }       /* write to an unmapped address */
    if (!strcmp(m, "ro"))    { char *s = (char *)"literal"; s[0] = 'L'; }   /* write to read-only memory */
    if (!strcmp(m, "stack")) return depth(0);                                /* unbounded recursion */
    if (!strcmp(m, "bus"))   {                                               /* touch a mapping past the end of its file */
        int fd = open("/tmp/bus.dat", O_RDWR | O_CREAT | O_TRUNC, 0600);
        ftruncate(fd, 4096);
        char *p = mmap(NULL, 8192, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        p[4096] = 1;
    }
    if (!strcmp(m, "abrt"))  { char *p = malloc(16); free(p); free(p); }    /* double free: glibc aborts */
    if (!strcmp(m, "fpe"))   { volatile int z = 0; return 10 / z; }          /* integer division by zero */
    if (!strcmp(m, "ill"))   __builtin_trap();                               /* ud2 on x86 */
    puts("no crash");
    return 0;
}
