#pragma once
#include "coset_features.h"
#include <QTimer>
class Window;
class QTreeWidget;
class QLabel;
class QComboBox;
class QPushButton;
class QPlainTextEdit;
class QToolButton;

class GitPanel final : public QObject {
    Q_OBJECT
public:
    explicit GitPanel(Window *);
    ~GitPanel() override;
    QJsonObject state() const { return data; }
    void refresh();
    bool busy() const { return running; }
    bool blocked() const;
    void execute(QString op, QJsonObject options = {}, Features::Reply callback = {});
    void applyPull(QJsonObject review);
signals:
    void updated();
    void problem(const QString &message);
    void finished(const QString &op);

private:
    QJsonObject input(const QString &op, QJsonObject options = {}) const;
    QJsonObject actions(QJsonObject fields = {}) const;
    void render();
    void buttons();
    void report(QString text);
    void stage(bool unstage, bool all = false);
    void inspectDiff();
    void addRemote();
    void choose(bool push);
    void preview(bool push, QJsonObject fields, QJsonObject result);
    void commit();
    void reviewSharing();
    void reviewIncoming(const QJsonObject &plan);
    void sharedRequest(QJsonObject request, bool commit = false);
    void confirmInitialize();
    void schedule();
    QString pullReason(const QJsonObject &review) const;
    Window *w;
    QString session, branch, restoredDraft;
    bool running = false, dirty = false;
    qint64 sequence = -1;
    QTimer timer;
    QJsonObject data, sharedState;
    QTreeWidget *files;
    QPlainTextEdit *message;
    QComboBox *remotes;
    QToolButton *reload, *add;
    QPushButton *init, *share, *stageFile, *unstageFile, *diff, *save, *fetch, *push, *pull;
#ifdef Q_OS_WIN
    QPushButton *getGit;
#endif
    QLabel *header, *issue, *summary, *syncNote;
};
