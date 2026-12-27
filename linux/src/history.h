#pragma once
#include "project.h"
#include <QDialog>
#include <QTimer>
class Changes;
class Window;
class QCheckBox;
class QLabel;
class QComboBox;
class QTreeWidget;
class QTreeWidgetItem;
class QToolButton;

class HistoryDialog final : public QDialog {
    Q_OBJECT
public:
    enum Mode { FileVersions, Timeline, CatchUp };
    explicit HistoryDialog(Window *window, Mode mode, QString id = {}, int revision = 0,
                           bool grouped = false);
    void refresh();
    void reject() override;
    void nameVersion(QString name, bool current);
    void bookmark();
    void restore(bool whole = false);
    void revertMerge();
    void exportVersion(QString destination);
    void saveCopy();
    QJsonObject selected() const { return row; }
    QJsonObject point() const { return through; }
    QByteArray savedPoint() const;
signals:
    void copied(QString path);
    void restored();
    void reviewed(int through);

private:
    Mode mode;
    Window *w;
    QString branch, id, generation, scope, error, message;
    QJsonObject row, reference, entry, through, from;
    QJsonArray rows;
    int target = 0, ticket = 0, listing = 0, baseSeq = 0, listedThrough = 0;
    bool listingBusy = false, busy = false, sending = false, more = false, readingPrevious = true;
    QByteArray marker;
    QTreeWidget *items;
    QComboBox *basis, *files;
    QPushButton *loadMore, *reload, *apply, *file, *privateCopy, *mark, *keep, *revert;
    QToolButton *naming, *archive, *conversations;
    QCheckBox *sessions, *named;
    QLabel *title, *notice, *caption;
    Changes *diff;
    using Reply = Project::Reply;
    void submit(QJsonObject, Reply);
    void read(QJsonObject, Reply);
    void errorMessage(QString text);
    bool writable() const;
    bool current() const;
    bool stale() const;
    void controls();
    void load(bool older);
    void addRows(QJsonArray values);
    void addMembers(QTreeWidgetItem *item);
    void clicked();
    void compare();
    void readFile();
    void loadPair();
    void chooseFile();
    void readSide(QJsonObject info, QJsonObject point, Reply);
    void readPoint();
    void readStarts(bool older);
    void visit(QJsonObject change);
    QJsonObject query(QString op, QJsonObject version) const;
    void name(bool current);
    void archiveVersion();
    void saveFolder();
    void dismiss();
    void afterRestore();
    QString fileId() const;
};

class History final : public QObject {
    Q_OBJECT
public:
    explicit History(Window *);
    void open(HistoryDialog::Mode mode, QString id = {}, int seq = 0, bool grouped = false);
    QWidget *recentPane();
    void recovered();

private:
    Window *w;
    QAction *authors, *fileHistory, *projectHistory, *catchUp, *reviewOutside, *inspect;
    QTimer wait;
    bool queued = false, reading = false;
    int generation = 0, retries = 0;
    QString lastId, lastRevision, lastText, lastRules;
    QJsonArray lastThreads;
    bool lastVisible = false;
    void update();
    void load();
    void credit(int line, QPoint screen);
};
