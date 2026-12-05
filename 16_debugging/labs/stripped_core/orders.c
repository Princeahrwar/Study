/* orders.c: price a list of orders; one customer is missing from the table */
#include <stdio.h>
#include <string.h>

struct customer { const char *name; int discount_pct; };
struct order { const char *customer; int cents; };

static struct customer customers[] = { {"acme", 10}, {"globex", 0}, {"initech", 25} };

static struct customer *find_customer(const char *name) {
    for (size_t i = 0; i < sizeof customers / sizeof customers[0]; i++)
        if (strcmp(customers[i].name, name) == 0) return &customers[i];
    return NULL;                                        /* not found */
}
static int price(const struct order *o) {
    struct customer *c = find_customer(o->customer);
    return o->cents - o->cents * c->discount_pct / 100; /* the bug: c may be NULL */
}
int main(void) {
    struct order orders[] = { {"acme", 1000}, {"initech", 400}, {"umbrella", 250}, {"globex", 999} };
    long total = 0;
    for (size_t i = 0; i < sizeof orders / sizeof orders[0]; i++) {
        total += price(&orders[i]);
        printf("order %zu ok, running total %ld\n", i, total);
    }
    printf("total %ld\n", total);
    return 0;
}
