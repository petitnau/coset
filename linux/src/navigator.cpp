#include "coset_features.h"
#include "history.h"
#include "ui.h"
#include "window.h"
#include "writing.h"
#include <QAction>
#include <QFileInfo>
#include <QMenu>
#include <QScrollBar>
#include <QTreeWidgetItemIterator>

using namespace CosetUi;

namespace {
QTreeWidget *list(QVBoxLayout *box, const QString &name, const QString &id) {
    auto t = tree(name);
    t->setObjectName(id);
    t->setRootIsDecorated(false);
    t->setUniformRowHeights(false);
    t->setTextElideMode(Qt::ElideRight);
    t->setVerticalScrollMode(QAbstractItemView::ScrollPerPixel);
    box->addWidget(t, 1);
    return t;
}

QTreeWidgetItem *entry(QTreeWidget *view, const QString &text, const QString &detail,
                       const QJsonObject &data) {
    const auto both = detail.isEmpty() ? text : text + "\n" + detail;
    auto item = new QTreeWidgetItem(view, {both});
    item->setSizeHint(0, QSize(100, (detail.isEmpty() ? 1 : 2) * view->fontMetrics().lineSpacing() + 16));
    item->setData(0, Qt::UserRole, data);
    item->setToolTip(0, Qt::convertFromPlainText(both));
    return item;
}

void note(QTreeWidget *view, const QString &text, bool strong = false) {
    auto row = new QTreeWidgetItem(view, {text});
    row->setFlags(Qt::ItemIsEnabled);
    auto font = view->font();
    font.setBold(strong);
    row->setFont(0, font);
    row->setToolTip(0, Qt::convertFromPlainText(text));
}

QToolButton *linkAction(QAction *action) {
    auto b = new QToolButton;
    b->setDefaultAction(action);
    b->setToolButtonStyle(Qt::ToolButtonTextOnly);
    b->setAutoRaise(true);
    return b;
}

class Issues final : public QWidget {
public:
    explicit Issues(Window *window) : w(window) {
        auto body = stack(this);
        QHBoxLayout *row;
        bar(body, row)->setFixedHeight(38);
        row->addWidget(label("Issues", true));
        row->addStretch();
        row->addWidget(linkAction(w->findChild<QAction *>("log")));
        items = list(body, "Issues in this project", "issueList");
        auto activate = [this](QTreeWidgetItem *item) {
            const auto v = item->data(0, Qt::UserRole).toJsonObject();
            if (v.isEmpty())
                return;
            if (v.contains("key")) {
                w->writing->inspectKey(v["key"].toString());
                return;
            }
            int line = v["line"].toInt();
            for (auto &file : w->project.files()) {
                if (line <= 0 || file.path != v["path"].toString() || !file.source())
                    continue;
                auto id = file.id;
                w->remember();
                w->showSource();
                w->openFile(id);
                w->editor->jump(line, .32);
                w->editor->setFocus();
                return;
            }
            w->findChild<QAction *>("log")->trigger();
        };
        connect(items, &QTreeWidget::itemClicked, this, activate);
        connect(items, &QTreeWidget::itemActivated, this, activate);
        connect(w, &Window::panelChanged, this, &Issues::refresh);
        connect(w->writing, &Writing::indexedPaper, this, &Issues::refresh);
        for (auto signal : {&Typesetter::completed, &Typesetter::verified})
            connect(&w->typesetter, signal, this, &Issues::refresh);
        connect(&w->typesetter, &Typesetter::failed, this, &Issues::refresh);
        connect(&w->project, &Project::branchChanging, this, [this] {
            ++generation;
            items->clear();
        });
    }

private:
    Window *w;
    QTreeWidget *items;
    int generation = 0;
    void refresh() {
        auto id = ++generation;
        if (!isVisible() || w->project.changingBranch())
            return;
        auto job = w->writing->issueRequest();
        const auto meta = w->typesetter.report();
        const auto diagnostics = meta["issues"].toArray();
        auto error = meta["error"].toString();
        if (error.isEmpty())
            job["warnings"] = diagnostics;
        Features::run(this, job, [this, id, error, diagnostics](const QJsonObject &r) {
            if (generation != id || !isVisible())
                return;
            auto scroll = items->verticalScrollBar()->value();
            items->clear();
            auto problems = error.isEmpty() && r.contains("warnings") ? r["warnings"].toArray() : diagnostics;
            if (!error.isEmpty() && problems.isEmpty())
                problems.append(QJsonObject{{"message", error}});
            const auto icon = themed("dialog-warning", QStyle::SP_MessageBoxWarning);
            for (auto raw : problems) {
                const auto p = raw.toObject();
                auto path = p["path"].toString();
                if (!path.isEmpty() && p["line"].toInt() > 0)
                    path += " · " + QString::number(p["line"].toInt());
                auto item = entry(items, p["message"].toString().simplified(), path, p);
                item->setIcon(0,
                              error.isEmpty() ? icon : themed("dialog-error", QStyle::SP_MessageBoxCritical));
            }
            for (auto raw : r["rows"].toArray()) {
                const auto ref = raw.toObject();
                bool duplicate = ref["problem"] == "Duplicate";
                QString title = duplicate ? "Duplicate " : "Unresolved ";
                title += ref["kind"].toString().toLower() + " “" + ref["key"].toString() + "”";
                const auto places = ref[duplicate ? "definitions" : "uses"].toArray();
                QString location;
                if (!places.isEmpty()) {
                    const auto first = places.first().toObject();
                    location = first["path"].toString() + " · " + QString::number(first["line"].toInt());
                    if (places.size() > 1)
                        location += QString("  +%1").arg(places.size() - 1);
                }
                entry(items, title, location, ref)->setIcon(0, icon);
            }
            if (!items->topLevelItemCount())
                note(items, r.contains("error")                ? r["error"].toString()
                            : w->typesetter.busy()             ? "Typesetting…"
                            : w->typesetter.report().isEmpty() ? "No build yet"
                                                               : "No issues");
            items->verticalScrollBar()->setValue(scroll);
        });
    }
};

// The navigator requests the same sessions as File History. It can stay open
// while typing, so postpone reads until the journal has acknowledged the edit.
class Recent final : public QWidget {
public:
    Recent(Window *window, QAction *review, QAction *project, QAction *file, QAction *authors) : w(window) {
        auto body = stack(this);
        QHBoxLayout *row;
        bar(body, row)->setFixedHeight(38);
        row->addWidget(linkAction(review));
        row->addStretch();
        bar(body, row)->setFixedHeight(38);
        current = label("", true);
        current->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
        row->addWidget(current, 1);
        auto reload = tool(symbol("refresh"), "Refresh history");
        connect(reload, &QToolButton::clicked, this, [this] { schedule(true); });
        row->addWidget(reload);
        items = list(body, "Recent edits", "recentEdits");
        auto visit = [this](QTreeWidgetItem *item) {
            const auto row = item->data(0, Qt::UserRole).toJsonObject();
            if (!row.isEmpty() && forCurrentFile())
                w->versions->open(HistoryDialog::FileVersions, id, row["seq"].toInt(), true);
        };
        connect(items, &QTreeWidget::itemClicked, this, visit);
        connect(items, &QTreeWidget::itemActivated, this, visit);
        bar(body, row);
        row->addWidget(linkAction(file));
        row->addStretch();
        auto button = tool(symbol("users"), "Show line authors (Ctrl+Alt+A)");
        button->setCheckable(true);
        connect(button, &QToolButton::clicked, authors, &QAction::trigger);
        connect(authors, &QAction::toggled, button, &QToolButton::setChecked);
        connect(authors, &QAction::enabledChanged, button, &QToolButton::setEnabled);
        button->setEnabled(authors->isEnabled());
        row->addWidget(button);
        bar(body, row);
        row->addWidget(linkAction(project));
        row->addStretch();
        timer.setSingleShot(true);
        connect(&timer, &QTimer::timeout, this, &Recent::load);
        connect(w, &Window::panelChanged, this, [this] { schedule(true); });
        connect(w, &Window::fileOpened, this, [this] { schedule(true); });
        auto update = [this] { schedule(false); };
        connect(&w->project, &Project::stateChanged, this, update);
        connect(&w->project, &Project::changed, this, update);
        connect(&w->project, &Project::branchChanging, this, [this] {
            ++generation;
            items->clear();
            timer.stop();
        });
    }

private:
    Window *w;
    QTreeWidget *items;
    QLabel *current;
    QTimer timer;
    QString id, branch;
    int generation = 0, seq = -1;
    bool forCurrentFile() const {
        return w->project.ready() && w->activeId() == id && branch == w->project.draft() &&
               !w->project.changingBranch();
    }
    void schedule(bool refresh) {
        auto &p = w->project;
        if (!isVisible()) {
            timer.stop();
            ++generation;
            return;
        }
        bool different = !forCurrentFile();
        auto file = p.file(w->activeId());
        if (different || !file || !file->source()) {
            ++generation;
            seq = -1;
            items->clear();
            timer.stop();
            id = w->activeId();
            branch = p.draft();
            current->setText(file ? QFileInfo(file->path).fileName() : "");
            current->setToolTip(file ? file->path : "");
        }
        if (!file || !file->source() || !forCurrentFile()) {
            note(items, p.ready() ? "Select a source file" : "Connecting…");
            return;
        }
        current->setText(QFileInfo(file->path).fileName());
        current->setToolTip(file->path);
        if (p.unsent()) {
            timer.stop();
            seq = -1;
            ++generation;
            return;
        }
        auto next = p.serviceStatus().value("seq").toInt();
        if (!refresh && next == seq)
            return;
        ++generation;
        seq = next;
        timer.start(refresh || different || !items->topLevelItemCount() ? 0 : 500);
    }
    void load() {
        if (!isVisible() || !forCurrentFile() || w->project.unsent())
            return;
        w->project.request(
            {{"op", "history"}, {"id", id}, {"expanded", false}, {"members", false}, {"sessions", true}},
            this, [this, n = generation](const QJsonObject &r) {
                if (n != generation || !forCurrentFile() || !isVisible())
                    return;
                auto offset = items->verticalScrollBar()->value();
                items->clear();
                if (r.contains("error")) {
                    note(items, r["error"].toString());
                    return;
                }
                auto revisions = r["revisions"].toArray();
                while (revisions.size() > 16)
                    revisions.removeLast();
                const auto data =
                    Features::call({{"feature", "history"},
                                    {"op", "revisions"},
                                    {"rows", revisions},
                                    {"shared", w->project.access().value("mode") == "project"}});
                const auto rows = data["rows"].toArray();
                QString day;
                for (int i = 0; i < rows.size() && i < 15; i++) {
                    const auto v = rows[i].toObject();
                    const auto date = v["day"].toString();
                    if (day != date && !date.isEmpty())
                        note(items, date, true);
                    day = date;
                    const auto title = v["title"].toString(), author = v["author"].toString();
                    auto item = entry(items, title == author ? author : author + " · " + title,
                                      v["detail"].toString(), v);
                    item->setData(0, Qt::UserRole + 1, i);
                }
                if (rows.isEmpty())
                    note(items, data.contains("error") ? data["error"].toString() : "No saved changes");
                items->verticalScrollBar()->setValue(offset);
                if (rows.size() > 1)
                    QTimer::singleShot(135, this, [this, n, rows] { totals(n, rows, 0, {}); });
            });
    }
    // Read each revision once, newest to oldest. Only one request is outstanding
    // and no document text is retained by the list once the totals are ready.
    void totals(int n, const QJsonArray &rows, int index, const QJsonObject &after) {
        if (n != generation || !forCurrentFile() || !isVisible() || index >= rows.size())
            return;
        int revision = rows[index].toObject().value("seq").toInt();
        w->project.request({{"op", "revision"}, {"id", id}, {"revision", revision}}, this,
                           [this, n, index, rows, revision, after](const QJsonObject &r) {
                               if (n != generation || !forCurrentFile() || !isVisible())
                                   return;
                               if (r["revision"].toInt() != revision || !r["text"].isString()) {
                                   totals(n, rows, index + 1, {});
                                   return;
                               }
                               if (after.isEmpty()) {
                                   totals(n, rows, index + 1, r);
                                   return;
                               }
                               Features::run(
                                   this,
                                   {{"feature", "history"},
                                    {"op", "total"},
                                    {"before", r["text"]},
                                    {"after", after["text"]}},
                                   [this, n, index, rows, r](const QJsonObject &diff) {
                                       if (n != generation || !forCurrentFile() || !isVisible())
                                           return;
                                       if (diff.contains("added")) {
                                           for (int i = 0; i < items->topLevelItemCount(); i++) {
                                               auto item = items->topLevelItem(i);
                                               if (item->data(0, Qt::UserRole + 1).toInt() != index - 1 ||
                                                   !item->data(0, Qt::UserRole).isValid())
                                                   continue;
                                               const auto metrics = QString("   +%1  −%2")
                                                                        .arg(diff["added"].toInt())
                                                                        .arg(diff["removed"].toInt());
                                               auto value = item->text(0);
                                               value.insert(value.indexOf('\n'), metrics);
                                               item->setText(0, value);
                                               item->setToolTip(0, Qt::convertFromPlainText(value));
                                               break;
                                           }
                                       }
                                       totals(n, rows, index + 1, r);
                                   });
                           });
    }
};
} // namespace

