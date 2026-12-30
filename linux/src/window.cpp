#include "window.h"
#include "branches.h"
#include "coset_features.h"
#include "external.h"
#include "files.h"
#include "gitpanel.h"
#include "history.h"
#include "library.h"
#include "output.h"
#include "preferences.h"
#include "reading.h"
#include "review.h"
#include "roster.h"
#include "search.h"
#include "settings.h"
#include "support.h"
#include "ui.h"
#include "vim.h"
#include "writing.h"
#include <QActionGroup>
#include <QApplication>
#include <QBoxLayout>
#include <QBuffer>
#include <QButtonGroup>
#include <QCloseEvent>
#include <QDesktopServices>
#include <QDialog>
#include <QDialogButtonBox>
#include <QFileDialog>
#include <QFontDatabase>
#include <QImageReader>
#include <QLabel>
#include <QLineEdit>
#include <QListWidget>
#include <QMenuBar>
#include <QMessageBox>
#include <QPdfDocument>
#include <QPushButton>
#include <QRegularExpression>
#include <QResizeEvent>
#include <QSaveFile>
#include <QScopeGuard>
#include <QScopedValueRollback>
#include <QScrollBar>
#include <QShortcut>
#include <QSplitter>
#include <QStackedWidget>
#include <QStatusBar>
#include <QStyle>
#include <QTabBar>
#include <QTextEdit>
#include <QToolButton>
#include <QTreeWidget>

namespace CosetUi {
constexpr int FileId = Qt::UserRole;
constexpr int Path = Qt::UserRole + 1;
constexpr int Line = Qt::UserRole + 2;

// QTabBar remains authoritative for order, active file and shortcuts in every
// mode. Keep the current filename legible even when the splitter is narrow.
class DocumentStrip final : public QStackedWidget {
public:
    DocumentStrip(QTabBar *bar, Window *window) : tabs(bar) {
        setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
        single = pathLabel(true);
        single->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
        addWidget(single);
        addWidget(tabs);
        compact = new QToolButton;
        compact->setObjectName("openFilesMenu");
        compact->setAutoRaise(true);
        compact->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
        compact->setPopupMode(QToolButton::InstantPopup);
        compact->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
        compact->setIconSize(QSize(18, 18));
        auto menu = new QMenu(compact);
        compact->setMenu(menu);
        addWidget(compact);
        connect(menu, &QMenu::aboutToShow, this, [this, window, menu] {
            menu->clear();
            for (int i = 0; i < tabs->count(); ++i) {
                const auto id = tabs->tabData(i).toString();
                const auto path = tabs->tabToolTip(i);
                auto action =
                    menu->addAction(fileSymbol(path), QString(path).replace("&", "&&"), window, [window, id] {
                        if (window->openIds().contains(id))
                            window->openFile(id);
                    });
                action->setCheckable(true);
                action->setChecked(i == tabs->currentIndex());
            }
            const auto id = window->activeId();
            menu->addSeparator();
            menu->addAction("Close Tab", window, [window, id] {
                if (window->openIds().size() > 1)
                    window->closeTab(id);
            });
        });
    }
    void refresh() {
        const auto path = tabs->currentIndex() >= 0 ? tabs->tabToolTip(tabs->currentIndex()) : QString();
        single->setText(path);
        single->update(); // The file icon is in the margin, outside QLabel’s text rectangle.
        single->setToolTip(Qt::convertFromPlainText(path));
        compact->setText(QFileInfo(path).fileName());
        compact->setAccessibleName("Open files, " + path);
        compact->setToolTip(Qt::convertFromPlainText(path));
        compact->setIcon(fileSymbol(path));
        choose();
    }

protected:
    void resizeEvent(QResizeEvent *event) override {
        QStackedWidget::resizeEvent(event);
        choose();
    }

private:
    void choose() {
        if (tabs->count() <= 1)
            setCurrentWidget(single);
        else if (width() < qMin(tabs->sizeHint().width(),
                                tabs->count() * (fontMetrics().horizontalAdvance("main.tex") + 48)))
            setCurrentWidget(compact);
        else
            setCurrentWidget(tabs);
    }
    QTabBar *tabs;
    QLabel *single;
    QToolButton *compact;
};

void newWindow(const QString &folder) {
    if (auto library = Library::current()) {
        library->open(folder);
        return;
    }
    auto *other = new Window(folder);
    other->setAttribute(Qt::WA_DeleteOnClose);
    other->show();
}
} // namespace CosetUi
using namespace CosetUi;

Window::Window(const QString &folder) {
    setWindowTitle(QFileInfo(folder).fileName() + " — Coset");
    resize(1280, 790);
    setMinimumSize(820, 500);
    auto *content = new QWidget;
    auto *layout = stack(content);
    setCentralWidget(content);
    actions();
    toolbar(layout);
    title->setText(QFileInfo(folder).fileName());
    panes(layout);
    wire();
    discussions = new ReviewPane(this);
    people = new Roster(this);
    writing = new Writing(this);
    finder = new Search(this);
    vim = new VimInput(this);
    addLibraryTools(this);
    git = new GitPanel(this);
    branches = new Branches(this);
    versions = new History(this);
    projectFiles = new ProjectFiles(this);
    reading = new Reading(this);
    preferences = new Preferences(this);
    finishNavigator();
    menuBar()->addMenu(findChild<QMenu *>("buildMenu"));
    Support::install(this);
    finishMenu();
    state();
    project.open(folder);
}
Window::~Window() {
    people->leave();
    discussions->save();
    project.shutdown();
}
void Window::closeEvent(QCloseEvent *e) {
    if (projectFiles && projectFiles->importing()) {
        feedback("Wait for the selected files to finish importing.");
        e->ignore();
        return;
    }
    if (project.exporting() || output->busy()) {
        feedback("Wait for the paper export to finish.");
        e->ignore();
        return;
    }
    if (blockedEdit &&
        QMessageBox::warning(this, "Unsaved text",
                             "The last edit couldn’t be recorded. Copy the text before closing this window.",
                             QMessageBox::Cancel | QMessageBox::Discard,
                             QMessageBox::Cancel) != QMessageBox::Discard) {
        e->ignore();
        return;
    }
    if (!discussions->save() &&
        QMessageBox::warning(this, "Draft not saved",
                             "Couldn’t save your discussion drafts. Close and discard the unsaved changes?",
                             QMessageBox::Cancel | QMessageBox::Discard,
                             QMessageBox::Cancel) != QMessageBox::Discard) {
        e->ignore();
        return;
    }
    people->leave();
    debounce.stop();
    typesetter.reset();
    project.shutdown();
    QMainWindow::closeEvent(e);
}

