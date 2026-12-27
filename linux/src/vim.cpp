#include "vim.h"
#include "coset_features.h"
#include "roster.h"
#include "ui.h"
#include "window.h"
#include "writing.h"
#include <QApplication>
#include <QCheckBox>
#include <QClipboard>
#include <QDialog>
#include <QDialogButtonBox>
#include <QFileDialog>
#include <QFileInfo>
#include <QFontDatabase>
#include <QHeaderView>
#include <QInputMethodEvent>
#include <QJsonDocument>
#include <QMenuBar>
#include <QMessageBox>
#include <QPushButton>
#include <QSaveFile>
#include <QScopedValueRollback>
#include <QScrollBar>
#include <QStatusBar>
#include <QTextBlock>

using namespace CosetUi;

extern "C" void *coset_vim_create(void *, const char *(*)(void *, const char *));
extern "C" void coset_vim_destroy(void *);
extern "C" char *coset_vim_call(void *, const char *);
extern "C" void coset_features_free(char *);

namespace {
QString keyName(QKeyEvent *key) {
    switch (key->key()) {
    case Qt::Key_Return:
    case Qt::Key_Enter:
        return "<CR>";
    case Qt::Key_Tab:
    case Qt::Key_Backtab:
        return "<Tab>";
    case Qt::Key_Left:
        return "<Left>";
    case Qt::Key_Right:
        return "<Right>";
    case Qt::Key_Up:
        return "<Up>";
    case Qt::Key_Down:
        return "<Down>";
    case Qt::Key_Home:
        return "<Home>";
    case Qt::Key_End:
        return "<End>";
    case Qt::Key_Escape:
        return "<Esc>";
    case Qt::Key_Backspace:
        return "<BS>";
    case Qt::Key_Delete:
        return "<Del>";
    }
    if (key->modifiers().testFlag(Qt::ControlModifier) && !key->modifiers().testFlag(Qt::AltModifier)) {
        if (key->key() == Qt::Key_BracketLeft)
            return "<Esc>";
        if (key->key() >= Qt::Key_Space && key->key() <= Qt::Key_AsciiTilde)
            return "<C-" + QString(QChar(key->key())).toLower() + ">";
    }
    return key->text();
}
} // namespace

