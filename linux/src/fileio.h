#pragma once
#include <QTemporaryFile>
#include <optional>

// File selection and PDF export operate on user-chosen paths outside
// the workspace. The service owns all writes to the project itself.
namespace FileIO {
constexpr qint64 limit = 24 * 1024 * 1024;
std::optional<QByteArray> selected(const QString &path);
// The first pair is the parent volume and directory ID. If an entry
// exists, its own identity, length and timestamps follow.
QByteArray stamp(const QString &path);
inline bool replacing(const QByteArray &before) {
    return before.size() > 2 * int(sizeof(quint64));
}
bool publish(QTemporaryFile &output, const QString &dest, bool replace);
} // namespace FileIO
