/* sched.c: two threads count; does the other thread run while you step this one? */
#include <pthread.h>
#include <stdio.h>
static volatile long count[2];
static void *work(void *arg) {
    long id = (long)arg;
    if (id == 0) while (count[1] < 1000000) ;   /* let thread 1 get going first */
    for (long i = 0; i < 300000000; i++)
        count[id]++;
    return 0;
}
int main(void) {
    pthread_t t[2];
    for (long i = 0; i < 2; i++) pthread_create(&t[i], 0, work, (void *)i);
    for (int i = 0; i < 2; i++) pthread_join(t[i], 0);
    printf("%ld %ld\n", count[0], count[1]);
    return 0;
}