void Window::actions() {
    auto *file = menuBar()->addMenu("&File");
    file->setObjectName("fileMenu");
    file->addAction("&Open Folder…", QKeySequence::Open, this,
                    [this] {
                        auto path = QFileDialog::getExistingDirectory(this, "Open a LaTeX Project");
                        if (!path.isEmpty())
                            newWindow(path);
                    })
        ->setObjectName("openFolder");
    file->addAction("&Save", QKeySequence::Save, &project, &Project::flush);
    output = new PdfOutput(this, file);
    file->addAction("Duplicate Project…", this, [this] { offerPaper(true); });
    privateCopy = file->addAction(Features::workspaceUI()["privateCopy"].toString(), &project,
                                  &Project::savePrivateCopy);
    privateCopy->setObjectName("savePrivateCopy");
    privateCopy->setToolTip(Features::workspaceUI()["privateCopyHelp"].toString());
    connect(&project, &Project::privateCopySaved, this, [this](const QString &folder) {
        auto saved = new QMessageBox(QMessageBox::Information, "Private Copy Saved",
                                     "Saved the local source and figures in Recovered Files.",
                                     QMessageBox::Close, this);
        saved->setObjectName("savedPrivateCopy");
        saved->setTextFormat(Qt::PlainText);
        saved->setAttribute(Qt::WA_DeleteOnClose);
        saved->setInformativeText(folder);
        auto open = saved->addButton("Show Folder", QMessageBox::ActionRole);
        connect(open, &QPushButton::clicked, saved,
                [folder] { QDesktopServices::openUrl(QUrl::fromLocalFile(folder)); });
        saved->open();
    });
    file->addAction("Export Paper…", this, [this] { offerPaper(false); });
    connect(&project, &Project::duplicated, this, [](const QString &folder) { newWindow(folder); });
    connect(&project, &Project::exported, this,
            [this](const QString &file) { feedback("Exported " + QFileInfo(file).fileName()); });
    file->addSeparator();
    file->addAction("&Close Tab", QKeySequence::Close, this, [this] { closeTab(selected); });
    file->addAction("Close Window", QKeySequence("Ctrl+Shift+W"), this, &QWidget::close);
    file->addAction("&Quit", QKeySequence::Quit, qApp, &QApplication::closeAllWindows);
    auto *edit = menuBar()->addMenu("&Edit");
    edit->setObjectName("editMenu");
    auto action = [this, edit](QString name, QKeySequence::StandardKey key) {
        return edit->addAction(name, QKeySequence(key), this, [this, key] { routeEdit(key); });
    };
    undoAction = action("&Undo", QKeySequence::Undo);
    redoAction = action("&Redo", QKeySequence::Redo);
    edit->addSeparator();
    action("Cu&t", QKeySequence::Cut);
    action("&Copy", QKeySequence::Copy)->setObjectName("copySelection");
    action("&Paste", QKeySequence::Paste);
    action("Select &All", QKeySequence::SelectAll);
    connect(edit, &QMenu::aboutToShow, this, [this] {
        QWidget *target = focusWidget();
        if (auto line = qobject_cast<QLineEdit *>(target)) {
            undoAction->setEnabled(line->isUndoAvailable());
            redoAction->setEnabled(line->isRedoAvailable());
        } else if (target != editor &&
                   (qobject_cast<QTextEdit *>(target) || qobject_cast<QPlainTextEdit *>(target))) {
            auto doc = qobject_cast<QTextEdit *>(target) ? qobject_cast<QTextEdit *>(target)->document()
                                                         : qobject_cast<QPlainTextEdit *>(target)->document();
            undoAction->setEnabled(doc->isUndoAvailable());
            redoAction->setEnabled(doc->isRedoAvailable());
        } else if (target != editor) {
            undoAction->setEnabled(false);
            redoAction->setEnabled(false);
        } else
            state();
    });
    connect(edit, &QMenu::aboutToHide, this, [this] { QTimer::singleShot(0, this, [this] { state(); }); });
    edit->addSeparator();
    edit->addAction("&Find…", QKeySequence::Find, this,
                    [this] {
                        if (focusInPdf())
                            findPdf();
                        else
                            findSource();
                    })
        ->setObjectName("find");
    edit->addAction(Features::workspaceUI()["reading"].toObject()["findPDF"].toString() + "…", this,
                    &Window::findPdf);
    auto *view = menuBar()->addMenu("&View");
    view->setObjectName("viewMenu");
    auto *go = menuBar()->addMenu("&Go");
    go->setObjectName("goMenu");
    go->addAction("Back", QKeySequence("Alt+Left"), this, [this] {
          if (focusInPdf() && preview->hasBack())
              preview->goBack();
          else
              revisit(false);
      })->setObjectName("back");
    go->addAction("Forward", QKeySequence("Alt+Right"), this, [this] {
          revisit(true);
      })->setObjectName("forward");
    go->addSeparator();
    const auto commands = Features::workspaceUI()["reading"].toObject();
    auto cycle = [this](bool backward) {
        const auto result = Features::call({{"feature", "adjacentTab"},
                                            {"current", tabs->currentIndex()},
                                            {"count", tabs->count()},
                                            {"backward", backward}});
        const int next = result.value("index").toInt(-1);
        if (next >= 0 && next < tabs->count())
            tabs->setCurrentIndex(next);
    };
    go->addAction(commands["nextTab"].toString(), QKeySequence("Ctrl+PgDown"), this, [cycle] {
          cycle(false);
      })->setObjectName("nextTab");
    go->addAction(commands["previousTab"].toString(), QKeySequence("Ctrl+PgUp"), this, [cycle] {
          cycle(true);
      })->setObjectName("previousTab");
    go->addSeparator();
    showFiles = view->addAction("Project &Sidebar", QKeySequence("Ctrl+Alt+S"), this, [this] {
        sidebar->setVisible(showFiles->isChecked());
        emit panelChanged(showFiles->isChecked() ? currentPanel() : QString());
    });
    showFiles->setCheckable(true);
    showFiles->setChecked(true);
    view->addSeparator();
    const auto &ui = Features::workspaceUI();
    layoutActions = new QActionGroup(this);
    for (const auto &choice : ui["layouts"].toArray()) {
        const auto item = choice.toObject();
        const auto id = item["id"].toInt();
        const auto name = item["title"].toString();
        auto *action =
            view->addAction(symbol(item["icon"].toString()), name, QKeySequence(item["shortcut"].toString()),
                            this, [this, id] { showLayout(id); });
        action->setIconVisibleInMenu(false);
        action->setObjectName("layout-" + item["icon"].toString());
        action->setCheckable(true);
        action->setData(id);
        layoutActions->addAction(action);
        action->setChecked(mode == id);
        modes.insert(id, action);
    }
    view->addSeparator();
    const auto readingUI = ui["reading"].toObject();
    const auto factor = readingUI["step"].toDouble();
    auto plus = view->addAction(readingUI["zoomIn"].toString(), QKeySequence::ZoomIn, this,
                                [this, factor] { preview->zoomBy(factor); });
    auto minus = view->addAction(readingUI["zoomOut"].toString(), QKeySequence::ZoomOut, this,
                                 [this, factor] { preview->zoomBy(1. / factor); });
    plus->setObjectName("zoomIn");
    minus->setObjectName("zoomOut");
    for (const auto &v : readingUI["fit"].toArray()) {
        auto fit = v.toObject();
        auto id = fit["id"].toString();
        auto a = view->addAction(fit["title"].toString(), this, [this, id] {
            if (id == "width")
                preview->fitWidth();
            else if (id == "page")
                preview->setPercent(-1);
            else if (id == "actual")
                preview->setPercent(100);
        });
        if (id == "width")
            a->setShortcut(QKeySequence("Ctrl+0"));
        a->setObjectName("fit-" + id);
    }
    go->addAction(readingUI["jump"].toString(), Features::shortcut("jump"), this, [this] {
          auto c = editor->textCursor();
          jumpToPdf(c.blockNumber() + 1, c.positionInBlock(), editor->cursorHeight());
      })->setObjectName("jump");
    menuBar()->addMenu("&Source")->setObjectName("sourceMenu");
    menuBar()->addMenu("&Project")->setObjectName("projectMenu");
    auto *buildMenu = new QMenu("&Build", this);
    buildMenu->setObjectName("buildMenu");
    buildAction = buildMenu->addAction("&" + ui["typeset"].toString(), Features::shortcut("typeset"), this,
                                       [this] { typeset(true); });
    buildMenu->addAction("Show &Issues", this, [this] { showPanel("issues"); });
    buildMenu->addAction("Build &Log", QKeySequence("Ctrl+Shift+L"), this, &Window::showBuildLog)
        ->setObjectName("log");
}

