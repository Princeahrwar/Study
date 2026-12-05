/* procs.c: opens a file, forks, the child execs /bin/echo, the parent gets a signal and waits */
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>
static volatile sig_atomic_t got;
static void on_usr1(int s) { (void)s; got = 1; }
int main(void) {
    signal(SIGUSR1, on_usr1);
    int fd = open("/etc/hostname", O_RDONLY);
    char buf[64]; ssize_t n = read(fd, buf, sizeof buf); close(fd);
    printf("read %zd bytes\n", n); fflush(stdout);
    pid_t pid = fork();
    if (pid == 0) { execl("/bin/echo", "echo", "child says hi", (char *)0); _exit(127); }
    raise(SIGUSR1);
    int st; waitpid(pid, &st, 0);
    printf("parent: got=%d, child exit %d\n", got, WEXITSTATUS(st));
    return 0;
}