VimInput::VimInput(Window *window) : QObject(window), w(window), e(w->editor), writing(w->writing) {
    session = coset_vim_create(this, [](void *ctx, const char *raw) -> const char * {
        auto *self = static_cast<VimInput *>(ctx);
        const auto req = QJsonDocument::fromJson(QByteArray::fromRawData(raw, strlen(raw))).object();
        self->buffer = QJsonDocument(self->callback(req)).toJson(QJsonDocument::Compact);
        return self->buffer.constData();
    });
    timer.setSingleShot(true);
    connect(&timer, &QTimer::timeout, this, [this] {
        if (enabled)
            invoke("timeout");
    });
    scroll.setDuration(144);
    scroll.setEasingCurve(QEasingCurve::OutCubic);
    connect(&scroll, &QVariantAnimation::valueChanged, this,
            [this](QVariant v) { e->verticalScrollBar()->setValue(v.toInt()); });
    status = label("", true);
    status->setObjectName("VimMode");
    w->statusBar()->insertWidget(0, status);
    auto *menu = w->findChild<QMenu *>("sourceMenu")->addMenu("&Vim");
    toggle = menu->addAction("Vim Mode");
    toggle->setCheckable(true);
    connect(toggle, &QAction::triggered, this, [this](bool on) {
        configure({{"enabled", on}});
        e->setFocus();
    });
    menu->addAction("Configuration…", this, [this] { settings(w); });
    menu->addAction("Marks…", this, &VimInput::marks);
    menu->addAction("Vim Commands", this, &VimInput::help);
    e->installEventFilter(this);
    e->viewport()->installEventFilter(this);
    connect(&w->project, &Project::connected, this, [this] {
        if (enabled && !inside && lastProject != w->project.storage() + "/" + w->project.draft())
            invoke("reset");
    });
    connect(w, &Window::fileOpened, this, [this] {
        if (!inside && enabled)
            invoke("reset");
    });
    connect(&w->project, &Project::refreshed, this, [this] {
        if (enabled && !inside && last != e->source() && lastId == w->activeId())
            invoke("selection", {{"remote", true}});
    });
    connect(writing, &Writing::replaced, this, [this](int at, int removed, int added) {
        if (enabled && !inside)
            invoke("edit", {{"edit", QJsonObject{{"start", at},
                                                 {"end", at + removed},
                                                 {"text", e->source().mid(at, added)}}}});
    });
    connect(writing, &Writing::completed, this, [this](const QJsonObject &item) {
        if (enabled) {
            if (inside)
                completion = item;
            else
                invoke("completed", item);
        }
    });
    connect(e, &QPlainTextEdit::cursorPositionChanged, this, &VimInput::redraw);
    refresh();
}
VimInput::~VimInput() {
    coset_vim_destroy(session);
}
void VimInput::refresh() {
    invoke("settingsChanged");
}
QJsonObject VimInput::configure(QJsonObject changes) {
    bool modified = !changes.isEmpty();
    changes.insert("feature", "vimSettings");
    auto result = Features::call(changes);
    if (modified && !result.contains("error")) {
        for (auto window : QApplication::topLevelWidgets()) {
            if (auto *v = window->findChild<VimInput *>(QString(), Qt::FindDirectChildrenOnly))
                v->refresh();
        }
    }
    return result;
}
QJsonObject VimInput::state() {
    auto c = e->textCursor();
    QJsonObject r{{"start", e->rawPoint(c.selectionStart())},
                  {"end", e->rawPoint(c.selectionEnd())},
                  {"id", w->activeId()},
                  {"preedit", preedit},
                  {"editable", !e->isReadOnly()}};
    if (e->source() != last || lastId != w->activeId()) {
        last = e->source();
        lastId = w->activeId();
        r["text"] = last;
    }
    return r;
}
QJsonObject VimInput::invoke(const QString &op, QJsonObject request) {
    if (inside)
        return {};
    QScopedValueRollback<bool> busy(inside, true);
    auto inputs = state();
    for (auto i = inputs.begin(); i != inputs.end(); ++i)
        request[i.key()] = i.value();
    const auto project = w->project.storage() + "/" + w->project.draft();
    if (project != lastProject && !w->project.storage().isEmpty()) {
        request["project"] = project;
        lastProject = project;
    }
    request["op"] = op;
    const auto json = QJsonDocument(request).toJson(QJsonDocument::Compact);
    std::unique_ptr<char, decltype(&coset_features_free)> raw(coset_vim_call(session, json.constData()),
                                                              coset_features_free);
    if (!raw)
        return {};
    const auto result =
        QJsonDocument::fromJson(QByteArray::fromRawData(raw.get(), strlen(raw.get()))).object();
    if (result.contains("error"))
        w->feedback(result["error"].toString());
    else
        update(result);
    if (!completion.isEmpty()) {
        inside = false;
        invoke("completed", std::exchange(completion, {}));
    }
    return result;
}
void VimInput::redraw() {
    if (!enabled || insert || current != "NORMAL" || e->textCursor().hasSelection()) {
        e->decorate("vim", {});
        return;
    }
    auto c = e->textCursor();
    auto at = e->rawPoint(c.position());
    if (!c.atBlockEnd())
        c.movePosition(QTextCursor::NextCharacter);
    e->decorate("vim", {{at, e->rawPoint(c.position()), e->palette().color(QPalette::Text), {}, true}});
}
void VimInput::update(const QJsonObject &result) {
    const auto previous = current;
    const bool was = enabled;
    enabled = result["enabled"].toBool();
    toggle->setChecked(enabled);
    current = enabled ? result["mode"].toString() : "";
    status->setVisible(enabled);
    const auto input = result["input"].toString();
    status->setText(current + (input.isEmpty() ? "" : "   " + input));
    insert = !enabled || result["insert"].toBool();
    writing->setInserting(!enabled || result["allow"].toBool());
    if (enabled || was) {
        writing->indent = enabled ? result["indent"].toInt(2) : 4;
        writing->spaces = !enabled || result["expand"].toBool();
        e->autoIndent = !enabled || result["autoindent"].toBool();
        e->displayNumbers(enabled ? result["number"].toBool(e->defaultNumbers) : e->defaultNumbers,
                          enabled && result["relative"].toBool());
        const int stop = (enabled ? result["tab"].toInt(4) : 4) * e->fontMetrics().horizontalAdvance(' ');
        if (e->tabStopDistance() != stop)
            e->setTabStopDistance(stop);
        const auto wrap = (enabled ? result["wrap"].toBool(e->defaultWrap) : e->defaultWrap)
                              ? QPlainTextEdit::WidgetWidth
                              : QPlainTextEdit::NoWrap;
        if (e->lineWrapMode() != wrap)
            e->setLineWrapMode(wrap);
    }
    if (previous != current || was != enabled) {
        if (current != "V-BLOCK")
            e->decorate("block", {});
        redraw();
    }
}

