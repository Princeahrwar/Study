/* target.c: the program we debug "on the target": it parses a config line and divides by a field */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
struct config { int rate; int divisor; };
__attribute__((noinline)) static int parse(const char *line, struct config *c) {
    return sscanf(line, "rate=%d divisor=%d", &c->rate, &c->divisor) == 2 ? 0 : -1;
}
__attribute__((noinline)) static int per_slot(const struct config *c) { return c->rate / c->divisor; }
int main(int argc, char **argv) {
    struct config c = { 0, 0 };
    const char *line = argc > 1 ? argv[1] : "rate=1000 divisor=4";
    if (parse(line, &c)) { fprintf(stderr, "bad config\n"); }
    printf("per slot: %d\n", per_slot(&c));
    return 0;
}
