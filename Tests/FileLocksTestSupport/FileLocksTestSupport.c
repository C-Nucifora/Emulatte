#include "FileLocksTestSupport.h"

#include <errno.h>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

static int child_status(pid_t child) {
    int status;
    while (waitpid(child, &status, 0) < 0) {
        if (errno != EINTR) return -1;
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

int player_child_receives(int descriptor) {
    pid_t child = fork();
    if (child == 0) _exit(fcntl(descriptor, F_GETFD) != -1);
    if (child < 0) return -1;
    return child_status(child);
}

int player_lock_after_close(int holder, int probe) {
    int gate[2];
    if (flock(holder, LOCK_EX | LOCK_NB) < 0 || socketpair(AF_UNIX, SOCK_STREAM, 0, gate) < 0) {
        close(holder);
        return -1;
    }
    pid_t child = fork();
    if (child == 0) {
        close(gate[1]);
        // Stay between fork and exec until the parent has tried the second lock.
        char byte;
        ssize_t n;
        do { n = read(gate[0], &byte, 1); } while (n < 0 && errno == EINTR);
        _exit(n == 0 ? 0 : 1);
    }
    int available = -1;
    if (close(holder) == 0 && child > 0) {
        if (flock(probe, LOCK_EX | LOCK_NB) == 0) available = 1;
        else if (errno == EWOULDBLOCK) available = 0;
    }
    shutdown(gate[1], SHUT_WR);
    close(gate[0]);
    close(gate[1]);
    if (child < 0 || child_status(child) != 0) return -1;
    return available;
}
