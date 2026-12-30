// Win32 adapters for the shared desktop feature library.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <wincrypt.h>
#include <dpapi.h>
#include <shlobj.h>
#include <sddl.h>
#include <aclapi.h>
#include <spellcheck.h>
#include <algorithm>
#include <cstring>
#include <memory>
#include <string>
#include <vector>
#include "include/CosetPlatform.h"

namespace {
using std::wstring;
struct Close {
    void operator()(HANDLE h) const { if (h && h != INVALID_HANDLE_VALUE) CloseHandle(h); }
};
using Handle = std::unique_ptr<void, Close>;
static Handle checked(HANDLE h) { return Handle(h == INVALID_HANDLE_VALUE ? nullptr : h); }

static wstring decode(const char *text) {
    if (!text || !*text) return {};
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, -1, nullptr, 0);
    if (n <= 1) return {};
    wstring value(n, L'\0');
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, -1, value.data(), n)) return {};
    value.pop_back();
    return value;
}

static char *encode(const wstring &value) {
    if (value.empty()) return nullptr;
    int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, value.c_str(), -1, nullptr, 0, nullptr, nullptr);
    if (!n) return nullptr;
    char *result = static_cast<char *>(malloc(n));
    if (result && !WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, value.c_str(), -1, result, n, nullptr, nullptr)) {
        free(result);
        return nullptr;
    }
    return result;
}

static bool component(const wstring &part) {
    if (part.empty() || part.back() == L'.' || part.back() == L' ' ||
        part.find_first_of(L"\\/:*?\"<>|") != wstring::npos) return false;
    auto stem = part.substr(0, part.find(L'.'));
    while (!stem.empty() && stem.back() == L' ') stem.pop_back();
    for (auto &ch : stem) if (ch >= L'a' && ch <= L'z') ch -= L'a' - L'A';
    if (stem == L"NUL" || stem == L"CON" || stem == L"AUX" || stem == L"PRN" ||
        stem == L"CONIN$" || stem == L"CONOUT$") return false;
    if (stem.size() == 4 && (stem.starts_with(L"COM") || stem.starts_with(L"LPT")) &&
        wcschr(L"0123456789\u00B9\u00B2\u00B3", stem.back())) return false;
    return true;
}

static wstring local(wstring name) {
    std::replace(name.begin(), name.end(), L'/', L'\\');
    if (name.size() >= 4 && name[0] == L'\\' && name[2] == L':') name.erase(0, 1);
    if (name.size() < 3 || name[1] != L':' || name[2] != L'\\' ||
        !((name[0] >= L'A' && name[0] <= L'Z') || (name[0] >= L'a' && name[0] <= L'z'))) return {};
    if (name.size() > 3 && name.back() == L'\\') name.pop_back();
    for (size_t i = 3; i < name.size();) {
        auto end = name.find(L'\\', i);
        if (!component(name.substr(i, end - i))) return {};
        if (end == wstring::npos) break;
        i = end + 1;
    }
    return name;
}

static wstring known(REFKNOWNFOLDERID id) {
    PWSTR data = nullptr;
    if (FAILED(SHGetKnownFolderPath(id, 0, nullptr, &data))) return {};
    auto path = local(data);
    CoTaskMemFree(data);
    return path;
}

static wstring executable() {
    wstring name(32768, L'\0');
    auto count = GetModuleFileNameW(nullptr, name.data(), DWORD(name.size()));
    if (count == 0 || count == name.size()) return {};
    name.resize(count);
    return local(name);
}

static wstring support() {
#ifdef COSET_NATIVE_CHECKS
    // A native check binary never opens the signed-in user's vault.
    wchar_t isolated[32768]{};
    auto n = GetEnvironmentVariableW(L"COSET_NATIVE_HOME", isolated, 32768);
    return n && n < 32768 ? local(isolated) : wstring{};
#else
    auto root = known(FOLDERID_LocalAppData);
    return root.empty() ? root : root + L"\\Coset";
#endif
}

