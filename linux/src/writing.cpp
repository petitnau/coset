#include "writing.h"
#include "coset_features.h"
#include "preferences.h"
#include "reading.h"
#include "search.h"
#include "ui.h"
#include "window.h"
#include <QApplication>
#include <QClipboard>
#include <QComboBox>
#include <QFileInfo>
#include <QFrame>
#include <QInputDialog>
#include <QKeyEvent>
#include <QLineEdit>
#include <QListWidget>
#include <QMenuBar>
#include <QMouseEvent>
#include <QRegularExpression>
#include <QScopedValueRollback>
#include <QScrollBar>
#include <QTextBlock>
#include <QTreeWidgetItemIterator>
#include <QUuid>

using namespace CosetUi;

Writing::Writing(Window *window)
    : QObject(window), w(window), session(QUuid::createUuid().toString(QUuid::WithoutBraces)) {
    auto e = w->editor;
    popup = new QListWidget(e->viewport());
    popup->setObjectName("completion");
    popup->setAccessibleName("LaTeX completions");
    popup->setFocusPolicy(Qt::NoFocus);
    popup->setFont(w->font());
    popup->setFrameShape(QFrame::StyledPanel);
    popup->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    popup->setVerticalScrollMode(QAbstractItemView::ScrollPerPixel);
    popup->setMouseTracking(true);
    popup->hide();
    connect(popup, &QListWidget::itemClicked, this, [this] { accept(); });
    e->installEventFilter(this);
    e->viewport()->installEventFilter(this);
    e->viewport()->setMouseTracking(true);
    auto pane = new QWidget;
    auto body = stack(pane);
    QHBoxLayout *row;
    bar(body, row);
    row->addWidget(label("References", true));
    row->addStretch();
    auto go = tool(symbol("jump"), "Go to definition or uses (F12)");
    row->addWidget(go);
    bar(body, row);
    query = new QLineEdit;
    query->setClearButtonEnabled(true);
    query->setPlaceholderText("Find labels and citations");
    query->setObjectName("referenceQuery");
    row->addWidget(query, 1);
    bar(body, row);
    scope = new QComboBox;
    scope->addItems({"All", "Missing or duplicate", "No direct uses"});
    scope->setAccessibleName("Reference filter");
    row->addWidget(scope, 1);
    references = tree("Reference locations");
    references->setObjectName("references");
    body->addWidget(references, 1);
    references->setContextMenuPolicy(Qt::CustomContextMenu);
    connect(references, &QTreeWidget::customContextMenuRequested, this, [this](QPoint point) {
        auto item = references->itemAt(point);
        if (!item || indexed != version)
            return;
        if (item->parent())
            item = item->parent();
        const auto key = item->data(0, Qt::UserRole + 1).toString();
        QMenu menu(w);
        menu.addAction("Copy Key", this, [key] { QApplication::clipboard()->setText(key); });
        if (item->data(0, Qt::UserRole + 2).toString() == "Label")
            menu.addAction("Rename Label…", this, [this, key] { w->finder->open(true, false, key); });
        menu.exec(references->viewport()->mapToGlobal(point));
    });
    refs = w->addPanel("references", pane);
    connect(references, &QTreeWidget::itemActivated, this, [this](QTreeWidgetItem *i) {
        if (i->parent())
            visit(i->data(0, Qt::UserRole).toJsonObject());
    });
    connect(references, &QTreeWidget::itemClicked, this, [this](QTreeWidgetItem *i) {
        if (i->parent())
            visit(i->data(0, Qt::UserRole).toJsonObject());
        else
            i->setExpanded(!i->isExpanded());
    });
    connect(query, &QLineEdit::textChanged, this, &Writing::rebuildReport);
    connect(scope, &QComboBox::currentIndexChanged, this, &Writing::rebuildReport);
    connect(go, &QToolButton::clicked, this, &Writing::definition);
    connect(w, &Window::panelChanged, this, [this](const QString &key) {
        if (key == "references")
            rebuildReport();
    });
    auto menu = w->findChild<QMenu *>("sourceMenu");
    auto goMenu = w->findChild<QMenu *>("goMenu");
    menu->addAction("Complete", QKeySequence("Ctrl+Space"), this, [this] { complete(true); });
    menu->addAction(Features::workspaceUI()["reading"].toObject()["jumpPair"].toString(),
                    QKeySequence("Ctrl+Shift+%"), this, [this] { jumpPair(); })
        ->setObjectName("jumpPair");
    goMenu->addAction("Go to Definition or Uses", QKeySequence("F12"), this, &Writing::definition);
    goMenu
        ->addAction("Find All References", QKeySequence("Shift+F12"), this,
                    [this] {
                        if (indexed != version) {
                            w->feedback("Updating references…");
                            return;
                        }
                        const auto key = command("definition", {}, false).value("key").toString();
                        if (key.isEmpty())
                            w->feedback("Choose a reference, citation or label.");
                        else
                            inspectKey(key);
                    })
        ->setObjectName("findAllReferences");
    menu->addAction("Browse References", QKeySequence("Ctrl+Shift+R"), this, &Writing::showReferences);
    menu->addSeparator();
    auto toggle = [this, menu](QString title, QString key) {
        QAction *action = menu->addAction(title);
        action->setObjectName("writing/" + key);
        action->setCheckable(true);
        connect(action, &QAction::triggered, this,
                [key](bool on) { Preferences::set("writing/" + key, on); });
    };
    toggle("Suggest Commands and Environments", "automatic");
    toggle("Continue Lists", "lists");
    toggle("Rename Matching Environment", "mirror");
    toggle("Highlight Matching Delimiters", "pair");
    for (auto timer : {&rebuild, &popupTimer, &pairTimer})
        timer->setSingleShot(true);
    connect(&rebuild, &QTimer::timeout, this, &Writing::index);
    connect(&popupTimer, &QTimer::timeout, this, [this] { complete(false); });
    connect(&pairTimer, &QTimer::timeout, this, [this] { match(mouse >= 0 ? mouse : position()); });
    connect(e, &Editor::cursorPositionChanged, this, [this] {
        mouse = -1;
        if (!popup->isHidden() && position() != optionAt)
            dismiss();
        if (pairHighlight)
            pairTimer.start(70);
    });
    connect(e->verticalScrollBar(), &QScrollBar::valueChanged, this, &Writing::dismiss);
    connect(w, &Window::fileOpened, this, &Writing::reset);
    connect(&w->project, &Project::beforeRefresh, this, [this] {
        if (!editing && !applying)
            reset();
    });
    connect(&w->project, &Project::changed, this, [this] { schedule(!indexed); });
    connect(&w->project, &Project::branchChanging, this, [this] {
        reset();
        indexed = 0;
        version++;
    });
    connect(&w->typesetter, &Typesetter::verified, this, [this] {
        if (w->typesetter.report().value("matched").toBool() && w->project.ready())
            schedule(true, false);
    });
    connect(&w->typesetter, &Typesetter::completed, this, [this] {
        if (w->project.ready())
            schedule(true, false);
    });
}

