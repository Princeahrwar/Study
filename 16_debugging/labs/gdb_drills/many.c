/* many.c: five variables to watch at once, and one large array */
long v1, v2, v3, v4, v5;
char big[64];
int main(void) { v1 = 1; v2 = 2; v3 = 3; v4 = 4; v5 = 5; big[40] = 1; return 0; }
