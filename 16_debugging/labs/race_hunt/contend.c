/* contend.c: four threads update shared statistics, under one global lock or under per-thread locks */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
static long OPS = 2000000;
static pthread_mutex_t global = PTHREAD_MUTEX_INITIALIZER;
static struct { pthread_mutex_t m; long hits; char pad[64]; } shard[4];   /* pad: one cache line or more each */
static long total_hits;
static int sharded;
static void *worker(void *arg) {
    long id = (long)arg;
    for (int i = 0; i < OPS; i++) {
        if (sharded) { pthread_mutex_lock(&shard[id].m); shard[id].hits++; pthread_mutex_unlock(&shard[id].m); }
        else         { pthread_mutex_lock(&global); total_hits++; pthread_mutex_unlock(&global); }
    }
    return NULL;
}
int main(int argc, char **argv) {
    sharded = argc > 1 && !strcmp(argv[1], "sharded");
    if (argc > 2) OPS = atol(argv[2]);
    for (int i = 0; i < 4; i++) pthread_mutex_init(&shard[i].m, NULL);
    struct timespec a, b; clock_gettime(CLOCK_MONOTONIC, &a);
    pthread_t t[4];
    for (long i = 0; i < 4; i++) pthread_create(&t[i], NULL, worker, (void *)i);
    for (int i = 0; i < 4; i++) pthread_join(t[i], NULL);
    clock_gettime(CLOCK_MONOTONIC, &b);
    long sum = total_hits; for (int i = 0; i < 4; i++) sum += shard[i].hits;
    printf("%-7s %ld updates in %.2f s\n", sharded ? "sharded" : "global", sum, (b.tv_sec - a.tv_sec) + (b.tv_nsec - a.tv_nsec) / 1e9);
    return 0;
}