void Window::toolbar(QVBoxLayout *layout) {
    auto top = surface(Surface::Header);
    top->setObjectName("tools");
    layout->addWidget(top);
    auto row = new QHBoxLayout(top);
    row->setSpacing(5);
    row->setContentsMargins(10, 8, 10, 9);
    // The host owns the widgets. The shared declaration owns their placement.
    const auto &ui = Features::workspaceUI();
    for (const auto &slot : ui["toolbar"].toArray()) {
        const auto key = slot.toString();
        if (key == "sidebar") {
            auto toggle = tool(symbol("sidebar"), "Project sidebar (Ctrl+Alt+S)");
            toggle->setObjectName("toggleSidebar");
            toggle->setCheckable(true);
            toggle->setChecked(true);
            toggle->setFixedSize(34, 34);
            connect(toggle, &QToolButton::clicked, showFiles, &QAction::trigger);
            connect(showFiles, &QAction::toggled, toggle, &QToolButton::setChecked);
            row->addWidget(toggle);
            projectsButton = tool(symbol("folder"), "Open folder (Ctrl+O)");
            projectsButton->setObjectName("openToolbar");
            projectsButton->setText(Library::current() ? "Projects" : "Open");
            projectsButton->setMinimumSize(34, 34);
            projectsButton->setMaximumWidth(QWIDGETSIZE_MAX);
            connect(projectsButton, &QToolButton::clicked, findChild<QAction *>("openFolder"),
                    &QAction::trigger);
            row->addWidget(projectsButton);
            auto separator = new QFrame;
            separator->setFrameShape(QFrame::VLine);
            separator->setFixedSize(1, 22);
            separator->setStyleSheet("background:palette(midlight);border:none;");
            row->addSpacing(3);
            row->addWidget(separator);
            row->addSpacing(3);
        } else if (key == "heading") {
            backButton = tool(symbol("back"), "Back (Alt+Left)");
            forwardButton = tool(symbol("forward"), "Forward (Alt+Right)");
            for (auto button : {backButton, forwardButton}) {
                button->setFixedWidth(28);
                row->addWidget(button);
            }
            connect(backButton, &QToolButton::clicked, this, [this] { revisit(false); });
            connect(forwardButton, &QToolButton::clicked, this, [this] { revisit(true); });
            updateNavigation();
            row->addSpacing(4);
            title = pathLabel();
            title->setObjectName("projectTitle");
            title->setSizePolicy(QSizePolicy::Preferred, QSizePolicy::Preferred);
            title->setMaximumWidth(360);
            title->setMinimumWidth(48);
            row->addWidget(title);
            branchTools = new QHBoxLayout;
            row->addLayout(branchTools);
            row->addWidget(buildStatus());
        } else if (key == "space") {
            row->addStretch();
        } else if (key == "people") {
            peopleTools = new QHBoxLayout;
            peopleTools->setSpacing(4);
            row->addLayout(peopleTools);
        } else if (key == "writingMode") {
            writingMode = tool(symbol("edit"), Features::hint(ui["editing"].toString(), "writingMode"));
            writingMode->setObjectName("editing");
            auto action = new QAction(writingMode->icon(), "Suggest Changes", this);
            action->setToolTip(writingMode->toolTip());
            action->setShortcut(Features::shortcut("writingMode"));
            action->setCheckable(true);
            action->setIconVisibleInMenu(false);
            action->setEnabled(false);
            writingMode->setDefaultAction(action);
            row->addWidget(writingMode);
        } else if (key == "layout") {
            row->addSpacing(5);
            row->addWidget(layoutSelector(layoutActions, ui["layoutTitle"].toString()));
        } else if (key == "typeset") {
            row->addSpacing(6);
            auto run = new QPushButton(symbol("play"), ui["typeset"].toString());
            run->setProperty("primary", true);
            run->setObjectName("typeset");
            run->setMinimumHeight(34);
            run->setIconSize(QSize(14, 14));
            auto font = run->font();
            font.setWeight(QFont::DemiBold);
            run->setFont(font);
            run->setToolTip(Features::hint(ui["fullBuild"].toString(), "typeset"));
            connect(run, &QPushButton::clicked, buildAction, &QAction::trigger);
            connect(buildAction, &QAction::enabledChanged, run, &QPushButton::setEnabled);
            row->addWidget(run);
        } else if (key == "share") {
            row->addSpacing(3);
            auto exportFile = tool(symbol("save"), Features::hint(ui["exportPDF"].toString(), "exportPDF"));
            exportFile->setFixedSize(42, 34);
            output->attach(exportFile);
            row->addWidget(exportFile);
        }
    }
    // The toolbar exposes all desktop menus, including their shortcuts.
    appMenu = tool(symbol("menu"), "Main menu (F10)");
    appMenu->setObjectName("appMenu");
    appMenu->setFixedSize(34, 34);
    row->addWidget(appMenu);
    outsideReview = new OutsidePresenter(this);
    notice = surface(Surface::Notice);
    layout->addWidget(notice);
    row = new QHBoxLayout(notice);
    row->setSpacing(9);
    row->setContentsMargins(14, 6, 14, 7);
    notice->setObjectName("notice");
    notice->hide();
    noticeText = pathLabel();
    noticeText->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    row->addWidget(noticeText, 1);
    recover = new QToolButton;
    recover->setDefaultAction(privateCopy);
    row->addWidget(recover);
    recheck = new QToolButton;
    recheck->setObjectName("recheckCheckout");
    connect(recheck, &QToolButton::clicked, this, [this] {
        if (project.serviceStatus().value("switchPending").toBool())
            branches->change("retryBranch");
        else
            project.flush();
    });
    row->addWidget(recheck);
    review = new QPushButton("Review…");
    review->setObjectName("review");
    review->setAccessibleName("Review external changes");
    review->setProperty("primary", true);
    review->setMinimumSize(94, 30);
    row->addWidget(review);
    connect(review, &QPushButton::clicked, this, &Window::reviewExternal);
}

void Window::reviewExternal() {
    if (review->isEnabled() && !review->isHidden())
        outsideReview->open();
}

void Window::finishMenu() {
    // Reuse the menus themselves. Dynamic commands, shortcuts and checked
    // state stay in sync when the traditional menu bar is turned back on.
    auto menu = new QMenu(appMenu);
    appMenu->setPopupMode(QToolButton::InstantPopup);
    appMenu->setMenu(menu);
    auto bar = menuBar();
    menu->addActions(bar->actions());
    addActions(bar->actions());
    auto view = findChild<QMenu *>("viewMenu");
    view->addSeparator();
    auto show = view->addAction("Show Menu Bar");
    show->setCheckable(true);
    show->setObjectName("showMenuBar");
    show->setChecked(Settings().value("window/menuBar", false).toBool());
    bar->setVisible(show->isChecked());
    appMenu->setVisible(!show->isChecked());
    connect(show, &QAction::toggled, this, [this, bar](bool visible) {
        Settings().setValue("window/menuBar", visible);
        bar->setVisible(visible);
        appMenu->setVisible(!visible);
    });
    // A hidden menu bar no longer handles Alt+letter. Scope the shortcuts to
    // the visible menu button so the classic bar can use Qt's own mnemonics.
    for (auto action : bar->actions()) {
        auto key = QKeySequence::mnemonic(action->text());
        auto child = action->menu();
        if (!child || key.isEmpty())
            continue;
        auto shortcut = new QShortcut(key, appMenu);
        connect(shortcut, &QShortcut::activated, child, [this, child] {
            child->popup(appMenu->mapToGlobal(
                QPoint(appMenu->width() - child->sizeHint().width(), appMenu->height())));
            if (!child->actions().isEmpty())
                child->setActiveAction(child->actions().first());
        });
    }
    auto shortcut = new QShortcut(QKeySequence(Qt::Key_F10), appMenu);
    connect(shortcut, &QShortcut::activated, appMenu, &QToolButton::showMenu);
}

