/* lazy.c: lazy initialisation without a lock; rarely, two threads both initialise */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
struct config { int version; };
static struct config *cfg;
static int inits;
static int widen;                                        /* microseconds to sleep inside the race window */
static struct config *get_config(void) {
    if (cfg == NULL) {                                   /* check ... */
        if (widen) usleep(widen);                        /* debugging aid: make the window wider */
        struct config *c = malloc(sizeof *c); c->version = 1;
        cfg = c; inits++;                                /* ... then act */
    }
    return cfg;
}
static void *worker(void *a) {
    (void)a;
    free(malloc(16));                                    /* warm this thread's allocator outside the window */
    get_config();
    return NULL;
}
int main(void) {
    widen = getenv("WIDEN") ? atoi(getenv("WIDEN")) : 0;
    pthread_t a, b; pthread_create(&a, NULL, worker, NULL); pthread_create(&b, NULL, worker, NULL);
    pthread_join(a, NULL); pthread_join(b, NULL);
    return inits == 1 ? 0 : 1;                           /* exit 1: initialised twice */
}
