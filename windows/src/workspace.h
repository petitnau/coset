#pragma once
#include "session.h"
#include <QHash>
#include <QJsonObject>
#include <QMainWindow>

class Editor;
class Paper;
class QLabel;
class QTreeWidget;
class QTreeWidgetItem;
namespace CosetUi {
class SourceFind;
}

class Workspace final : public QMainWindow {
    Q_OBJECT
public:
    Workspace();
    // Each window owns one session. An empty error string means it is ready.
    QString openProject(const QString &path, const QString &state);

signals:
    void openFolder();

protected:
    void closeEvent(QCloseEvent *event) override;

private:
    struct Position {
        int anchor, caret, scroll;
    };
    enum Mode { Source, Split, PDF };
    DesktopSession session;
    void select(QTreeWidgetItem *item);
    void showPDF(const QString &path);
    void showMode(Mode mode);
    void history(bool redo);
    void changed(const QJsonObject &reply, bool edited);
    void updateState();
    void warn(const QString &message);
    bool save();

    QWidget *sidebar, *sourcePane;
    Editor *editor;
    Paper *paper;
    CosetUi::SourceFind *findBar;
    QTreeWidget *files;
    QLabel *title, *filename, *notice, *stateLabel, *location;
    QAction *undo, *redo, *saveAction, *modes[3];
    QHash<QString, Position> positions;
    QString current;
    bool dirty = false, blocked = false;
};
