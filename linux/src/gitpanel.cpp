#include "gitpanel.h"
#include "support.h"
#include "ui.h"
#include "window.h"
#include <QCheckBox>
#include <QComboBox>
#include <QDialog>
#include <QDialogButtonBox>
#include <QFileDialog>
#include <QFormLayout>
#include <QHeaderView>
#include <QLineEdit>
#include <QMenuBar>
#include <QMessageBox>
#include <QPushButton>
#include <QSplitter>
#include <QSyntaxHighlighter>
#include <QTabWidget>
#include <QUuid>

using namespace CosetUi;

namespace {
enum Column { Data = Qt::UserRole, Type, Kind };
struct PatchColor : QSyntaxHighlighter {
    explicit PatchColor(QTextDocument *document) : QSyntaxHighlighter(document) {}
    void highlightBlock(const QString &line) override {
        QColor color;
        if (line.startsWith("+"))
            color = QColor(42, 158, 92, 42);
        else if (line.startsWith("-"))
            color = QColor(223, 62, 60, 37);
        else if (line.startsWith("@@"))
            color = QColor(32, 138, 238, 44);
        else
            return;
        QTextCharFormat style;
        style.setBackground(color);
        setFormat(0, line.size(), style);
    }
};
QPlainTextEdit *patch(QString text) {
    auto *view = new QPlainTextEdit;
    view->setReadOnly(true);
    view->setObjectName("patch");
    view->setFont(sourceFont());
    textPanel(view);
    new PatchColor(view->document());
    view->setPlainText(text);
    return view;
}
QStringList selected(QTreeWidget *files, QString area, bool all) {
    QStringList names;
    QTreeWidgetItemIterator it(files);
    while (*it) {
        if ((all || (*it)->isSelected()) && (*it)->data(0, Type).toString() == area)
            names << (*it)->data(0, Data).toJsonObject().value("id").toString();
        ++it;
    }
    return names;
}
} // namespace
GitPanel::GitPanel(Window *window)
    : QObject(window), w(window), session(QUuid::createUuid().toString(QUuid::WithoutBraces)) {
    auto *pane = new QWidget;
    auto *layout = stack(pane);
    QHBoxLayout *row;
    bar(layout, row)->setFixedHeight(38);
    header = label("Git", true);
    header->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    row->addWidget(header, 1);
    reload = tool(symbol("refresh"), "Refresh Git");
    row->addWidget(reload);
    auto *body = new QWidget;
    auto *column = new QVBoxLayout(body);
    column->setContentsMargins(10, 4, 10, 9);
    column->setSpacing(7);
    layout->addWidget(body, 1);
    issue = label("");
    issue->setWordWrap(true);
    issue->hide();
    issue->setObjectName("gitIssue");
    column->addWidget(issue);
    share = new QPushButton;
    share->setObjectName("gitSharing");
    share->hide();
    column->addWidget(share);
    syncNote = label("");
    syncNote->setWordWrap(true);
    syncNote->setTextFormat(Qt::PlainText);
    syncNote->setObjectName("gitSyncStatus");
    syncNote->hide();
    column->addWidget(syncNote);
    init = new QPushButton("Initialize Repository…");
    init->setObjectName("gitInit");
    column->addWidget(init);
#ifdef Q_OS_WIN
    getGit = Support::getGit(body);
    column->addWidget(getGit);
#endif
    auto *remote = new QHBoxLayout;
    remotes = new QComboBox;
    remotes->setAccessibleName("Git remote");
    remotes->setObjectName("remotes");
    remotes->setSizeAdjustPolicy(QComboBox::AdjustToMinimumContentsLengthWithIcon);
    add = tool(symbol("plus"), "Add remote");
    add->setObjectName("addRemote");
    remote->addWidget(remotes, 1);
    remote->addWidget(add);
    column->addLayout(remote);
    auto *network = new QHBoxLayout;
    network->setSpacing(4);
    fetch = new QPushButton("Fetch");
    push = new QPushButton("Push…");
    pull = new QPushButton("Pull…");
    fetch->setObjectName("fetch");
    push->setObjectName("push");
    pull->setObjectName("pull");
    for (auto button : {fetch, pull, push}) {
        button->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Fixed);
        network->addWidget(button, 1);
    }
    column->addLayout(network);
    summary = label("");
    summary->setWordWrap(true);
    column->addWidget(summary);
    files = tree("Git changes and commits");
    files->setObjectName("gitFiles");
    files->setContextMenuPolicy(Qt::CustomContextMenu);
    files->setSelectionMode(QAbstractItemView::ExtendedSelection);
    column->addWidget(files, 1);
    auto *actions = new QHBoxLayout;
    actions->setSpacing(4);
    diff = new QPushButton("Show…");
    stageFile = new QPushButton("Stage");
    unstageFile = new QPushButton("Unstage");
    diff->setObjectName("showPatch");
    stageFile->setObjectName("stage");
    unstageFile->setObjectName("unstage");
    for (auto b : {diff, stageFile, unstageFile}) {
        b->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Fixed);
        actions->addWidget(b, 1);
    }
    column->addLayout(actions);
    message = new QPlainTextEdit;
    message->setPlaceholderText("Commit message");
    message->setAccessibleName("Commit message");
    message->setObjectName("commitMessage");
    message->setFixedHeight(78);
    textPanel(message);
    column->addWidget(message);
    save = new QPushButton("Commit Staged…");
    save->setObjectName("commit");
    save->setProperty("primary", true);
    column->addWidget(save);
    w->addPanel("git", pane);
    auto *menu = w->menuBar()->addMenu("G&it");
    menu->setObjectName("gitMenu");
    menu->addAction("Show Git", QKeySequence("Ctrl+Alt+G"), w, [this] { w->showPanel("git"); });
    menu->addAction("Refresh", this, &GitPanel::refresh);
    menu->addSeparator();
    menu->addAction("Stage All", this, [this] { stage(false, true); });
    menu->addAction("Unstage All", this, [this] { stage(true, true); });
    menu->addAction("Commit Staged…", this, [this] {
        w->showPanel("git");
        message->setFocus();
    });
    menu->addSeparator();
    menu->addAction("Add Remote…", this, [this] {
        w->showPanel("git");
        if (add->isEnabled())
            addRemote();
    });
    connect(reload, &QToolButton::clicked, this, &GitPanel::refresh);
    connect(init, &QPushButton::clicked, this, &GitPanel::confirmInitialize);
    connect(files, &QTreeWidget::itemSelectionChanged, this, &GitPanel::buttons);
    connect(files, &QTreeWidget::itemActivated, this, [this](QTreeWidgetItem *i) {
        if (i->parent())
            inspectDiff();
    });
    connect(files, &QWidget::customContextMenuRequested, this, [this](QPoint p) {
        auto *item = files->itemAt(p);
        if (!item)
            return;
        auto area = item->data(0, Type).toString();
        auto group = item->data(0, Kind).toString();
        QMenu menu;
        if (item->parent())
            menu.addAction("Show Changes…", this, &GitPanel::inspectDiff);
        if (area == "working")
            menu.addAction("Stage", this, [this] { stage(false); });
        if (area == "staged")
            menu.addAction("Unstage", this, [this] { stage(true); });
        if (group == "working")
            menu.addAction("Stage All", this, [this] { stage(false, true); });
        if (group == "staged")
            menu.addAction("Unstage All", this, [this] { stage(true, true); });
        if (!menu.isEmpty())
            menu.exec(files->viewport()->mapToGlobal(p));
    });
    connect(save, &QPushButton::clicked, this, &GitPanel::commit);
    connect(share, &QPushButton::clicked, this, &GitPanel::reviewSharing);
    connect(message, &QPlainTextEdit::textChanged, this, &GitPanel::buttons);
    connect(add, &QToolButton::clicked, this, &GitPanel::addRemote);
    connect(fetch, &QPushButton::clicked, this,
            [this] { execute("fetch", {{"remote", remotes->currentText()}}); });
    connect(push, &QPushButton::clicked, this, [this] { choose(true); });
    connect(pull, &QPushButton::clicked, this, [this] { choose(false); });
    connect(stageFile, &QPushButton::clicked, this, [this] { stage(false); });
    connect(unstageFile, &QPushButton::clicked, this, [this] { stage(true); });
    connect(diff, &QPushButton::clicked, this, &GitPanel::inspectDiff);
    timer.setSingleShot(true);
    connect(&timer, &QTimer::timeout, this, &GitPanel::refresh);
    connect(w, &Window::panelChanged, this, [this](QString key) {
        if (key == "git")
            refresh();
    });
    connect(&w->project, &Project::changed, this, &GitPanel::schedule);
    connect(&w->project, &Project::stateChanged, this, [this] {
        const auto next = w->project.serviceStatus().value("sharedGit").toObject();
        const auto changed = next["revision"] != sharedState["revision"] || next["tag"] != sharedState["tag"];
        if (next["error"] != sharedState["error"] && !next["error"].toString().isEmpty() &&
            w->currentPanel() != "git")
            w->feedback(next["error"].toString());
        sharedState = next;
        if (changed)
            schedule();
        buttons();
    });
    connect(&w->project, &Project::branchChanging, this, [this] {
        data = {};
        restoredDraft.clear();
        message->clear();
        timer.stop();
    });
    render();
}
GitPanel::~GitPanel() {
    // Qt deletes this child after Window's Project member has gone away.
    // Releasing the Git session only needs its id, never the project path.
    Features::call({{"feature", "git"}, {"op", "close"}, {"session", session}});
}
void GitPanel::report(QString reason) {
    issue->setText(reason);
    issue->setVisible(!reason.isEmpty());
    if (!reason.isEmpty()) {
        w->feedback(reason);
        emit problem(reason);
    }
}
void GitPanel::schedule() {
    if (w->currentPanel() == "git") {
        if (running)
            dirty = true;
        else
            timer.start(650);
    }
}
void GitPanel::refresh() {
    if (!w->project.ready())
        return;
    if (running) {
        dirty = true;
        return;
    }
    timer.stop();
    execute("inspect");
}
QJsonObject GitPanel::input(const QString &op, QJsonObject options) const {
    options["feature"] = "git";
    options["op"] = op;
    options["token"] = data.value("token");
    options["session"] = session;
    options["path"] = w->project.folder();
    return options;
}
bool GitPanel::blocked() const {
    auto status = w->project.serviceStatus();
    return running || !w->project.ready() || status.value("checkoutBlocked").toBool() ||
           status.value("switchPending").toBool() || data.value("nested").toBool();
}
QJsonObject GitPanel::actions(QJsonObject fields) const {
    fields["feature"] = "gitUI";
    fields["busy"] = running;
    fields["switching"] = blocked() && !running;
    fields["saved"] = w->project.saved();
    fields["outside"] = !w->project.outsideSaves().isEmpty();
    fields["blocked"] = data.value("blocked");
    fields["localHead"] = data.value("head");
    fields["indexReview"] = data.value("indexReview");
    fields["sharedGit"] = w->project.serviceStatus().value("sharedGit");
    fields["reviewer"] = w->project.reviewer();
    return Features::call(fields);
}
void GitPanel::buttons() {
    const bool repo = data.value("repository").toBool();
    const auto *selected = files->currentItem();
    auto area = selected ? selected->data(0, Type).toString() : QString();
    reload->setEnabled(!running && w->project.ready());
    init->setEnabled(!blocked() && data.value("installed").toBool() && w->project.draft().isEmpty());
    diff->setEnabled(!running && selected && selected->parent());
    bool staged = false;
    for (auto v : data.value("changes").toArray())
        if (v.toObject().value("area") == "staged") {
            staged = true;
            break;
        }
    const auto allowed = actions({{"head", !data.value("head").toString().isEmpty()},
                                  {"remote", remotes->count() > 0},
                                  {"message", message->toPlainText()},
                                  {"staged", staged}});
    const auto index = repo && allowed.value("index").toBool();
    share->setText(allowed["title"].toString());
    share->setVisible(!share->text().isEmpty() && !data.value("nested").toBool());
    share->setEnabled(!blocked() && data.value("installed").toBool());
    syncNote->setText(allowed["activity"].toString());
    syncNote->setVisible(!syncNote->text().isEmpty());
    save->setText(allowed["commitTitle"].toString() + "…");
    save->setAccessibleDescription(allowed["help"].toString());
    stageFile->setEnabled(index && area == "working" && w->project.saved());
    unstageFile->setEnabled(index && area == "staged");
    save->setEnabled(repo && allowed.value("commit").toBool());
    save->setToolTip(allowed.value("commitHold").toString());
    add->setEnabled(repo && !blocked());
    fetch->setEnabled(repo && !running && remotes->count() > 0);
    pull->setEnabled(repo && allowed.value("transfer").toBool());
    push->setEnabled(pull->isEnabled());
    remotes->setEnabled(!running);
}
void GitPanel::render() {
    auto prev = remotes->currentText();
    auto *cur = files->currentItem();
    auto choice = cur ? cur->data(0, Data).toJsonObject().value("id").toString() : QString();
    QSignalBlocker block(files);
    files->clear();
    remotes->clear();
    const bool repo = data.value("repository").toBool(), any = !data.isEmpty();
    const bool empty = any && !repo && !data.value("nested").toBool();
    const bool installed = data.value("installed").toBool();
    init->setVisible(empty && installed && !sharedState["available"].toBool() &&
                     !sharedState["enabled"].toBool());
#ifdef Q_OS_WIN
    getGit->setVisible(empty && !installed);
#endif
    for (QWidget *control : QList<QWidget *>{remotes, add, message, stageFile, unstageFile, diff, save})
        control->setVisible(repo);
    const auto local = data.value("branch").toString();
    header->setText(!repo ? "Git" : local.isEmpty() ? "Detached HEAD" : local);
    header->setToolTip(data.value("head").toString());
    const QString preferred = data.value("preferred").toString();
    for (auto v : data.value("remotes").toArray()) {
        const auto row = v.toObject();
        remotes->addItem(row["name"].toString(), row);
        remotes->setItemData(remotes->count() - 1, row["fetch"].toString(), Qt::ToolTipRole);
    }
    if (remotes->count() > 0) {
        int i = remotes->findText(prev);
        remotes->setCurrentIndex(qMax(0, i >= 0 ? i : remotes->findText(preferred)));
    } else
        remotes->setPlaceholderText("No remote");
    for (auto button : {fetch, pull, push})
        button->setVisible(repo && remotes->count());
    auto text = data.value("tracking").toString();
    if (repo && !data.value("blocked").toString().isEmpty())
        text = data.value("blocked").toString();
    else if (!text.isEmpty())
        text += QString("  ↑%1  ↓%2").arg(data.value("ahead").toInt()).arg(data.value("behind").toInt());
    else if (repo && data.value("changes").toArray().isEmpty())
        text = "No uncommitted changes";
    if (!repo && any) {
        if (data.value("nested").toBool())
            text = "Open the repository root to use Git.";
        else if (!installed)
#ifdef Q_OS_WIN
            text = "Refresh after installing Git.";
#else
            text = "Install Git to use version control.";
#endif
        else if (!w->project.draft().isEmpty())
            text = "Switch to main to initialize Git.";
        else if (!sharedState["available"].toBool() && !sharedState["enabled"].toBool())
            text = "No Git repository";
    }
    summary->setVisible(!text.isEmpty());
    summary->setText(text);
    auto group = [&](QString area, QString name, QJsonArray rows) {
        QTreeWidgetItem *top = nullptr;
        for (auto v : rows) {
            const auto f = v.toObject();
            if (area != "commit" && f["area"] != area)
                continue;
            if (!top) {
                top = new QTreeWidgetItem(files, QStringList{name});
                top->setData(0, Kind, area);
                top->setExpanded(true);
                auto font = top->font(0);
                font.setWeight(QFont::DemiBold);
                top->setFont(0, font);
            }
            const auto title = area == "commit" ? f["title"].toString() : f["path"].toString();
            auto item = new QTreeWidgetItem(top, QStringList{title});
            item->setData(0, Data, f);
            item->setData(0, Type, area);
            item->setToolTip(0, Qt::convertFromPlainText(area == "commit"
                                                             ? title + "\n" + f["author"].toString() + " · " +
                                                                   f["when"].toString()
                                                             : f["description"].toString() + " · " + title));
            if (f["id"] == choice)
                files->setCurrentItem(item);
        }
    };
    for (auto const &p : QList<QPair<QString, QString>>{
             {"conflict", "Conflicts"}, {"staged", "Staged"}, {"working", "Changes"}})
        group(p.first, p.second, data.value("changes").toArray());
    group("commit", "Commits", data.value("history").toArray());
    if (sharedState["draft"].isObject()) {
        const auto key = sharedState["tag"].toString() + data.value("indexReview").toString();
        if (key != restoredDraft && message->toPlainText().isEmpty()) {
            const auto draft = actions({{"op", "savedMessage"}})["message"].toString();
            if (!draft.isEmpty()) {
                restoredDraft = key;
                message->setPlainText(draft);
            }
        }
    }
    buttons();
    emit updated();
}

