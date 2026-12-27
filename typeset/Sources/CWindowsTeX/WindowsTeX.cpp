// Private TeX Live adapter. It accepts a typed job from Swift and never launches
// an executable from a paper, the current folder, a shell, or PATH.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <aclapi.h>
#include <sddl.h>
#include <userenv.h>
#include <shlobj.h>
#include <io.h>
#include <fcntl.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cstring>
#include <filesystem>
#include <memory>
#include <mutex>
#include <string>
#include <vector>
#include "include/CWindowsTeX.h"

namespace {
namespace fs = std::filesystem;
using std::wstring;
struct Close {
    void operator()(HANDLE file) const { if (file != INVALID_HANDLE_VALUE && file) CloseHandle(file); }
};
using Handle = std::unique_ptr<void, Close>;
static Handle checked(HANDLE file) { return Handle(file == INVALID_HANDLE_VALUE ? nullptr : file); }

static wstring decode(const char *text, UINT page = CP_UTF8) {
    auto n = MultiByteToWideChar(page, MB_ERR_INVALID_CHARS, text, -1, nullptr, 0);
    if (n <= 1) return {};
    wstring value(n, L'\0');
    if (!MultiByteToWideChar(page, MB_ERR_INVALID_CHARS, text, -1, value.data(), n)) return {};
    value.pop_back();
    return value;
}

static wstring native(const char *path) {
    auto value = decode(path);
    std::replace(value.begin(), value.end(), L'/', L'\\');
    if (value.size() >= 4 && value[0] == L'\\' && value[2] == L':') value.erase(0, 1);
    if (value.size() < 3 || value[1] != L':' || value[2] != L'\\' || value.find(L':', 2) != wstring::npos)
        return {};
    if (value.size() > 3 && value.back() == L'\\') value.pop_back();
    return value;
}

static bool ordinary(const fs::path &path, bool directory = false) {
    auto attr = GetFileAttributesW(path.c_str());
    return attr != INVALID_FILE_ATTRIBUTES && !(attr & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE)) &&
           bool(attr & FILE_ATTRIBUTE_DIRECTORY) == directory;
}

static fs::path folders(REFKNOWNFOLDERID key) {
    PWSTR data = nullptr;
    if (FAILED(SHGetKnownFolderPath(key, 0, nullptr, &data))) return {};
    fs::path location(data);
    CoTaskMemFree(data);
    return location;
}

static fs::path discover() {
    auto valid = [](const fs::path &root) {
        return root.is_absolute() && ordinary(root, true) &&
            ordinary(root / L"bin/windows/pdflatex.exe") && ordinary(root / L"texmf-dist/web2c/texmf.cnf");
    };
    wstring exe(32768, 0);
    auto n = GetModuleFileNameW(nullptr, exe.data(), DWORD(exe.size()));
    if (n && n < exe.size()) {
        exe.resize(n);
        auto bundled = fs::path(exe).parent_path() / L"TeXLive";
        if (valid(bundled)) return bundled;
    }
    auto system = folders(FOLDERID_Windows).root_path();
    if (system.empty()) return {};
    auto local = folders(FOLDERID_LocalAppData);
    for (auto base : {system / L"texlive", local / L"Programs/texlive"}) {
        if (!base.is_absolute() || !ordinary(base, true)) continue;
        fs::path latest;
        std::error_code error;
        for (fs::directory_iterator item(base, error), end; !error && item != end; item.increment(error)) {
            auto year = item->path().filename().wstring();
            if (year.size() != 4 || year.find_first_not_of(L"0123456789") != wstring::npos) continue;
            if (valid(item->path()) && item->path() > latest) latest = item->path();
        }
        if (!latest.empty()) return latest;
    }
    return {};
}

static fs::path source() {
    static std::mutex lock;
    static fs::path current;
    std::lock_guard guard(lock);
    if (current.empty() || !ordinary(current / L"bin/windows/pdflatex.exe")) current = discover();
    return current;
}

