#pragma once
#include <QJsonObject>
#include <QObject>
#include <QQueue>
class Window;
class QAction;
class QTreeWidget;
class QMenu;
class QToolButton;

class ProjectFiles final : public QObject {
    Q_OBJECT
public:
    explicit ProjectFiles(Window *);
    QString create(QString path, QString text = {});
    bool rename(QString id, QString path);
    bool remove(QString id);
    bool setMain(QString id, bool bibliography);
    void importFiles(const QStringList &paths);
    void preferences();
    void reveal(QString path = {});
    bool importing() const { return loading; }
    void setAutomatic(bool);
    bool automatic() const { return live; }
    QString scope() const;
signals:
    void issue(QString message);
    void imported(QString path);
    void finished();

private:
    Window *w;
    QTreeWidget *tree;
    QToolButton *add;
    QAction *newFile, *include, *settings, *automaticToggle;
    QString branch;
    QQueue<QString> pending;
    bool loading = false, live = true;
    void buttons();
    void choose();
    void suggestName(QString id = {}, QString folder = {});
    void menu(QPoint point);
    void readNext();
    bool ready() const;
    QJsonObject run(QJsonObject request);

protected:
    bool eventFilter(QObject *, QEvent *) override;
};
