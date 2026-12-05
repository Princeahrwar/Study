/* layout.c: where things are, and what the environment says, for this run */
#include <stdio.h>
#include <stdlib.h>
int main(void) {
    int local; char *heap = malloc(16);
    printf("stack %p  heap %p  main %p\n", (void *)&local, (void *)heap, (void *)main);
    printf("LINES=%s COLUMNS=%s\n", getenv("LINES") ? getenv("LINES") : "(unset)", getenv("COLUMNS") ? getenv("COLUMNS") : "(unset)");
    return 0;
}