static wstring git() {
    auto binary = executable();
    auto programs = known(FOLDERID_ProgramFiles);
    auto user = known(FOLDERID_LocalAppData);
    for (auto base : {binary.substr(0, binary.rfind(L'\\')), programs,
                      user.empty() ? wstring() : user + L"\\Programs"}) {
        if (base.empty()) continue;
        auto file = base + L"\\Git\\cmd\\git.exe";
        auto flags = GetFileAttributesW(file.c_str());
        if (flags != INVALID_FILE_ATTRIBUTES && !(flags & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)))
            return file;
    }
    return {};
}

static uint64_t indexOf(const BY_HANDLE_FILE_INFORMATION &info) {
    return (uint64_t(info.nFileIndexHigh) << 32) | info.nFileIndexLow;
}

static bool plain(HANDLE file, bool dir, BY_HANDLE_FILE_INFORMATION &info) {
    return file && GetFileType(file) == FILE_TYPE_DISK && GetFileInformationByHandle(file, &info) &&
           !(info.dwFileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE)) &&
           bool(info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == dir;
}

static Handle directory(const wstring &path, DWORD access = FILE_READ_ATTRIBUTES) {
    return checked(CreateFileW(path.c_str(), access, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING,
                               FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
}

// Keep ancestors open without FILE_SHARE_DELETE through exclusive creation.
// An existing junction or a substituted alias cannot bypass the project list.
static int pin(const wstring &path, std::vector<Handle> &held, const uint64_t *ids = nullptr, size_t count = 0) {
    if (path.size() < 3 || (count && !ids) || count > 100000) return -1;
    auto volume = path.substr(0, 3);
    auto type = GetDriveTypeW(volume.c_str());
    if (type != DRIVE_FIXED && type != DRIVE_REMOVABLE && type != DRIVE_RAMDISK) return -1;
    for (size_t end = 3; held.size() < 512;) {
        auto folder = directory(path.substr(0, end));
        BY_HANDLE_FILE_INFORMATION info{};
        if (!plain(folder.get(), true, info)) return -1;
        for (size_t i = 0; i < count; ++i) {
            if (info.dwVolumeSerialNumber == ids[2*i] && indexOf(info) == ids[2*i+1]) return 2;
        }
        held.emplace_back(std::move(folder));
        if (end == path.size()) return 0;
        end = std::min(path.find(L'\\', end + 1), path.size());
    }
    return -1;
}

// Match the folder service's owner-only policy for Recovered. Do not
// inherit permissions from the project or grant access to another account.
struct PrivateSecurity {
    SECURITY_ATTRIBUTES security{sizeof(SECURITY_ATTRIBUTES), nullptr, FALSE};
    PrivateSecurity() {
        HANDLE raw = nullptr;
        if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &raw)) return;
        Handle token(raw);
        DWORD size = 0;
        GetTokenInformation(token.get(), TokenUser, nullptr, 0, &size);
        std::vector<BYTE> buffer(size);
        if (!size || !GetTokenInformation(token.get(), TokenUser, buffer.data(), size, &size)) return;
        PSID sid = reinterpret_cast<TOKEN_USER *>(buffer.data())->User.Sid;
        wchar_t *id = nullptr;
        if (!ConvertSidToStringSidW(sid, &id)) return;
        wstring sddl = wstring(L"O:") + id + L"D:P(A;OICI;FA;;;" + id + L")";
        LocalFree(id);
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl.c_str(), SDDL_REVISION_1, &security.lpSecurityDescriptor, nullptr);
    }
    ~PrivateSecurity() { LocalFree(security.lpSecurityDescriptor); }
    bool valid() const { return security.lpSecurityDescriptor != nullptr; }
};