Writing::~Writing() {
    Features::call({{"feature", "writing"}, {"op", "release"}, {"session", session}});
}

int Writing::position() const {
    return w->editor->rawPoint(w->editor->textCursor().position());
}
QString Writing::indentation() const {
    return spaces ? QString(qBound(1, indent, 12), ' ') : QString("\t");
}
void Writing::setInserting(bool value) {
    if (inserting == value)
        return;
    inserting = value;
    if (!value)
        clear();
}
void Writing::clear() {
    dismiss();
    command("fields", {}, false);
}
void Writing::configure() {
    auto setting = [this](QString key) {
        QString path = "writing/" + key;
        auto value = Preferences::enabled(path);
        w->findChild<QAction *>(path)->setChecked(value);
        return value;
    };
    automatic = setting("automatic");
    lists = setting("lists");
    mirror = setting("mirror");
    pairHighlight = setting("pair");
    dismiss();
    if (!pairHighlight)
        w->editor->decorate("pairs", {});
}
void Writing::reset() {
    pendingJump = {};
    dismiss();
    mouse = -1;
    textKnown = false;
    sent.clear();
    command("reset", {}, false);
    w->editor->decorate("pairs", {});
}
void Writing::dismiss() {
    popupTimer.stop();
    popup->hide();
    choices = {};
    optionAt = -1;
    awaiting = false;
}
bool Writing::suggestionsVisible() const {
    return !popup->isHidden();
}
void Writing::schedule(bool direct, bool content) {
    dirty = true;
    if (content) {
        pendingJump = {};
        version++;
    }
    if (!busy)
        rebuild.start(direct ? 0 : 220);
}

