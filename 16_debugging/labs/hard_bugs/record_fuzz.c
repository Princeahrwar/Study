/* record_fuzz.c: a record parser and its libFuzzer entry point. Record: 'K' 'V' len payload[len] */
#include <stddef.h>
#include <stdint.h>
#include <string.h>
static int parse_record(const uint8_t *d, size_t n, char *out) {
    if (n < 3 || d[0] != 'K' || d[1] != 'V') return -1;
    size_t len = d[2];
    if (len > n - 3) return -1;            /* checks the input is long enough ... */
    memcpy(out, d + 3, len);               /* ... but not that out is: 16 bytes */
    out[len] = 0;
    return (int)len;
}
volatile char sink;
int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    char value[16];
    if (parse_record(data, size, value) > 0) sink = value[0];     /* use the result, or the compiler drops it */
    return 0;
}