void Window::resizeEvent(QResizeEvent *event) {
    QMainWindow::resizeEvent(event);
    const int width = event->size().width();
    const bool wide = width >= 1030;
    people->setVisibleLimit(width < 920 ? 1 : width < 1120 ? 2 : 4);
    projectsButton->setToolButtonStyle(wide ? Qt::ToolButtonTextBesideIcon : Qt::ToolButtonIconOnly);
    backButton->setVisible(wide);
    forwardButton->setVisible(wide);
}

void Window::updateNavigation() {
    backButton->setEnabled(!past.isEmpty());
    forwardButton->setEnabled(!future.isEmpty());
}

void Window::panes(QVBoxLayout *layout) {
    split = new QSplitter(this);
    split->setChildrenCollapsible(false);
    split->setHandleWidth(1);
    sidebar = surface(Surface::Rail);
    sidebar->setObjectName("navigator");
    sidebar->setMinimumWidth(235);
    auto *side = stack(sidebar);
    bar(side, panelBar)->setFixedHeight(42);
    panelBar->setContentsMargins(6, 3, 6, 3);
    panelBar->setSpacing(1);
    panelBar->addStretch();
    panels = new QStackedWidget;
    panelGroup = new QButtonGroup(this);
    side->addWidget(panels, 1);
    auto makeList = [this](const QString &key) {
        const auto panes = Features::workspaceUI()["sidebar"].toObject()["panes"].toArray();
        QString heading;
        for (const auto &pane : panes)
            if (pane.toObject()["id"] == key)
                heading = pane.toObject()["title"].toString();
        auto pane = new QWidget;
        auto body = stack(pane);
        QHBoxLayout *row;
        bar(body, row)->setFixedHeight(38);
        row->addWidget(label(heading, true));
        if (key == "files")
            fileTools = row;
        auto t = tree(heading);
        body->addWidget(t, 1);
        addPanel(key, pane);
        return t;
    };
    files = makeList("files");
    files->setObjectName("files");
    sections = makeList("outline");
    sections->setObjectName("outline");
    split->addWidget(sidebar);
    sourcePane = new QWidget;
    sourcePane->setMinimumWidth(260);
    auto source = stack(sourcePane);
    auto row = paneHeader(source);
    sourceTools = row;
    tabs = new QTabBar;
    tabs->setObjectName("filesOpen");
    tabs->setExpanding(false);
    tabs->setMovable(true);
    tabs->setElideMode(Qt::ElideMiddle);
    tabs->setDrawBase(false);
    tabs->setDocumentMode(true);
    tabs->setTabsClosable(true);
    tabs->setUsesScrollButtons(true);
    tabs->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    documents = new DocumentStrip(tabs, this);
    row->addWidget(documents, 1);
    connect(tabs, &QTabBar::currentChanged, this, [this](int i) {
        if (i >= 0)
            openFile(tabs->tabData(i).toString());
    });
    connect(tabs, &QTabBar::tabCloseRequested, this,
            [this](int i) { closeTab(tabs->tabData(i).toString()); });
    connect(&project, &Project::branchChanging, this, [this] {
        past.clear();
        future.clear();
        updateNavigation();
        positions.clear();
    });
    const auto readingUI = Features::workspaceUI()["reading"].toObject();
    auto find = tool(symbol("find"), readingUI["find"].toString() + " (Ctrl+F)");
    connect(find, &QToolButton::clicked, this, &Window::findSource);
    row->addWidget(find);
    jump = tool(symbol("jump"), Features::hint(readingUI["jump"].toString(), "jump"));
    connect(jump, &QToolButton::clicked, findChild<QAction *>("jump"), &QAction::trigger);
    row->addWidget(jump);
    editor = new Editor;
    editor->setReadOnly(true);
    findBar = new SourceFind(editor, readingUI["find"].toString());
    connect(findBar, &SourceFind::noMatches, this, [this] { feedback("No matches"); });
    source->addWidget(findBar);
    source->addWidget(editor, 1);
    split->addWidget(sourcePane);
    pdfPane = new QWidget;
    pdfPane->setMinimumWidth(240);
    auto pdf = stack(pdfPane);
    row = paneHeader(pdf);
    row->setSpacing(1);
    row->setContentsMargins(6, 4, 6, 5);
    prev = tool(symbol("up"), readingUI["previous"].toString());
    next = tool(symbol("down"), readingUI["next"].toString());
    pdfTools = new QHBoxLayout;
    pdfTools->setSpacing(1);
    auto popup = [](QString name) {
        auto button = new QToolButton;
        button->setAccessibleName(name);
        button->setToolTip(name);
        button->setAutoRaise(true);
        button->setPopupMode(QToolButton::InstantPopup);
        button->setMenu(new QMenu(button));
        button->setFixedHeight(30);
        button->setSizePolicy(QSizePolicy::Minimum, QSizePolicy::Fixed);
        return button;
    };
    page = popup(readingUI["goToPage"].toString());
    page->setObjectName("pageMenu");
    page->setText("—");
    page->setEnabled(false);
    connect(page->menu(), &QMenu::aboutToShow, this, [this] {
        auto menu = page->menu();
        menu->clear();
        menu->addAction(findChild<QAction *>("goToPage"));
        menu->addSeparator();
        const auto groups = Features::call({{"feature", "pageRanges"}, {"pages", preview->pageCount()}})
                                .value("groups")
                                .toArray();
        for (const auto &v : groups) {
            const auto part = v.toObject();
            const auto first = part["first"].toInt(), last = part["last"].toInt();
            auto group = groups.size() > 1 ? menu->addMenu(QString("%1–%2").arg(first).arg(last)) : menu;
            for (int n = first; n <= last; ++n) {
                auto a =
                    group->addAction(QString("Page %1").arg(n), this, [this, n] { reading->turn(n - 1); });
                a->setCheckable(true);
                a->setChecked(preview->pageNumber() == n);
            }
        }
    });
    auto smaller = tool(symbol("minus"), readingUI["zoomOut"].toString() + " (Ctrl+−)");
    auto larger = tool(symbol("plus"), readingUI["zoomIn"].toString() + " (Ctrl++)");
    zoom = popup(readingUI["zoom"].toString());
    zoom->setObjectName("zoomMenu");
    zoom->setEnabled(false);
    for (const auto &v : readingUI["fit"].toArray())
        zoom->menu()->addAction(findChild<QAction *>("fit-" + v.toObject()["id"].toString()));
    zoom->menu()->addSeparator();
    for (const auto &value : readingUI["percentages"].toArray()) {
        const auto n = value.toInt();
        zoom->menu()->addAction(QString("%1%").arg(n), this, [this, n] { preview->setPercent(n); });
    }
    for (const auto &group : readingUI["groups"].toArray()) {
        if (row->count())
            row->addStretch();
        if (group == "follow") {
            row->addLayout(pdfTools);
        } else if (group == "pages") {
            row->addWidget(prev);
            row->addWidget(page);
            row->addWidget(next);
        } else if (group == "zoom") {
            row->addWidget(smaller);
            row->addWidget(zoom);
            row->addWidget(larger);
        }
    }
    for (auto button : {prev, next, smaller, larger}) {
        button->setMinimumWidth(19);
        button->setSizePolicy(QSizePolicy::Preferred, QSizePolicy::Fixed);
    }
    preview = new Preview;
    auto searchPdf = bar(pdf, row);
    searchPdf->setObjectName("pdfFindBar");
    searchPdf->hide();
    pdfQuery = new QLineEdit;
    pdfQuery->setObjectName("pdfQuery");
    pdfQuery->setClearButtonEnabled(true);
    pdfQuery->setPlaceholderText(readingUI["findPDF"].toString());
    row->addWidget(pdfQuery, 1);
    auto previousMatch = tool(symbol("up"), readingUI["previousMatch"].toString());
    auto nextMatch = tool(symbol("down"), readingUI["nextMatch"].toString());
    auto dismissSearch = tool(symbol("close"), readingUI["closeSearch"].toString() + " (Esc)");
    row->addWidget(previousMatch);
    row->addWidget(nextMatch);
    row->addWidget(dismissSearch);
    auto match = [this](int step) { stepPdfMatch(step); };
    connect(previousMatch, &QToolButton::clicked, this, [match] { match(-1); });
    connect(nextMatch, &QToolButton::clicked, this, [match] { match(1); });
    connect(pdfQuery, &QLineEdit::returnPressed, this,
            [match] { match(QApplication::keyboardModifiers().testFlag(Qt::ShiftModifier) ? -1 : 1); });
    connect(pdfQuery, &QLineEdit::textEdited, this, [this] { preview->clearSelection(); });
    connect(dismissSearch, &QToolButton::clicked, this, [this, searchPdf] {
        searchPdf->hide();
        preview->clearSelection();
        preview->setFocus();
    });
    searchPdf->addAction("Close PDF search", QKeySequence(Qt::Key_Escape), dismissSearch, &QToolButton::click)
        ->setShortcutContext(Qt::WidgetWithChildrenShortcut);
    pdf->addWidget(preview, 1);
    connect(smaller, &QToolButton::clicked, findChild<QAction *>("zoomOut"), &QAction::trigger);
    connect(larger, &QToolButton::clicked, findChild<QAction *>("zoomIn"), &QAction::trigger);
    smaller->setEnabled(false);
    larger->setEnabled(false);
    connect(preview, &Preview::viewChanged, this, [this, smaller, larger] {
        smaller->setEnabled(preview->pageCount() > 0);
        larger->setEnabled(preview->pageCount() > 0);
    });
    connect(prev, &QToolButton::clicked, this, [this] { reading->turn(preview->pageNumber() - 2); });
    connect(next, &QToolButton::clicked, this, [this] { reading->turn(preview->pageNumber()); });
    split->addWidget(pdfPane);
    for (int idx = 1; idx < split->count(); ++idx)
        split->handle(idx)->setStyleSheet("background: palette(midlight);");
    split->setStretchFactor(0, 0);
    split->setStretchFactor(1, 1);
    split->setStretchFactor(2, 1);
    split->setSizes({252, 514, 512});
    layout->addWidget(split, 1);
    stateText = new QToolButton;
    stateText->setAutoRaise(true);
    stateText->setText("Opening…");
    stateText->setObjectName("saveStatus");
    connect(stateText, &QToolButton::clicked, this, [this] {
        if (project.saveStatus()["review"].toBool() && review->isEnabled() && !review->isHidden())
            reviewExternal();
        else
            showSyncStatus(this);
    });
    position = new QToolButton;
    position->setAutoRaise(true);
    position->setAccessibleName("Go to line");
    position->setToolTip("Go to line (Ctrl+L)");
    connect(position, &QToolButton::clicked, this, [this] { reading->line(); });
    statusBar()->setSizeGripEnabled(false);
    statusBar()->addWidget(position);
    statusBar()->addPermanentWidget(stateText);
    statusBar()->setContentsMargins(8, 1, 10, 1);
    statusBar()->setStyleSheet(
        "QStatusBar { border-top: 1px solid palette(midlight); background: palette(base); }");
    prev->setEnabled(false);
    next->setEnabled(false);
    jump->setEnabled(false);
}

