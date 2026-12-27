#include "workspace.h"
#include "editor.h"
#include "paper.h"
#include "ui.h"
#include <QActionGroup>
#include <QCloseEvent>
#include <QFileInfo>
#include <QInputDialog>
#include <QJsonArray>
#include <QLineEdit>
#include <QMenuBar>
#include <QMessageBox>
#include <QScrollBar>
#include <QSplitter>
#include <QStatusBar>
#include <utility>

using namespace CosetUi;

namespace {
constexpr int FileId = Qt::UserRole;
constexpr int Path = Qt::UserRole + 1;
QToolButton *button(QAction *action, const QString &hint) {
    auto item = tool(action->icon(), hint);
    item->setDefaultAction(action);
    item->setToolTip(hint);
    return item;
}

QTreeWidgetItem *addFile(QTreeWidget *tree, QHash<QString, QTreeWidgetItem *> &folders, const QString &path,
                         const QString &id) {
    auto parent = tree->invisibleRootItem();
    QString prefix;
    auto parts = path.split('/');
    auto name = parts.takeLast();
    for (const auto &part : parts) {
        prefix += part + "/";
        auto &folder = folders[prefix];
        if (!folder) {
            folder = new QTreeWidgetItem(parent, {part});
            folder->setIcon(0, symbol("directory"));
        }
        parent = folder;
    }
    auto row = new QTreeWidgetItem(parent, {name});
    row->setData(0, FileId, id);
    row->setData(0, Path, path);
    row->setToolTip(0, Qt::convertFromPlainText(path));
    row->setIcon(0, id.isEmpty() ? symbol("pdfFile") : fileSymbol(path));
    return row;
}
} // namespace