// A document cannot change any installed file permissions. The private
// runtime contains only distribution data and the two required commands.
// Formatting and package metadata invalidate it after a TeX Live update.
static fs::path runtime(const fs::path &root) {
    auto base = folders(FOLDERID_LocalAppData);
    if (base.empty() || root.empty()) return {};
    std::uint64_t stamp = 14695981039346656037ULL;
    auto add = [&](uint64_t n) { stamp = (stamp ^ n) * 1099511628211ULL; };
    for (auto ch : root.native()) add(ch);
    for (const auto *name : {L"texmf-dist/ls-R", L"tlpkg/texlive.tlpdb", L"bin/windows/pdflatex.exe",
                             L"texmf-var/web2c/pdftex/pdflatex.fmt", L"texmf-dist/web2c/texmf.cnf"}) {
        BY_HANDLE_FILE_INFORMATION info{};
        auto h = checked(CreateFileW((root / name).c_str(), FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE |
            FILE_SHARE_DELETE, nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
        if (h && GetFileInformationByHandle(h.get(), &info)) {
            add(info.nFileIndexLow);
            add(info.nFileIndexHigh);
            add(info.ftLastWriteTime.dwHighDateTime);
            add(info.ftLastWriteTime.dwLowDateTime);
            add(info.nFileSizeLow);
        }
    }
    return base / L"Coset" / L"Typeset" / (L"TeXLive-1-" + std::to_wstring(stamp));
}

static wstring uniqueName() {
    GUID id{};
    wchar_t result[40]{};
    if (FAILED(CoCreateGuid(&id)) || !StringFromGUID2(id, result, 40)) return {};
    return wstring(result + 1, 36);
}

// Give a private writable scratch tree to exactly one package SID. Installed
// data copied into the cache must only be readable by the restricted runtime.
static bool grant(const fs::path &root, const wchar_t *sid, bool writable) {
    HANDLE raw = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &raw)) return false;
    Handle token(raw);
    DWORD size = 0;
    GetTokenInformation(token.get(), TokenUser, nullptr, 0, &size);
    std::vector<BYTE> buffer(size);
    if (!size || !GetTokenInformation(token.get(), TokenUser, buffer.data(), size, &size)) return false;
    wchar_t *owner = nullptr;
    auto user = reinterpret_cast<TOKEN_USER *>(buffer.data())->User.Sid;
    if (!ConvertSidToStringSidW(user, &owner)) return false;
    wstring sddl = wstring(L"D:P(A;OICI;FA;;;") + owner + L")(A;OICI;FA;;;SY)(A;OICI;" +
                   (writable ? L"0x1301ff" : L"FRFX") + L";;;" + sid + L")";
    LocalFree(owner);
    if (writable) sddl += L"S:(ML;OICI;NW;;;LW)";
    PSECURITY_DESCRIPTOR sd = nullptr;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.c_str(), SDDL_REVISION_1, &sd, nullptr))
        return false;
    BOOL present, fallback;
    PACL dacl = nullptr, label = nullptr;
    bool ok = GetSecurityDescriptorDacl(sd, &present, &dacl, &fallback) && present && dacl &&
        (!writable || (GetSecurityDescriptorSacl(sd, &present, &label, &fallback) && present && label));
    SECURITY_INFORMATION options = DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION;
    if (writable) options |= LABEL_SECURITY_INFORMATION;
    if (ok) {
        auto access = WRITE_DAC | READ_CONTROL | FILE_READ_ATTRIBUTES | (writable ? WRITE_OWNER : DWORD(0));
        auto h = checked(CreateFileW(root.c_str(), access, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
            OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
        BY_HANDLE_FILE_INFORMATION info{};
        ok = h && GetFileInformationByHandle(h.get(), &info) &&
            (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) &&
            !(info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) &&
            SetSecurityInfo(h.get(), SE_FILE_OBJECT, options, nullptr, nullptr, dacl, label) == ERROR_SUCCESS;
    }
    LocalFree(sd);
    return ok;
}

static bool runtimeFile(const fs::path &rel) {
    auto part = rel.begin();
    if (part == rel.end()) return false;
    auto first = *part++;
    if (first == L"bin") {
        if (part == rel.end()) return true;
        if (*part++ != L"windows") return false;
        if (part == rel.end()) return true;
        auto name = *part++;
        return part == rel.end() && (name == L"pdflatex.exe" || name == L"pdftex.exe" ||
            name == L"bibtex.exe" || !_wcsicmp(name.extension().c_str(), L".dll"));
    }
    if (first != L"texmf-dist" && first != L"texmf-var" && first != L"texmf-config") return false;
    if (part == rel.end()) return true;
    return *part == L"tex" || *part == L"fonts" || *part == L"bibtex" || *part == L"web2c" ||
           *part == L"pdftex" || *part == L"dvips" || *part == L"ls-R";
}

static std::atomic<int> preparing{-1};
static std::atomic<bool> shuttingDown{false};

enum class CopyKind { Runtime, Scratch };

// Create independent files under the new directory's permissions. In
// particular, no link or per-job AppContainer ACL follows a preview copy.
static bool copyTree(const fs::path &base, const fs::path &stage, CopyKind kind) {
    const bool runtime = kind == CopyKind::Runtime;
    std::array<uint8_t, 65536> data;
    std::error_code ec;
    for (fs::recursive_directory_iterator item(base, ec), end; !ec && item != end; item.increment(ec)) {
        if (shuttingDown.load(std::memory_order_relaxed)) return false;
        auto relative = item->path().lexically_relative(base);
        auto flags = GetFileAttributesW(item->path().c_str());
        if (flags == INVALID_FILE_ATTRIBUTES) return false;
        if ((runtime && !runtimeFile(relative)) || flags & (FILE_ATTRIBUTE_DEVICE | FILE_ATTRIBUTE_REPARSE_POINT)) {
            if (!runtime) return false;
            item.disable_recursion_pending();
            continue;
        }
        auto dest = stage / relative;
        if (flags & FILE_ATTRIBUTE_DIRECTORY) {
            if (!CreateDirectoryW(dest.c_str(), nullptr)) return false;
        } else {
            auto from = checked(CreateFileW(item->path().c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
                OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_SEQUENTIAL_SCAN, nullptr));
            BY_HANDLE_FILE_INFORMATION info{};
            if (!from || !GetFileInformationByHandle(from.get(), &info) ||
                info.dwFileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE | FILE_ATTRIBUTE_DIRECTORY) ||
                (!runtime && info.nNumberOfLinks != 1)) return false;
            auto to = checked(CreateFileW(dest.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr));
            if (!to) return false;
            DWORD count = 0, sent = 0;
            do {
                if (!ReadFile(from.get(), data.data(), DWORD(data.size()), &count, nullptr) ||
                    (count && (!WriteFile(to.get(), data.data(), count, &sent, nullptr) || sent != count))) return false;
            } while (count != 0);
            if (runtime) preparing.fetch_add(1, std::memory_order_relaxed);
            else if (!SetFileTime(to.get(), nullptr, nullptr, &info.ftLastWriteTime)) return false;
        }
    }
    return !ec;
}

