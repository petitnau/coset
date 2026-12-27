/* Coset live page worker, based on pdfTeX from TeX Live 2025.
 * Copyright 2026 Coset contributors. GPL-2.0-or-later.
 * Linked into a separate, single-threaded tool. Never fork the GUI process.
 */
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

enum { READY = 1, PREFIX = 2, COMPLETE = 3, FAILED = 4, BUSY = 5, ANCHORED = 6,
       SHIPPED = 42, RETIRED = 43, MAX_FILES = 256 };
#define WHOLE UINT32_MAX
#define CHECK_WHOLE (UINT32_MAX - 1)
#define MOVE (UINT32_MAX - 2)
static struct stream {
    int fd, flags;
    off_t position;
    char path[PATH_MAX];
} streams[MAX_FILES];
static int count, commands, replies;
static const char *target;
static int anchor, focused;
static off_t boundary;
static struct stat focus;
static unsigned limit;

extern void coset_fonts_init(void);
extern void coset_full_fonts(void);

static void reply(uint32_t state, uint32_t value)
{
    uint32_t message[] = {state, value};
    if (write(replies, message, sizeof(message)) != sizeof(message)) _exit(70);
}

static void position(const char *file, const char *offset)
{
    target = file;
    if (!offset || !*offset || !*target || *target == '/' || *target == '.' ||
        strstr(target, "/.") || stat(target, &focus) || !S_ISREG(focus.st_mode)) _exit(71);
    char *end;
    errno = 0;
    boundary = strtoll(offset, &end, 10);
    if (errno || *end || boundary < 0 || boundary > focus.st_size) _exit(71);
}

void coset_init(void)
{
    target = getenv("COSET_FOCUS");
    if (!target) {
        fputs("Coset page worker (modified pdfTeX, 2026-12-16)\n", stdout);
        return;
    }
    position(target, getenv("COSET_OFFSET"));
    anchor = getenv("COSET_ANCHOR") != NULL;

    commands = dup(STDIN_FILENO);
    replies = dup(STDOUT_FILENO);
    if (commands < 0 || replies < 0 || !freopen("/dev/null", "r", stdin)
        || !freopen("/dev/null", "w", stdout)) _exit(72);
    signal(SIGPIPE, SIG_IGN);
    signal(SIGALRM, SIG_DFL);
    alarm(9);
    struct rlimit files = {MAX_FILES, MAX_FILES};
    struct rlimit bytes = {96 << 20, 96 << 20};
    if (setrlimit(RLIMIT_NOFILE, &files) || setrlimit(RLIMIT_FSIZE, &bytes)) _exit(72);
}

/* Resolve the open file inside the worker. A stale procfs link, deleted
 * file or truncated path cannot be used to reopen a stream in a child. */
#ifdef __linux__
int coset_descriptor_path(int fd, char *out)
{
    char name[64];
    struct stat stream, path;
    int n = snprintf(name, sizeof(name), "/proc/self/fd/%d", fd);
    if (n <= 0 || (size_t)n >= sizeof(name)) return -1;
    ssize_t used = readlink(name, out, PATH_MAX);
    if (used <= 0 || used >= PATH_MAX) return -1;
    out[used] = 0;
    if (*out != '/' || fstat(fd, &stream) || stat(out, &path)
        || stream.st_dev != path.st_dev || stream.st_ino != path.st_ino) return -1;
    return 0;
}
#else
#define coset_descriptor_path(fd, out) fcntl((fd), F_GETPATH, (out))
#endif

/* Fork copies stdio's buffers but shares kernel file offsets. Flush outputs
 * and record the underlying offsets (not ftell's logical read position).
 * The parent then never reads or writes a TeX stream again. */
static void save_streams(FILE *input)
{
    char dir[PATH_MAX];
    if (!getcwd(dir, sizeof(dir)) || fflush(NULL)) _exit(73);
    size_t n = strlen(dir);
    for (int i = 3; i < MAX_FILES; i++) {
        struct stat st;
        if (i == commands || i == replies || i == fileno(input) || fstat(i, &st)) continue;
        /* macOS runtime sockets and /dev/null have no file positions. */
        if (S_ISSOCK(st.st_mode) || S_ISCHR(st.st_mode)) continue;
        if (!S_ISREG(st.st_mode) || (st.st_dev == focus.st_dev && st.st_ino == focus.st_ino)) _exit(74);
        struct stream *item = &streams[count++];
        item->fd = i;
        if (coset_descriptor_path(i, item->path) < 0) _exit(74);
        item->position = lseek(i, 0, SEEK_CUR);
        item->flags = fcntl(i, F_GETFL) & (O_ACCMODE | O_APPEND);
        if (!strncmp(dir, item->path, n) && item->path[n] == '/') {
            memmove(item->path, item->path + n + 1, strlen(item->path + n + 1) + 1);
        } else if ((item->flags & O_ACCMODE) != O_RDONLY) _exit(75);
        if (item->position < 0) _exit(76);
    }
}

