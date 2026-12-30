// Runs in a disposable local directory. Link only with the COSET_NATIVE_CHECKS
// variant of the desktop adapter. Never read or modify a real Coset account.
#ifndef COSET_NATIVE_CHECKS
#error Build the platform test with COSET_NATIVE_CHECKS
#endif
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <objbase.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <filesystem>
#include <fstream>
#include <vector>
#include "../native/include/CosetPlatform.h"
#include "../../typeset/Sources/CWindowsTeX/include/CWindowsTeX.h"

namespace fs = std::filesystem;
static void check(bool result, const char *description) {
    printf("%s %s\n", result ? "PASS" : "FAIL", description);
    fflush(stdout);
    if (!result) {
        printf("Windows status %lu\n", GetLastError());
        exit(1);
    }
}
static std::string utf8(const fs::path &path) {
    auto u = path.generic_u8string();
    return std::string(reinterpret_cast<const char *>(u.data()), u.size());
}

static void platform(const fs::path &root) {
    auto state = root / L"State";
    check(SetEnvironmentVariableW(L"COSET_NATIVE_HOME", state.c_str()), "independent temporary vault");
    const auto loc = coset_windows_path(1);
    check(loc && std::string(loc).find("State") != std::string::npos, "data location");
    coset_string_free(loc);
    auto dir = root / L"Paper \u03b1";
    fs::create_directories(dir / L"notes");
    uint64_t serial = 0, index = 0, birth = 0;
    check(coset_directory_identity(utf8(dir).c_str(), &serial, &index, &birth) == 0 && index && birth,
          "Unicode directory identity");
    const uint64_t excluded[] = {serial, index};
    const uint8_t bytes[] = {44, 9, 0, 3};
    auto data = root / L"Test \u00e9.corec";
    auto file = utf8(data);
    auto inside = utf8(dir / L"notes/test.corec");
    check(coset_recovery_write(inside.c_str(), excluded, 1, bytes, sizeof bytes) == 2,
          "project root excluded by identity");
    check(coset_recovery_write(file.c_str(), excluded, 1, nullptr, 0) == 0 && !fs::exists(data),
          "destination validation is read only");
    check(coset_recovery_write(file.c_str(), excluded, 1, bytes, sizeof bytes) == 0, "exclusive write");
    check(coset_recovery_write(file.c_str(), excluded, 1, bytes, sizeof bytes) == 1, "no recovery overwrite");
    uint8_t read[4]{};
    check(coset_recovery_read(file.c_str(), read, sizeof read - 1) < 0 &&
          coset_recovery_read(file.c_str(), read, sizeof read) == 4 && !memcmp(read, bytes, 4), "bounded recovery read");
    check(coset_recovery_write((file + ":alias.corec").c_str(), nullptr, 0, bytes, 4) < 0 &&
          coset_recovery_write(utf8(root / L"NUL.corec").c_str(), nullptr, 0, bytes, 4) < 0,
          "reject device names and alternate streams");
    int failed = 0;
    check(!coset_secret_read(&failed) && !failed, "empty private account");
    void *lock = coset_secret_lock();
    check(lock && !coset_secret_lock(), "cross-process vault exclusion");
    const char *test = "YW4gaXNvbGF0ZWQgc2FtcGxl";
    check(coset_secret_write(test) == 1, "DPAPI write");
    auto raw = coset_secret_read(&failed);
    check(raw && !failed && !strcmp(raw, test), "DPAPI read");
    coset_secret_release(raw);
    check(!coset_session_read(&failed) && !failed, "empty sign-in slot");
    const char *signin = "cHJpdmF0ZSBzZXNzaW9u";
    check(coset_session_write(signin) == 1, "DPAPI sign-in write");
    raw = coset_session_read(&failed);
    check(raw && !failed && !strcmp(raw, signin), "DPAPI remembered sign-in read");
    coset_secret_release(raw);
    check(coset_session_clear() == 1 && !coset_session_read(&failed) && !failed, "forget sign-in");
    raw = coset_secret_read(&failed);
    check(raw && !failed && !strcmp(raw, test), "legacy login unchanged by password account");
    coset_secret_release(raw);
    coset_secret_unlock(lock);
    auto account = state / L"Account/Login.dpapi";
    {
        std::ifstream input(account, std::ios::binary);
        std::string cipher{std::istreambuf_iterator<char>(input), {}};
        check(cipher.size() > strlen(test) && cipher.find(test) == std::string::npos, "stored account is protected");
    }
    std::ofstream(account, std::ios::binary) << "damaged";
    check(!coset_secret_read(&failed) && failed, "damaged vault is not an empty login");
    auto home = utf8(state);
    check(coset_recovered_copy(home.c_str(), nullptr, nullptr, 0) == 0 &&
          coset_recovered_copy(home.c_str(), "test.tex", bytes, sizeof bytes) == 0 &&
          coset_recovered_copy(home.c_str(), "test.tex", bytes, sizeof bytes) != 0 &&
          coset_recovered_copy(home.c_str(), "..\\bad.tex", bytes, sizeof bytes) < 0, "private file recovery");
    check(coset_place_new(file.c_str(), utf8(account).c_str()) != 0 &&
          coset_place_new(file.c_str(), utf8(root / L"new.corec").c_str()) == 0, "atomic placement without overwrite");
    std::ofstream(dir / L"main.tex") << "hello";
    uint64_t s2 = 0, i2 = 0, b2 = 0;
    check(coset_directory_identity(utf8(dir).c_str(), &s2, &i2, &b2) == 0 &&
          serial == s2 && index == i2 && birth == b2, "folder identity is stable across child saves");
    auto spelling = coset_spell_open(nullptr);
    check(spelling, "Windows spelling service");
    auto dictionaries = coset_spell_words(spelling, nullptr);
    printf("Dictionaries %s\n", dictionaries ? dictionaries : "(none installed)");
    coset_string_free(dictionaries);
    coset_spell_close(spelling);
}