static bool copyRuntime(const fs::path &base, const fs::path &stage) {
    struct Progress {
        Progress() { preparing.store(0); }
        ~Progress() { preparing.store(-1); }
    } progress;
    return copyTree(base, stage, CopyKind::Runtime) && ordinary(stage / L"bin/windows/pdflatex.exe") &&
        ordinary(stage / L"texmf-dist/web2c/texmf.cnf");
}

static fs::path prepared(const fs::path &base) {
    static std::mutex lock;
    std::lock_guard guard(lock);
    if (base.empty() || shuttingDown.load()) return {};
    auto destination = runtime(base);
    if (destination.empty()) return {};
    auto good = [&]() {
        return ordinary(destination, true) && ordinary(destination / L"bin/windows/pdflatex.exe") &&
               ordinary(destination / L"texmf-dist/web2c/texmf.cnf");
    };
    if (good()) return destination;
    auto parent = destination.parent_path();
    std::error_code ec;
    fs::create_directories(parent, ec);
    if (ec || !ordinary(parent, true) || !ordinary(parent.parent_path(), true)) return {};
    auto unique = uniqueName();
    if (unique.empty()) return {};
    auto stage = parent / (L"Preparing-" + unique);
    if (!CreateDirectoryW(stage.c_str(), nullptr)) return {};
    if (grant(stage, L"S-1-15-2-1", false) && copyRuntime(base, stage) && runtime(base) == destination &&
        MoveFileExW(stage.c_str(), destination.c_str(), MOVEFILE_WRITE_THROUGH)) return destination;
    // May have lost a race with a second instance preparing the same runtime.
    fs::remove_all(stage, ec);
    return good() ? destination : fs::path{};
}

