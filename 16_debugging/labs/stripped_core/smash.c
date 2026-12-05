/* smash.c: a stack buffer overflow overwrites the saved frame pointer and return address */
#include <stdio.h>
#include <string.h>
__attribute__((noinline)) static void copy_name(const char *src) {
    char name[16];
    strcpy(name, src);                       /* no length check */
    printf("hello %s\n", name);
}
__attribute__((noinline)) static void greet(const char *who) { copy_name(who); puts("greeted"); }
__attribute__((noinline)) static void session(const char *who) { greet(who); puts("session over"); }
int main(int argc, char **argv) {
    session(argc > 1 ? argv[1] : "world");
    return 0;
}
