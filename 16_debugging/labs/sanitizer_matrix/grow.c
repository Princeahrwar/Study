/* grow.c: a "cache" that never evicts, next to a buffer that is freed; which allocation site owns the memory? */
#include <stdlib.h>
#include <string.h>
struct entry { char key[48]; char value[200]; struct entry *next; };
static struct entry *cache;
__attribute__((noinline)) static void remember(int i) {          /* grows forever */
    struct entry *e = malloc(sizeof *e); memset(e, i, sizeof *e); e->next = cache; cache = e;
}
__attribute__((noinline)) static void handle(int i) {            /* temporary: freed each time */
    char *buf = malloc(64 * 1024); memset(buf, i, 64 * 1024); free(buf);
}
int main(void) {
    for (int i = 0; i < 20000; i++) { handle(i); remember(i); }
    return 0;
}
