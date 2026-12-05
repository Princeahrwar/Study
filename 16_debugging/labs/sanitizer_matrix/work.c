/* work.c: a pointer-heavy workload with many small allocations, to measure what each tool costs */
#include <stdio.h>
#include <stdlib.h>
struct node { long key; struct node *l, *r; };
static struct node *insert(struct node *t, long k) {
    if (!t) { t = malloc(sizeof *t); t->key = k; t->l = t->r = NULL; return t; }
    if (k < t->key) t->l = insert(t->l, k); else t->r = insert(t->r, k);
    return t;
}
static long sum(const struct node *t) { return t ? t->key + sum(t->l) + sum(t->r) : 0; }
static void drop(struct node *t) { if (t) { drop(t->l); drop(t->r); free(t); } }
int main(int argc, char **argv) {
    long n = argc > 1 ? atol(argv[1]) : 200000, total = 0;
    unsigned long x = 88172645463325252UL;
    for (int round = 0; round < 5; round++) {
        struct node *t = NULL;
        for (long i = 0; i < n; i++) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; t = insert(t, (long)(x % 1000000007)); }
        total += sum(t);
        drop(t);
    }
    printf("total %ld\n", total);
    return 0;
}