QWidget *History::recentPane() {
    return new Recent(w, catchUp, projectHistory, fileHistory, authors);
}

void Window::followOutline() {
    if (!sections->isVisible())
        return;
    const int line = editor->textCursor().blockNumber() + 1;
    QTreeWidgetItem *item = nullptr;
    for (QTreeWidgetItemIterator it(sections); *it; ++it) {
        if ((*it)->data(0, Qt::UserRole).toString() == selected &&
            (*it)->data(0, Qt::UserRole + 2).toInt() <= line)
            item = *it;
    }
    // Highlight the visible ancestor without undoing a user's fold.
    for (auto p = item ? item->parent() : nullptr; p; p = p->parent())
        if (!p->isExpanded())
            item = p;
    if (item == sections->currentItem())
        return;
    QSignalBlocker guard(sections);
    sections->setCurrentItem(item);
    if (item)
        sections->scrollToItem(item);
}

void Window::panelIndicator(const QString &key, int open, int unread, int errors) {
    auto button = findChild<QToolButton *>(key + "Panel");
    if (!button)
        return;
    const QVariantList counts{open, unread, errors};
    if (button->property("counts") == counts)
        return;
    button->setProperty("counts", counts);
    const auto info = Features::call({{"feature", "sidebarIndicator"},
                                      {"pane", key},
                                      {"open", open},
                                      {"unread", unread},
                                      {"errors", errors}});
    const auto title = info["label"].toString();
    button->setAccessibleName(title);
    button->setToolTip(title + button->property("shortcutHint").toString());
    auto dot = button->findChild<QWidget *>("indicator");
    if (!dot) {
        dot = new QWidget(button);
        dot->setObjectName("indicator");
        dot->setAttribute(Qt::WA_TransparentForMouseEvents);
        dot->setGeometry(20, 2, 6, 6);
        connect(button, &QToolButton::toggled, dot, [button, dot](bool checked) {
            dot->setVisible(!checked && button->property("badged").toBool());
        });
    }
    const auto badge = info["badge"].toString();
    const bool visible = badge == "error" || badge == "unread";
    button->setProperty("badged", visible);
    dot->setStyleSheet(badge == "error" ? "background:#d12b2b;border-radius:3px;"
                                        : "background:palette(highlight);border-radius:3px;");
    dot->setVisible(visible && !button->isChecked());
}