bool VimInput::eventFilter(QObject *obj, QEvent *event) {
    if (!enabled || inside || literal)
        return false;
    if (obj == e->viewport()) {
        if (event->type() == QEvent::MouseButtonPress || event->type() == QEvent::Wheel)
            scroll.stop();
        if (event->type() == QEvent::MouseButtonRelease)
            QTimer::singleShot(0, this, [this] {
                if (enabled)
                    invoke("selection");
            });
        return false;
    }
    if (event->type() == QEvent::InputMethod) {
        auto *ime = static_cast<QInputMethodEvent *>(event);
        preedit = !ime->preeditString().isEmpty();
        if (!insert && !ime->commitString().isEmpty()) {
            for (auto ch : ime->commitString())
                invoke("key", {{"key", QString(ch)}});
            return true;
        }
    }
    if (event->type() == QEvent::FocusOut) {
        preedit = false;
        invoke("leave");
    }
    if (event->type() == QEvent::ShortcutOverride) {
        auto key = static_cast<QKeyEvent *>(event);
        if (key->modifiers() == Qt::ControlModifier && !preedit) {
            const auto code = keyName(key);
            static const QStringList normal{"<C-u>", "<C-d>", "<C-f>", "<C-b>", "<C-v>",
                                            "<C-r>", "<C-o>", "<C-i>", "<C-]>", "<C-w>"};
            if (code == "<Esc>" || code == "<C-c>" || (!insert && normal.contains(code)) ||
                (insert && (code == "<C-g>" || code == "<C-s>"))) {
                event->accept();
                return true;
            }
        }
    }
    if (event->type() == QEvent::KeyPress && handle(static_cast<QKeyEvent *>(event))) {
        event->accept();
        return true;
    }
    return false;
}
bool VimInput::handle(QKeyEvent *e) {
    const auto key = keyName(e);
    if (key.isEmpty() || preedit || w->activeId().isEmpty())
        return false;
    auto mods = e->modifiers();
    bool ctrl = mods.testFlag(Qt::ControlModifier);
    if (ctrl && mods.testFlag(Qt::ShiftModifier) && !mods.testFlag(Qt::AltModifier))
        return false;
    const auto result = invoke("key", {{"key", key},
                                       {"control", ctrl},
                                       {"alt", mods.testFlag(Qt::AltModifier)},
                                       {"shift", mods.testFlag(Qt::ShiftModifier)},
                                       {"meta", mods.testFlag(Qt::MetaModifier)}});
    return result["handled"].toBool();
}

void VimInput::pageTo(int target, bool animate) {
    auto *bar = e->verticalScrollBar();
    scroll.stop();
    target = qBound(bar->minimum(), target, bar->maximum());
    if (!animate || target == bar->value()) {
        bar->setValue(target);
        return;
    }
    scroll.setStartValue(bar->value());
    scroll.setEndValue(target);
    scroll.start();
}

