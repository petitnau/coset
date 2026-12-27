#pragma once
#include "typesetter.h"
#include <QDialog>
#include <QJsonArray>
#include <QTimer>
class Window;
class Preview;
class QTreeWidget;
class QToolButton;
class QMenu;
class QComboBox;
class QLabel;
class QCheckBox;
class QTabBar;
class QSplitter;
class QStackedWidget;
class QPlainTextEdit;
class QVBoxLayout;

class Branches final : public QObject {
    Q_OBJECT
public:
    explicit Branches(Window *);
    QString name(QString id) const;
    void change(QString op, QString value = {});
    void review(QString from, QString to);
    void manage();
signals:
    void failure(QString message);

private:
    mutable QJsonArray cachedBranches;
    mutable QJsonObject titles;
    QJsonObject actions(QJsonObject fields = {}) const;
    bool ready() const;
    void populate();
    void create();
    Window *w;
    QToolButton *indicator;
    QMenu *menu;
    bool requesting = false;
};

class MergeDialog final : public QDialog {
    Q_OBJECT
public:
    MergeDialog(Window *, QString from, QString to);
    void refresh();
    void reject() override;
    QJsonObject review() const { return computed; }
    QJsonObject preview() const { return plan; }
    void resolve(QString key, QString choice, QString text = {});
    void submit();
signals:
    void reviewed();
    void applied(const QJsonObject &);

private:
    Window *w;
    QString from, to, origin;
    QJsonObject plan, computed, paperChoices, gitChoices;
    QTreeWidget *files;
    QTabBar *layer, *display;
    QLabel *heading, *problem, *status, *hint;
    QCheckBox *includeGit, *pdf;
    QPushButton *next, *apply, *reload, *reverse;
    QStackedWidget *view;
    QPlainTextEdit *result;
    QPlainTextEdit *changes;
    QWidget *conflicts, *figures;
    int pictureRevision = 0;
    QWidget *figure(const QJsonObject &document, const QString &name);
    QJsonObject figureRequest(const QString &hash, bool git) const;
    Preview *pages;
    Typesetter typesetter;
    QTimer compile, editDelay;
    int generation = 0, publication = 0, request = 0;
    bool pending = false, sending = false, readyPDF = false;
    QString failureText;
    void issue(QString);
    void controls();
    void update(bool render = true);
    void select();
    void showFile();
    void showConflict(QJsonObject f, QJsonObject item, QString key);
    void schedulePreview();
    void buildPreview();
    void fetchAssets(Snapshot, QMap<QString, QString>, int);
    void focus();
    void nextConflict();
    void reverseDirection();
    QString selected() const;
    bool localGit() const;
    QJsonObject input(bool compile = false) const;
    QJsonObject currentFile() const;
    QJsonObject description(const QString &id) const;
};
