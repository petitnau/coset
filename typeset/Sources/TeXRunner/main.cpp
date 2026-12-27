// Separate, single-purpose process. It receives a private build directory as
// its cwd. Fail closed if this kernel cannot confine both files and syscalls.
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <initializer_list>
#include <limits.h>
#include <linux/landlock.h>
#include <sched.h>
#include <seccomp.h>
#include <signal.h>
#include <string>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>
#include <vector>

namespace {
[[noreturn]] void fail(const char *what) {
    std::fprintf(stderr, "Coset could not run TeX (%s): %s\n", what, std::strerror(errno));
    _exit(125);
}

void limit(int resource, rlim_t value) {
    const rlimit r{value, value};
    if (setrlimit(resource, &r) < 0)
        fail("resource limit");
}

constexpr auto readTree = LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_READ_DIR;
constexpr auto writeTree = LANDLOCK_ACCESS_FS_WRITE_FILE | LANDLOCK_ACCESS_FS_TRUNCATE |
                           LANDLOCK_ACCESS_FS_MAKE_REG | LANDLOCK_ACCESS_FS_MAKE_DIR |
                           LANDLOCK_ACCESS_FS_REMOVE_DIR | LANDLOCK_ACCESS_FS_REMOVE_FILE;

void allow(int rules, const char *path, __u64 access, bool required = false) {
    int fd = open(path, O_PATH | O_CLOEXEC);
    if (fd < 0) {
        if (!required && errno == ENOENT)
            return;
        fail(path);
    }
    landlock_path_beneath_attr rule{};
    rule.allowed_access = access;
    rule.parent_fd = fd;
    if (syscall(SYS_landlock_add_rule, rules, LANDLOCK_RULE_PATH_BENEATH, &rule, 0) < 0)
        fail("Landlock path");
    close(fd);
}

void confineFiles(const char *program, bool worker) {
    if (syscall(SYS_landlock_create_ruleset, nullptr, 0, LANDLOCK_CREATE_RULESET_VERSION) < 3) {
        errno = ENOTSUP;
        fail("requires Landlock ABI 3");
    }
    landlock_ruleset_attr policy{};
    policy.handled_access_fs = readTree | writeTree | LANDLOCK_ACCESS_FS_EXECUTE |
                               LANDLOCK_ACCESS_FS_MAKE_SYM | LANDLOCK_ACCESS_FS_MAKE_SOCK |
                               LANDLOCK_ACCESS_FS_MAKE_FIFO | LANDLOCK_ACCESS_FS_MAKE_BLOCK |
                               LANDLOCK_ACCESS_FS_MAKE_CHAR | LANDLOCK_ACCESS_FS_REFER;
    int rules = syscall(SYS_landlock_create_ruleset, &policy, sizeof(policy), 0);
    if (rules < 0)
        fail("Landlock");
    // The persistent helper sees the seed and disposable run directories
    // under one private root. Every other invocation gets only its own cwd.
    allow(rules, worker ? ".." : ".", readTree | writeTree, true);
    for (const char *directory :
         {"/usr/lib", "/usr/share/texlive", "/usr/share/texmf", "/var/lib/texmf", "/etc/texmf",
          "/usr/share/fonts", "/etc/fonts", "/var/cache/fontconfig", "/usr/share/locale"})
        allow(rules, directory, readTree);
    allow(rules, "/etc/ld.so.cache", LANDLOCK_ACCESS_FS_READ_FILE);
    allow(rules, "/dev/null", LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_WRITE_FILE);
    allow(rules, "/dev/urandom", LANDLOCK_ACCESS_FS_READ_FILE);
    allow(rules, program, LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_READ_FILE, true);
    for (const char *loader : {"/lib/ld-linux-aarch64.so.1", "/lib64/ld-linux-x86-64.so.2"})
        allow(rules, loader, LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_READ_FILE);
    if (syscall(SYS_landlock_restrict_self, rules, 0) < 0)
        fail("Landlock enforcement");
    close(rules);
}

void confineProcess(bool worker) {
    // No sockets, mount operations, tracing or arbitrary
    // metadata writes. Include the glibc variants used on arm64 and x86-64.
    scmp_filter_ctx filter = seccomp_init(SCMP_ACT_ERRNO(EPERM));
    if (!filter)
        fail("seccomp");
    for (const char *name : {"execve",
                             "exit",
                             "exit_group",
                             "read",
                             "write",
                             "pread64",
                             "pwrite64",
                             "readv",
                             "writev",
                             "fcntl",
                             "openat",
                             "open",
                             "close",
                             "lseek",
                             "fstat",
                             "newfstatat",
                             "stat",
                             "lstat",
                             "statx",
                             "access",
                             "faccessat",
                             "faccessat2",
                             "getcwd",
                             "chdir",
                             "getdents64",
                             "getdents",
                             "readlink",
                             "readlinkat",
                             "rename",
                             "renameat",
                             "renameat2",
                             "unlink",
                             "unlinkat",
                             "mkdir",
                             "mkdirat",
                             "ftruncate",
                             "truncate",
                             "fsync",
                             "fdatasync",
                             "dup",
                             "dup2",
                             "dup3",
                             "brk",
                             "mmap",
                             "munmap",
                             "mprotect",
                             "mremap",
                             "madvise",
                             "arch_prctl",
                             "getrandom",
                             "prlimit64",
                             "getrlimit",
                             "getpid",
                             "getppid",
                             "getuid",
                             "geteuid",
                             "getgid",
                             "getegid",
                             "gettid",
                             "getgroups",
                             "set_tid_address",
                             "set_robust_list",
                             "rseq",
                             "futex",
                             "uname",
                             "clock_gettime",
                             "clock_getres",
                             "gettimeofday",
                             "time",
                             "times",
                             "getrusage",
                             "rt_sigaction",
                             "rt_sigprocmask",
                             "rt_sigreturn",
                             "sigaltstack",
                             "sched_getaffinity",
                             "umask",
                             "restart_syscall",
                             "sysinfo"}) {
        int nr = seccomp_syscall_resolve_name(name);
        if (nr >= 0 && seccomp_rule_add(filter, SCMP_ACT_ALLOW, nr, 0) < 0)
            fail("seccomp rule");
    }
    if (worker) {
        // Only the separate checkpoint executable forks. Allow glibc's
        // ordinary fork flags, never namespace or shared-memory clones.
        for (auto name : {"fork", "wait4", "waitid", "alarm", "setitimer", "setrlimit"}) {
            int nr = seccomp_syscall_resolve_name(name);
            if (nr >= 0 && seccomp_rule_add(filter, SCMP_ACT_ALLOW, nr, 0) < 0)
                fail("checkpoint rule");
        }
        for (unsigned long flags :
             {(unsigned long)SIGCHLD, (unsigned long)(CLONE_CHILD_CLEARTID | CLONE_CHILD_SETTID | SIGCHLD)}) {
            if (seccomp_rule_add(filter, SCMP_ACT_ALLOW, SCMP_SYS(clone), 1, SCMP_A0(SCMP_CMP_EQ, flags)) < 0)
                fail("checkpoint fork");
        }
    }
    if (seccomp_load(filter) < 0)
        fail("seccomp enforcement");
    seccomp_release(filter);
}
} // namespace