Workspace::Workspace() {
    resize(1280, 790);
    setMinimumSize(780, 480);
    auto body = new QWidget;
    auto layout = stack(body);
    setCentralWidget(body);
    auto file = menuBar()->addMenu("&File");
    auto open = file->addAction(symbol("folder"), "&Open Local Folder…", QKeySequence::Open, this,
                                &Workspace::openFolder);
    saveAction = file->addAction(symbol("save"), "&Save", QKeySequence::Save, this, &Workspace::save);
    saveAction->setObjectName("save");
    file->addSeparator();
    file->addAction("&Close Window", QKeySequence::Close, this, &QWidget::close);

    auto edit = menuBar()->addMenu("&Edit");
    undo = edit->addAction("&Undo", QKeySequence::Undo, this, [this] { history(false); });
    redo = edit->addAction("&Redo", QKeySequence::Redo, this, [this] { history(true); });
    redo->setObjectName("redo");
    edit->addSeparator();
    auto find = edit->addAction(symbol("find"), "&Find in File…", QKeySequence::Find, this, [this] {
        if (sourcePane->isHidden())
            showMode(Split);
        findBar->open();
    });
    find->setObjectName("find");
    auto step = [this, find](bool backwards) {
        if (findBar->isVisible())
            findBar->search(backwards);
        else
            find->trigger();
    };
    edit->addAction("Find Next", QKeySequence::FindNext, this, [step] { step(false); });
    edit->addAction("Find Previous", QKeySequence::FindPrevious, this, [step] { step(true); });
    edit->addAction("Go to Line…", QKeySequence("Ctrl+L"), this, [this] {
        bool ok;
        int line =
            QInputDialog::getInt(this, "Go to Line", "Line number", editor->textCursor().blockNumber() + 1, 1,
                                 editor->blockCount(), 1, &ok);
        if (!ok)
            return;
        if (sourcePane->isHidden())
            showMode(Split);
        editor->jump(line, .32);
    });

    auto view = menuBar()->addMenu("&View");
    auto toggle = view->addAction(symbol("sidebar"), "Project &Sidebar");
    toggle->setShortcut(QKeySequence("Ctrl+Alt+S"));
    toggle->setCheckable(true);
    toggle->setChecked(true);
    view->addSeparator();
    auto choices = new QActionGroup(this);
    auto mode = [this, view, choices](Mode id, const QString &icon, const QString &title) {
        auto action = view->addAction(symbol(icon), title, QKeySequence(QString("Ctrl+%1").arg(id + 1)), this,
                                      [this, id] { showMode(id); });
        action->setObjectName("layout-" + icon);
        action->setCheckable(true);
        choices->addAction(action);
        modes[id] = action;
    };
    mode(Source, "source", "Source Only");
    mode(Split, "split", "Source and PDF");
    mode(PDF, "pdf", "PDF Only");
    view->addSeparator();
    auto numbers = view->addAction("Show line numbers");
    auto wrap = view->addAction("Wrap long lines");
    for (auto action : {numbers, wrap}) {
        action->setCheckable(true);
        action->setChecked(true);
    }

    auto top = surface(Surface::Header);
    auto tools = new QHBoxLayout(top);
    tools->setContentsMargins(10, 8, 10, 9);
    tools->setSpacing(5);
    tools->addWidget(button(toggle, "Project sidebar (Ctrl+Alt+S)"));
    tools->addWidget(button(open, "Open local folder (Ctrl+O)"));
    title = pathLabel();
    title->setObjectName("projectTitle");
    tools->addSpacing(6);
    tools->addWidget(title, 1);
    tools->addSpacing(8);
    tools->addWidget(layoutSelector(choices, "Layout"));
    tools->addSpacing(6);
    auto saveButton = button(saveAction, "Save all edited files (Ctrl+S)");
    saveButton->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
    saveButton->setFixedSize(86, 34);
    tools->addWidget(saveButton);
    layout->addWidget(top);
    notice = label({});
    notice->setObjectName("notice");
    notice->setMargin(9);
    notice->setWordWrap(true);
    notice->setTextInteractionFlags(Qt::TextSelectableByMouse);
    notice->hide();
    layout->addWidget(notice);

    auto split = new QSplitter;
    split->setChildrenCollapsible(false);
    split->setHandleWidth(1);
    sidebar = surface(Surface::Rail);
    sidebar->setMinimumWidth(195);
    auto side = stack(sidebar);
    paneHeader(side)->addWidget(label("Files", true));
    files = tree("Files");
    files->setObjectName("files");
    side->addWidget(files, 1);
    split->addWidget(sidebar);
    sourcePane = new QWidget;
    sourcePane->setMinimumWidth(260);
    auto source = stack(sourcePane);
    auto row = paneHeader(source);
    filename = pathLabel(true);
    filename->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    row->addWidget(filename, 1);
    row->addWidget(button(find, "Find in File (Ctrl+F)"));
    editor = new Editor;
    editor->setReadOnly(true);
    findBar = new SourceFind(editor, "Find in File");
    source->addWidget(findBar);
    source->addWidget(editor, 1);
    split->addWidget(sourcePane);
    paper = new Paper;
    split->addWidget(paper);
    split->setSizes({235, 530, 515});
    layout->addWidget(split, 1);
    stateLabel = label({});
    location = label({});
    statusBar()->addWidget(stateLabel);
    statusBar()->addPermanentWidget(location);
    connect(toggle, &QAction::toggled, sidebar, &QWidget::setVisible);
    connect(numbers, &QAction::toggled, this, [this](bool show) { editor->displayNumbers(show, false); });
    connect(wrap, &QAction::toggled, this, [this](bool enabled) {
        editor->setLineWrapMode(enabled ? QPlainTextEdit::WidgetWidth : QPlainTextEdit::NoWrap);
    });
    connect(findBar, &SourceFind::noMatches, this, [this] { statusBar()->showMessage("No matches", 2000); });
    connect(paper, &Paper::reload, this, [this] { showPDF(paper->path()); });
    connect(files, &QTreeWidget::currentItemChanged, this, &Workspace::select);
    connect(files, &QTreeWidget::itemActivated, this, [this](QTreeWidgetItem *item) {
        if (!item->data(0, FileId).toString().isEmpty()) {
            select(item);
            editor->setFocus();
        }
    });
    connect(editor, &Editor::cursorPositionChanged, this, [this] {
        auto cursor = editor->textCursor();
        location->setText(
            QString("Line %1, Column %2").arg(cursor.blockNumber() + 1).arg(cursor.columnNumber() + 1));
    });
    connect(editor, &Editor::undoStep, this, &Workspace::history);
    connect(editor, &Editor::replace, this, [this](int start, QString before, QString after, qint64 group) {
        changed(session.request({{"op", "edit"},
                                 {"id", current},
                                 {"start", start},
                                 {"before", before},
                                 {"text", after},
                                 {"group", group}}),
                true);
    });
}

