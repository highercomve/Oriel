#define _GNU_SOURCE
#include <fcntl.h>
#include <stdlib.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

static pid_t owner;
static const char *marker;

__attribute__((constructor))
static void init(void) {
    owner = getpid();
    marker = getenv("ORIEL_REPORTER_PROBE");
}

/* Delay only the forked reporter's stderr write, after its POLLOUT check. */
ssize_t write(int fd, const void *bytes, size_t len) {
    const pid_t child = getpid();
    if (fd == STDERR_FILENO && marker && child != owner) {
        const int ack = (int)syscall(SYS_openat, AT_FDCWD, marker, O_WRONLY | O_CREAT | O_EXCL, 0600);
        if (ack >= 0) {
            syscall(SYS_write, ack, &child, sizeof(child));
            close(ack);
        }
        const struct timespec pause = { .tv_nsec = 250000000 };
        nanosleep(&pause, NULL);
    }
    return syscall(SYS_write, fd, bytes, len);
}