static void reopen_streams(FILE *input, const char *directory)
{
    if (chdir(directory)) _exit(77);
    for (int i = 0; i < count; i++) {
        const struct stream *item = &streams[i];
        int fresh = open(item->path, item->flags);
        if (fresh < 0 || lseek(fresh, item->position, SEEK_SET) != item->position
            || dup2(fresh, item->fd) < 0) _exit(78);
        close(fresh);
    }
    /* Replace even stdio's unread bytes in the file that actually changed. */
    if (!freopen(target, "rb", input) || fseeko(input, boundary, SEEK_SET)) _exit(79);
}

static uint32_t command(void)
{
    uint32_t value;
    ssize_t n;
    alarm(90);
    do { n = read(commands, &value, sizeof(value)); } while (n < 0 && errno == EINTR);
    return n == sizeof(value) ? value : 0;
}

/* Preserve one copy of the loaded packages at the start of the body.
 * The active checkpoint reads the same command pipe. Its parent sleeps in
 * waitpid and never competes for messages. A MOVE retires that checkpoint
 * and its descendants before the host may replace the cursor directory. */
static void choose_cursor(FILE *input)
{
    static char request[PATH_MAX + 32];
    for (;;) {
        reply(ANCHORED, 0);
        uint32_t value = command();
        if (!value) _exit(0);
        if (value != MOVE) _exit(87);
        alarm(0);
        pid_t pid = fork();
        if (pid < 0) _exit(80);
        if (!pid) {
            alarm(9);
            reopen_streams(input, "../cursor");
            count = 0;
            int fd = open("../coordinate", O_RDONLY);
            if (fd < 0) _exit(88);
            ssize_t n = read(fd, request, sizeof(request));
            close(fd);
            if (n <= 0 || (size_t)n >= sizeof(request)) _exit(88);
            request[n] = 0;
            char *path = strchr(request, '\n');
            if (!path) _exit(88);
            *path++ = 0;
            position(path, request);
            focused = 1;
            return;
        }
        int status;
        pid_t result;
        do { result = waitpid(pid, &status, 0); } while (result < 0 && errno == EINTR);
        if (result != pid || !WIFEXITED(status) || WEXITSTATUS(status) != RETIRED) _exit(89);
    }
}

static int collect(pid_t pid, int flags)
{
    int status;
    pid_t done;
    do { done = waitpid(pid, &status, flags); } while (done < 0 && errno == EINTR);
    if (done < 0) _exit(81);
    if (!done) return 0;
    int code = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
    reply(code == SHIPPED ? PREFIX : code == 0 ? COMPLETE : FAILED, code);
    return 1;
}

void coset_line(void *stream, int pages)
{
    if (!target || limit) return;
    FILE *f = stream;
    if (f == stdin || ftello(f) != boundary) return;
    struct stat s;
    if (fstat(fileno(f), &s) || s.st_dev != focus.st_dev || s.st_ino != focus.st_ino) return;
    save_streams(f);
    if (anchor && !focused) {
        choose_cursor(f);
        /* The first body line can itself be the requested cursor. */
        coset_line(f, pages);
        return;
    }
    coset_fonts_init();
    pid_t whole = 0;
    reply(READY, pages);
    for (;;) {
        uint32_t value = command();
        if (!value || value == MOVE) {
            if (whole) while (waitpid(whole, NULL, 0) < 0 && errno == EINTR) {}
            _exit(value == MOVE && focused ? RETIRED : 0);
        }
        /* An ordinary whole-document request must not block a later
         * keystroke. At most one background child can own ../whole. */
        if (value == CHECK_WHOLE) {
            if (!whole) reply(FAILED, 84);
            else if (collect(whole, WNOHANG)) whole = 0;
            else reply(BUSY, 0);
            continue;
        }
        if (value == WHOLE && whole) _exit(85);
        pid_t pid = fork();
        if (pid < 0) _exit(80);
        if (!pid) {
            limit = value;
            close(commands);
            close(replies);
            alarm(2);
            if (limit == WHOLE) coset_full_fonts();
            reopen_streams(f, limit == WHOLE ? "../whole" : "../run");
            return;
        }
        if (value == WHOLE) {
            whole = pid;
            reply(BUSY, 0);
        } else {
            collect(pid, 0);
        }
    }
}

int coset_page(int pages)
{
    if ((limit == WHOLE || !limit) && target && access("../cancel", F_OK) == 0) _exit(86);
    return limit && pages >= 0 && (unsigned)pages >= limit;
}

void coset_done(void)
{
    _exit(fflush(NULL) ? 82 : SHIPPED);
}