QString Workspace::openProject(const QString &path, const QString &state) {
    if (!current.isEmpty())
        return "Open the other project in its own window.";
    QFileInfo entry(path);
    if (!entry.exists() || (!entry.isDir() && !entry.isFile()))
        return "Choose an existing local project folder or source file.";
    const auto root = entry.isDir() ? entry.absoluteFilePath() : entry.absolutePath();
    const auto opened = session.request({{"op", "openLocal"}, {"root", root}, {"state", state}});
    if (opened.contains("error"))
        return opened["error"].toString();
    struct SourceFile {
        QString path, id;
    };
    QList<SourceFile> sources;
    for (const auto &item : opened["files"].toArray()) {
        auto file = item.toObject();
        sources.append({file["path"].toString(), file["id"].toString()});
    }
    if (sources.isEmpty())
        return "Choose a local project folder with at least one source file.";
    const SourceFile *first = nullptr;
    if (entry.isDir()) {
        first = DesktopSession::mainDocument(sources, [this](const SourceFile &file) {
            return session.request({{"op", "text"}, {"id", file.id}})["text"].toString();
        });
        if (!first)
            first = &sources.constFirst();
    } else {
        for (const auto &file : std::as_const(sources))
            if (file.path == entry.fileName())
                first = &file;
        if (!first)
            return "Choose a source file in this project.";
    }

    const auto name = QFileInfo(root).fileName();
    title->setText(name);
    title->setToolTip(Qt::convertFromPlainText(root));
    setWindowTitle(name + "[*] — Coset");
    dirty = opened["dirty"].toBool();
    QHash<QString, QTreeWidgetItem *> folders;
    auto initial = addFile(files, folders, first->path, first->id);
    for (const auto &file : std::as_const(sources))
        if (file.id != first->id)
            addFile(files, folders, file.path, file.id);
    const auto matching = first->path.left(first->path.lastIndexOf('.')) + ".pdf";
    const auto pdfs = opened["pdfs"].toArray();
    for (const auto &pdf : pdfs) {
        auto file = pdf.toString();
        addFile(files, folders, file, {});
        if (file.compare(matching, Qt::CaseInsensitive) == 0)
            showPDF(file);
    }
    modes[Split]->setEnabled(!pdfs.isEmpty());
    modes[PDF]->setEnabled(!pdfs.isEmpty());
    showMode(paper->path().isEmpty() ? Source : Split);
    files->expandAll();
    files->setCurrentItem(initial);
    if (current.isEmpty())
        return notice->text().isEmpty() ? "Couldn’t open the source file." : notice->text();
    editor->setFocus();
    if (dirty)
        warn("Recovered unsaved changes. Save to write them to your local files.");
    return {};
}

void Workspace::showMode(Mode mode) {
    sourcePane->setVisible(mode != PDF);
    paper->setVisible(mode != Source);
    modes[mode]->setChecked(true);
}

void Workspace::showPDF(const QString &path) {
    const auto reply = session.request({{"op", "readLocalPDF"}, {"path", path}});
    const auto bytes =
        QByteArray::fromBase64(reply["data"].toString().toLatin1(),
                               QByteArray::Base64UrlEncoding | QByteArray::AbortOnBase64DecodingErrors);
    paper->display(path, bytes, reply["error"].toString());
}

