#pragma once
#include "coset_features.h"
#include <QJsonArray>
#include <QPointer>
#include <QSet>
#include <QTimer>
#include <QWidget>

class QTreeWidget;
class QLineEdit;
class QToolButton;
class QListWidget;
class QLabel;
class QPushButton;
class Window;
class Projects;
class AccountSheet;
class People;

class Library final : public QObject {
    Q_OBJECT
public:
    using Reply = Features::Reply;
    explicit Library(QObject *parent = nullptr);
    ~Library() override;
    static Library *current();
    void showProjects();
    void showInvitations();
    void openSource(QWidget *owner);
    void launch(const QStringList &paths);
    QJsonArray recent() const { return recentPaths; }
    void showAccount(QWidget *owner);
    void showPeople(QWidget *owner, const QString &room);
    void start();
    void reload();
    void directory(const QString &op, QJsonObject fields, QObject *owner, Reply callback);
    void catalog(const QString &op, const QString &path, QJsonObject options, QObject *owner, Reply callback);
    void change(const QString &op, const QJsonObject &item, QJsonObject fields, QObject *owner,
                Reply callback);
    void open(const QString &path, QJsonObject packet = {});
    void openShared(const QJsonObject &item, QWidget *owner, bool existing = false);
    void attach(const QString &room, const QString &folder, bool requireNew = false);
    void publish(Window *, const QString &name, const QString &gitReview, Reply callback);
    void create(QWidget *owner, bool remote = false);
    void importPaper(QWidget *owner, QString path = {});
    void example(QWidget *owner);
    void promptShare(Window *);
    void promptRelink(QWidget *owner, QJsonObject item, QString to = {}, QString file = {});
    void focus(Window *);
    Window *find(const QString &path) const;
    QJsonObject local(const QString &path) const;
    QJsonObject location(const QString &id) const;
    QJsonObject project(const QString &id) const;
    QString username() const { return account.value("name").toString(); }
    bool active() const { return account.value("active").toBool(); }
    bool sharedPapersOpen() const;
    bool verified() const;
    void checkedRecovery();
    QStringList roots() const;
    QJsonObject recoveryStatus() const;
    bool available() const {
        return online && !removed && active() && !account.value("pendingDevice").toBool();
    }
    bool lost() const { return removed; }
    bool loading() const { return refreshing; }
    bool enrolled() const { return !account.value("device").toString().isEmpty(); }
    bool supportsDevices() const { return deviceSupport; }
    bool supportsProjects() const { return projectSupport; }
    QJsonObject identity() const { return account; }
    QJsonArray folders() const { return localItems; }
    QJsonArray projects() const { return remoteItems; }
    QString warning() const { return issue; }
    void updateAccount(QJsonObject user);
    void problem(const QString &error);
    void sync(Window *);
signals:
    void updated();
    void opened(Window *);
    void issueChanged(const QString &);

private:
    void connectPaper(Window *, const QJsonObject &);
    void observe(Window *);
    void bind(Window *, QString room, QString member);
    void retire(const QJsonObject &item);
    void disconnectPaper(Window *, QString room);
    void received(const QJsonObject &result);
    void cache();
    void restoreCache();
    void display(QString folder, QString file, QJsonObject packet);
    void accessLost();
    QPointer<Projects> browser;
    QPointer<AccountSheet> sheet;
    QJsonObject account;
    QJsonArray localItems, remoteItems, recentPaths;
    QString issue;
    QTimer periodic;
    bool loaded = false, online = false, refreshing = false, projectSupport = false, deviceSupport = false,
         removed = false;
    int refreshToken = 0;
    qint64 catalogVersion = 0;
    QSet<QString> binding, retiring, opening;
    QList<QPointer<Window>> windows;
};

class Projects final : public QWidget {
    Q_OBJECT
public:
    explicit Projects(Library *);
    void select(QString path);
    void warn(QString);
    void showInvites();
    void showLocal();

private:
    Library *library;
    QLineEdit *query;
    QListWidget *sections, *favorites;
    QTreeWidget *list;
    QToolButton *refresh, *more, *sort;
    QString sortColumn = "modified";
    bool descending = true;
    QString section() const;
    void chooseSection(const QString &id);
    QString favoritesKey() const;
    void favorite(const QString &key, bool on);
    void sortMenu();
    QJsonObject presentation() const;
    QPushButton *open, *secondary, *account;
    QLabel *notice, *empty;
    QWidget *actions, *startActions, *welcome, *header;
    void refreshList();
    void controls();
    void act(bool other = false);
    void options();
    QJsonObject selected() const;
};

void addLibraryTools(Window *);
void showSyncStatus(Window *);