QJsonObject VimInput::callback(const QJsonObject &r) {
    const QString op = r["do"].toString();
    auto &project = w->project;
    const auto id = r["id"].toString(w->activeId());
    const int at = r["start"].toInt(), end = r["end"].toInt(at);
    const auto key = r["key"].toString();
    const int height = qMax(1, e->fontMetrics().lineSpacing());
    auto cursor = [this](int raw) {
        QTextCursor c(e->document());
        c.setPosition(e->visiblePoint(raw));
        return c;
    };
    if (op == "history")
        return project.history(id);
    if (op == "begin" || op == "end") {
        if (op == "begin") {
            groupId = id;
            project.undoGroup(id, true);
        } else
            project.undoGroup(std::exchange(groupId, {}), false);
        e->newGroup();
        return {};
    }
    if (op == "tabs")
        return {{"ids", QJsonArray::fromStringList(w->openIds())}};
    if (op == "access")
        return {{"suggesting", project.suggesting()},
                {"master", project.mainId()},
                {"show", project.showSuggestions()}};
    if (op == "paper")
        return project.paper();
    if (op == "manifest") {
        QJsonArray rows;
        for (auto &f : project.files())
            rows.append(
                QJsonObject{{"id", f.id}, {"path", f.path}, {"blob", f.hash}, {"revision", f.revision}});
        return {{"files", rows}};
    }
    if (op == "text") {
        if (auto f = project.file(id))
            return {{"text", f->text}};
        return {};
    }
    if (op == "mark")
        return project.mark(id, at, end);
    if (op == "resolve")
        return project.resolve(id, r);
    if (op == "replacing") {
        w->replacing = r["active"].toBool();
        w->people->setReplacing(w->replacing);
        if (!w->replacing && w->stale && !w->previewHeld)
            w->debounce.start(150);
        return {};
    }
    if (op == "feedback") {
        w->feedback(r["text"].toString());
        return {};
    }
    if (op == "dismiss") {
        writing->dismiss();
        return {};
    }
    if (op == "clearFields") {
        writing->clear();
        return {};
    }
    if (op == "save") {
        project.flush();
        return {};
    }
    if (op == "close" || op == "closeWindow") {
        project.request({{"op", "flush"}}, this, [this, op, id](const QJsonObject &reply) {
            if (reply.contains("error") || !w->project.saved() || id != w->activeId()) {
                w->feedback(reply["error"].toString("Wait for the paper to finish saving."));
                return;
            }
            if (op == "close")
                w->closeTab(id);
            else
                w->close();
        });
        return {};
    }
    if (op == "typeset") {
        w->typeset(r["full"].toBool());
        return {};
    }
    if (op == "marks") {
        QTimer::singleShot(0, this, [this] { marks(); });
        return {};
    }
    if (op == "help") {
        QTimer::singleShot(0, this, &VimInput::help);
        return {};
    }
    if (op == "copy") {
        QApplication::clipboard()->setText(r["text"].toString());
        return {};
    }
    if (op == "paste")
        return {{"text", QApplication::clipboard()->text()}};
    if (op == "timer") {
        timer.start(r["delay"].toInt(700));
        return {};
    }
    if (op == "select") {
        e->selectRaw(at, end);
        return {};
    }
    if (op == "block") {
        QList<Editor::Decoration> block;
        for (auto item : r["ranges"].toArray()) {
            const auto part = item.toObject();
            if (block.isEmpty())
                e->selectRaw(part["start"].toInt(), part["end"].toInt());
            block.append({part["start"].toInt(), part["end"].toInt(), e->palette().highlight().color(), {}});
        }
        e->decorate("block", block);
        return {};
    }
    if (op == "visible") {
        auto y = e->cursorRect(cursor(at)).center().y();
        const int extent = e->viewport()->height();
        if (y < 0 || y >= extent)
            pageTo(e->verticalScrollBar()->value() + qRound((y - extent / 2.) / height), false);
        else if (!e->textCursor().hasSelection())
            e->ensureCursorVisible();
        return {};
    }
    if (op == "found") {
        e->decorate("vimFound", {{at, end, QColor("#eaa310"), {}}});
        QTimer::singleShot(700, this, [this] { e->decorate("vimFound", {}); });
        return {};
    }
    if (op == "position") {
        auto rect = e->cursorRect(cursor(at));
        startScroll = e->verticalScrollBar()->value();
        return {{"x", rect.x()}, {"y", rect.y()}, {"w", rect.width()}, {"h", rect.height()}};
    }
    if (op == "height")
        return {{"rows", e->viewport()->height() / height}};
    if (op == "displayLine") {
        auto c = cursor(at);
        if (r.contains("x"))
            c.setVerticalMovementX(qMax(0, r["x"].toInt() - qRound(e->document()->documentMargin())));
        const auto move = r["direction"].toInt() > 0 ? QTextCursor::Down : QTextCursor::Up;
        int n = qMin(100000, r["count"].toInt(1));
        while (n-- > 0 && c.movePosition(move)) {
        }
        return {{"start", e->rawPoint(c.position())}};
    }
    if (op == "stopScroll") {
        if (scroll.state() == QAbstractAnimation::Running) {
            scroll.stop();
            if (r["finish"].toBool())
                e->verticalScrollBar()->setValue(scroll.endValue().toInt());
        }
        return {};
    }
    if (op == "page") {
        targetY = r["y"].toInt();
        e->verticalScrollBar()->setValue(startScroll);
        pageTo(startScroll + qRound(r["dy"].toDouble() / height), r["animate"].toBool());
        return {};
    }
    if (op == "retarget" || op == "align") {
        const auto align = r["align"].toString();
        if (op == "retarget" && scroll.state() != QAbstractAnimation::Running)
            return {};
        if (op == "align")
            targetY = (e->viewport()->height() - height) * (align == "z" ? 0.5 : (align == "b" ? 1. : 0.));
        int delta = qRound(double(e->cursorRect(cursor(at)).y() - targetY) / height);
        pageTo(e->verticalScrollBar()->value() + delta, op == "retarget");
        return {};
    }
    if (op == "field") {
        auto c = e->textCursor();
        const auto step = writing->command("step",
                                           {{"start", e->rawPoint(c.selectionStart())},
                                            {"end", e->rawPoint(c.selectionEnd())},
                                            {"back", r["back"]}},
                                           false);
        if (step.contains("caret")) {
            int p = step["caret"].toInt();
            e->selectRaw(p, p);
        }
        auto result = state();
        result["ok"] = step.contains("caret");
        return result;
    }
    if (op == "picker") {
        int k = key == "<CR>"     ? Qt::Key_Return
                : key == "<Tab>"  ? Qt::Key_Tab
                : key == "<Up>"   ? Qt::Key_Up
                : key == "<Down>" ? Qt::Key_Down
                                  : 0;
        bool handled = false;
        if (k && writing->suggestionsVisible()) {
            QKeyEvent event(QEvent::KeyPress, k, Qt::NoModifier);
            handled = writing->key(&event);
        }
        auto result = state();
        result["handled"] = handled;
        return result;
    }
    if (op == "completion") {
        const bool ok = writing->apply(r);
        auto result = state();
        result["ok"] = ok;
        return result;
    }
    if (op == "literal" || op == "line") {
        static const QHash<QString, int> codes{
            {"left", Qt::Key_Left}, {"right", Qt::Key_Right},   {"up", Qt::Key_Up},
            {"down", Qt::Key_Down}, {"home", Qt::Key_Home},     {"end", Qt::Key_End},
            {"tab", Qt::Key_Tab},   {"delete", Qt::Key_Delete}, {"backspace", Qt::Key_Backspace}};
        int k = op == "line" ? Qt::Key_Return : codes.value(key);
        if (k && !e->isReadOnly()) {
            if (op == "line" && r["plain"].toBool())
                e->insertPlainText("\n");
            else {
                QScopedValueRollback<bool> guard(literal, true);
                QKeyEvent event(QEvent::KeyPress, k, Qt::NoModifier,
                                k == Qt::Key_Return ? "\r"
                                : k == Qt::Key_Tab  ? "\t"
                                                    : "");
                QCoreApplication::sendEvent(e, &event);
            }
        }
    }
    if (op == "undo" || op == "redo")
        w->history(op == "redo");
    if (op == "back")
        w->revisit();
    if (op == "definition")
        writing->definition();
    if (op == "open" && project.file(id))
        w->openFile(id);
    return state();
}