void Window::finishNavigator() {
    addPanel("issues", new Issues(this));
    addPanel("history", versions->recentPane());
    const auto sidebarUI = Features::workspaceUI()["sidebar"].toObject();
    auto menu = new QMenu(sidebarUI["title"].toString(), this);
    menu->setObjectName("navigatorMenu");
    auto view = findChild<QMenu *>("viewMenu");
    view->insertMenu(view->actions().at(view->actions().indexOf(showFiles) + 1), menu);
    const auto order = sidebarUI["panes"].toArray();
    int tab = 0;
    for (int i = 0; i < order.size(); ++i) {
        const auto pane = order.at(i).toObject();
        const auto key = pane["id"].toString();
        if (pane["tab"].toBool(true)) {
            auto b = findChild<QToolButton *>(key + "Panel");
            Q_ASSERT(b);
            panelBar->removeWidget(b);
            panelBar->insertWidget(tab++, b);
            b->setFixedWidth(27);
            b->setIconSize(QSize(18, 18));
        }
        auto action =
            menu->addAction(symbol(pane["icon"].toString()), pane["title"].toString(),
                            QKeySequence(pane["shortcut"].toString()), this, [this, key] { showPanel(key); });
        action->setObjectName(key + "Navigator");
        action->setCheckable(true);
        connect(menu, &QMenu::aboutToShow, action,
                [this, key, action] { action->setChecked(sidebar->isVisible() && currentPanel() == key); });
    }
    panelBar->insertStretch(0);
    connect(writing, &Writing::indexedPaper, this, &Window::followOutline);
    connect(this, &Window::panelChanged, this, &Window::followOutline);
    connect(editor, &Editor::cursorPositionChanged, this, &Window::followOutline);
    connect(this, &Window::fileOpened, this, &Window::followOutline);
}