static fs::path scratch(const char *input, bool create = false) {
    fs::path root(native(input));
    if (root.empty() || !root.is_absolute() || (!create && !ordinary(root, true))) return {};
    auto name = root.filename().native();
    if (name.size() <= 43 || !name.starts_with(L"Coset-") || name[name.size() - 37] != L'-') return {};
    auto suffix = name.substr(name.size() - 36);
    if (suffix.find_first_not_of(L"0123456789abcdefABCDEF-") != wstring::npos) return {};
    wstring temp(32768, 0);
    auto n = GetTempPathW(DWORD(temp.size()), temp.data());
    if (!n || n >= temp.size()) return {};
    temp.resize(n);
    std::error_code ec;
    if (!fs::equivalent(root.parent_path(), fs::path(temp), ec) || ec) return {};
    if (create && !CreateDirectoryW(root.c_str(), nullptr)) return {};
    return root;
}

static wstring quote(const wstring &raw) {
    wstring result = L"\"";
    size_t slash = 0;
    for (auto ch : raw) {
        if (ch == L'\\') { ++slash; continue; }
        result.append(ch == L'"' ? 2 * slash + 1 : slash, L'\\');
        slash = 0;
        result += ch;
    }
    result.append(slash * 2, L'\\');
    result += L'"';
    return result;
}

static wstring environment(const fs::path &data, const fs::path &work, bool fast) {
    auto root = data.generic_wstring(), folder = work.generic_wstring();
    auto windows = folders(FOLDERID_Windows).wstring();
    // CreateProcessW needs LOCALAPPDATA to resolve the AppContainer profile
    // even when we provide a minimal environment. This grants no file access.
    auto local = folders(FOLDERID_LocalAppData).wstring();
    if (windows.empty() || local.empty() || folder.find(L';') != wstring::npos || root.find(L';') != wstring::npos) return {};
    std::vector<wstring> vars{
        L"LOCALAPPDATA=" + local,
        L"SystemRoot=" + windows, L"WINDIR=" + windows, L"TEMP=" + work.wstring(), L"TMP=" + work.wstring(),
        L"HOME=" + folder, L"USERPROFILE=" + work.wstring(), L"PATH=" + (data / L"bin/windows").wstring() +
        L";" + windows + L"\\System32", L"TEXMFCNF=" + root + L"/texmf-dist/web2c",
        L"TEXMFROOT=" + root, L"TEXMFHOME=" + folder + L"/Private", L"TEXMFCONFIG=" + folder + L"/Private",
        L"TEXMFVAR=" + folder + L"/Private", L"TEXMFOUTPUT=" + folder, L"TEXMFLOCAL=" + root + L"/texmf-local",
        L"openin_any=p", L"openout_any=p", L"shell_escape=f", L"MKTEXPK=0", L"MKTEXMF=0",
        L"MKTEXTFM=0", L"MKTEXTEX=0", L"MKTEXFMT=0", L"max_print_line=1000", L"LANG=C"
    };
    if (fast) {
        for (auto *key : {L"TEXINPUTS", L"TEXFORMATS", L"TEXFONTMAPS", L"TFMFONTS", L"ENCFONTS",
                          L"T1FONTS", L"VFFONTS", L"TEXPSHEADERS", L"TEXPOOL", L"TEXCONFIG"})
            vars.push_back(wstring(key) + L"=.;CosetLookups");
        vars.emplace_back(L"TEXMFDBS=CosetLookups");
    }
    std::sort(vars.begin(), vars.end(), [](const auto &a, const auto &b) { return _wcsicmp(a.c_str(), b.c_str()) < 0; });
    wstring block;
    for (const auto &variable : vars) {
        block += variable;
        block += L'\0';
    }
    block += L'\0';
    return block;
}

