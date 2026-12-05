/* svc.c: a small "service" with five ways to misbehave, picked by the first argument */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

__attribute__((noinline)) static void handle_request(int n) {                        /* each request appends to a journal and syncs it */
    int fd = open("/var/tmp/svc.journal", O_WRONLY | O_CREAT | O_APPEND, 0644);
    char line[64]; int len = snprintf(line, sizeof line, "request %d\n", n);
    write(fd, line, len);
    fsync(fd);                                             /* the slow part */
    close(fd);
}
__attribute__((noinline)) static long checksum(const char *p, long n) { long s = 0; for (long i = 0; i < n; i++) s = s * 31 + p[i]; return s; }

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "slow";
    printf("pid %d mode %s\n", getpid(), mode); fflush(stdout);
    if (!strcmp(mode, "slow")) for (int i = 0; i < 200; i++) handle_request(i);
    if (!strcmp(mode, "hang")) {                           /* waits for a reply that never comes */
        int sv[2]; socketpair(AF_UNIX, SOCK_STREAM, 0, sv);
        char buf[16]; read(sv[0], buf, sizeof buf);
    }
    if (!strcmp(mode, "spin")) {                           /* busy in one function, forever */
        static char data[1 << 20]; static volatile long s;
        for (;;) s += checksum(data, sizeof data);
    }
    if (!strcmp(mode, "fdleak")) {                         /* opens a socket per "connection" and forgets to close it */
        for (int i = 0; ; i++) {
            int s = socket(AF_INET, SOCK_STREAM, 0);
            if (s < 0) { printf("connection %d: socket: %s\n", i, strerror(errno)); fflush(stdout); pause(); }
            if (i % 10 == 0) usleep(50000);
        }
    }
    if (!strcmp(mode, "grow")) {                           /* a cache that keeps every entry */
        for (int i = 0; ; i++) { char *e = malloc(4096); memset(e, i, 4096); if (i % 1000 == 0) usleep(100000); }
    }
    return 0;
}
