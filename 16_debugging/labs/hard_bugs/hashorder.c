/* hashorder.c: output order depends on object addresses, so on address-space layout randomisation */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
int main(void) {
    const char *names[] = { "alpha", "beta", "gamma", "delta" };
    const char *bucket[8] = { 0 };
    for (int i = 0; i < 4; i++) {
        void *obj = malloc(4096 * (i + 1));                     /* the object's address is its key */
        unsigned h = ((uintptr_t)obj >> 12) % 8;
        while (bucket[h]) h = (h + 1) % 8;                      /* linear probing */
        bucket[h] = names[i];
    }
    for (int h = 0; h < 8; h++) if (bucket[h]) printf("%s ", bucket[h]);
    printf("\n");
    return 0;
}