struct Attributes {
    std::vector<BYTE> storage;
    LPPROC_THREAD_ATTRIBUTE_LIST list{};
    explicit Attributes(DWORD count) {
        SIZE_T size = 0;
        InitializeProcThreadAttributeList(nullptr, count, 0, &size);
        if (!size) return;
        storage.resize(size);
        auto p = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(storage.data());
        if (InitializeProcThreadAttributeList(p, count, 0, &size)) list = p;
    }
    ~Attributes() { if (list) DeleteProcThreadAttributeList(list); }
    template<typename T> bool add(DWORD_PTR key, T &value) {
        return list && UpdateProcThreadAttribute(list, 0, key, &value, sizeof(value), nullptr, nullptr);
    }
};

// The Windows build of Kpathsea enumerates every parent of argv[0]
// (including C:\Users). The AppContainer must not list those folders.
// Give the read-only runtime a temporary per-session name with no drive
// letter. Keep the executable path passed to CreateProcessW absolute.
struct RuntimeName {
    wstring name, target;

    wstring command(const fs::path &data, const fs::path &app, const wstring &unique) {
        target = data.wstring();
        name = L"CosetTeX-" + unique;
        if (!DefineDosDeviceW(DDD_NO_BROADCAST_SYSTEM, name.c_str(), target.c_str())) {
            name.clear();
            return {};
        }
        return L"\\\\.\\" + name + L"\\bin\\windows\\" + app.filename().wstring();
    }
    ~RuntimeName() {
        if (!name.empty()) DefineDosDeviceW(DDD_NO_BROADCAST_SYSTEM | DDD_REMOVE_DEFINITION |
            DDD_EXACT_MATCH_ON_REMOVE, name.c_str(), target.c_str());
    }
};

// A pass that is still shipping pages can take longer than one quiet
// interval. Log traffic must never let a job run indefinitely.
struct Deadline {
    DWORD quiet, limit;

    constexpr int expired(ULONGLONG elapsed, ULONGLONG silent) const {
        if (elapsed >= limit) return COSET_TEX_LIMIT;
        if (silent >= quiet) return COSET_TEX_QUIET;
        return 0;
    }
};

struct Job {
    Handle process, group, reader, supervisor;
    Handle resume, suffix;
    bool parked{};
    std::atomic<ULONGLONG> resumedAt{};
    RuntimeName alias;
    wstring profile;
    PSID sid{};
    Deadline deadline{};
    std::string log;
    int status{-1};

    ~Job() {
        cancel();
        supervisor.reset();
        reader.reset();
        process.reset();
        group.reset();
        if (sid) {
            FreeSid(sid);
            DeleteAppContainerProfile(profile.c_str());
        }
    }

    void cancel() {
        if (process && WaitForSingleObject(process.get(), 0) != WAIT_OBJECT_0) {
            TerminateProcess(process.get(), ERROR_CANCELLED);
            if (group) TerminateJobObject(group.get(), ERROR_CANCELLED);
            WaitForSingleObject(process.get(), INFINITE);
        }
        if (supervisor) WaitForSingleObject(supervisor.get(), INFINITE);
    }

