/* oversell.c: every access is atomic, so there is no data race, and the program is still wrong */
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#define SEATS 100000
static atomic_int sold;
static int use_cas;
static void *agent(void *a) {
    (void)a;
    for (;;) {
        if (!use_cas) {
            if (atomic_load(&sold) >= SEATS) break;          /* check ... */
            atomic_fetch_add(&sold, 1);                       /* ... then act: another thread may sell in between */
        } else {
            int s = atomic_load(&sold);
            do { if (s >= SEATS) return NULL; }               /* the check and the update as one atomic step */
            while (!atomic_compare_exchange_weak(&sold, &s, s + 1));
        }
    }
    return NULL;
}
int main(int argc, char **argv) {
    use_cas = argc > 1 && !strcmp(argv[1], "cas");
    pthread_t t[4];
    for (int i = 0; i < 4; i++) pthread_create(&t[i], NULL, agent, NULL);
    for (int i = 0; i < 4; i++) pthread_join(t[i], NULL);
    printf("%-5s seats %d, sold %d\n", use_cas ? "cas" : "check", SEATS, atomic_load(&sold));
    return 0;
}
