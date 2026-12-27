#pragma once
#include "editor.h"
#include "preview.h"
#include <QMainWindow>
#include <QTimer>

namespace CosetUi {
class DocumentStrip;
class SourceFind;
}
class QVBoxLayout;
class QHBoxLayout;
class QButtonGroup;
class QActionGroup;
class QStackedWidget;
class ReviewPane;
class Roster;
class Writing;
class QTabBar;
class VimInput;
class GitPanel;
class Branches;
class History;
class ProjectFiles;
class Search;
class Reading;
class PdfOutput;
class Preferences;
class OutsidePresenter;
class QTreeWidget;
class QLineEdit;
class QToolButton;
class QLabel;
class QPushButton;
class QAction;
class QSplitter;
class Window final : public QMainWindow {
    Q_OBJECT
public:
    explicit Window(const QString &folder);
    ~Window() override;
    Project project;
    Typesetter typesetter;
    Editor *editor;
    Preview *preview;
    QString activeId() const { return selected; }
    void openFile(const QString &id);
    void typeset(bool clean);
    void holdPreview(bool pause);
    bool replacing = false;
    void showLayout(int index);
    void reviewExternal();
    void showSource();
    void feedback(const QString &text);
    QToolButton *addPanel(const QString &key, QWidget *view);
    void panelIndicator(const QString &key, int open, int unread, int errors);
    void showPanel(const QString &key);
    QString currentPanel() const;
    QHBoxLayout *branchTools, *peopleTools, *sourceTools;
    QToolButton *writingMode;
    ReviewPane *discussions;
    Roster *people;
    Writing *writing;
    VimInput *vim;
    GitPanel *git;
    Branches *branches;
    History *versions;
    Search *finder;
    PdfOutput *output;
    Preferences *preferences = nullptr;
    Reading *reading = nullptr;
    ProjectFiles *projectFiles = nullptr;
    QStringList openIds() const;
    void closeTab(const QString &id);
    void revisit(bool forward = false);
    void remember();
    void history(bool redo);
signals:
    void fileOpened();
    void panelChanged(const QString &key);

protected:
    void closeEvent(QCloseEvent *) override;
    void resizeEvent(QResizeEvent *) override;

private:
    void toolbar(QVBoxLayout *);
    void finishMenu();
    void updateNavigation();
    void panes(QVBoxLayout *);
    void actions();
    void finishNavigator();
    void followOutline();
    void wire();
    QWidget *buildStatus();
    void showBuildLog();
    void updateDiagnostics(bool needsTeX = false);
    void refresh();
    void state();
    friend class Reading;
    QHBoxLayout *pdfTools;
    friend class Search;
    friend class ProjectFiles;
    QHBoxLayout *fileTools;
    friend class Writing;
    friend class VimInput;
    void showAsset(const File &entry);
    struct Visit {
        QString id;
        QJsonObject mark;
        int scroll = 0;
    };
    Visit here();
    QList<Visit> past, future;
    QHash<QString, Visit> positions;
    QTabBar *tabs;
    CosetUi::DocumentStrip *documents;
    bool traversing = false;
    void openTab(const QString &id);
    void jumpToPdf(int line, int column, double height);
    void jumpToSource(int page, QPointF point, double height);
    QStackedWidget *panels;
    QButtonGroup *panelGroup;
    QHBoxLayout *panelBar;
    void findPdf();
    void stepPdfMatch(int direction);
    void findSource();
    void routeEdit(QKeySequence::StandardKey key);
    bool focusInPdf() const;
    QLineEdit *pdfQuery;
    friend class PdfOutput;
    friend class Preferences;
    void offerPaper(bool duplicate);
    void exportPaper(const QStringList &extras, bool duplicate);
    QString selected;
    QJsonObject anchor;
    QTimer debounce;
    bool previewHeld = false;
    QElapsedTimer cadence, heldSince;
    int mode = 1;
    bool stale = true, first = true, blockedEdit = false;
    QAction *undoAction, *redoAction, *buildAction, *showFiles;
    QWidget *sidebar, *sourcePane, *pdfPane, *notice;
    CosetUi::SourceFind *findBar;
    QSplitter *split;
    QTreeWidget *files, *sections;
    QLabel *noticeText, *title;
    OutsidePresenter *outsideReview;
    QToolButton *page, *zoom, *position;
    QToolButton *projectsButton, *backButton, *forwardButton, *appMenu;
    QToolButton *stateText;
    QToolButton *diagnostic, *prev, *next, *jump, *recover, *recheck;
    QPushButton *review;
    QAction *privateCopy;
    QActionGroup *layoutActions;
    QMap<int, QAction *> modes;
};
