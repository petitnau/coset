// Start the fixed TeX launcher with isolated standard streams. A parked
// worker must not occupy Foundation's shared process completion channel.
#define _GNU_SOURCE
#include "CTeXProcess.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

static int stream(posix_spawn_file_actions_t *actions, int fd, int target) {
    if (fd < 0)
        return posix_spawn_file_actions_addopen(actions, target, "/dev/null",
                                                target == STDIN_FILENO ? O_RDONLY : O_WRONLY, 0);
    // Keep distinct copies even if the host originally lacked an stdio FD.
    return posix_spawn_file_actions_adddup2(actions, fd, target);
}

int coset_tex_start(const char *runner, const char *folder, const char *mode, const char *job, int input,
                    int output, int errorOutput, const char *focus, const char *offset, int anchor,
                    int *identity) {
    int fd = -1;
    pid_t pid;
    char *args[] = {(char *)runner, (char *)mode, (char *)job, NULL};
    char *env[] = {(char *)focus, (char *)offset, anchor ? "COSET_ANCHOR=1" : NULL, NULL};
    int copies[] = {input, output, errorOutput};
    for (int i = 0; i < 3; i++) {
        if (copies[i] < 0)
            continue;
        int n = fcntl(copies[i], F_DUPFD_CLOEXEC, 3);
        if (n < 0) {
            for (int j = 0; j < i; j++)
                if (copies[j] >= 0)
                    close(copies[j]);
            return -1;
        }
        copies[i] = n;
    }
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    if (posix_spawnattr_init(&attr))
        goto done;
    if (posix_spawn_file_actions_init(&actions))
        goto attributes;
    if (posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP) || posix_spawnattr_setpgroup(&attr, 0) ||
        posix_spawn_file_actions_addchdir_np(&actions, folder) || stream(&actions, copies[0], STDIN_FILENO) ||
        stream(&actions, copies[1], STDOUT_FILENO) || stream(&actions, copies[2], STDERR_FILENO) ||
        posix_spawn_file_actions_addclosefrom_np(&actions, 3) ||
        posix_spawn(&pid, runner, &actions, &attr, args, env))
        goto cleanup;
    fd = syscall(SYS_pidfd_open, pid, 0);
    if (fd < 0) {
        kill(-pid, SIGKILL);
        coset_tex_status(pid);
    } else {
        *identity = pid;
    }
cleanup:
    posix_spawn_file_actions_destroy(&actions);
attributes:
    posix_spawnattr_destroy(&attr);
done:
    for (int j = 0; j < 3; j++)
        if (copies[j] >= 0)
            close(copies[j]);
    return fd;
}

int coset_tex_status(int identity) {
    int status;
    pid_t result;
    do {
        result = waitpid(identity, &status, 0);
    } while (result == -1 && errno == EINTR);
    return result == identity && WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}
