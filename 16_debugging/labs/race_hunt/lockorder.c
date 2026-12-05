/* lockorder.c: two code paths take the same two locks in opposite orders, but never at the same time */
#include <pthread.h>
#include <stdio.h>
static pthread_mutex_t accounts = PTHREAD_MUTEX_INITIALIZER, audit = PTHREAD_MUTEX_INITIALIZER;
static int balance, entries;
static void *transfer(void *x) { (void)x;              /* accounts, then audit */
    pthread_mutex_lock(&accounts); pthread_mutex_lock(&audit);
    balance -= 10; entries++;
    pthread_mutex_unlock(&audit); pthread_mutex_unlock(&accounts); return NULL; }
static void *report(void *x) { (void)x;                /* audit, then accounts: the opposite order */
    pthread_mutex_lock(&audit); pthread_mutex_lock(&accounts);
    printf("balance %d after %d entries\n", balance, entries);
    pthread_mutex_unlock(&accounts); pthread_mutex_unlock(&audit); return NULL; }
int main(void) {
    pthread_t t;
    pthread_create(&t, NULL, transfer, NULL); pthread_join(t, NULL);   /* one after the other: no deadlock today */
    pthread_create(&t, NULL, report, NULL);   pthread_join(t, NULL);
    return 0;
}
