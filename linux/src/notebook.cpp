#include "notebook.h"
#include "coset_features.h"
#include "library.h"
#include "project.h"
#include <QCryptographicHash>
#include <QDir>
#include <QFile>
#include <QJsonDocument>
#include <QLockFile>
#include <QSaveFile>
#include <optional>

namespace {
constexpr int limit = 16 * 1024 * 1024;

// Empty bytes mean no notebook yet. An unreadable, truncated or replaced
// notebook must never be treated like an empty one.
std::optional<QByteArray> existing(const QString &path) {
    QFileInfo info(path);
    if (info.isSymLink())
        return {};
    if (!info.exists())
        return QByteArray();
    if (!info.isFile() || info.size() <= 0 || info.size() > limit)
        return {};
    QFile in(path);
    if (!in.open(QIODevice::ReadOnly))
        return {};
    auto bytes = in.read(limit + 1);
    if (in.error() != QFileDevice::NoError || bytes.size() != info.size())
        return {};
    return bytes;
}
} // namespace

bool ReviewNotebook::select(const Project &project, QJsonObject &content, QString &warning,
                            const std::function<void()> &flush) {
    const auto access = project.access();
    const auto user = access["username"].toString();
    const auto room = access["room"].toString();
    const auto library = Library::current();
    QString key;
    if (library && library->active() && library->username() == user && !room.isEmpty())
        key = library->identity().value("checkID").toString().section('.', -1);
    const QJsonObject context{{"feature", "privateReviews"},
                              {"user", user},
                              {"room", room},
                              {"folder", QFileInfo(project.storage()).fileName()},
                              {"branch", project.draft()},
                              {"identity", key}};
    const QString next =
        QString::fromLatin1(QCryptographicHash::hash(QJsonDocument(context).toJson(QJsonDocument::Compact),
                                                     QCryptographicHash::Sha256)
                                .toHex());
    if (scope == next)
        return false;
    if (!scope.isEmpty())
        flush();
    scope = next;
    if (failed.contains(scope)) {
        current = failed.value(scope);
        content = current.content;
        warning = "Some changes to your drafts are still unsaved.";
        return true;
    }
    current = {};
    current.context = context;
    content = memory.value(scope);
    if (key.isEmpty())
        return true;
    auto path = QDir(project.storage()).filePath("reviews-" + scope + ".sealed");
    auto prior = existing(path);
    auto request = context;
    request["op"] = "open";
    if (prior && !prior->isEmpty())
        request["blob"] = QString::fromLatin1(prior->toBase64());
    const auto result = Features::call(request);
    if (!prior || result.contains("error")) {
        warning = "Couldn’t open the previous drafts. They were left untouched.";
        return true;
    }
    if (!result["available"].toBool())
        return true;
    current.path = path;
    current.original = *prior;
    content = result["content"].toObject();
    return true;
}

bool ReviewNotebook::write(const QJsonObject &content) {
    if (scope.isEmpty())
        return false;
    if (!persistent()) {
        memory[scope] = content;
        return true;
    }
    // A branch switch can happen while a write is failing. Keep an
    // inaccessible page separate, ready to retry when the writer returns.
    current.content = content;
    failed.insert(scope, current);
    auto request = current.context;
    request["op"] = "seal";
    request["content"] = content;
    const auto sealed = Features::call(request);
    const auto bytes = QByteArray::fromBase64(sealed["blob"].toString().toLatin1());
    if (bytes.isEmpty() || bytes.size() > limit)
        return false;
    QLockFile lock(current.path + ".lock");
    if (!lock.tryLock() || existing(current.path) != current.original)
        return false;
    QSaveFile out(current.path);
    if (!out.open(QIODevice::WriteOnly) || !out.setPermissions(QFile::ReadOwner | QFile::WriteOwner) ||
        out.write(bytes) != bytes.size() || !out.commit())
        return false;
    current.original = bytes;
    current.content = {};
    failed.remove(scope);
    return true;
}