QJsonObject Writing::input(const QString &op) const {
    auto req = w->project.paper();
    req["session"] = session;
    req["feature"] = "writing";
    req["op"] = op;
    req["id"] = w->activeId();
    req["caret"] = position();
    return req;
}

QJsonObject Writing::command(const QString &op, QJsonObject options, bool text) {
    options["session"] = session;
    options["op"] = op;
    options["feature"] = "writing";
    options["id"] = w->activeId();
    if (!options.contains("caret"))
        options["caret"] = position();
    if (text) {
        auto f = w->project.file(w->activeId());
        const auto source = f ? f->text : QString();
        if (!textKnown || source != sent) {
            options["text"] = source;
            sent = source;
            textKnown = true;
        }
    }
    return Features::call(options);
}
void Writing::index() {
    if (!w->project.ready() || busy)
        return;
    auto job = input("index");
    auto publication = w->typesetter.current();
    if (publication && !w->stale)
        job["numbers"] = w->typesetter.report().value("numbers");
    job["packages"] = w->typesetter.packages();
    busy = true;
    dirty = false;
    const int requested = version;
    Features::run(this, job, [this, requested, publication](const QJsonObject &result) {
        busy = false;
        if (dirty || requested != version)
            rebuild.start(50);
        if (!w->project.ready() || result.contains("error"))
            return;
        if (requested != version && indexed)
            return;
        indexed = requested;
        issues = result["issues"].toInt();
        refs->setToolTip(issues ? QString("References · %1 missing or duplicate").arg(issues) : "References");
        auto tree = w->sections;
        QSignalBlocker guard(tree);
        auto scroll = tree->verticalScrollBar()->value();
        QSet<QString> folded;
        for (QTreeWidgetItemIterator it(tree); *it; ++it)
            if ((*it)->childCount() && !(*it)->isExpanded())
                folded.insert((*it)->data(0, Qt::UserRole + 3).toString());
        tree->clear();
        QHash<QString, QTreeWidgetItem *> headings;
        for (auto v : result["outline"].toArray()) {
            const auto part = v.toObject();
            auto file = w->project.file(part["id"].toString());
            if (!file)
                continue;
            const auto title = part["title"].toString();
            auto parent = headings.value(part["parent"].toString(), tree->invisibleRootItem());
            auto item = new QTreeWidgetItem(parent, {title});
            const auto key = part["key"].toString();
            headings.insert(key, item);
            item->setData(0, Qt::UserRole + 3, key);
            item->setExpanded(!folded.contains(key));
            item->setData(0, Qt::UserRole, file->id);
            item->setData(0, Qt::UserRole + 2, part["line"].toInt());
            item->setToolTip(0, Qt::convertFromPlainText(title + "\n" + file->path + " · " +
                                                         QString::number(part["line"].toInt())));
            if (part["level"].toInt() < 2) {
                auto f = tree->font();
                f.setWeight(QFont::DemiBold);
                item->setFont(0, f);
            }
        }
        if (!tree->topLevelItemCount()) {
            auto empty = new QTreeWidgetItem(tree, {"No headings"});
            empty->setFlags(Qt::ItemIsEnabled);
        }
        tree->verticalScrollBar()->setValue(scroll);
        if (w->currentPanel() == "references")
            rebuildReport();
        if (awaiting && inserting)
            complete(manualRequested);
        if (!pendingJump.isEmpty() && indexed == version) {
            const auto request = pendingJump;
            pendingJump = {};
            if (request["id"] == w->activeId() && request["caret"].toInt() == position() &&
                w->editor->hasFocus())
                goTo(request);
        }
        emit indexedPaper();
    });
}

