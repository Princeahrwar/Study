/* race.c: two threads increment one counter; three versions */
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#define N 1000000
static long plain;                         /* no protection: a data race */
static long locked;  static pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER;
static atomic_long atomic_count;
static const char *mode;
static void *work(void *arg) {
    (void)arg;
    for (int i = 0; i < N; i++) {
        if (!strcmp(mode, "plain"))  plain++;
        if (!strcmp(mode, "mutex"))  { pthread_mutex_lock(&m); locked++; pthread_mutex_unlock(&m); }
        if (!strcmp(mode, "atomic")) atomic_fetch_add_explicit(&atomic_count, 1, memory_order_relaxed);
    }
    return NULL;
}
int main(int argc, char **argv) {
    mode = argc > 1 ? argv[1] : "plain";
    pthread_t a, b;
    pthread_create(&a, NULL, work, NULL); pthread_create(&b, NULL, work, NULL);
    pthread_join(a, NULL); pthread_join(b, NULL);
    long got = !strcmp(mode, "plain") ? plain : !strcmp(mode, "mutex") ? locked : atomic_count;
    printf("%-6s expected %d, got %ld, lost %ld\n", mode, 2 * N, got, 2 * N - got);
    return 0;
}
