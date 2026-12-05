/* corrupt.c: a heap buffer overflow damages a neighbouring object; the crash comes much later */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct account { char owner[8]; long balance; };

static void set_owner(struct account *a, const char *name) {
    strcpy(a->owner, name);                 /* no length check: the bug */
}
static void deposit(struct account *a, long amount) { a->balance += amount; }

int main(void) {
    struct account *acct = malloc(sizeof *acct);
    acct->balance = 100;
    for (int day = 1; day <= 5; day++) {
        deposit(acct, 10);
        if (day == 3) set_owner(acct, "Bartholomew");   /* 12 bytes into an 8-byte field */
    }
    printf("owner %s balance %ld\n", acct->owner, acct->balance);
    free(acct);
    return 0;
}