void Writing::rebuildReport() {
    if (!ready() || w->currentPanel() != "references")
        return;
    const auto request = ++reportVersion;
    QJsonObject job{{"feature", "writing"},
                    {"op", "report"},
                    {"session", session},
                    {"scope", scope->currentIndex()},
                    {"query", query->text()}};
    Features::run(this, job, [this, request](const QJsonObject &result) {
        if (request != reportVersion || w->currentPanel() != "references")
            return;
        QSignalBlocker guard(references);
        const auto scroll = references->verticalScrollBar()->value();
        references->clear();
        for (auto v : result["rows"].toArray()) {
            const auto row = v.toObject();
            auto title = row["key"].toString();
            const auto uses = row["uses"].toArray();
            const auto problem = row["problem"].toString();
            title += problem.isEmpty() ? "  ·  " + QString::number(uses.size()) : "  ·  " + problem;
            auto item = new QTreeWidgetItem(references, {title});
            item->setData(0, Qt::UserRole + 1, row["key"].toString());
            item->setData(0, Qt::UserRole + 2, row["kind"].toString());
            if (!problem.isEmpty())
                item->setIcon(0, themed("dialog-warning", QStyle::SP_MessageBoxWarning));
            item->setToolTip(
                0, Qt::convertFromPlainText(row["title"].toString() + "\n" + row["credit"].toString()));
            for (auto field : {"definitions", "uses"})
                for (auto place : row[field].toArray()) {
                    const auto at = place.toObject();
                    auto path = at["path"].toString() + " · " + QString::number(at["line"].toInt());
                    auto name = at["detail"].toString();
                    if (name.isEmpty())
                        name = path;
                    auto location = new QTreeWidgetItem(item, {name});
                    location->setData(0, Qt::UserRole, at);
                    location->setToolTip(0, Qt::convertFromPlainText(path + "\n" + name));
                    if (QString(field) == "definitions") {
                        auto f = references->font();
                        f.setBold(true);
                        location->setFont(0, f);
                    }
                }
            if (!query->text().isEmpty() || scope->currentIndex() == 1)
                item->setExpanded(true);
        }
        references->verticalScrollBar()->setValue(scroll);
    });
}
QJsonObject Writing::issueRequest() const {
    return {{"feature", "writing"}, {"op", "report"}, {"session", session}, {"scope", 1}};
}
void Writing::showIssues() {
    query->clear();
    scope->setCurrentIndex(1);
    showReferences();
}
void Writing::inspectKey(const QString &key) {
    scope->setCurrentIndex(0);
    query->setText(key);
    showReferences();
}
void Writing::showReferences() {
    w->showPanel("references");
    query->setFocus();
    query->selectAll();
}

void Writing::visit(const QJsonObject &where) {
    if (indexed != version || !w->project.file(where["id"].toString())) {
        w->feedback("Updating references…");
        return;
    }
    if (where["id"].toString() == w->activeId())
        w->remember();
    w->openFile(where["id"].toString());
    w->editor->selectRaw(where["start"].toInt(), where["end"].toInt());
    w->editor->centerCursor();
}
QJsonObject Writing::target() {
    if (indexed != version)
        return {};
    const auto reply = command("definition", {}, false);
    auto definitions = reply["definitions"].toArray();
    return !reply["citation"].toBool() && definitions.size() == 1 ? definitions.first().toObject()
                                                                  : QJsonObject();
}
void Writing::definition() {
    QJsonObject request{{"id", w->activeId()}, {"caret", position()}};
    if (suggestionsVisible() && optionVersion == version && optionAt == position() &&
        popup->currentRow() >= 0 && popup->currentRow() < choices.size()) {
        const auto choice = choices.at(popup->currentRow()).toObject().value("choice");
        if (choice.isObject())
            request["choice"] = choice;
    }
    dismiss();
    if (indexed != version) {
        pendingJump = request;
        if (!busy)
            rebuild.start(0);
        return;
    }
    goTo(request);
}
void Writing::goTo(const QJsonObject &request) {
    const auto reply = command("definition", request, false);
    auto places = reply["places"].toArray();
    if (places.size() == 1)
        visit(places.first().toObject());
    else if (!reply["key"].toString().isEmpty()) {
        scope->setCurrentIndex(0);
        query->setText(reply["key"].toString());
        w->showPanel("references");
    } else
        w->feedback("Choose a reference, citation or label.");
}