static int saveExclusive(const wstring &path, const uint8_t *bytes, size_t count) {
    if ((count && !bytes) || count > 0x7fffffff) return -1;
    PrivateSecurity security;
    if (!security.valid()) return -1;
    auto file = checked(CreateFileW(path.c_str(), GENERIC_READ | GENERIC_WRITE | DELETE, 0,
        &security.security, CREATE_NEW, FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
    if (!file) return GetLastError() == ERROR_FILE_EXISTS || GetLastError() == ERROR_ALREADY_EXISTS ? 1 : -1;
    DWORD written = 0;
    bool ok = (!count || (WriteFile(file.get(), bytes, DWORD(count), &written, nullptr) && written == count)) &&
        FlushFileBuffers(file.get()) && SetFilePointerEx(file.get(), {}, nullptr, FILE_BEGIN);
    uint8_t block[16384];
    for (size_t offset = 0; ok && offset < count;) {
        const auto want = std::min(count - offset, sizeof(block));
        DWORD n = 0;
        ok = ReadFile(file.get(), block, DWORD(want), &n, nullptr) && n == want &&
             !memcmp(block, bytes + offset, want);
        offset += want;
    }
    SecureZeroMemory(block, sizeof(block));
    if (!ok) {
        FILE_DISPOSITION_INFO remove{TRUE};
        SetFileInformationByHandle(file.get(), FileDispositionInfo, &remove, sizeof remove);
    }
    return ok ? 0 : -1;
}

static int readBounded(const wstring &path, uint8_t *bytes, size_t capacity) {
    if (path.empty()) return -1;
    auto file = checked(CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
        OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
    if (!file) return GetLastError() == ERROR_FILE_NOT_FOUND ? -2 : -1;
    BY_HANDLE_FILE_INFORMATION info{};
    if (!plain(file.get(), false, info) || info.nFileSizeHigh || info.nFileSizeLow > capacity ||
        !info.nFileSizeLow || info.nFileSizeLow > INT_MAX) return -1;
    DWORD count = 0;
    if (!ReadFile(file.get(), bytes, info.nFileSizeLow, &count, nullptr) || count != info.nFileSizeLow) return -1;
    return int(count);
}

static bool ensurePrivate(const wstring &folder, std::vector<Handle> &chain) {
    PrivateSecurity security;
    if (!security.valid() || folder.empty()) return false;
    auto parent = folder.substr(0, folder.rfind(L'\\'));
    if (pin(parent, chain)) return false;
    if (!CreateDirectoryW(folder.c_str(), &security.security) && GetLastError() != ERROR_ALREADY_EXISTS) return false;
    auto handle = directory(folder, FILE_READ_ATTRIBUTES | READ_CONTROL | WRITE_DAC);
    BY_HANDLE_FILE_INFORMATION info{};
    if (!plain(handle.get(), true, info)) return false;
    PSID expected = nullptr, actual = nullptr;
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    BOOL isDefault = FALSE;
    if (!GetSecurityDescriptorOwner(security.security.lpSecurityDescriptor, &expected, &isDefault) ||
        GetSecurityInfo(handle.get(), SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION,
                        &actual, nullptr, nullptr, nullptr, &descriptor) != ERROR_SUCCESS) return false;
    bool own = actual && expected && EqualSid(actual, expected);
    LocalFree(descriptor);
    if (!own || !SetKernelObjectSecurity(handle.get(), DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                                          security.security.lpSecurityDescriptor)) return false;
    chain.emplace_back(std::move(handle));
    return true;
}
} // namespace

char *coset_windows_path(int kind) {
    switch (kind) {
        case 0: return encode(executable());
        case 1: return encode(support());
        case 2: return encode(git());
        default: return nullptr;
    }
}

void coset_string_free(char *text) { free(text); }

int coset_directory_identity(const char *path, uint64_t *volume, uint64_t *index, uint64_t *created) {
    auto root = local(decode(path));
    if (root.empty()) return -1;
    auto folder = directory(root);
    BY_HANDLE_FILE_INFORMATION info{};
    if (!plain(folder.get(), true, info)) return -1;
    *volume = info.dwVolumeSerialNumber;
    *index = indexOf(info);
    *created = (uint64_t(info.ftCreationTime.dwHighDateTime) << 32) | info.ftCreationTime.dwLowDateTime;
    return *index ? 0 : -1;
}

int coset_place_new(const char *source, const char *destination) {
    auto src = local(decode(source));
    auto dest = local(decode(destination));
    if (src.empty() || dest.empty()) return -1;
    return MoveFileExW(src.c_str(), dest.c_str(), MOVEFILE_WRITE_THROUGH) ? 0 : -1;
}

int coset_recovery_write(const char *path, const uint64_t *excluded, size_t count,
                         const uint8_t *bytes, size_t size) {
    const auto target = local(decode(path));
    if (target.empty() || target.size() <= 9 || _wcsicmp(target.c_str() + target.size() - 6, L".corec"))
        return -1;
    std::vector<Handle> directories;
    auto status = pin(target.substr(0, std::max<size_t>(3, target.rfind(L'\\'))), directories, excluded, count);
    if (status) return status;
    if (size == 0) {
        if (GetFileAttributesW(target.c_str()) != INVALID_FILE_ATTRIBUTES) return 1;
        return GetLastError() == ERROR_FILE_NOT_FOUND ? 0 : -1;
    }
    return saveExclusive(target, bytes, size);
}

int coset_recovery_read(const char *path, uint8_t *bytes, size_t capacity) {
    return readBounded(local(decode(path)), bytes, capacity);
}

int coset_recovered_copy(const char *root, const char *name, const uint8_t *bytes, size_t count) {
    auto parent = local(decode(root));
    auto base = parent + L"\\Recovered";
    std::vector<Handle> locked;
    if (parent.empty() || !ensurePrivate(base, locked)) return -1;
    if (!name) return 0;
    auto leaf = decode(name);
    if (!component(leaf)) return -1;
    return saveExclusive(base + L"\\" + leaf, bytes, count);
}

namespace {
struct Vault {
    wstring base;
    std::vector<Handle> directories;
    Handle lease;
    bool open() {
        auto root = support();
        if (root.empty() || (!CreateDirectoryW(root.c_str(), nullptr) && GetLastError() != ERROR_ALREADY_EXISTS))
            return false;
        base = root + L"\\Account";
        return ensurePrivate(base, directories);
    }
    wstring file(bool session) const { return base + (session ? L"\\Session.dpapi" : L"\\Login.dpapi"); }
};

struct ProtectedBytes {
    DATA_BLOB blob{};
    ~ProtectedBytes() {
        if (blob.pbData) {
            SecureZeroMemory(blob.pbData, blob.cbData);
            LocalFree(blob.pbData);
        }
    }
};
}

void *coset_secret_lock() {
    auto entry = std::make_unique<Vault>();
    if (!entry->open()) return nullptr;
    auto file = entry->base + L"\\Account.lock";
    entry->lease = checked(CreateFileW(file.c_str(), GENERIC_READ | GENERIC_WRITE, 0,
        nullptr, OPEN_ALWAYS, FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
    BY_HANDLE_FILE_INFORMATION info{};
    return plain(entry->lease.get(), false, info) ? entry.release() : nullptr;
}

void coset_secret_unlock(void *lock) { delete static_cast<Vault *>(lock); }

static char *readLogin(bool session, int *failed) {
    *failed = 1;
    Vault vault;
    if (!vault.open()) return nullptr;
    std::vector<uint8_t> buffer(1024 * 1024);
    int size = readBounded(vault.file(session), buffer.data(), buffer.size());
    if (size == -2) { *failed = 0; return nullptr; }
    if (size <= 0) return nullptr;
    DATA_BLOB encoded{DWORD(size), buffer.data()};
    ProtectedBytes decoded;
    if (!CryptUnprotectData(&encoded, nullptr, nullptr, nullptr, nullptr, CRYPTPROTECT_UI_FORBIDDEN,
                            &decoded.blob) || !decoded.blob.cbData ||
        memchr(decoded.blob.pbData, 0, decoded.blob.cbData)) return nullptr;
    char *result = static_cast<char *>(malloc(size_t(decoded.blob.cbData) + 1));
    if (!result) return nullptr;
    memcpy(result, decoded.blob.pbData, decoded.blob.cbData);
    result[decoded.blob.cbData] = 0;
    *failed = 0;
    return result;
}

char *coset_secret_read(int *failed) { return readLogin(false, failed); }
char *coset_session_read(int *failed) { return readLogin(true, failed); }

void coset_secret_release(char *secret) {
    if (secret) SecureZeroMemory(secret, strlen(secret));
    free(secret);
}

static int writeLogin(bool session, const char *text) {
    Vault vault;
    const auto size = strlen(text);
    if (!size || size > 512 * 1024 || !vault.open()) return 0;
    DATA_BLOB source{DWORD(size), reinterpret_cast<BYTE *>(const_cast<char *>(text))};
    ProtectedBytes encrypted;
    if (!CryptProtectData(&source, L"Coset", nullptr, nullptr, nullptr, CRYPTPROTECT_UI_FORBIDDEN,
                          &encrypted.blob)) return 0;
    GUID id{};
    wchar_t suffix[40]{};
    if (FAILED(CoCreateGuid(&id)) || !StringFromGUID2(id, suffix, 40)) return 0;
    auto temporary = vault.base + L"\\" + suffix;
    if (saveExclusive(temporary, encrypted.blob.pbData, encrypted.blob.cbData)) return 0;
    if (MoveFileExW(temporary.c_str(), vault.file(session).c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
        return 1;
    DeleteFileW(temporary.c_str());
    return 0;
}

int coset_secret_write(const char *text) { return writeLogin(false, text); }
int coset_session_write(const char *text) { return writeLogin(true, text); }

int coset_session_clear() {
    Vault vault;
    if (!vault.open()) return 0;
    return DeleteFileW(vault.file(true).c_str()) || GetLastError() == ERROR_FILE_NOT_FOUND;
}

namespace {
struct Spell {
    HRESULT apartment = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    ISpellCheckerFactory *factory = nullptr;
    ISpellChecker *checker = nullptr;
    ~Spell() {
        if (checker) checker->Release();
        if (factory) factory->Release();
        if (SUCCEEDED(apartment)) CoUninitialize();
    }
};
}

void *coset_spell_open(const char *language) {
    auto state = std::make_unique<Spell>();
    if ((FAILED(state->apartment) && state->apartment != RPC_E_CHANGED_MODE) ||
        FAILED(CoCreateInstance(__uuidof(SpellCheckerFactory), nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&state->factory)))) return nullptr;
    if (language && FAILED(state->factory->CreateSpellChecker(decode(language).c_str(), &state->checker)))
        return nullptr;
    return state.release();
}

void coset_spell_close(void *spelling) { delete static_cast<Spell *>(spelling); }

char *coset_spell_words(void *spelling, const char *word) {
    auto &state = *static_cast<Spell *>(spelling);
    IEnumString *items = nullptr;
    if (!word) {
        if (FAILED(state.factory->get_SupportedLanguages(&items))) return nullptr;
    } else if (!state.checker || FAILED(state.checker->Suggest(decode(word).c_str(), &items))) {
        return nullptr;
    }
    if (!items) return nullptr;
    wstring choices;
    for (int i = 0; i < (word ? 8 : 512); ++i) {
        LPOLESTR item = nullptr;
        ULONG count = 0;
        if (items->Next(1, &item, &count) != S_OK || !count || !item) break;
        choices += item;
        choices += L'\n';
        CoTaskMemFree(item);
    }
    items->Release();
    return encode(choices);
}

int coset_spell_error(void *spelling, const char *word) {
    auto checker = static_cast<Spell *>(spelling)->checker;
    IEnumSpellingError *errors = nullptr;
    if (!checker || FAILED(checker->Check(decode(word).c_str(), &errors)) || !errors) return -1;
    ISpellingError *error = nullptr;
    bool misspelled = errors->Next(&error) == S_OK && error;
    if (error) error->Release();
    errors->Release();
    return misspelled ? 1 : 0;
}

int coset_spell_learn(void *spelling, const char *word) {
    auto checker = static_cast<Spell *>(spelling)->checker;
    return checker && SUCCEEDED(checker->Add(decode(word).c_str())) ? 0 : -1;
}