void Workspace::select(QTreeWidgetItem *item) {
    if (!item || blocked)
        return;
    const auto path = item->data(0, Path).toString();
    if (path.isEmpty())
        return;
    const auto id = item->data(0, FileId).toString();
    if (id.isEmpty()) {
        showPDF(path);
        if (paper->isHidden())
            showMode(Split);
        return;
    }
    if (sourcePane->isHidden())
        showMode(Split);
    if (current == id)
        return;
    const auto reply = session.request({{"op", "text"}, {"id", id}});
    if (!reply["text"].isString()) {
        warn(reply["error"].toString("Couldn’t read this file."));
        return;
    }
    if (!current.isEmpty()) {
        auto cursor = editor->textCursor();
        positions[current] = {cursor.anchor(), cursor.position(), editor->verticalScrollBar()->value()};
    }
    current = id;
    filename->setText(path);
    filename->setToolTip(Qt::convertFromPlainText(path));
    editor->display(reply["text"].toString(), true);
    editor->setReadOnly(false);
    if (positions.contains(id)) {
        const auto position = positions.value(id);
        auto cursor = editor->textCursor();
        cursor.setPosition(position.anchor);
        cursor.setPosition(position.caret, QTextCursor::KeepAnchor);
        editor->setTextCursor(cursor);
        editor->verticalScrollBar()->setValue(position.scroll);
    }
    updateState();
}

void Workspace::warn(const QString &message) {
    notice->setText(message);
    notice->setVisible(!message.isEmpty());
}

void Workspace::updateState() {
    setWindowModified(dirty || blocked);
    stateLabel->setText(blocked ? "Saving stopped" : dirty ? "Unsaved changes" : "Local project");
    saveAction->setEnabled(dirty && !blocked);
    const auto history = blocked ? QJsonObject() : session.request({{"op", "historyState"}, {"id", current}});
    undo->setEnabled(history["undo"].toBool());
    redo->setEnabled(history["redo"].toBool());
}

void Workspace::changed(const QJsonObject &reply, bool edited) {
    statusBar()->clearMessage();
    if (reply.contains("error")) {
        // The text widget has already applied a keystroke. Never replace that
        // buffer with an older revision after a failed journal write.
        blocked = edited || reply["fatal"].toBool();
        if (blocked) {
            files->setEnabled(false);
            editor->setReadOnly(true);
            showMode(Source);
        }
        warn(reply["error"].toString() + (blocked ? " Copy your text before closing." : ""));
    } else {
        dirty = reply["dirty"].toBool(true);
    }
    updateState();
}

void Workspace::history(bool forward) {
    if (auto line = qobject_cast<QLineEdit *>(focusWidget())) {
        forward ? line->redo() : line->undo();
        return;
    }
    if (!(forward ? redo : undo)->isEnabled())
        return;
    const auto result = session.request({{"op", forward ? "redo" : "undo"}, {"id", current}});
    if (!result.contains("error")) {
        const auto text = session.request({{"op", "text"}, {"id", current}});
        if (!text["text"].isString()) {
            changed({{"error", "Couldn’t load the new revision."}, {"fatal", true}}, true);
            return;
        }
        if (sourcePane->isHidden())
            showMode(Split);
        editor->display(text["text"].toString(), false);
        const auto caret = result["caret"].toInt();
        editor->selectRaw(caret, caret);
        editor->ensureCursorVisible();
    }
    changed(result, false);
}

bool Workspace::save() {
    if (blocked)
        return false;
    const auto reply = session.request({{"op", "saveLocal"}});
    changed(reply, false);
    if (reply.contains("error") || dirty)
        return false;
    editor->newGroup();
    warn({});
    statusBar()->showMessage("Saved locally", 1800);
    return true;
}

void Workspace::closeEvent(QCloseEvent *event) {
    event->ignore();
    if (blocked) {
        const auto answer =
            QMessageBox::warning(this, "Unsaved text",
                                 "The last edit couldn’t be recorded. Copy your text before closing. "
                                 "Any recovery files will be kept. Close without saving?",
                                 QMessageBox::Close | QMessageBox::Cancel, QMessageBox::Cancel);
        if (answer != QMessageBox::Close)
            return;
    } else if (dirty) {
        const auto answer = QMessageBox::question(
            this, "Unsaved changes", "Save changes to all edited files in this local project?",
            QMessageBox::Save | QMessageBox::Discard | QMessageBox::Cancel, QMessageBox::Save);
        if (answer == QMessageBox::Save) {
            if (!save())
                return;
        } else if (answer == QMessageBox::Discard) {
            const auto result = session.request({{"op", "discardLocal"}});
            changed(result, false);
            if (result.contains("error") || dirty)
                return;
        } else {
            return;
        }
    }
    event->accept();
}