void Writing::addNavigation(QMenu *menu, int at) {
    if (indexed != version)
        return;
    const auto request = QJsonObject{{"caret", at}};
    const auto reply = command("definition", request, false);
    const auto key = reply["key"].toString();
    if (key.isEmpty())
        return;
    menu->addSeparator();
    auto add = [this, menu, id = w->activeId(), rev = version](QString title, std::function<void()> action) {
        menu->addAction(title, this, [this, id, rev, action] {
            if (id == w->activeId() && rev == version && rev == indexed)
                action();
            else
                w->feedback("The source changed. Choose the reference again.");
        });
    };
    add("Go to Definition or Uses", [this, request] { goTo(request); });
    add("Find All References", [this, key] { inspectKey(key); });
    const auto definitions = reply["definitions"].toArray();
    if (!reply["citation"].toBool() && definitions.size() == 1) {
        const auto location = definitions.first().toObject();
        add("Show Definition in PDF", [this, location] {
            w->reading->toPdf(location["line"].toInt(), 0, .32, false, location["id"].toString());
        });
    }
}
bool Writing::wantsCompletion() const {
    auto c = w->editor->textCursor();
    if (c.hasSelection() || !inserting)
        return false;
    auto line = c.block().text().left(c.positionInBlock()).right(1536);
    if (line.isEmpty())
        return false;
    if (line.endsWith('}') || line.endsWith('%'))
        return false;
    return (automatic && line.contains('\\')) || line.contains('{') || suggestionsVisible();
}

bool Writing::replace(int at, const QString &oldText, const QString &newText, qint64 group) {
    QScopedValueRollback<bool> lock(editing, true);
    auto id = w->activeId();
    auto f = w->project.file(id);
    if (!f)
        return false;
    const auto primary = QJsonObject{{"start", at}, {"end", at + oldText.size()}, {"text", newText}};
    const auto effect = command("change", {{"edit", primary}, {"mirror", mirror}});
    bool accepted = false;
    if (effect.contains("edit")) {
        const auto second = effect["edit"].toObject();
        int caret = at + newText.size();
        if (f->text.mid(at, oldText.size()) == oldText) {
            accepted = w->project.editMany(
                id, QJsonArray{QJsonObject{{"id", id}, {"edits", QJsonArray{primary, second}}}},
                at + oldText.size(), caret);
            if (accepted)
                w->editor->selectRaw(caret, caret);
        }
    } else
        accepted = w->project.edit(id, at, oldText, newText, group);
    if (accepted) {
        emit replaced(at, oldText.size(), newText.size());
        if (!applying && newText.size() <= 24 && !newText.contains('\n') && inserting)
            popupTimer.start(45);
        else
            dismiss();
        if (pairHighlight)
            pairTimer.start(70);
    } else
        reset();
    return accepted;
}

bool Writing::apply(const QJsonObject &plan) {
    if (w->editor->isReadOnly())
        return false;
    QScopedValueRollback<bool> applyingNow(applying, true);
    const int after = plan["caret"].toInt(-1);
    auto id = w->activeId();
    if (plan.contains("files")) {
        if (!w->project.editMany(id, plan["files"].toArray(), position(), after))
            return false;
    } else {
        const auto edit = plan["edit"].toObject();
        if (edit.isEmpty())
            return false;
        int from = edit["start"].toInt(), to = edit["end"].toInt();
        const auto current = w->editor->source();
        if (from < 0 || to < from || to > current.size())
            return false;
        auto next = current;
        next.replace(from, to - from, edit["text"].toString());
        if (next != current) {
            w->editor->newGroup();
            auto c = w->editor->textCursor();
            c.setPosition(w->editor->visiblePoint(from));
            c.setPosition(w->editor->visiblePoint(to), QTextCursor::KeepAnchor);
            c.insertText(QString(edit["text"].toString()).replace("\r\n", "\n"));
            if (w->editor->source() == current || !w->project.canEdit())
                return false;
        }
    }
    if (after >= 0)
        w->editor->selectRaw(after, after);
    w->editor->ensureCursorVisible();
    w->editor->newGroup();
    if (!plan["fields"].toArray().isEmpty())
        command("fields", {{"positions", plan["fields"]}}, false);
    if (plan["handoff"].toBool())
        popupTimer.start(0);
    return true;
}