int main(int argc, char **argv) {
    if (argc != 3 || !*argv[2] || argv[2][0] == '-' || argv[2][0] == '.' || strpbrk(argv[2], "\\\n\r\"") ||
        argv[2][0] == '/' || strstr(argv[2], "/.") || strstr(argv[2], "//"))
        return 2;
    const std::string mode(argv[1]);
    const bool bib = mode == "bibtex", worker = mode == "pages", fast = mode == "preview" || worker;
    const bool pageFormat = mode == "page-format";
    if (pageFormat && strcmp(argv[2], "pdflatex.ini"))
        return 2;
    std::string path = bib ? "/usr/bin/bibtex" : "/usr/bin/pdflatex";
    std::string focus, offset;
    bool anchor = false;
    if (worker || pageFormat) {
        char exe[PATH_MAX];
        const auto n = readlink("/proc/self/exe", exe, sizeof(exe));
        if (n <= 0 || n >= int(sizeof(exe)))
            fail("page worker location");
        path.assign(exe, n);
        path.resize(path.rfind('/') + 1);
        path += "coset-tex";
    }
    if (worker) {
        char cwd[PATH_MAX];
        if (!getcwd(cwd, sizeof(cwd)))
            fail("page workspace location");
        std::string dir(cwd);
        const auto place = dir.rfind("/Coset-pages-");
        if (place == std::string::npos || dir.size() != place + strlen("/Coset-pages-") + 36 + 5 ||
            dir.compare(dir.size() - 5, 5, "/seed") || dir.find('/', place + 1) != dir.size() - 5)
            return 2;
        if (!getenv("COSET_FOCUS") || !getenv("COSET_OFFSET"))
            return 2;
        focus = getenv("COSET_FOCUS");
        offset = getenv("COSET_OFFSET");
        anchor = getenv("COSET_ANCHOR") != nullptr;
        if (focus.empty() || focus.size() > PATH_MAX || focus[0] == '.' || focus[0] == '/' ||
            focus.find("/.") != std::string::npos || offset.empty() || offset.size() > 16 ||
            offset.find_first_not_of("0123456789") != std::string::npos)
            return 2;
    }
    const char *program = path.c_str();
    if (access(program, X_OK) < 0)
        fail(program);
    if (clearenv())
        fail("environment");
    auto put = [](const char *key, const char *value) {
        if (setenv(key, value, 1))
            fail("environment");
    };
    put("PATH", "/usr/bin");
    put("HOME", "/nonexistent");
    put("TZ", "UTC");
    put("LC_ALL", "C.UTF-8");
    put("TMPDIR", ".");
    put("openin_any", "p");
    put("openout_any", "p");
    put("shell_escape", "f");
    put("max_print_line", "1000");
    for (auto key : {"MKTEXPK", "MKTEXMF", "MKTEXTFM", "MKTEXTEX", "MKTEXFMT"})
        put(key, "0");
    if (fast) {
        for (auto key : {"TEXINPUTS", "TEXFORMATS", "TEXFONTMAPS", "TFMFONTS", "ENCFONTS", "T1FONTS",
                         "VFFONTS", "TEXPSHEADERS", "TEXPOOL", "TEXCONFIG"})
            put(key, ".:CosetLookups");
        if (!worker)
            put("TEXMFDBS", "/dev/null");
    }
    if (worker || pageFormat) {
        put("TEXMFCNF", "/etc/texmf/web2c:/usr/share/texmf/web2c:/usr/share/texlive/texmf-dist/web2c");
        put("TEXMFROOT", "/usr/share/texlive");
        put("TEXMFOUTPUT", ".");
    }
    if (worker) {
        for (auto key : {"T1FONTS", "TFMFONTS", "ENCFONTS", "VFFONTS"})
            put(key, ".:CosetLookups:");
        put("COSET_FOCUS", focus.c_str());
        put("COSET_OFFSET", offset.c_str());
        if (anchor)
            put("COSET_ANCHOR", "1");
    }
    std::vector<std::string> arguments{path};
    if (bib)
        arguments.push_back(argv[2]);
    else {
        if (worker || pageFormat)
            arguments.emplace_back("-progname=pdflatex");
        auto add = [&](std::initializer_list<const char *> args) {
            for (auto word : args)
                arguments.emplace_back(word);
        };
        add({"-no-shell-escape", "-no-parse-first-line", "-halt-on-error", "-interaction=nonstopmode",
             "-file-line-error"});
        if (pageFormat)
            add({"-ini", "-etex", "-jobname=pdflatex", "pdflatex.ini"});
        else if (mode == "latex")
            add({"-synctex=1", "-recorder"});
        else if (mode == "live")
            add({"-synctex=-1", "-recorder"});
        else if (mode == "fonts")
            add({"-recorder"});
        else if (mode == "draft")
            add({"-draftmode"});
        else if (mode == "format")
            add({"-ini", "-recorder", "-jobname=CosetPre", "&pdflatex", "mylatexformat.ltx"});
        else if (fast)
            add({"-synctex=-1", "-fmt=./CosetPre"});
        else
            return 2;
        if (!pageFormat)
            arguments.push_back(std::string("./") + argv[2]);
    }
    std::vector<char *> args;
    for (auto &arg : arguments)
        args.push_back(arg.data());
    args.push_back(nullptr);
    umask(0077);
    if (close_range(3, ~0U, 0) < 0 || prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0))
        fail("isolation");
    // Only the fixed, distribution-only initialization gets extra time.
    // Keep the existing limit for all jobs that process a paper.
    limit(RLIMIT_CPU, pageFormat ? 75 : 30);
    limit(RLIMIT_FSIZE, 128 * 1024 * 1024);
    limit(RLIMIT_AS, 1536ULL * 1024 * 1024);
    limit(RLIMIT_CORE, 0);
    limit(RLIMIT_NOFILE, 256);
    confineFiles(program, worker);
    confineProcess(worker);
    execv(program, args.data());
    fail(program);
}
