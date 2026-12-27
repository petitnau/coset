#pragma once

#include "session.h"
#include <QHash>
#include <QJsonArray>
#include <QJsonObject>
#include <QMap>
#include <QObject>
#include <QPointer>
#include <QProcess>
#include <QSet>
#include <QTimer>
#include <functional>

struct File {
    QString id, path, text, hash, revision;
    QString approved;
    QJsonArray threads;
    bool conflicted = false;
    bool source() const { return hash.isEmpty(); }
};

struct Snapshot {
    QString master;
    QMap<QString, QByteArray> files;
    bool bibliography = true;
};

struct Editions {
    Snapshot original, proposed;
    int included = 0, pending = 0;
    int held() const { return qMax(0, pending - included); }
};
class Project final : public QObject {
    Q_OBJECT
public:
    explicit Project(QObject *parent = nullptr);
    ~Project() override;
    using Reply = std::function<void(const QJsonObject &)>;
    void request(QJsonObject request, QObject *owner, Reply callback);
    QJsonObject apply(QJsonObject command);
    QJsonObject paper() const;
    bool editMany(const QString &focus, const QJsonArray &files, int caret, int after);
    QJsonObject serviceStatus() const { return status; }
    QJsonObject access() const { return status["sync"].toObject(); }
    QJsonObject live() const { return status["live"].toObject(); }
    QJsonObject buildOptions() const { return settings; }
    QString draft() const { return branch; }
    QString storage() const { return projectState; }
    bool reviewer() const { return access()["reviewer"].toBool(); }
    bool suggesting() const { return tracking || reviewer(); }
    bool showSuggestions() const { return show; }
    void setSuggesting(bool enabled);
    void setSuggestionsVisible(bool enabled);
    QJsonObject thread(const QString &key) const;
    QJsonObject originalMark(const QString &id, int start, int end);
    QJsonObject originalRange(const QString &id, const QJsonObject &anchor);
    void announce(const QJsonObject &payload);
    void open(const QString &folder);
    void shutdown();
    void flush();
    QString folder() const { return root; }
    const QList<File> &files() const { return items; }
    const File *file(const QString &id) const;
    QString mainId() const;
    QString currentRevision(const QString &id);
    bool canAct() const;
    bool canEdit() const;
    QJsonObject saveStatus() const;
    QString saveState() const { return saveStatus().value("label").toString("Needs attention"); }
    bool ready() const { return active; }
    bool saved() const;
    int unsent() const { return waiting.size(); }
    bool canSavePrivateCopy() const;
    void savePrivateCopy();
    bool changingBranch() const { return switching; }
    bool exporting() const;
    bool hasAssets() const;
    Snapshot snapshot() const;
    Editions editions() const;
    QByteArray asset(const QString &hash) const { return assets.value(hash); }
    QJsonObject mark(const QString &id, int start, int end);
    QJsonObject resolve(const QString &id, const QJsonObject &anchor);
    bool edit(const QString &id, int start, const QString &before, const QString &after, qint64 group);
    int undo(const QString &id, bool redo);
    void undoGroup(const QString &id, bool begin);
    QJsonObject history(const QString &id);
    QJsonArray outsideSaves() const;
    void compare(const QJsonObject &row);
    void decide(const QJsonObject &view, bool useFile);
    QString warning() const;
    void listExtras();
    void exportPaper(const QString &destination, const QStringList &extras, QJsonObject version = {},
                     bool duplicate = false);

signals:
    void connected();
    void beforeRefresh();
    void branchChanging();
    void peer(const QJsonObject &cursor, const QString &branchId);
    void discussionsChanged();
    void refreshed();
    void changed(bool incoming = false, bool removingPassage = false);
    void stateChanged();
    void problem(const QString &message);
    void extraFiles(const QStringList &names);
    void exported(const QString &destination);
    void duplicated(const QString &destination);
    void privateCopySaved(const QString &folder);
    void comparison(const QJsonObject &view);

private:
    struct Request {
        QString op, key;
        QPointer<QObject> owner;
        Reply callback;
    };
    void pendingFailed(const QString &message);
    QJsonObject review(const File &item, const QString &op, QJsonObject options = {}) const;
    void projectText(File &item, QJsonArray rows);
    void reloadDiscussions();
    void launch();
    void read();
    void message(const QJsonObject &msg);
    void reply(const QJsonObject &msg);
    void rebuild(bool incoming = false);
    void pack(const QString &snapshot, const QString &destination, bool duplicate);
    void send(QJsonObject request, const QString &key = {}, QObject *owner = nullptr, Reply callback = {});
    void deliver(const QJsonObject &delta);
    void stopEditing(const QString &error);
    QJsonObject call(const QJsonObject &request) const;
    void setStatus(const QJsonObject &msg);

    DesktopSession session;
    QProcess service;
    QByteArray buffer;
    QString root, branch, issue, projectState;
    QJsonObject status, settings;
    mutable QJsonObject labelState;
    mutable QJsonObject cachedStatus;
    QHash<qint64, Request> requests;
    QSet<QString> waiting, loading;
    QList<File> items;
    QHash<QString, QByteArray> assets;
    qint64 serial = 0;
    int attempts = 0;
    bool active = false, closing = false, stopped = false, packing = false;
    bool refreshStamps = false;
    bool show = true, tracking = false, switching = false;
};