void GitPanel::execute(QString op, QJsonObject options, Features::Reply callback) {
    if (running || !w->project.ready())
        return;
    if (op != "inspect" && op != "diff" && op != "fetch" && blocked()) {
        report("Finish the branch switch before changing Git.");
        return;
    }
    const auto id = w->project.draft();
    const auto seq = w->project.serviceStatus().value("seq").toInteger();
    if (op != "inspect" && id != branch) {
        report("The branch changed. Refresh Git.");
        return;
    }
    bool staging = false;
    if (op == "index") {
        const auto ids = options.value("files").toArray();
        QJsonArray selected, paths;
        for (auto item : data.value("changes").toArray()) {
            const auto f = item.toObject();
            if (f["area"] == "working" && ids.contains(f["id"]))
                selected.append(f["path"].toString());
        }
        staging = !selected.isEmpty();
        for (auto entry : w->project.outsideSaves()) {
            const auto external = entry.toObject();
            paths.append(external["path"].toString());
            paths.append(external["originalPath"].toString());
        }
        const auto hold = actions({{"op", "index"},
                                   {"staging", staging},
                                   {"paths", paths},
                                   {"selected", selected},
                                   {"sameDraft", id == branch},
                                   {"sameSequence", seq == sequence}})
                              .value("hold")
                              .toString("Review the files again.");
        if (!hold.isEmpty()) {
            report(hold);
            if (staging && seq != sequence)
                refresh();
            return;
        }
    }
    if (op == "init" && !id.isEmpty()) {
        report("Switch to main to initialize Git.");
        return;
    }
    if (op == "commit") {
        const auto hold = actions().value("commitHold").toString("Review the staged files again.");
        if (!hold.isEmpty()) {
            report(hold);
            return;
        }
        options["shared"] = w->project.serviceStatus().value("sharedGit").toObject()["enabled"];
    }
    timer.stop();
    running = true;
    buttons();
    report({});
    options["seq"] = seq;
    auto packet = input(op, options);
    auto call = [this, op, id, seq, staging, packet, callback](const QJsonObject &flush) {
        if (flush.contains("error") || id != w->project.draft() ||
            (staging &&
             (!w->project.saved() || w->project.serviceStatus().value("seq").toInteger() != seq))) {
            running = false;
            buttons();
            report(flush["error"].toString("The paper changed. Review it again."));
            schedule();
            return;
        }
        Features::run(this, packet, [this, op, id, seq, callback](const QJsonObject &answer) {
            running = false;
            if (id != w->project.draft()) {
                data = {};
                render();
                schedule();
                return;
            }
            if (op == "commit" && answer.contains("request")) {
                sharedRequest(answer["request"].toObject(), true);
                return;
            }
            if (answer.contains("error")) {
                report(answer["error"].toString());
                if (op == "inspect") {
                    data = {};
                    render();
                }
            } else if (answer.contains("token")) {
                branch = id;
                sequence = seq;
                data = answer;
                if (op == "commit") {
                    message->clear();
                    w->feedback("Committed staged changes");
                }
                if (op == "push")
                    w->feedback("Pushed to the selected branch");
                if (op == "fetch")
                    w->feedback("Fetch complete");
                render();
                if (op == "index" && sharedState["following"].toBool()) {
                    bool staged = false;
                    for (const auto &row : data.value("changes").toArray())
                        staged |= row.toObject()["area"] == "staged";
                    if (!staged)
                        sharedRequest({{"op", "retryGit"}});
                }
            }
            buttons();
            emit finished(op);
            if (std::exchange(dirty, false))
                schedule();
            if (callback)
                callback(answer);
        });
    };
    if (staging)
        w->project.request({{"op", "flush"}}, this, call);
    else
        call({});
}
void GitPanel::confirmInitialize() {
    if (QMessageBox::question(
            w, "Initialize Git", "Create a Git repository in this folder with main as its first branch?",
            QMessageBox::Yes | QMessageBox::Cancel, QMessageBox::Cancel) == QMessageBox::Yes)
        execute("init");
}
void GitPanel::stage(bool undo, bool all) {
    auto area = undo ? "staged" : "working";
    auto ids = selected(files, area, all);
    if (ids.isEmpty()) {
        w->showPanel("git");
        w->feedback("Select changes to stage or unstage.");
        return;
    }
    execute("index", {{"files", QJsonArray::fromStringList(ids)}});
}
void GitPanel::inspectDiff() {
    auto *item = files->currentItem();
    if (!item || !item->parent() || running)
        return;
    const auto row = item->data(0, Data).toJsonObject();
    auto type = item->data(0, Type).toString();
    const bool revision = type == "commit";
    auto token = data.value("token");
    execute("diff", {{"id", row["id"]}, {"commit", revision}},
            [this, revision, type, row, token](const QJsonObject &r) {
                if (r.contains("error"))
                    return;
                auto *d = new QDialog(w);
                d->setAttribute(Qt::WA_DeleteOnClose);
                d->setWindowTitle(revision ? row["title"].toString() : row["path"].toString());
                d->resize(fittedSize(d, {860, 566}));
                auto *layout = new QVBoxLayout(d);
                layout->addWidget(patch(r["text"].toString()), 1);
                auto *buttons = new QDialogButtonBox(QDialogButtonBox::Close);
                layout->addWidget(buttons);
                if (!revision && type != "conflict") {
                    auto b = buttons->addButton(type == "staged" ? "Unstage" : "Stage",
                                                QDialogButtonBox::ActionRole);
                    connect(b, &QPushButton::clicked, d, [this, token, row, d] {
                        d->accept();
                        if (token != data.value("token")) {
                            report("Git changed. Check the file again.");
                            return;
                        }
                        execute("index", {{"files", QJsonArray{row["id"]}}});
                    });
                }
                connect(buttons, &QDialogButtonBox::rejected, d, &QDialog::reject);
                d->open();
            });
}
void GitPanel::sharedRequest(QJsonObject request, bool commit) {
    if (blocked())
        return;
    running = true;
    buttons();
    report({});
    w->project.request(request, this, [this, commit](const QJsonObject &reply) {
        running = false;
        if (reply.contains("error"))
            report(reply["error"].toString());
        else if (commit)
            message->clear();
        else if (!reply["backup"].toString().isEmpty())
            w->feedback("Saved " + reply["backup"].toString());
        buttons();
        emit finished(commit ? "commit" : "sharedGit");
        schedule();
    });
}