void Writing::complete(bool manual) {
    auto e = w->editor;
    if (e->isReadOnly() || !e->hasFocus() || (!manual && !wantsCompletion())) {
        dismiss();
        return;
    }
    if (!ready()) {
        awaiting = true;
        manualRequested = manual;
        return;
    }
    const auto result =
        command("complete", {{"manual", manual}, {"commandsOff", !automatic}, {"indent", indentation()}});
    if (result.contains("error"))
        w->feedback(result["error"].toString());
    auto found = result["items"].toArray();
    if (found.isEmpty()) {
        dismiss();
        return;
    }
    showOptions(found);
}

void Writing::showOptions(const QJsonArray &items) {
    auto e = w->editor;
    popup->clear();
    choices = items;
    optionAt = position();
    optionVersion = version;
    awaiting = false;
    const int width = qMin(496, e->viewport()->width() - 12);
    if (width < 135) {
        dismiss();
        return;
    }
    auto fm = popup->fontMetrics();
    const int itemHeight = fm.height() + 14;
    for (auto v : items) {
        const auto row = v.toObject();
        auto title = row["key"].toString();
        if (row.contains("target"))
            title = "Add " + title + "…";
        auto detail = row["title"].toString();
        if (detail == title || detail.isEmpty())
            detail = row["detail"].toString();
        if (row["proposed"].toBool())
            title += " · Proposed";
        auto desc = title + (detail.isEmpty() ? QString() : "   " + detail);
        auto item = new QListWidgetItem(fm.elidedText(desc, Qt::ElideRight, width - 28), popup);
        item->setSizeHint(QSize(0, itemHeight));
        item->setToolTip(Qt::convertFromPlainText(title + "\n" + row["title"].toString() + "\n" +
                                                  row["detail"].toString()));
    }
    popup->setCurrentRow(0);
    auto rect = e->cursorRect();
    const auto h = qMin(int(items.size()), 7) * itemHeight + 4;
    int x = qBound(5, rect.left() - 8, e->viewport()->width() - width - 5);
    int above = rect.top() - 5, below = e->viewport()->height() - rect.bottom() - 6;
    bool down = (below >= h || below >= above);
    int height = qMin(h, qMax(40, down ? below : above));
    int y = down ? rect.bottom() + 3 : rect.top() - height - 3;
    popup->setGeometry(x, y, width, height);
    popup->show();
    popup->raise();
}

void Writing::accept() {
    int index = popup->currentRow();
    if (index < 0 || index >= choices.size() || optionAt != position() || optionVersion != version) {
        dismiss();
        return;
    }
    const auto item = choices.at(index).toObject();
    if (item["proposed"].toBool() && !w->project.suggesting()) {
        w->feedback("Switch to Suggesting to use this proposed definition.");
        return;
    }
    dismiss();
    if (item.contains("target")) {
        const int before = version, at = position();
        const auto id = w->activeId();
        bool ok = false;
        auto key =
            QInputDialog::getText(w, "Add Label", "Label key", QLineEdit::Normal, item["key"].toString(), &ok)
                .trimmed();
        if (!ok)
            return;
        if (before != version || id != w->activeId() || position() != at) {
            w->feedback("The source changed. Choose the reference again.");
            return;
        }
        auto request = input("addLabel");
        request["target"] = item["target"];
        request["at"] = item["at"];
        request["key"] = key;
        request["suggested"] = item["key"];
        const auto plan = Features::call(request);
        if (plan.contains("error")) {
            w->feedback(plan["error"].toString());
            return;
        }
        apply(plan);
    } else {
        const auto text = w->editor->source();
        const auto at = position();
        if (apply(item))
            emit completed({{"before", text}, {"at", at}, {"choice", item["key"]}, {"item", item}});
    }
}

