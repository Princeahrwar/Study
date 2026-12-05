/* corrupt.c: a pointer is overwritten long before it is used; the crash site says nothing about the cause */
#include <stdio.h>
struct node { char name[16]; struct node *next; int value; };
static struct node b = { "second", 0, 2 }, a = { "first", &b, 1 };
__attribute__((noinline)) static void set_name(struct node *n, const char *s) {
    int i = 0;
    while (s[i]) { n->name[i] = s[i]; i++; }      /* no bound: a long name runs into 'next' */
    n->name[i] = 0;
}
__attribute__((noinline)) static int sum(struct node *n) { int s = 0; for (; n; n = n->next) s += n->value; return s; }
int main(int argc, char **argv) {
    printf("sum before: %d\n", sum(&a)); fflush(stdout);
    set_name(&a, argc > 1 ? argv[1] : "short");
    for (volatile int k = 0; k < 1000; k++) ;      /* other work between the cause and the effect */
    printf("sum after: %d\n", sum(&a));
    return 0;
}
