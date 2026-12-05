/* hello.c: a program that needs libgreet.so */
void greet(const char *who);
int main(void) { greet("loader"); return 0; }
