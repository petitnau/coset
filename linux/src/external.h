#pragma once
#include <QDialog>
#include <QJsonArray>
#include <QJsonObject>
#include <QPointer>
#include <QTimer>
class Changes;
class Window;
class QCheckBox;
class QLabel;
class QTreeWidget;

class OutsideDialog final : public QDialog {
    Q_OBJECT
public:
    explicit OutsideDialog(Window *, QString initial = {});
    void refresh();
    void resolve(QString decision);
    void reject() override;
    QJsonObject comparison() const { return pair; }
signals:
    void resolved(QString decision);

private:
    Window *w;
    QString branch, problemText, initial;
    QJsonArray listed;
    void updateFiles(bool reloadComparison);
    QJsonObject pair, row, choice;
    int ticket = 0;
    bool sending = false, loading = false, confirming = false, selecting = false;
    QLabel *title, *notice, *count;
    QPushButton *keep, *adopt, *suggest, *reload, *chooseChanges, *later;
    QTreeWidget *files;
    QCheckBox *rename;
    Changes *diff;
    bool changed() const;
    bool pending() const;
    void choose();
    QJsonObject actions(const QString &decision = {}) const;
    void controls();
    void compare(const QJsonObject &value);
};

// One presenter belongs to each open paper. Only the foreground window
// may offer a review, and an explicit "later" lasts for the shown versions.
class OutsidePresenter final : public QObject {
public:
    explicit OutsidePresenter(Window *);
    QString update(const QJsonArray &saves, bool ready);
    QString help() const { return reviewHelp; }
    void open();

private:
    bool eventFilter(QObject *, QEvent *) override;
    void schedule();
    void offer();
    Window *w;
    QPointer<OutsideDialog> dialog;
    QTimer quiet;
    QJsonArray shown, pending, lastSaves;
    QString message, reviewHelp;
    bool available = false;
    bool canOffer() const;
};