    static DWORD WINAPI run(void *context) {
        auto &job = *static_cast<Job *>(context);
        const auto start = GetTickCount64();
        auto lastOutput = start;
        constexpr size_t limit = 2'000'000;
        std::array<char, 32768> block;
        for (;;) {
            DWORD available = 0, count = 0;
            if (PeekNamedPipe(job.reader.get(), nullptr, 0, nullptr, &available, nullptr) && available) {
                if (ReadFile(job.reader.get(), block.data(), std::min<DWORD>(available, DWORD(block.size())),
                             &count, nullptr) && count && job.log.size() < limit) {
                    lastOutput = GetTickCount64();
                    job.log.append(block.data(), std::min<size_t>(count, limit - job.log.size()));
                }
            } else if (WaitForSingleObject(job.process.get(), 10) == WAIT_OBJECT_0) {
                if (PeekNamedPipe(job.reader.get(), nullptr, 0, nullptr, &available, nullptr) && available) continue;
                DWORD code = 0;
                if (GetExitCodeProcess(job.process.get(), &code) && code < 256) job.status = int(code);
                break;
            }
            const auto sent = job.resumedAt.load(std::memory_order_relaxed);
            const auto now = GetTickCount64();
            // Until the editor sends the suffix, the child may be waiting
            // on its pipe. Keep a wall limit AND the job's CPU limit. The
            // quiet clock for the suffix starts when it is actually sent.
            const auto begun = sent ? sent : start;
            const int expired = job.parked && !sent
                ? (now - start >= job.deadline.limit + 60000 ? COSET_TEX_LIMIT : 0)
                : job.deadline.expired(now - begun, now - std::max(lastOutput, begun));
            if (expired && WaitForSingleObject(job.process.get(), 0) != WAIT_OBJECT_0) {
                job.status = expired;
                TerminateJobObject(job.group.get(), ERROR_TIMEOUT);
                WaitForSingleObject(job.process.get(), INFINITE);
                break;
            }
        }
        return 0;
    }

    bool launch(const fs::path &data, const fs::path &work, bool bibtex, wstring arguments,
                bool fast, DWORD quiet, DWORD limit, uint32_t &failure) {
        const auto app = data / (bibtex ? L"bin/windows/bibtex.exe" : L"bin/windows/pdflatex.exe");
        auto env = environment(data, work, fast);
        auto unique = uniqueName();
        if (!ordinary(app) || env.empty() || unique.empty()) { failure = ERROR_PATH_NOT_FOUND; return false; }
        profile = L"Coset.Typeset." + unique;
        const auto result = CreateAppContainerProfile(profile.c_str(), L"Coset", L"Coset typesetting",
                                                      nullptr, 0, &sid);
        if (FAILED(result)) { failure = HRESULT_CODE(result); return false; }
        wchar_t *id = nullptr;
        if (!ConvertSidToStringSidW(sid, &id)) return false;
        const bool accessible = grant(work, id, true);
        LocalFree(id);
        if (!accessible) { failure = ERROR_ACCESS_DENIED; return false; }
        deadline.limit = std::clamp<DWORD>(limit, 1000, 120000);
        deadline.quiet = std::clamp<DWORD>(quiet, 1000, deadline.limit);

        group = checked(CreateJobObjectW(nullptr, nullptr));
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE |
            JOB_OBJECT_LIMIT_ACTIVE_PROCESS | JOB_OBJECT_LIMIT_PROCESS_MEMORY | JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION;
        limits.BasicLimitInformation.ActiveProcessLimit = 1;
        limits.ProcessMemoryLimit = 2ULL * 1024 * 1024 * 1024;
        if (parked) {
            // A parked process can spend one minute asleep waiting for
            // the next edit. Do not extend its CPU allowance while idle.
            limits.BasicLimitInformation.LimitFlags |= JOB_OBJECT_LIMIT_PROCESS_TIME;
            limits.BasicLimitInformation.PerProcessUserTimeLimit.QuadPart = LONGLONG(deadline.limit) * 10000;
        }
        if (!group || !SetInformationJobObject(group.get(), JobObjectExtendedLimitInformation, &limits, sizeof limits))
            return false;

        SECURITY_ATTRIBUTES inherit{sizeof(SECURITY_ATTRIBUTES), nullptr, TRUE};
        HANDLE readEnd = nullptr, writeEnd = nullptr;
        if (!CreatePipe(&readEnd, &writeEnd, &inherit, 65536)) return false;
        reader.reset(readEnd);
        Handle writer(writeEnd);
        Handle input;
        if (parked) {
            // The child can write to its scratch folder. Reserve the exact
            // output handle before it starts and never reopen a child path.
            suffix = checked(CreateFileW((work / L"CosetPageTail.tex").c_str(), GENERIC_WRITE, 0,
                                         nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr));
            if (!suffix || !CreatePipe(&readEnd, &writeEnd, &inherit, 4096)) return false;
            input.reset(readEnd);
            resume.reset(writeEnd);
            if (!SetHandleInformation(resume.get(), HANDLE_FLAG_INHERIT, 0)) return false;
        } else {
            input = checked(CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, &inherit,
                                        OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr));
        }
        if (!input || !SetHandleInformation(reader.get(), HANDLE_FLAG_INHERIT, 0)) return false;
        HANDLE handles[] = {input.get(), writer.get()};
        SECURITY_CAPABILITIES capabilities{};
        capabilities.AppContainerSid = sid;
        DWORD64 mitigation = PROCESS_CREATION_MITIGATION_POLICY_IMAGE_LOAD_PREFER_SYSTEM32_ALWAYS_ON |
                             PROCESS_CREATION_MITIGATION_POLICY_IMAGE_LOAD_NO_REMOTE_ALWAYS_ON;
        Attributes attrs(3);
        if (!attrs.add(PROC_THREAD_ATTRIBUTE_HANDLE_LIST, handles) ||
            !attrs.add(PROC_THREAD_ATTRIBUTE_SECURITY_CAPABILITIES, capabilities) ||
            !attrs.add(PROC_THREAD_ATTRIBUTE_MITIGATION_POLICY, mitigation)) return false;