void GitPanel::reviewIncoming(const QJsonObject &plan) {
    if (plan["token"].toString().isEmpty())
        return;
    const auto model = actions({{"op", "reviewIncoming"}, {"plan", plan}});
    auto *dialog = new QDialog(w);
    dialog->setAttribute(Qt::WA_DeleteOnClose);
    dialog->setObjectName("incomingGit");
    dialog->setWindowTitle(model["title"].toString());
    dialog->resize(fittedSize(dialog, {780, 560}));
    auto *column = new QVBoxLayout(dialog);
    auto line = [column](const QString &text) {
        auto *item = new QLabel;
        item->setTextFormat(Qt::PlainText);
        item->setText(text);
        item->setWordWrap(true);
        item->setTextInteractionFlags(Qt::TextSelectableByMouse | Qt::TextSelectableByKeyboard);
        column->addWidget(item);
        return item;
    };
    for (const auto &row : model["commits"].toArray())
        line(row.toString());
    const auto pages = model["tabs"].toArray();
    if (pages.size() == 1) {
        column->addWidget(patch(pages.first().toObject()["patch"].toString()), 1);
    } else {
        auto *tabs = new QTabWidget;
        for (const auto &page : pages) {
            const auto row = page.toObject();
            tabs->addTab(patch(row["patch"].toString()), row["title"].toString());
        }
        column->addWidget(tabs, 1);
    }
    line(model["detail"].toString());
    auto *warning = line("Git updated. Reopen the comparison to see the latest commit.");
    auto *box = new QDialogButtonBox(QDialogButtonBox::Cancel);
    auto *accept = box->addButton(model["accept"].toString(), QDialogButtonBox::AcceptRole);
    accept->setObjectName("confirmGitUpdate");
    box->button(QDialogButtonBox::Cancel)->setDefault(true);
    column->addWidget(box);
    const auto tag = plan["tag"];
    const auto room = w->project.access().value("room");
    const auto draft = w->project.draft();
    auto valid = [this, tag, room, draft] {
        const auto next = w->project.serviceStatus().value("sharedGit").toObject();
        return next["review"].toBool() && next["tag"] == tag && draft == w->project.draft() &&
               room == w->project.access().value("room");
    };
    auto check = [warning, accept, valid] {
        const auto current = valid();
        accept->setEnabled(current);
        warning->setVisible(!current);
    };
    connect(&w->project, &Project::stateChanged, dialog, check);
    check();
    connect(box, &QDialogButtonBox::rejected, dialog, &QDialog::reject);
    connect(box, &QDialogButtonBox::accepted, dialog, &QDialog::accept);
    connect(dialog, &QDialog::accepted, this, [this, valid, command = model["command"].toObject()] {
        if (valid())
            sharedRequest(command);
    });
    dialog->open();
}

