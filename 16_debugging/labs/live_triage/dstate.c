/* dstate.c: the parent of a vfork() waits in the kernel, uninterruptibly, until the child execs or exits */
#include <stdio.h>
#include <unistd.h>
int main(void) {
    printf("parent %d\n", getpid()); fflush(stdout);
    if (vfork() == 0) { sleep(30); _exit(0); }   /* the child should only exec or _exit; sleeping keeps the parent blocked */
    return 0;
}
