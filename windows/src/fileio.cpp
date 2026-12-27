#include "fileio.h"
#include <QDataStream>
#include <QDir>
#include <QFileInfo>
#include <qt_windows.h>

namespace {
// Accept absolute names on a local disk, never a device, stream or named
// pipe. Use the same drive policy as the Rust folder service.
bool local(const QString &path) {
    if (path.size() < 4 || path[1] != ':' || path[2] != '/' || path.contains(QChar::Null) ||
        path.indexOf(':', 2) != -1 || path != QDir::cleanPath(path) || path.endsWith('.') ||
        path.endsWith(' '))
        return false;
    auto drive = QDir::toNativeSeparators(path.left(3)).toStdWString();
    const auto type = GetDriveTypeW(drive.c_str());
    return type == DRIVE_FIXED || type == DRIVE_REMOVABLE;
}

// Read all metadata from the opened handle. FILE_FLAG_OPEN_REPARSE_POINT
// makes a link visible for rejection instead of following it to another file.
struct Entry {
    Entry(const QString &path, bool folder, bool reading = false) {
        const auto native = (QStringLiteral("\\\\?\\") + QDir::toNativeSeparators(path)).toStdWString();
        handle = CreateFileW(
            native.c_str(), reading ? GENERIC_READ : FILE_READ_ATTRIBUTES,
            FILE_SHARE_READ | (reading ? 0 : FILE_SHARE_WRITE | FILE_SHARE_DELETE), nullptr, OPEN_EXISTING,
            FILE_FLAG_OPEN_REPARSE_POINT | (folder ? FILE_FLAG_BACKUP_SEMANTICS : 0), nullptr);
        if (handle == INVALID_HANDLE_VALUE) {
            missing = GetLastError() == ERROR_FILE_NOT_FOUND;
            return;
        }
        BY_HANDLE_FILE_INFORMATION info{};
        if (GetFileType(handle) != FILE_TYPE_DISK || !GetFileInformationByHandle(handle, &info) ||
            info.dwFileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE) ||
            bool(info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != folder ||
            (!folder && info.nNumberOfLinks != 1))
            return;
        volume = info.dwVolumeSerialNumber;
        id = (quint64(info.nFileIndexHigh) << 32) | info.nFileIndexLow;
        size = (quint64(info.nFileSizeHigh) << 32) | info.nFileSizeLow;
    }
    ~Entry() {
        if (handle != INVALID_HANDLE_VALUE)
            CloseHandle(handle);
    }
    Q_DISABLE_COPY(Entry)
    HANDLE handle = INVALID_HANDLE_VALUE;
    bool missing = false;
    quint64 volume = 0, id = 0, size = 0;
};
} // namespace

std::optional<QByteArray> FileIO::selected(const QString &path) {
    if (!local(path))
        return std::nullopt;
    // Refuse concurrent writers and renames for the duration of this read.
    Entry source(path, false, true);
    if (!source.id || source.size > limit)
        return std::nullopt;
    QByteArray bytes(qsizetype(source.size), Qt::Uninitialized);
    DWORD length = 0;
    if (!ReadFile(source.handle, bytes.data(), DWORD(source.size), &length, nullptr) || length != source.size)
        return std::nullopt;
    return bytes;
}

QByteArray FileIO::stamp(const QString &path) {
    if (!local(path))
        return {};
    Entry folder(QFileInfo(path).absolutePath(), true);
    if (!folder.id)
        return {};
    QByteArray stamp;
    QDataStream out(&stamp, QIODevice::WriteOnly);
    out << folder.volume << folder.id;
    Entry file(path, false);
    if (file.missing)
        return stamp;
    FILE_BASIC_INFO info{};
    if (!file.id || !GetFileInformationByHandleEx(file.handle, FileBasicInfo, &info, sizeof(info)))
        return {};
    out << file.volume << file.id << file.size << qint64(info.LastWriteTime.QuadPart)
        << qint64(info.ChangeTime.QuadPart);
    return stamp;
}

bool FileIO::publish(QTemporaryFile &output, const QString &dest, bool replace) {
    // Same-directory atomic renames keep a newly created destination intact.
    return replace ? output.renameOverwrite(dest) : output.rename(dest);
}