void GitPanel::reviewSharing() {
    if (blocked())
        return;
    const auto action = actions().value("action").toString();
    if (action == "retryGit") {
        sharedRequest({{"op", action}});
        return;
    }
    const auto draft = w->project.draft();
    const auto room = w->project.access().value("room");
    const auto follow = action == "followGit";
    auto ask = [this, draft, room, follow, action](const QJsonObject &plan) {
        running = false;
        buttons();
        if (plan.contains("error")) {
            report(plan["error"].toString());
            return;
        }
        if (draft != w->project.draft() || room != w->project.access().value("room"))
            return;
        if (plan["retry"].toBool())
            return;
        if (action == "previewGitUpdate" || plan.contains("shared")) {
            reviewIncoming(plan);
            return;
        }
        QMessageBox dialog(QMessageBox::Question, follow ? "Get Shared Git History" : "Share Git History", {},
                           QMessageBox::Cancel, w);
        dialog.setTextFormat(Qt::PlainText);
        dialog.setText(actions({{"op", "confirmSharing"}, {"plan", plan}, {"follow", follow}})
                           .value("message")
                           .toString());
        auto confirm = dialog.addButton(follow ? "Get History" : "Share History", QMessageBox::AcceptRole);
        dialog.exec();
        if (dialog.clickedButton() != confirm || draft != w->project.draft() ||
            room != w->project.access().value("room"))
            return;
        if (follow)
            sharedRequest({{"op", "followGit"}});
        else
            sharedRequest({{"op", "shareGit"}, {"token", plan["token"]}});
    };
    if (follow)
        ask({});
    else if (action == "previewGitShare" || action == "previewGitUpdate") {
        running = true;
        buttons();
        w->project.request({{"op", action}}, this, ask);
    }
}