static void scratchCopy(const fs::path &root) {
    const auto copy = root.parent_path() / (L"Coset-copy-" + root.filename().wstring());
    const auto relative = fs::path(L"sections") / L"part-\u03b1.tex";
    const auto source = root / relative, duplicate = copy / relative;
    fs::create_directory(source.parent_path());
    std::string bytes(150001, 'x');
    bytes[65535] = '\0';
    bytes[131072] = 'y';
    std::ofstream(source, std::ios::binary).write(bytes.data(), bytes.size());
    std::ofstream(root / L"empty.aux").close();
    const auto clone = [&] { return coset_tex_copy_scratch(utf8(root).c_str(), utf8(copy).c_str()); };
    check(!coset_tex_copy_scratch(utf8(root).c_str(), utf8(root / L"nested").c_str()) &&
          !fs::exists(root / L"nested"), "scratch copy requires a private sibling");
    check(clone() && fs::file_size(duplicate) == bytes.size() && !fs::file_size(copy / L"empty.aux") &&
          !fs::equivalent(source, duplicate) && fs::last_write_time(source) == fs::last_write_time(duplicate),
          "independent preview files with original timestamps");
    std::string saved(bytes.size(), '\0');
    std::ifstream(duplicate, std::ios::binary).read(saved.data(), saved.size());
    check(saved == bytes, "preview copy preserves nested names and binary contents");
    std::ofstream(duplicate) << "edit";
    check(!clone() && fs::file_size(duplicate) == 4 && fs::file_size(source) == bytes.size(),
          "editing the copy cannot change the prior job and existing copies stay intact");
    fs::remove_all(copy);
    auto alias = root / L"alias.tex";
    fs::create_hard_link(source, alias);
    check(!clone() && !fs::exists(copy), "partial preview copy discarded on a linked input");
    fs::remove(alias);
}

