/* inversion.c: low-priority thread holds a lock, a medium-priority thread hogs the CPU, a high-priority thread waits
 * All three real-time (SCHED_FIFO) threads run on CPU 0. Run as root. Argument "pi" makes the mutex priority-inheriting. */
#define _GNU_SOURCE
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
static pthread_mutex_t bus;
static volatile int held, trying;
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static void spin(double s) { double end = now() + s; while (now() < end) ; }
static void *low(void *a) { (void)a;
    pthread_mutex_lock(&bus); held = 1; spin(0.05); pthread_mutex_unlock(&bus); return NULL; }  /* needs 50 ms of CPU with the lock */
static void *medium(void *a) { (void)a; spin(0.5); return NULL; }                    /* 500 ms of unrelated work */
static void *high(void *a) { (void)a;
    trying = 1; double t0 = now(); pthread_mutex_lock(&bus); double waited = now() - t0; pthread_mutex_unlock(&bus);
    printf("high-priority thread waited %.0f ms for the lock\n", waited * 1000); return NULL; }
static pthread_t start(void *(*f)(void *), int prio) {
    pthread_attr_t at; pthread_attr_init(&at);
    pthread_attr_setinheritsched(&at, PTHREAD_EXPLICIT_SCHED);
    pthread_attr_setschedpolicy(&at, SCHED_FIFO);
    struct sched_param p = { .sched_priority = prio }; pthread_attr_setschedparam(&at, &p);
    cpu_set_t c; CPU_ZERO(&c); CPU_SET(0, &c); pthread_attr_setaffinity_np(&at, sizeof c, &c);
    pthread_t t; if (pthread_create(&t, &at, f, NULL)) { perror("pthread_create (need root)"); _exit(1); }
    return t;
}
int main(int argc, char **argv) {
    cpu_set_t c1; CPU_ZERO(&c1); CPU_SET(1, &c1); sched_setaffinity(0, sizeof c1, &c1);   /* main stays off CPU 0 */
    pthread_mutexattr_t ma; pthread_mutexattr_init(&ma);
    int pi = argc > 1 && !strcmp(argv[1], "pi");
    if (pi) pthread_mutexattr_setprotocol(&ma, PTHREAD_PRIO_INHERIT);
    pthread_mutex_init(&bus, &ma);
    printf("%s mutex: ", pi ? "priority-inheritance" : "ordinary");
    fflush(stdout);
    pthread_t l = start(low, 10);  while (!held) usleep(100);                  /* low holds the lock, 50 ms of work to do */
    pthread_t h = start(high, 30); while (!trying) usleep(100); usleep(1000);  /* high blocks on the lock */
    pthread_t m = start(medium, 20);                /* medium preempts low, which still holds the lock */
    pthread_join(h, NULL); pthread_join(m, NULL); pthread_join(l, NULL);
    return 0;
}