void GitPanel::commit() {
    if (!save->isEnabled())
        return;
    // A peer may keep typing throughout this dialog. A refresh invalidates
    // the inspection token even when the reviewed index is identical.
    const auto reviewed = data;
    const auto draft = w->project.draft();
    const auto room = w->project.access().value("room");
    QDialog d(w);
    d.setWindowTitle("Commit Staged Changes");
    d.resize(520, 360);
    auto layout = new QVBoxLayout(&d);
    auto form = new QFormLayout;
    auto name = new QLineEdit(data.value("author").toString()),
         email = new QLineEdit(data.value("email").toString());
    name->setObjectName("commitAuthor");
    email->setObjectName("commitEmail");
    form->addRow("&Author", name);
    form->addRow("&Email", email);
    layout->addLayout(form);
    auto *files = tree("Staged files");
    for (auto entry : data.value("changes").toArray()) {
        const auto f = entry.toObject();
        if (f["area"] == "staged")
            new QTreeWidgetItem(files,
                                QStringList{f["description"].toString() + "   " + f["path"].toString()});
    }
    layout->addWidget(files, 1);
    auto *text = new QPlainTextEdit(message->toPlainText());
    text->setAccessibleName("Commit message");
    layout->addWidget(text, 1);
    auto box = new QDialogButtonBox(QDialogButtonBox::Cancel);
    const auto shared = sharedState["enabled"].toBool();
    box->addButton(shared ? "Commit and Share" : "Commit", QDialogButtonBox::AcceptRole)
        ->setObjectName("confirmCommit");
    layout->addWidget(box);
    connect(box, &QDialogButtonBox::rejected, &d, &QDialog::reject);
    connect(box, &QDialogButtonBox::accepted, &d, &QDialog::accept);
    if (d.exec() != QDialog::Accepted)
        return;
    message->setPlainText(text->toPlainText());
    if (draft != w->project.draft() || room != w->project.access().value("room") ||
        shared != sharedState["enabled"].toBool() || reviewed.value("branch") != data.value("branch") ||
        reviewed.value("head") != data.value("head") ||
        reviewed.value("indexReview") != data.value("indexReview")) {
        report("The staged content changed. Review it again.");
        return;
    }
    execute("commit", {{"message", text->toPlainText()}, {"author", name->text()}, {"email", email->text()}});
}
void GitPanel::addRemote() {
    QDialog d(w);
    d.setWindowTitle("Add Git Remote");
    auto *layout = new QFormLayout(&d);
    auto *name = new QLineEdit(remotes->count() ? "" : "origin");
    name->setObjectName("remoteName");
    auto *address = new QLineEdit;
    address->setObjectName("remoteAddress");
    address->setMinimumWidth(300);
    address->setPlaceholderText("SSH, HTTPS or local path");
    auto row = new QHBoxLayout;
    row->addWidget(address, 1);
    auto folder = tool(symbol("folder"), "Choose local repository");
    row->addWidget(folder);
    connect(folder, &QToolButton::clicked, &d, [&] {
        auto path = QFileDialog::getExistingDirectory(&d, "Choose Local Repository");
        if (!path.isEmpty())
            address->setText(path);
    });
    layout->addRow("&Name", name);
    layout->addRow("&Address", row);
    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Cancel);
    buttons->addButton("Add Remote", QDialogButtonBox::AcceptRole)->setObjectName("confirmRemote");
    layout->addRow(buttons);
    connect(buttons, &QDialogButtonBox::accepted, &d, &QDialog::accept);
    connect(buttons, &QDialogButtonBox::rejected, &d, &QDialog::reject);
    if (d.exec() == QDialog::Accepted)
        execute("addRemote", {{"name", name->text()}, {"address", address->text()}});
}
void GitPanel::choose(bool pushing) {
    const auto ref = remotes->currentData().toJsonObject();
    if (ref.isEmpty())
        return;
    auto token = data.value("token");
    QDialog d(w);
    d.setWindowTitle(pushing ? "Push to Remote" : "Compare with Remote");
    auto *form = new QFormLayout(&d);
    auto *topic = new QComboBox;
    topic->setObjectName("remoteBranch");
    topic->setEditable(true);
    const auto remote = ref["name"].toString(), prefix = remote + "/";
    auto target = ref["target"].toString();
    topic->addItem(target);
    for (auto entry : data.value("trackingBranches").toArray()) {
        const auto name = entry.toString();
        if (name.startsWith(prefix) && name != prefix + target)
            topic->addItem(name.mid(prefix.size()));
    }
    auto address = label(ref[pushing ? "push" : "fetch"].toString());
    address->setTextInteractionFlags(Qt::TextSelectableByMouse);
    address->setWordWrap(true);
    address->setMinimumWidth(310);
    form->addRow("Remote", label(remote, true));
    form->addRow("Address", address);
    form->addRow("Local branch", label(data.value("branch").toString()));
    form->addRow("Remote branch", topic);
    auto *extra = new QCheckBox(pushing ? "Set as upstream" : "Fetch before comparing");
    extra->setChecked(!pushing || data.value("tracking").toString().isEmpty());
    form->addRow(extra);
    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Cancel);
    buttons->addButton(pushing ? "Review Push" : "Compare", QDialogButtonBox::AcceptRole)
        ->setObjectName("compareRemote");
    form->addRow(buttons);
    connect(buttons, &QDialogButtonBox::accepted, &d, &QDialog::accept);
    connect(buttons, &QDialogButtonBox::rejected, &d, &QDialog::reject);
    if (d.exec() != QDialog::Accepted)
        return;
    if (token != data.value("token")) {
        report("Git changed. Choose a destination again.");
        return;
    }
    QJsonObject options{{"remote", remote},
                        {"branch", topic->currentText().trimmed()},
                        {pushing ? "track" : "fetch", extra->isChecked()}};
    const auto id = w->project.draft();
    const auto shared = w->project.access().value("room");
    execute(pushing ? "outgoing" : "incoming", options,
            [this, pushing, options, id, shared, token](const QJsonObject &r) {
                if (r.contains("error"))
                    return;
                auto result = r;
                result["live"] = id;
                result["shared"] = shared;
                result["state"] = token;
                preview(pushing, options, result);
            });
}