void VimInput::settings(QWidget *parent) {
    QDialog d(parent);
    d.setObjectName("vimSettings");
    d.setWindowTitle("Vim Configuration");
    d.resize(580, 352);
    auto *layout = new QVBoxLayout(&d);
    auto *enabledBox = new QCheckBox("Vim mode");
    enabledBox->setObjectName("enableVim");
    auto *list = tree("Configuration files");
    list->setHeaderLabels({"Configuration file", "Status"});
    list->setHeaderHidden(false);
    list->header()->setSectionResizeMode(0, QHeaderView::Stretch);
    list->header()->setStretchLastSection(false);
    list->header()->setSectionResizeMode(1, QHeaderView::ResizeToContents);
    auto *buttons = new QHBoxLayout;
    auto *add = new QPushButton("Add File…"), *personal = new QPushButton("Edit Personal vimrc…"),
         *remove = new QPushButton("Remove"), *reload = new QPushButton("Reload");
    list->setObjectName("vimFiles");
    personal->setObjectName("editPersonalVimrc");
    auto *issues = label("");
    issues->setWordWrap(true);
    auto *close = new QDialogButtonBox(QDialogButtonBox::Close);
    layout->addWidget(enabledBox);
    layout->addWidget(list, 1);
    layout->addWidget(issues);
    layout->addLayout(buttons);
    for (auto button : {add, remove, personal, reload})
        buttons->addWidget(button);
    buttons->addStretch();
    layout->addWidget(close);
    connect(close, &QDialogButtonBox::rejected, &d, &QDialog::reject);
    auto refreshList = [&](QJsonObject update = {}) {
        const auto result = configure(update);
        QSignalBlocker a(enabledBox), b(list);
        enabledBox->setChecked(result["enabled"].toBool());
        list->clear();
        remove->setEnabled(false);
        QStringList notes;
        for (auto v : result["files"].toArray()) {
            const auto f = v.toObject();
            auto problems = f["issues"].toArray();
            auto item = new QTreeWidgetItem(
                list, QStringList{f["name"].toString(),
                                  problems.isEmpty() ? "" : QString("%1 skipped").arg(problems.size())});
            item->setCheckState(0, f["use"].toBool() ? Qt::Checked : Qt::Unchecked);
            item->setData(0, Qt::UserRole, f["path"].toString());
            item->setToolTip(0, f["path"].toString());
            for (auto p : problems)
                notes.append(p.toString());
        }
        issues->setText(notes.mid(0, 3).join("\n"));
        issues->setToolTip(notes.join("\n"));
        issues->setVisible(!notes.isEmpty());
    };
    connect(enabledBox, &QCheckBox::toggled, &d, [&](bool on) { refreshList({{"enabled", on}}); });
    connect(list, &QTreeWidget::itemSelectionChanged, &d, [&] { remove->setEnabled(list->currentItem()); });
    connect(list, &QTreeWidget::itemChanged, &d, [&](auto item, int) {
        auto path = item->data(0, Qt::UserRole).toString();
        bool on = item->checkState(0) == Qt::Checked;
        QTimer::singleShot(0, &d, [&, on, path] { refreshList({{"file", path}, {"use", on}}); });
    });
    connect(add, &QPushButton::clicked, &d, [&] {
        auto files = QFileDialog::getOpenFileNames(&d, "Add Vim Configuration", QDir::homePath());
        if (!files.isEmpty())
            refreshList({{"paths", QJsonArray::fromStringList(files)}});
    });
    connect(remove, &QPushButton::clicked, &d, [&] {
        if (auto item = list->currentItem())
            refreshList({{"file", item->data(0, Qt::UserRole).toString()}, {"remove", true}});
    });
    connect(reload, &QPushButton::clicked, &d, [&] { refreshList({{"reload", true}}); });
    connect(personal, &QPushButton::clicked, &d, [&] {
        const auto result = configure({{"personal", true}});
        if (result.contains("error")) {
            QMessageBox::warning(&d, "Vim Configuration", result["error"].toString());
            return;
        }
        const QString path = result["personal"].toString();
        QFile input(path);
        if (!QFileInfo(path).isFile() || QFileInfo(path).isSymLink() || !input.open(QIODevice::ReadOnly) ||
            input.size() > 256 * 1024) {
            QMessageBox::warning(&d, "Vim Configuration", "Open your vimrc in its original editor.");
            return;
        }
        auto original = input.readAll();
        input.close();
        QString text = QString::fromUtf8(original);
        if (text.toUtf8() != original) {
            QMessageBox::warning(&d, "Vim Configuration", "Save your vimrc in UTF-8 before editing it here.");
            return;
        }
        QDialog edit(&d);
        edit.resize(600, 400);
        edit.setWindowTitle("Personal vimrc");
        auto *body = new QVBoxLayout(&edit);
        auto *view = new QPlainTextEdit(text);
        view->setObjectName("vimrc");
        view->setFont(QFontDatabase::systemFont(QFontDatabase::FixedFont));
        body->addWidget(view);
        auto *save = new QDialogButtonBox(QDialogButtonBox::Cancel | QDialogButtonBox::Save);
        body->addWidget(save);
        connect(save, &QDialogButtonBox::rejected, &edit, &QDialog::reject);
        connect(save, &QDialogButtonBox::accepted, &edit, [&] {
            QFile check(path);
            if (QFileInfo(path).isSymLink() || !QFileInfo(path).isFile() ||
                !check.open(QIODevice::ReadOnly) || check.size() != original.size() ||
                check.read(original.size() + 1) != original) {
                QMessageBox::warning(&edit, "Vim Configuration",
                                     "The file changed on disk. Copy your edits before reopening it.");
                return;
            }
            // Windows can deny the atomic rename while our own read
            // handle is still open.
            check.close();
            QSaveFile f(path);
            auto packet = view->toPlainText().toUtf8();
            if (original.contains("\r\n"))
                packet.replace("\n", "\r\n");
            if (packet.size() > 256 * 1024 || packet.contains('\0')) {
                QMessageBox::warning(&edit, "Vim Configuration", "Use a text file up to 256 KiB.");
                return;
            }
            if (!f.open(QIODevice::WriteOnly) || f.write(packet) != packet.size() || !f.commit()) {
                QMessageBox::warning(&edit, "Vim Configuration", f.errorString());
                return;
            }
            edit.accept();
        });
        edit.exec();
        refreshList({{"reload", true}});
    });
    refreshList();
    d.exec();
}
void VimInput::marks() {
    const auto result = invoke("marks");
    showMarks(result["items"].toArray());
}
void VimInput::showMarks(const QJsonArray &items) {
    QDialog dialog(w);
    dialog.setWindowTitle("Marks");
    dialog.resize(560, 320);
    auto *body = new QVBoxLayout(&dialog);
    auto *table = tree("Marks");
    table->setHeaderLabels({"Mark", "File", "Line", "Text"});
    table->setHeaderHidden(false);
    for (int col = 0; col < 3; ++col)
        table->header()->setSectionResizeMode(col, QHeaderView::ResizeToContents);
    body->addWidget(table);
    for (auto row : items) {
        const auto mark = row.toObject();
        const auto f = w->project.file(mark["id"].toString());
        if (!f)
            continue;
        int offset = mark["start"].toInt();
        const auto line = f->text.left(offset).count('\n');
        auto item =
            new QTreeWidgetItem(table, QStringList{mark["key"].toString(), f->path, QString::number(line + 1),
                                                   f->text.section('\n', line, line).trimmed()});
        item->setData(0, Qt::UserRole, f->id);
    }
    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Close);
    auto *go = buttons->addButton("Jump", QDialogButtonBox::AcceptRole);
    auto *remove = buttons->addButton("Delete Mark", QDialogButtonBox::ActionRole);
    go->setEnabled(false);
    remove->setEnabled(false);
    body->addWidget(buttons);
    connect(table, &QTreeWidget::currentItemChanged, &dialog, [=](QTreeWidgetItem *i) {
        go->setEnabled(i != nullptr);
        remove->setEnabled(i != nullptr);
    });
    connect(buttons, &QDialogButtonBox::accepted, &dialog, &QDialog::accept);
    connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
    connect(table, &QTreeWidget::itemActivated, &dialog, &QDialog::accept);
    connect(remove, &QPushButton::clicked, &dialog, [&] {
        if (auto item = table->currentItem()) {
            invoke("forget", {{"name", item->text(0)}, {"target", item->data(0, Qt::UserRole).toString()}});
            delete item;
        }
    });
    if (dialog.exec() != QDialog::Accepted || !table->currentItem())
        return;
    const auto id = table->currentItem()->data(0, Qt::UserRole).toString();
    const auto name = table->currentItem()->text(0);
    for (auto row : invoke("marks").value("items").toArray()) {
        const auto mark = row.toObject();
        if (mark["id"] == id && mark["key"] == name && w->project.file(id)) {
            int at = mark["start"].toInt();
            w->remember();
            w->openFile(id);
            e->selectRaw(at, at);
            invoke("selection");
            return;
        }
    }
    w->feedback("That mark is no longer available.");
}
void VimInput::help() {
    QMessageBox::information(w, "Vim Commands",
                             "i   Insert       Esc   Normal       v   Visual       Ctrl+V   Block\n"
                             "%   Matching delimiter or environment\n"
                             "Ctrl+D / Ctrl+U   Half page down or up\n"
                             "mA   Set project mark A       \x60"
                             "A   Jump to A\n"
                             "qa … q   Record macro a       @a   Replay\n"
                             "ysiw)   Surround a word       ds)   Remove parentheses\n"
                             "gt / gT   Next or previous tab       gd   Definition\n"
                             ":w   Save       :build   Typeset       :marks   Show marks");
}
