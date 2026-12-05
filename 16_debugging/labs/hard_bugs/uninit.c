/* uninit.c: a counter that is never initialised; its starting value is whatever the stack held */
#include <stdio.h>
__attribute__((noinline)) static void busy(void) { volatile int junk[8]; for (int i = 0; i < 8; i++) junk[i] = 1000 + i; }
__attribute__((noinline)) static int count_positive(const int *v, int n) {
    int count;                                                   /* bug: should be = 0 */
    for (int i = 0; i < n; i++) if (v[i] > 0) count++;
    return count;
}
int main(void) {
    int v[] = { 3, -1, 4, -1, 5 };
    busy();
    printf("positives: %d\n", count_positive(v, 5));
    return 0;
}
