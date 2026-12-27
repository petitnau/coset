#pragma once
#include <QCoreApplication>
#include <QDir>
#include <QStandardPaths>

// The service and tools are private to the running app. Never search the
// current paper or PATH, even when a helper isn't installed.
namespace Desktop {
#ifdef Q_OS_WIN
inline constexpr auto platform = "Windows";
inline constexpr auto pathCase = Qt::CaseInsensitive;
#else
inline constexpr auto platform = "Linux";
inline constexpr auto pathCase = Qt::CaseSensitive;
#endif

inline QString executable(QString name) {
#ifdef Q_OS_WIN
    name += ".exe";
#endif
    return QCoreApplication::applicationDirPath() + "/" + name;
}

inline QString service() {
#ifdef Q_OS_WIN
    // "coset.exe" collides with the GUI on case-insensitive volumes.
    return executable("coset-service");
#else
    return executable("coset");
#endif
}

inline QString defaultHome() {
#ifdef Q_OS_WIN
    return QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation) + "/Coset";
#else
    return QStandardPaths::writableLocation(QStandardPaths::ConfigLocation) + "/coset";
#endif
}

inline QString home() {
#if defined(Q_OS_WIN) && !defined(COSET_QA)
    return defaultHome();
#else
    return QDir::fromNativeSeparators(qEnvironmentVariable("COSET_HOME", defaultHome()));
#endif
}

// Normalize only filesystem paths arriving over a bridge. Swift file
// URLs may include a slash before the drive letter. Never rewrite text or IDs.
inline QString path(QString input) {
#ifdef Q_OS_WIN
    input = QDir::fromNativeSeparators(input);
    if (input.size() >= 4 && input[0] == '/' && input[1].isLetter() && input[2] == ':' && input[3] == '/')
        input.remove(0, 1);
#endif
    return input;
}

inline bool samePath(const QString &left, const QString &right) {
    return path(left).compare(path(right), pathCase) == 0;
}

inline bool insideProject(const QString &folder, const QString &project) {
    const auto root = path(project);
    const auto prefix = root.endsWith('/') ? root : root + "/";
    return samePath(folder, root) || path(folder).startsWith(prefix, pathCase);
}
} // namespace Desktop