void Window::wire() {
    typesetter.useLivePreview();
    debounce.setSingleShot(true);
    connect(&debounce, &QTimer::timeout, this, [this] { typeset(false); });
    connect(&project, &Project::beforeRefresh, this, [this] {
        if (reading)
            reading->captureBeforeEdit();
        if (selected.isEmpty() || blockedEdit)
            return;
        auto c = editor->textCursor();
        anchor = project.mark(selected, editor->rawPoint(c.anchor()), editor->rawPoint(c.position()));
    });
    connect(&project, &Project::refreshed, this, &Window::refresh);
    debounce.setTimerType(Qt::PreciseTimer);
    connect(&typesetter, &Typesetter::pageReady, preview, &Preview::showPages);
    auto focus = [this] {
        const auto file = project.file(selected);
        typesetter.anticipate(file && projectFiles && projectFiles->automatic() ? file->path : QString(),
                              editor->textCursor().blockNumber() + 1);
    };
    connect(this, &Window::fileOpened, this, focus);
    connect(editor, &Editor::cursorPositionChanged, this, focus);
    connect(&project, &Project::changed, this, [this](bool incoming, bool removing) {
        const auto busy = typesetter.busy();
        typesetter.invalidate();
        stale = true;
        jump->setEnabled(false);
        if (!project.hasAssets() || !projectFiles->automatic()) {
            debounce.stop();
            preview->discardPages();
            return;
        }
        bool requested = false;
        const bool isolated = !incoming && (!cadence.isValid() || cadence.elapsed() > 350);
        if (!incoming)
            cadence.start();
        // Keep the old page through a Vim change or the gap between a
        // selected paragraph being deleted and its replacement being pasted.
        if (!incoming && !removing && !replacing && !previewHeld && mode != 0 && typesetter.current()) {
            int from, to;
            if (typesetter.readiness(&from, &to) & 2) {
                auto [first, last] = preview->visiblePages();
                if (first >= 0 && (to < 0 || last <= to))
                    requested = typesetter.preview(project.snapshot(), qMax(first, from), last);
            }
        }
        auto delay = typesetter.delay(incoming && typesetter.current(), removing, busy, requested, isolated);
        if (delay >= 0 || !debounce.isActive())
            debounce.start(qMax(0, delay));
    });
    connect(&project, &Project::stateChanged, this, &Window::state);
    connect(&project, &Project::problem, this, &Window::feedback);
    connect(editor, &Editor::replace, this,
            [this](int start, const QString &oldText, const QString &newText, qint64 group) {
                if (reading)
                    reading->captureBeforeEdit();
                const bool accepted = writing->replace(start, oldText, newText, group);
                if (project.ready() && project.file(selected)) {
                    const auto &text = project.file(selected)->text;
                    if (!accepted || text != editor->source()) {
                        editor->display(text, false);
                        editor->selectRaw(start, start);
                        editor->newGroup();
                    }
                } else if (!accepted) {
                    blockedEdit = true;
                    editor->setReadOnly(true);
                    files->setEnabled(false);
                    sections->setEnabled(false);
                    state();
                }
            });
    connect(editor, &Editor::undoStep, this, &Window::history);
    connect(editor, &Editor::cursorPositionChanged, this, [this] {
        auto c = editor->textCursor();
        position->setText(QString("Ln %1, Col %2").arg(c.blockNumber() + 1).arg(c.positionInBlock() + 1));
    });
    connect(editor, &Editor::navigate, this, &Window::jumpToPdf);
    connect(preview, &Preview::locate, this, &Window::jumpToSource);
    connect(preview, &Preview::viewChanged, this, [this] {
        const int n = preview->pageNumber(), total = preview->pageCount();
        page->setText(total ? QString("%1 of %2").arg(n).arg(total) : "—");
        page->setEnabled(total > 0);
        zoom->setEnabled(total > 0);
        zoom->setText(QString::number(preview->percent()) + "%");
        prev->setEnabled(n > 1);
        next->setEnabled(n < total);
    });
    connect(files, &QTreeWidget::currentItemChanged, this, [this](QTreeWidgetItem *item) {
        if (!item)
            return;
        const QString id = item->data(0, FileId).toString();
        if (project.file(id) && selected != id)
            openFile(id);
    });
    auto visitSection = [this](QTreeWidgetItem *item) {
        if (!item || !item->data(0, FileId).isValid())
            return;
        const auto id = item->data(0, FileId).toString();
        int line = item->data(0, Line).toInt();
        remember();
        showSource();
        openFile(id);
        editor->jump(line, .25);
        editor->setFocus();
    };
    connect(sections, &QTreeWidget::itemClicked, this, visitSection);
    connect(sections, &QTreeWidget::itemActivated, this, visitSection);
    connect(&typesetter, &Typesetter::preparing, preview, &Preview::buildActivity);
    connect(&typesetter, &Typesetter::completed, this, [this] {
        if (!preview->publish(typesetter.current())) {
            feedback("Could not display the new PDF");
            return;
        }
        stale = false;
        preview->placeholder({});
        updateDiagnostics();
        jump->setEnabled(true);
        state();
    });
    connect(&typesetter, &Typesetter::verified, this, [this] { updateDiagnostics(); });
    auto notice = new Support::TeXNotice(this);
    connect(&typesetter, &Typesetter::failed, this, [this, notice](const QString &reason) {
        preview->discardPages();
        const auto font = Support::missingECFont(reason);
        const auto issue = font.isEmpty() ? reason : "TeX Live couldn’t find the font " + font + ".";
        const auto needsTeX = notice->showFor(Support::texTools(), font);
        preview->placeholder(needsTeX ? QString() : issue);
        updateDiagnostics(needsTeX);
        state();
        if (!preview->isVisible() || preview->pageCount() > 0)
            feedback(issue);
    });
}

