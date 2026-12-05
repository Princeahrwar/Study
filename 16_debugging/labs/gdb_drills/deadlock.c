/* deadlock.c: two threads take two locks in opposite orders */
#include <pthread.h>
#include <stdio.h>
#include <unistd.h>
static pthread_mutex_t a = PTHREAD_MUTEX_INITIALIZER, b = PTHREAD_MUTEX_INITIALIZER;
static void *transfer_ab(void *x) { (void)x;
    pthread_mutex_lock(&a); usleep(100000); pthread_mutex_lock(&b);
    pthread_mutex_unlock(&b); pthread_mutex_unlock(&a); return 0; }
static void *transfer_ba(void *x) { (void)x;
    pthread_mutex_lock(&b); usleep(100000); pthread_mutex_lock(&a);
    pthread_mutex_unlock(&a); pthread_mutex_unlock(&b); return 0; }
int main(void) {
    pthread_t t1, t2;
    printf("pid %d\n", getpid()); fflush(stdout);
    pthread_create(&t1, 0, transfer_ab, 0); pthread_create(&t2, 0, transfer_ba, 0);
    pthread_join(t1, 0); pthread_join(t2, 0);
    puts("done");
    return 0;
}
