/* greet.c: a tiny shared library */
#include <stdio.h>
void greet(const char *who) { printf("hello, %s\n", who); }