void Window::refresh() {
    if (blockedEdit)
        return;
    if (first) {
        title->setText(QFileInfo(project.folder()).fileName());
        title->setToolTip(project.folder());
    }
    {
        QSignalBlocker blocker(tabs);
        for (int i = tabs->count() - 1; i >= 0; --i) {
            const auto *f = project.file(tabs->tabData(i).toString());
            if (!f || !f->source())
                tabs->removeTab(i);
            else {
                tabs->setTabText(i, QFileInfo(f->path).fileName());
                tabs->setTabToolTip(i, f->path);
            }
        }
    }
    documents->refresh();
    QSignalBlocker blocker(files);
    auto scroll = files->verticalScrollBar()->value();
    QSet<QString> collapsed;
    for (QTreeWidgetItemIterator it(files); *it; ++it)
        if ((*it)->childCount() && !(*it)->isExpanded())
            collapsed.insert((*it)->data(0, Path).toString());
    files->clear();
    const auto &entries = project.files();
    const auto master = project.mainId();
    QString choice = project.file(selected) ? selected : master;
    QJsonArray metadata;
    for (const auto &f : entries)
        metadata.append(QJsonObject{{"id", f.id}, {"path", f.path}});
    const auto result =
        Features::call({{"feature", "sidebarFiles"}, {"files", metadata}, {"master", master}});
    QList<QTreeWidgetItem *> levels{files->invisibleRootItem()};
    for (const auto &value : result["rows"].toArray()) {
        const auto row = value.toObject();
        const int depth = row["level"].toInt(), index = row["index"].toInt(-1);
        if (depth < 0 || depth >= levels.size() || index >= entries.size())
            continue;
        levels.resize(depth + 1);
        auto item = new QTreeWidgetItem(levels.last(), {row["name"].toString()});
        if (index < 0) {
            const auto key = row["path"].toString() + '/';
            item->setData(0, Path, key);
            item->setIcon(0, symbol("directory"));
            item->setExpanded(!collapsed.contains(key));
            levels.append(item);
            continue;
        }
        const auto &f = entries.at(index);
        item->setData(0, FileId, f.id);
        item->setData(0, Path, f.path);
        item->setToolTip(0, f.path + (f.conflicted     ? " · Conflict"
                                      : f.id == master ? " · Main document"
                                                       : ""));
        if (f.id == master) {
            auto font = item->font(0);
            font.setWeight(QFont::DemiBold);
            item->setFont(0, font);
        }
        item->setIcon(0, symbol(f.path.endsWith(".bib", Qt::CaseInsensitive)   ? "bibliography"
                                : f.source()                                   ? "sourceFile"
                                : f.path.endsWith(".pdf", Qt::CaseInsensitive) ? "pdfFile"
                                                                               : "asset"));
        if (f.conflicted)
            item->setIcon(0, style()->standardIcon(QStyle::SP_MessageBoxWarning));
        if (choice.isEmpty() && f.source())
            choice = f.id;
        if (choice == f.id)
            files->setCurrentItem(item);
    }
    files->verticalScrollBar()->setValue(scroll);
    if (choice != selected || first)
        openFile(choice);
    else if (auto f = project.file(selected)) {
        auto mark = project.resolve(selected, anchor);
        editor->display(f->text, false);
        if (!mark.isEmpty())
            editor->selectRaw(mark["start"].toInt(), mark["end"].toInt());
    }
    anchor = {};
    first = false;
    state();
}

void Window::openFile(const QString &id) {
    const auto *file = project.file(id);
    if (blockedEdit)
        return;
    if (file && !file->source()) {
        QSignalBlocker block(files);
        QTreeWidgetItemIterator it(files);
        while (*it) {
            if ((*it)->data(0, FileId).toString() == selected) {
                files->setCurrentItem(*it);
                break;
            }
            ++it;
        }
        showAsset(*file);
        return;
    }
    if (mode == 2)
        showLayout(1);
    if (id != selected || first) {
        if (!selected.isEmpty() && project.file(selected)) {
            positions[selected] = here();
            if (!traversing)
                remember();
        }
        selected = id;
        openTab(id);
        editor->display(file ? file->text : QString(), true);
        if (file && positions.contains(id)) {
            const auto slot = positions.value(id);
            auto at = project.resolve(id, slot.mark);
            if (!at.isEmpty())
                editor->selectRaw(at["start"].toInt(), at["end"].toInt());
            editor->verticalScrollBar()->setValue(slot.scroll);
        }
        QSignalBlocker block(files);
        QTreeWidgetItemIterator it(files);
        while (*it) {
            if ((*it)->data(0, FileId).toString() == id) {
                files->setCurrentItem(*it);
                break;
            }
            ++it;
        }
        if (!file)
            feedback("No editable source files in this folder");
        emit fileOpened();
        state();
    }
    editor->setFocus();
}

void Window::state() {
    const auto *file = project.file(selected);
    editor->setReadOnly(!file || !project.canEdit() || blockedEdit);
    const auto history = file ? project.history(selected) : QJsonObject();
    undoAction->setEnabled(!editor->isReadOnly() && history["undo"].toBool());
    redoAction->setEnabled(!editor->isReadOnly() && history["redo"].toBool());
    const auto available =
        Features::toolbarAvailability(project.changingBranch(), project.canAct(), project.reviewer());
    layoutActions->setEnabled(available.layout);
    writingMode->defaultAction()->setEnabled(available.writingMode);
    buildAction->setEnabled(project.ready() && project.hasAssets());
    const auto outside = project.outsideSaves();
    auto warning = project.warning();
    if (blockedEdit)
        warning = "This edit couldn’t be saved. Copy your text before closing.";
    const bool ready = !blockedEdit && project.saved() && project.canAct() && !project.exporting();
    const auto message = outsideReview->update(outside, ready);
    review->setToolTip(outsideReview->help());
    if (warning.isEmpty())
        warning = message;
    noticeText->setText(warning);
    noticeText->setToolTip(warning);
    const auto status = project.serviceStatus();
    const auto pending = status["switchPending"].toBool(), blocked = status["checkoutBlocked"].toBool();
    privateCopy->setEnabled(!blockedEdit && project.canSavePrivateCopy());
    recover->setVisible(project.access().value("removed").toBool());
    recheck->setVisible(pending || blocked);
    recheck->setText(pending ? "Finish Switch" : "Check Again");
    recheck->setEnabled(project.ready() && !project.changingBranch());
    notice->setVisible(!warning.isEmpty());
    review->setVisible(!outside.isEmpty() && !pending && !blocked);
    review->setEnabled(ready);
    const auto indicator = project.saveStatus();
    const bool direct = ready && !outside.isEmpty() && indicator["review"].toBool();
    const auto help = direct ? tr("Review external changes") : tr("Save and sync status");
    stateText->setText(indicator.value("label").toString("Needs attention"));
    stateText->setToolTip(help);
    stateText->setAccessibleName(help);
}

