/* stats.c: a "statistics module" whose result differs between -O0 and -O2; cvise reduces it */
#include <limits.h>
#include <stdio.h>
#include <string.h>
struct stats { long sum; int count; int min; int max; char label[16]; };
static void stats_init(struct stats *s, const char *label) {
    memset(s, 0, sizeof *s); s->min = INT_MAX; s->max = INT_MIN;
    strncpy(s->label, label, sizeof s->label - 1);
}
static int safe_increment(int v) {
    if (v + 1 < v) return v;                 /* "saturate" on overflow */
    return v + 1;
}
static void stats_add(struct stats *s, int v) {
    s->sum += v; s->count = safe_increment(s->count);
    if (v < s->min) s->min = v;
    if (v > s->max) s->max = v;
}
static double stats_mean(const struct stats *s) { return s->count ? (double)s->sum / s->count : 0.0; }
static void stats_print(const struct stats *s) {
    printf("%s: n=%d min=%d max=%d mean=%.2f\n", s->label, s->count, s->min, s->max, stats_mean(s));
}
static int parse_int(const char *p) { int v = 0, neg = 0; if (*p == '-') { neg = 1; p++; } while (*p >= '0' && *p <= '9') v = v * 10 + (*p++ - '0'); return neg ? -v : v; }
int main(void) {
    const char *input[] = { "12", "-7", "40", "3", "19" };
    struct stats s; stats_init(&s, "latency");
    for (unsigned i = 0; i < sizeof input / sizeof input[0]; i++) stats_add(&s, parse_int(input[i]));
    stats_print(&s);
    struct stats big; stats_init(&big, "saturated");
    big.count = INT_MAX; big.count = safe_increment(big.count);
    printf("%s: count after increment at INT_MAX = %d\n", big.label, big.count);
    return 0;
}
