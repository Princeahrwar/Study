/* handler.c: an in-process crash handler that prints a backtrace, then lets the crash continue */
#define _GNU_SOURCE
#include <execinfo.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void put(const char *s) { write(2, s, strlen(s)); }          /* write(2) is async-signal-safe */
static void put_hex(unsigned long v) {                                /* no printf in a signal handler */
    char b[19] = "0x"; for (int i = 0; i < 16; i++) b[2 + i] = "0123456789abcdef"[(v >> (60 - 4 * i)) & 15];
    b[18] = 0; put(b);
}
static void on_crash(int sig, siginfo_t *si, void *ctx) {
    (void)ctx;
    void *frames[64];
    put("*** fatal signal "); put(sig == SIGSEGV ? "SIGSEGV" : sig == SIGABRT ? "SIGABRT" : "other");
    put(" at address "); put_hex((unsigned long)si->si_addr); put("\n");
    int n = backtrace(frames, 64);                                    /* walks the stack using .eh_frame */
    backtrace_symbols_fd(frames, n, 2);                               /* writes to fd 2, no malloc */
    signal(sig, SIG_DFL);                                             /* restore the default action ... */
    raise(sig);                                                       /* ... so the process still dies and dumps core */
}
static void install(int use_altstack) {
    if (use_altstack) {                                               /* a separate stack, for stack overflows */
        stack_t ss = { .ss_sp = malloc(SIGSTKSZ * 4), .ss_size = SIGSTKSZ * 4, .ss_flags = 0 };
        sigaltstack(&ss, NULL);
    }
    struct sigaction sa; memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = on_crash;
    sa.sa_flags = SA_SIGINFO | (use_altstack ? SA_ONSTACK : 0);
    sigaction(SIGSEGV, &sa, NULL); sigaction(SIGABRT, &sa, NULL); sigaction(SIGBUS, &sa, NULL);
    void *warm[1]; backtrace(warm, 1);                                /* load libgcc now, not inside the handler */
}

__attribute__((noinline)) static int parse(const char *s) { return s[3]; }          /* crashes on NULL */
__attribute__((noinline)) static int handle_request(const char *body) { return parse(body) + 1; }
__attribute__((noinline)) static int recurse(int n) { volatile char pad[256]; pad[0] = (char)n; return recurse(n + 1) + pad[0]; }

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "null";
    install(argc > 2 ? strcmp(argv[2], "noalt") != 0 : 1);
    if (!strcmp(mode, "null")) return handle_request(NULL);
    if (!strcmp(mode, "stack")) return recurse(0);
    return 0;
}