void Window::holdPreview(bool pause) {
    if (previewHeld == pause)
        return;
    previewHeld = pause;
    if (pause)
        heldSince.start();
    if (!pause && stale && !replacing && project.hasAssets() && projectFiles->automatic())
        debounce.start(120);
}

void Window::typeset(bool clean) {
    if (!clean && projectFiles && !projectFiles->automatic())
        return;
    if (!clean && (replacing || (previewHeld && (!heldSince.isValid() || heldSince.elapsed() < 4000)))) {
        debounce.start(200);
        return;
    }
    debounce.stop();
    if (!project.ready() || !project.hasAssets())
        return;
    stale = true;
    jump->setEnabled(false);
    const auto file = project.file(selected);
    typesetter.anticipate(file && projectFiles->automatic() ? file->path : QString(),
                          editor->textCursor().blockNumber() + 1);
    typesetter.compile(project.snapshot(), clean);
}

void Window::showLayout(int index) {
    if (!modes.contains(index))
        return;
    if (reading)
        reading->layoutChanging(index);
    mode = index;
    modes[index]->setChecked(true);
    sourcePane->setVisible(index != 2);
    pdfPane->setVisible(index != 0);
    // Qt defers a splitter layout when a child is shown. Settle both panes
    // before converting a click's relative height into a scroll position.
    split->refresh();
    for (auto *pane : {sourcePane, pdfPane}) {
        if (pane->isVisible())
            pane->layout()->activate();
    }
    if (index != 2)
        editor->setFocus();
    else
        preview->setFocus();
    if (reading)
        reading->layoutReady();
}

void Window::feedback(const QString &text) {
    statusBar()->showMessage(fontMetrics().elidedText(text, Qt::ElideRight, width() - 180), 5500);
}

void Window::history(bool redo) {
    if (editor->isReadOnly())
        return;
    auto pos = project.undo(selected, redo);
    if (pos < 0)
        return;
    editor->display(project.file(selected)->text, false);
    editor->selectRaw(pos, pos);
    editor->setFocus();
}

void Window::jumpToPdf(int line, int column, double height) {
    reading->toPdf(line, column, height);
}
void Window::jumpToSource(int page, QPointF point, double height) {
    reading->toSource(page, point, height);
}

bool Window::focusInPdf() const {
    return mode == 2 || focusWidget() == preview || focusWidget() == pdfQuery ||
           preview->isAncestorOf(focusWidget());
}
void Window::findSource() {
    showSource();
    findBar->open();
}
void Window::stepPdfMatch(int direction) {
    if (!pdfQuery->isVisible()) {
        findPdf();
        return;
    }
    if (pdfQuery->text().isEmpty()) {
        preview->clearSelection();
        return;
    }
    reading->input(Reading::Paper);
    if (!preview->find(pdfQuery->text(), direction))
        feedback(Features::workspaceUI()["reading"].toObject()["noMatch"].toString());
}
void Window::findPdf() {
    if (mode == 0)
        showLayout(1);
    findChild<QWidget *>("pdfFindBar")->show();
    const auto chosen = preview->selection();
    if (!chosen.isEmpty() &&
        chosen.size() <= Features::workspaceUI()["reading"].toObject()["selectionLimit"].toInt())
        pdfQuery->setText(chosen.simplified());
    pdfQuery->setFocus();
    pdfQuery->selectAll();
}
void Window::routeEdit(QKeySequence::StandardKey key) {
    auto target = focusWidget();
    if (target == editor && (key == QKeySequence::Undo || key == QKeySequence::Redo)) {
        history(key == QKeySequence::Redo);
        return;
    }
    auto send = [key](auto *widget) {
        switch (key) {
        case QKeySequence::Undo:
            widget->undo();
            break;
        case QKeySequence::Redo:
            widget->redo();
            break;
        case QKeySequence::SelectAll:
            widget->selectAll();
            break;
        case QKeySequence::Copy:
            widget->copy();
            break;
        case QKeySequence::Cut:
            widget->cut();
            break;
        case QKeySequence::Paste:
            widget->paste();
            break;
        default:
            break;
        }
    };
    if (auto line = qobject_cast<QLineEdit *>(target))
        send(line);
    else if (auto plain = qobject_cast<QPlainTextEdit *>(target))
        send(plain);
    else if (auto text = qobject_cast<QTextEdit *>(target))
        send(text);
    else if (focusInPdf()) {
        if (key == QKeySequence::SelectAll)
            preview->selectAll();
        if (key == QKeySequence::Copy)
            preview->copy();
    }
}

void Window::showAsset(const File &entry) {
    auto bytes = project.asset(entry.hash);
    if (bytes.isEmpty()) {
        feedback("This file is not available yet.");
        return;
    }
    QBuffer data(&bytes);
    data.open(QIODevice::ReadOnly);
    QImage image;
    const auto extension = QFileInfo(entry.path).suffix().toLower();
    if (extension == "pdf") {
        QPdfDocument pdf;
        pdf.load(&data);
        if (pdf.pageCount() && !pdf.pagePointSize(0).isEmpty()) {
            auto size = pdf.pagePointSize(0).scaled({1700, 1350}, Qt::KeepAspectRatio).toSize();
            image = pdf.render(0, size);
        }
    } else if (QStringList{"png", "jpg", "jpeg", "webp", "gif"}.contains(extension)) {
        QImageReader reader(&data);
        reader.setAutoTransform(true);
        if (reader.size().isValid()) {
            auto size = reader.size();
            if (size.width() > 1700 || size.height() > 1350)
                reader.setScaledSize(size.scaled({1700, 1350}, Qt::KeepAspectRatio));
            image = reader.read();
        }
    }
    if (image.isNull()) {
        feedback("No preview available for " + entry.path);
        return;
    }
    auto dialog = new QDialog(this);
    dialog->setObjectName("figure");
    dialog->setWindowTitle(entry.path);
    dialog->setAttribute(Qt::WA_DeleteOnClose);
    auto layout = new QVBoxLayout(dialog);
    auto figure = new QLabel;
    auto bounds = QSize(qMin(840, width() - 100), qMin(645, height() - 110));
    auto pixmap = QPixmap::fromImage(image);
    if (image.width() > bounds.width() || image.height() > bounds.height()) {
        auto size = image.size().scaled(bounds, Qt::KeepAspectRatio);
        pixmap = pixmap.scaled(size * devicePixelRatioF(), Qt::KeepAspectRatio, Qt::SmoothTransformation);
        pixmap.setDevicePixelRatio(devicePixelRatioF());
    }
    figure->setAlignment(Qt::AlignCenter);
    figure->setPixmap(pixmap);
    layout->addWidget(figure);
    auto close = new QDialogButtonBox(QDialogButtonBox::Close);
    connect(close, &QDialogButtonBox::rejected, dialog, &QDialog::reject);
    layout->addWidget(close);
    dialog->open();
}

