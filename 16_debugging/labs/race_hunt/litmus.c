/* litmus.c: two memory-ordering tests, run many times on two CPUs
 *   SB (store buffering):  T0: x = 1; r0 = y          T1: y = 1; r1 = x         can r0 == 0 and r1 == 0?
 *   MP (message passing):  T0: x = 1 (data); y = 1 (flag)   T1: r0 = y; r1 = x  can r0 == 1 and r1 == 0?
 * The accesses are relaxed atomics: no data race, so the compiler keeps them as plain loads and stores.
 * "fenced" puts a sequentially consistent fence between each thread's two accesses. */
#define _GNU_SOURCE
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#define ROUNDS 1000000
#define R memory_order_relaxed
static atomic_int x, y, r0, r1, ready1, start, done1;
static int fenced, mp;
static long weird;
static void pin(int cpu) { cpu_set_t s; CPU_ZERO(&s); CPU_SET(cpu, &s); pthread_setaffinity_np(pthread_self(), sizeof s, &s); }
static void *thread1(void *a) {
    (void)a; pin(1);
    for (int i = 1; i <= ROUNDS; i++) {
        atomic_store(&ready1, i);
        while (atomic_load(&start) != i) ;
        if (mp) { int f = atomic_load_explicit(&y, R); if (fenced) atomic_thread_fence(memory_order_seq_cst);
                  atomic_store_explicit(&r0, f, R); atomic_store_explicit(&r1, atomic_load_explicit(&x, R), R); }
        else    { atomic_store_explicit(&y, 1, R); if (fenced) atomic_thread_fence(memory_order_seq_cst);
                  atomic_store_explicit(&r1, atomic_load_explicit(&x, R), R); }
        atomic_store(&done1, i);
    }
    return NULL;
}
int main(int argc, char **argv) {
    mp = argc > 1 && !strcmp(argv[1], "mp");
    fenced = argc > 2 && !strcmp(argv[2], "fenced");
    pthread_t t; pthread_create(&t, NULL, thread1, NULL);
    pin(0);
    for (int i = 1; i <= ROUNDS; i++) {
        while (atomic_load(&ready1) != i) ;
        atomic_store(&x, 0); atomic_store(&y, 0); atomic_store(&r0, -1); atomic_store(&r1, -1);
        atomic_store(&start, i);                                   /* both threads go */
        atomic_store_explicit(&x, 1, R);                           /* SB: x = 1 / MP: data = 1 */
        if (fenced) atomic_thread_fence(memory_order_seq_cst);
        if (mp) atomic_store_explicit(&y, 1, R);                   /* MP: flag = 1 */
        else    atomic_store_explicit(&r0, atomic_load_explicit(&y, R), R);   /* SB: r0 = y */
        while (atomic_load(&done1) != i) ;
        if (!mp && atomic_load(&r0) == 0 && atomic_load(&r1) == 0) weird++;
        if (mp && atomic_load(&r0) == 1 && atomic_load(&r1) == 0) weird++;
    }
    pthread_join(t, NULL);
    printf("%s %-7s  %7ld of %d rounds showed the reordered outcome\n", mp ? "MP" : "SB", fenced ? "fenced" : "relaxed", weird, ROUNDS);
    return 0;
}