bool Writing::key(QKeyEvent *event) {
    int k = event->key();
    auto mods = event->modifiers() & ~Qt::KeypadModifier;
    bool enter = k == Qt::Key_Return || k == Qt::Key_Enter;
    bool tab = k == Qt::Key_Tab || k == Qt::Key_Backtab;
    if (suggestionsVisible()) {
        if (k == Qt::Key_Escape) {
            dismiss();
            return true;
        }
        if (k == Qt::Key_Up || k == Qt::Key_Down) {
            popup->setCurrentRow((popup->currentRow() + popup->count() + (k == Qt::Key_Down ? 1 : -1)) %
                                 popup->count());
            return true;
        }
        if ((enter || tab) && mods == Qt::NoModifier) {
            if (optionVersion == version && optionAt == position()) {
                accept();
                return true;
            }
            dismiss();
        }
        if (k == Qt::Key_Left || k == Qt::Key_Right || k == Qt::Key_Home || k == Qt::Key_End ||
            (mods & Qt::ControlModifier))
            dismiss();
    }
    if (w->editor->isReadOnly() || !inserting)
        return false;
    auto c = w->editor->textCursor();
    if (k == Qt::Key_Escape) {
        clear();
        return false;
    }
    if ((enter || tab) && mods == Qt::NoModifier && popupTimer.isActive() && wantsCompletion()) {
        popupTimer.stop();
        complete(false);
        if (suggestionsVisible()) {
            accept();
            return true;
        }
    }
    if (tab && (mods == Qt::NoModifier || mods == Qt::ShiftModifier)) {
        const auto step = command("step",
                                  {{"start", w->editor->rawPoint(c.selectionStart())},
                                   {"end", w->editor->rawPoint(c.selectionEnd())},
                                   {"back", k == Qt::Key_Backtab || mods == Qt::ShiftModifier}},
                                  false);
        if (step.contains("caret")) {
            int p = step["caret"].toInt();
            w->editor->selectRaw(p, p);
            return true;
        }
        if (mods == Qt::NoModifier && !c.hasSelection()) {
            c.insertText(indentation());
            return true;
        }
    }
    if (enter && mods == Qt::NoModifier && !c.hasSelection()) {
        const auto plan = command("enter", {{"lists", lists}, {"indent", indentation()}});
        if (plan.contains("edit")) {
            dismiss();
            apply(plan);
            return true;
        }
    }
    return false;
}

bool Writing::eventFilter(QObject *obj, QEvent *event) {
    auto e = w->editor;
    if (obj == e) {
        if (event->type() == QEvent::KeyPress && key(static_cast<QKeyEvent *>(event))) {
            event->accept();
            return true;
        }
        if (event->type() == QEvent::FocusOut)
            dismiss();
    }
    if (obj == e->viewport()) {
        if (event->type() == QEvent::MouseMove && pairHighlight) {
            auto pos = static_cast<QMouseEvent *>(event)->position().toPoint();
            int next = e->rawPoint(e->cursorForPosition(pos).position());
            if (mouse != next) {
                mouse = next;
                pairTimer.start(65);
            }
        } else if (event->type() == QEvent::MouseButtonPress || event->type() == QEvent::Resize)
            dismiss();
        else if (event->type() == QEvent::Leave && pairHighlight) {
            mouse = -1;
            pairTimer.start(35);
        }
    }
    return false;
}

void Writing::match(int at) {
    QList<Editor::Decoration> marks;
    if (pairHighlight && w->project.ready()) {
        const auto result = command("pair", {{"caret", at}});
        for (auto key : {"open", "close"}) {
            auto pos = result[key].toObject();
            if (!pos.isEmpty())
                marks.append(
                    {pos["start"].toInt(), pos["end"].toInt(), w->palette().color(QPalette::Highlight), {}});
        }
    }
    w->editor->decorate("pairs", marks);
}

bool Writing::jumpPair() {
    auto e = w->editor;
    auto c = e->textCursor();
    c.movePosition(QTextCursor::EndOfBlock);
    const auto result = command("jump", {{"limit", e->rawPoint(c.position())}});
    if (!result.contains("caret"))
        return false;
    int pos = result["caret"].toInt();
    e->selectRaw(pos, pos);
    e->ensureCursorVisible();
    return true;
}