void Window::offerPaper(bool duplicate) {
    if (!project.saved() || project.exporting()) {
        feedback("Wait for the local save to finish.");
        return;
    }
    const auto branch = project.draft();
    project.request({{"op", "paperExtras"}}, this, [this, duplicate, branch](const QJsonObject &reply) {
        if (reply.contains("error")) {
            feedback(reply["error"].toString());
            return;
        }
        QStringList extras;
        for (auto path : reply["files"].toArray())
            extras << path.toString();
        QTimer::singleShot(0, this, [this, duplicate, branch, extras] {
            if (branch == project.draft())
                exportPaper(extras, duplicate);
        });
    });
}

void Window::exportPaper(const QStringList &extras, bool duplicate) {
    const auto branch = project.draft();
    QStringList selectedExtras;
    const auto policy = Features::call({{"feature", "archive"},
                                        {"extras", QJsonArray::fromStringList(extras)},
                                        {"open", project.editions().pending}});
    if (policy.contains("error")) {
        feedback(policy["error"].toString());
        return;
    }
    const auto notice = policy["notice"].toString();
    const QString title = duplicate ? "Duplicate Project" : "Export Paper";
    if (!extras.isEmpty() || !notice.isEmpty()) {
        QDialog options(this);
        options.setWindowTitle(title);
        auto layout = new QVBoxLayout(&options);
        if (!notice.isEmpty())
            layout->addWidget(label(notice));
        auto list = new QListWidget(&options);
        list->hide();
        if (!extras.isEmpty()) {
            layout->addWidget(label("Additional local files", true));
            const auto checked = policy["selected"].toArray();
            for (auto name : extras) {
                auto entry = new QListWidgetItem(name, list);
                entry->setCheckState(checked.contains(name) ? Qt::Checked : Qt::Unchecked);
            }
            list->show();
            layout->addWidget(list, 1);
            auto row = new QHBoxLayout;
            for (bool select : {true, false}) {
                auto b = new QPushButton(select ? "Select All" : "Clear");
                b->setAutoDefault(false);
                row->addWidget(b);
                connect(b, &QPushButton::clicked, list, [list, select] {
                    for (int i = 0; i < list->count(); ++i)
                        list->item(i)->setCheckState(select ? Qt::Checked : Qt::Unchecked);
                });
            }
            row->addStretch();
            layout->addLayout(row);
            options.resize(450, 340);
        }
        auto buttons = new QDialogButtonBox(QDialogButtonBox::Cancel);
        buttons->addButton("Continue…", QDialogButtonBox::AcceptRole)->setDefault(true);
        connect(buttons, &QDialogButtonBox::accepted, &options, &QDialog::accept);
        connect(buttons, &QDialogButtonBox::rejected, &options, &QDialog::reject);
        layout->addWidget(buttons);
        if (!options.exec())
            return;
        for (int i = 0; i < list->count(); ++i)
            if (list->item(i)->checkState() == Qt::Checked)
                selectedExtras << list->item(i)->text();
    }
    const auto filename = QFileInfo(project.folder()).fileName() + (duplicate ? " Copy" : ".zip");
    QFileDialog dialog(this, title, QDir::home().filePath(filename), duplicate ? "" : "ZIP files (*.zip)");
    if (!duplicate)
        dialog.setDefaultSuffix("zip");
    dialog.setAcceptMode(QFileDialog::AcceptSave);
    dialog.setOption(QFileDialog::DontConfirmOverwrite);
    if (duplicate)
        dialog.setLabelText(QFileDialog::Accept, "Duplicate");
    if (dialog.exec() != QDialog::Accepted)
        return;
    const auto name = dialog.selectedFiles().value(0);
    if (!duplicate && !name.endsWith(".zip", Qt::CaseInsensitive)) {
        feedback("Choose a .zip filename.");
        return;
    }
    if (branch != project.draft()) {
        feedback("Reopen the original branch and try again.");
        return;
    }
    project.exportPaper(name, selectedExtras, {}, duplicate);
}

void Window::showSource() {
    if (mode == 2)
        showLayout(1);
}

void Window::addPanel(const QString &key, QWidget *view) {
    const auto panes = Features::workspaceUI()["sidebar"].toObject()["panes"].toArray();
    QJsonObject spec;
    for (const auto &pane : panes)
        if (pane.toObject()["id"] == key)
            spec = pane.toObject();
    Q_ASSERT(!spec.isEmpty());
    int index = panels->addWidget(view);
    view->setProperty("panel", key);
    if (!spec["tab"].toBool(true))
        return;
    auto b = tool(symbol(spec["icon"].toString()), spec["title"].toString());
    const auto shortcut = QKeySequence(spec["shortcut"].toString()).toString(QKeySequence::NativeText);
    b->setProperty("shortcutHint", " (" + shortcut + ")");
    b->setToolTip(b->accessibleName() + b->property("shortcutHint").toString());
    b->setObjectName(key + "Panel");
    b->setCheckable(true);
    panelGroup->addButton(b, index);
    b->setChecked(index == panels->currentIndex());
    panelBar->insertWidget(index, b);
    connect(b, &QAbstractButton::clicked, this, [this, key] { showPanel(key); });
}

QString Window::currentPanel() const {
    return panels->currentWidget()->property("panel").toString();
}

void Window::showPanel(const QString &key) {
    for (int i = 0; i < panels->count(); ++i)
        if (panels->widget(i)->property("panel") == key) {
            panels->setCurrentIndex(i);
            if (auto tab = panelGroup->button(i)) {
                tab->setChecked(true);
            } else if (auto old = panelGroup->checkedButton()) {
                panelGroup->setExclusive(false);
                old->setChecked(false);
                panelGroup->setExclusive(true);
            }
            sidebar->show();
            showFiles->setChecked(true);
            emit panelChanged(key);
            return;
        }
}

QStringList Window::openIds() const {
    QStringList ids;
    for (int i = 0; i < tabs->count(); i++)
        ids.append(tabs->tabData(i).toString());
    return ids;
}

void Window::openTab(const QString &id) {
    auto f = project.file(id);
    if (!f || !f->source()) {
        documents->refresh();
        return;
    }
    QSignalBlocker lock(tabs);
    int index = openIds().indexOf(id);
    if (index < 0) {
        index = tabs->addTab(QFileInfo(f->path).fileName());
        tabs->setTabData(index, id);
        tabs->setTabToolTip(index, f->path);
    }
    tabs->setCurrentIndex(index);
    documents->refresh();
}

void Window::closeTab(const QString &id) {
    int index = openIds().indexOf(id);
    if (index < 0 || blockedEdit)
        return;
    if (tabs->count() <= 1) {
        close();
        return;
    }
    tabs->removeTab(index);
    documents->refresh();
}

Window::Visit Window::here() {
    auto c = editor->textCursor();
    return {selected, project.mark(selected, editor->rawPoint(c.anchor()), editor->rawPoint(c.position())),
            editor->verticalScrollBar()->value()};
}

void Window::remember() {
    if (traversing || selected.isEmpty())
        return;
    auto visit = here();
    if (visit.mark.isEmpty())
        return;
    if (!past.isEmpty() && past.last().id == selected && past.last().mark == visit.mark)
        return;
    if (past.size() >= 256)
        past.removeFirst();
    past.append(visit);
    future.clear();
    updateNavigation();
}

void Window::revisit(bool forward) {
    const auto refresh = qScopeGuard([this] { updateNavigation(); });
    auto &source = forward ? future : past;
    auto &target = forward ? past : future;
    while (!source.isEmpty()) {
        auto slot = source.takeLast();
        if (!project.file(slot.id))
            continue;
        auto at = project.resolve(slot.id, slot.mark);
        if (at.isEmpty())
            continue;
        QScopedValueRollback<bool> guard(traversing, true);
        target.append(here());
        openFile(slot.id);
        editor->selectRaw(at["start"].toInt(), at["end"].toInt());
        editor->verticalScrollBar()->setValue(slot.scroll);
        editor->ensureCursorVisible();
        return;
    }
}