QString GitPanel::pullReason(const QJsonObject &review) const {
    const auto packet = review["packet"].toObject();
    const auto &project = w->project;
    const auto access = project.access();
    const auto state = project.serviceStatus();
    const bool current = review["state"] == data.value("token") && packet["seq"] == state.value("seq") &&
                         review["live"] == project.draft() && review["shared"] == access["room"];
    return actions({{"op", "pull"},
                    {"incoming", review["count"]},
                    {"diverged", review["diverged"]},
                    {"packet", !packet.isEmpty()},
                    {"reviewer", project.reviewer()},
                    {"current", current},
                    {"clean", review["clean"]},
                    {"warnings", !project.warning().isEmpty() ||
                                     !state.value("reviews").toArray().isEmpty() || !project.canAct()},
                    {"synced", access["mode"] != "project" || access["synced"].toBool()}})
        .value("hold")
        .toString("Compare the branches again.");
}
void GitPanel::applyPull(QJsonObject review) {
    const auto blocked = pullReason(review);
    if (!blocked.isEmpty()) {
        report(blocked);
        return;
    }
    running = true;
    buttons();
    w->project.request(review.value("packet").toObject(), this, [this](const QJsonObject &reply) {
        running = false;
        buttons();
        emit finished("pull");
        if (reply.contains("error")) {
            report(reply["error"].toString());
            return;
        }
        w->feedback(reply["warning"].toString("Pulled changes into the live paper"));
        refresh();
    });
}
void GitPanel::preview(bool pushing, QJsonObject fields, QJsonObject result) {
    QDialog d(w);
    d.setObjectName("remoteReview");
    d.resize(fittedSize(&d, {750, pushing ? 412 : 615}));
    const auto destination = result.value("label").toString();
    d.setWindowTitle(pushing ? "Push to " + destination : "Pull from " + destination);
    auto layout = new QVBoxLayout(&d);
    auto *address = label(result.value("address").toString());
    address->setWordWrap(true);
    layout->addWidget(address);
    auto count = result.value("count").toInt();
    auto *title =
        label(pushing ? QString("%1 outgoing").arg(count)
                      : QString("%1 incoming · %2 outgoing").arg(count).arg(result.value("outgoing").toInt()),
              true);
    layout->addWidget(title);
    auto split = new QSplitter(Qt::Vertical);
    layout->addWidget(split, 1);
    auto list = tree("Commits");
    list->setHeaderLabels({"Commit", "Message", "Author", "When"});
    list->setHeaderHidden(false);
    list->header()->setSectionResizeMode(0, QHeaderView::ResizeToContents);
    list->header()->setSectionResizeMode(1, QHeaderView::Stretch);
    list->header()->setSectionResizeMode(2, QHeaderView::ResizeToContents);
    list->setRootIsDecorated(false);
    for (auto v : result.value("commits").toArray()) {
        const auto commit = v.toObject();
        new QTreeWidgetItem(list, QStringList{commit["id"].toString().left(8), commit["title"].toString(),
                                              commit["author"].toString(), commit["when"].toString()});
    }
    split->addWidget(list);
    if (!pushing && !result.value("text").toString().isEmpty()) {
        split->addWidget(patch(result.value("text").toString()));
        split->setSizes({128, 360});
    }
    auto reason = label("");
    reason->setWordWrap(true);
    layout->addWidget(reason);
    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Cancel);
    auto apply = buttons->addButton(pushing ? "Push" : "Pull", QDialogButtonBox::AcceptRole);
    apply->setObjectName("applyTransfer");
    layout->addWidget(buttons);
    connect(buttons, &QDialogButtonBox::accepted, &d, &QDialog::accept);
    connect(buttons, &QDialogButtonBox::rejected, &d, &QDialog::reject);
    auto update = [&, this] {
        const auto warning =
            pushing ? (result.value("state") != data.value("token") ? QString("Git changed. Review again.")
                                                                    : QString())
                    : pullReason(result);
        QString detail;
        if (!warning.isEmpty())
            detail = warning;
        else if (pushing) {
            if (!result.value("tracked").toBool())
                detail = "No matching tracking branch. Showing the local commit history.";
            else if (count == 0)
                detail = "No outgoing commits.";
        } else if (sharedState["enabled"].toBool())
            detail = actions().value("pullInfo").toString();
        else
            detail = w->project.access().value("mode") == "project"
                         ? "Fast-forward the local checkout and share the new contents with everyone on this "
                           "live branch."
                         : "Fast-forward the local checkout and update this live branch.";
        if (count > list->topLevelItemCount())
            detail += QString(" Showing the latest %1 commits.").arg(list->topLevelItemCount());
        reason->setText(detail);
        reason->setVisible(!detail.isEmpty());
        apply->setEnabled(warning.isEmpty() && !running && count > 0);
    };
    connect(&w->project, &Project::stateChanged, &d, update);
    connect(this, &GitPanel::updated, &d, update);
    update();
    if (d.exec() != QDialog::Accepted)
        return;
    if (pushing) {
        fields["nonce"] = result.value("nonce");
        execute("push", fields);
    } else
        applyPull(result);
}