static void typeset(const fs::path &root) {
    auto tex = coset_tex_root();
    check(tex, "TeX Live discovered");
    coset_tex_free(tex);
    std::ofstream(root / L"main.tex") <<
        "\\documentclass{article}\n\\usepackage{amsmath}\n\\begin{document}\nA paper.\n"
        "\\input{notes}\n\\end{document}\n";
    std::ofstream(root / L"notes.tex") << "Unicode path. $e^{i\\pi}+1=0$.\n";
    const char request[] = "-no-shell-escape\0-no-parse-first-line\0-halt-on-error\0-interaction=nonstopmode\0"
                           "-file-line-error\0-synctex=1\0-recorder\0./main.tex";
    for (int i = 0; i < 2; ++i) {
        uint32_t failure = 0;
        auto then = GetTickCount64();
        auto job = coset_tex_start(0, utf8(root).c_str(), reinterpret_cast<const uint8_t *>(request),
            sizeof request, 0, 18000, COSET_TEX_DOCUMENT_LIMIT_MS, &failure);
        if (!job) printf("Start error %u\n", unsigned(failure));
        check(job, "AppContainer job started");
        while (!coset_tex_wait(job, 1000)) {}
        const char *log = nullptr;
        size_t length = 0;
        int code = coset_tex_status(job, &log, &length);
        printf("Pass %d complete in %llu ms, status %d\n", i + 1,
               static_cast<unsigned long long>(GetTickCount64() - then), code);
        if (code && length) fwrite(log, 1, (std::min)(length, size_t(4096)), stdout);
        coset_tex_destroy(job);
        check(!code && fs::file_size(root / L"main.pdf") > 1000, "private PDF render");
        auto fd = coset_tex_fd(utf8(root / L"main.synctex.gz").c_str());
        check(fd >= 0, "regular compressed SyncTeX file");
        coset_tex_close(fd);
    }

    // A finite five-second job. Use TeX's own elapsed clock so the two
    // cases have identical work except for periodic, flushed output.
    auto timed = [&](bool progress, uint32_t limit, bool cancel = false) {
        std::ofstream source(root / L"main.tex");
        source << "\\documentclass{article}\n\\begin{document}\n\\pdfresettimer\n";
        for (int i = 1; i <= 5; ++i) {
            // Write more than a CRT buffer even when stdout is a pipe.
            if (progress) source << "\\typeout{Coset step " << i << " " << std::string(8192, 'x') << "}\n";
            source << "\\loop\\ifnum\\pdfelapsedtime<" << i * 65536 << " \\relax\\repeat\n";
        }
        source << "Done.\\end{document}\n";
        source.close();
        uint32_t failure = 0;
        auto job = coset_tex_start(0, utf8(root).c_str(), reinterpret_cast<const uint8_t *>(request),
            sizeof request, 0, 3000, limit, &failure);
        check(job, "finite deadline fixture started");
        if (cancel) coset_tex_cancel(job);
        check(coset_tex_wait(job, limit + 5000), "typesetter and log reader exited");
        const char *log = nullptr;
        size_t length = 0;
        const int status = coset_tex_status(job, &log, &length);
        if (!cancel) check(length != 0, "retained the last output");
        coset_tex_destroy(job);
        return status;
    };
    check(timed(false, 12000) == COSET_TEX_QUIET, "silent pass stops at the quiet limit");
    check(timed(true, 12000) == 0, "working pass can continue while making progress");
    check(timed(true, 4000) == COSET_TEX_LIMIT, "output cannot extend the absolute limit");
    check(timed(true, 12000, true) == -1, "canceling a pass is independent of its deadline");
}

int main(int argc, char **argv) {
    GUID id{};
    wchar_t result[40]{};
    if (FAILED(CoCreateGuid(&id)) || !StringFromGUID2(id, result, 40)) return 2;
    auto root = fs::temp_directory_path() / (L"Coset-check-" + std::wstring(result + 1, 36));
    check(fs::create_directory(root), "new disposable workspace");
    if (argc == 1 || !strcmp(argv[1], "platform")) {
        scratchCopy(root);
        platform(root);
    }
    if (argc == 1 || !strcmp(argv[1], "tex")) typeset(root);
    fs::remove_all(root);
    puts("PASS native checks");
}
