#include "FileLocksTestSupport.h"

#include <errno.h>
#include <fcntl.h>
#include <sys/wait.h>
#include <unistd.h>

int player_child_receives(int descriptor) {
    pid_t child = fork();
    if (child == 0) _exit(fcntl(descriptor, F_GETFD) != -1);
    if (child < 0) return -1;
    int status;
    while (waitpid(child, &status, 0) < 0) {
        if (errno != EINTR) return -1;
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}
