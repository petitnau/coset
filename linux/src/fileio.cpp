#include "fileio.h"
#include <QDataStream>
#include <QDir>
#include <QFileInfo>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

std::optional<QByteArray> FileIO::selected(const QString &path) {
    int fd = ::open(QFile::encodeName(path).constData(), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0)
        return std::nullopt;
    QFile source;
    if (!source.open(fd, QIODevice::ReadOnly, QFileDevice::AutoCloseHandle)) {
        ::close(fd);
        return std::nullopt;
    }
    struct stat start{}, end{};
    if (::fstat(fd, &start) != 0 || !S_ISREG(start.st_mode) || start.st_size > limit)
        return std::nullopt;
    auto bytes = source.read(limit + 1);
    if (source.error() != QFile::NoError || bytes.size() != start.st_size || ::fstat(fd, &end) != 0 ||
        end.st_size != start.st_size || end.st_mtim.tv_sec != start.st_mtim.tv_sec ||
        end.st_mtim.tv_nsec != start.st_mtim.tv_nsec)
        return std::nullopt;
    return bytes;
}

QByteArray FileIO::stamp(const QString &path) {
    struct stat folder{}, file{};
    if (!QDir::isAbsolutePath(path) || path.contains(QChar(0)) ||
        ::stat(QFile::encodeName(QFileInfo(path).absolutePath()).constData(), &folder) != 0 ||
        !S_ISDIR(folder.st_mode))
        return {};
    QByteArray data;
    QDataStream out(&data, QIODevice::WriteOnly);
    out << quint64(folder.st_dev) << quint64(folder.st_ino);
    if (::lstat(QFile::encodeName(path).constData(), &file) != 0)
        return errno == ENOENT ? data : QByteArray();
    if (!S_ISREG(file.st_mode))
        return {};
    out << quint64(file.st_dev) << quint64(file.st_ino) << qint64(file.st_size) << qint64(file.st_mtim.tv_sec)
        << qint64(file.st_mtim.tv_nsec);
    return data;
}

bool FileIO::publish(QTemporaryFile &output, const QString &dest, bool replace) {
    const auto flags = !replace ? RENAME_NOREPLACE : 0;
    return ::renameat2(AT_FDCWD, QFile::encodeName(output.fileName()).constData(), AT_FDCWD,
                       QFile::encodeName(dest).constData(), flags) == 0;
}