        STARTUPINFOEXW launch{};
        launch.StartupInfo.cb = sizeof(launch);
        launch.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        launch.StartupInfo.hStdInput = input.get();
        launch.StartupInfo.hStdOutput = launch.StartupInfo.hStdError = writer.get();
        launch.lpAttributeList = attrs.list;
        PROCESS_INFORMATION child{};
        auto executable = alias.command(data, app, unique);
        std::error_code ec;
        if (executable.empty() || !fs::equivalent(executable, app, ec) || ec) {
            failure = ERROR_FILE_NOT_FOUND;
            return false;
        }
        auto command = quote(executable) + arguments;
        DWORD flags = EXTENDED_STARTUPINFO_PRESENT | CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT | CREATE_NO_WINDOW;
        if (!CreateProcessW(executable.c_str(), command.data(), nullptr, nullptr, TRUE, flags,
                            env.data(), work.c_str(), &launch.StartupInfo, &child)) {
            failure = GetLastError();
            return false;
        }
        process.reset(child.hProcess);
        Handle thread(child.hThread);
        HANDLE token = nullptr;
        if (!AssignProcessToJobObject(group.get(), process.get()) ||
            !OpenProcessToken(process.get(), TOKEN_QUERY, &token)) return false;
        Handle identity(token);
        DWORD isolated = 0, size = 0;
        if (!GetTokenInformation(identity.get(), TokenIsAppContainer, &isolated, sizeof(isolated), &size) || !isolated) {
            failure = ERROR_ACCESS_DENIED;
            return false;
        }
        supervisor.reset(CreateThread(nullptr, 0, &Job::run, this, 0, nullptr));
        return supervisor && ResumeThread(thread.get()) != DWORD(-1);
    }
};
} // namespace

static char *utf8(const wstring &root) {
    auto n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, root.c_str(), -1, nullptr, 0, nullptr, nullptr);
    if (n <= 1) return nullptr;
    auto *result = static_cast<char *>(malloc(n));
    if (result && !WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, root.c_str(), -1, result, n, nullptr, nullptr)) {
        free(result);
        return nullptr;
    }
    return result;
}
char *coset_tex_root() { return utf8(source().generic_wstring()); }
char *coset_tex_cache() { return utf8(runtime(source()).generic_wstring()); }

int coset_tex_copy_scratch(const char *sourcePath, const char *destinationPath) {
    auto from = scratch(sourcePath);
    if (from.empty()) return 0;
    auto to = scratch(destinationPath, true);
    if (to.empty()) return 0;
    if (copyTree(from, to, CopyKind::Scratch)) return 1;
    std::error_code ec;
    fs::remove_all(to, ec);
    return 0;
}

