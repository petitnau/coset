#pragma once
#include <QHash>
#include <QJsonObject>
#include <functional>
class Project;

// Per-window state for unpublished discussions. Only an unlocked project
// account can persist a notebook. Local drafts stay in memory across switches.
class ReviewNotebook {
public:
    bool select(const Project &, QJsonObject &content, QString &warning, const std::function<void()> &flush);
    bool write(const QJsonObject &content);
    bool persistent() const { return !current.path.isEmpty(); }
    bool retry() const { return failed.contains(scope); }
    bool pending() const { return !failed.isEmpty(); }

private:
    struct Page {
        QJsonObject context;
        QString path;
        QByteArray original;
        QJsonObject content;
    };
    Page current;
    QString scope;
    QHash<QString, QJsonObject> memory;
    QHash<QString, Page> failed;
};
