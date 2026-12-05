/* flag.c: one thread waits for a flag another thread sets; three ways to write the wait */
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
static int ready;                 /* plain int: a data race */
static atomic_int ready_a;        /* atomic */
static int data;
static const char *mode;
static void *waiter(void *arg) {
    (void)arg;
    long spins = 0;
    if (!strcmp(mode, "plain"))  while (!ready) spins++;
    if (!strcmp(mode, "printf")) while (!ready) { if (++spins % 100000000 == 0) printf("."); }   /* a call in the loop */
    if (!strcmp(mode, "atomic")) while (!atomic_load_explicit(&ready_a, memory_order_acquire)) spins++;
    printf("%-6s saw the flag after %ld spins, data = %d\n", mode, spins, data);
    return NULL;
}
int main(int argc, char **argv) {
    mode = argc > 1 ? argv[1] : "plain";
    pthread_t t; pthread_create(&t, NULL, waiter, NULL);
    usleep(100000);
    data = 42;
    ready = 1;
    atomic_store_explicit(&ready_a, 1, memory_order_release);
    pthread_join(t, NULL);
    return 0;
}