char *coset_tex_synctex_name(const char *name, int projectName) {
    if (GetACP() == CP_UTF8) return nullptr;
    if (!projectName) return utf8(decode(name, CP_ACP));
    // Match pdfTeX's best-fit conversions, including substitutions such as
    // Greek alpha -> Latin a. The caller rejects ambiguous matches.
    const auto text = decode(name);
    if (text.empty()) return nullptr;
    auto n = WideCharToMultiByte(CP_ACP, 0, text.c_str(), -1, nullptr, 0, nullptr, nullptr);
    if (n <= 1) return nullptr;
    std::string bytes(n, '\0');
    if (!WideCharToMultiByte(CP_ACP, 0, text.c_str(), -1, bytes.data(), n, nullptr, nullptr)) return nullptr;
    return utf8(decode(bytes.c_str(), CP_ACP));
}
void coset_tex_free(char *path) { free(path); }
int coset_tex_preparation() { return preparing.load(std::memory_order_relaxed); }
void coset_tex_shutdown() { shuttingDown.store(true); }

int coset_tex_on_battery() {
    SYSTEM_POWER_STATUS power{};
    return GetSystemPowerStatus(&power) && power.SystemStatusFlag == 1;
}

int coset_tex_fd(const char *path) {
    auto name = native(path);
    if (name.empty()) return -1;
    auto h = checked(CreateFileW(name.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
        OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
    BY_HANDLE_FILE_INFORMATION info{};
    if (!h || GetFileType(h.get()) != FILE_TYPE_DISK || !GetFileInformationByHandle(h.get(), &info) ||
        (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE)) ||
        info.nNumberOfLinks != 1) return -1;
    int fd = _open_osfhandle(reinterpret_cast<intptr_t>(h.get()), _O_RDONLY | _O_BINARY | _O_NOINHERIT);
    if (fd >= 0) h.release();
    return fd;
}
void coset_tex_close(int fd) { if (fd >= 0) _close(fd); }

void *coset_tex_start(int bibtex, const char *path, const uint8_t *request, size_t count,
                      int preview, uint32_t quiet, uint32_t limit, uint32_t *failure) {
    *failure = ERROR_INVALID_PARAMETER;
    if (!count || count > 32760 || request[count-1] != 0) return nullptr;
    auto folder = scratch(path);
    if (folder.empty()) { *failure = ERROR_DIRECTORY; return nullptr; }
    wstring arguments;
    while (count) {
        auto word = reinterpret_cast<const char *>(request);
        auto n = strlen(word) + 1;
        auto decoded = decode(word);
        if (decoded.empty() || decoded.find_first_of(L"\r\n\"") != wstring::npos) return nullptr;
        arguments += L" " + quote(decoded);
        request += n;
        count -= n;
    }
    auto data = prepared(source());
    if (data.empty()) { *failure = ERROR_PATH_NOT_FOUND; return nullptr; }
    auto job = std::make_unique<Job>();
    job->parked = preview == 2 && !bibtex;
    *failure = 0;
    if (!job->launch(data, folder, bibtex != 0, arguments, preview != 0, quiet, limit, *failure)) {
        if (!*failure) *failure = GetLastError();
        return nullptr;
    }
    return job.release();
}

int coset_tex_finish_page(void *job, const uint8_t *data, size_t count) {
    auto task = static_cast<Job *>(job);
    if (!task->suffix || !task->resume || !count || count > MAXDWORD) return 0;
    auto resume = std::move(task->resume);
    auto suffix = std::move(task->suffix);
    DWORD written = 0;
    if (!WriteFile(suffix.get(), data, DWORD(count), &written, nullptr) || written != count) return 0;
    suffix.reset();
    task->resumedAt.store(GetTickCount64(), std::memory_order_relaxed);
    return WriteFile(resume.get(), "\r\n", 2, &written, nullptr) && written == 2;
}

int coset_tex_wait(void *job, uint32_t milliseconds) {
    return WaitForSingleObject(static_cast<Job *>(job)->supervisor.get(), milliseconds) == WAIT_TIMEOUT ? 0 : 1;
}

int coset_tex_status(void *job, const char **log, size_t *count) {
    auto task = static_cast<Job *>(job);
    if (WaitForSingleObject(task->supervisor.get(), 0) != WAIT_OBJECT_0) return -1;
    *log = task->log.data();
    *count = task->log.size();
    return task->status;
}

void coset_tex_cancel(void *job) { static_cast<Job *>(job)->cancel(); }
void coset_tex_destroy(void *job) { delete static_cast<Job *>(job); }
