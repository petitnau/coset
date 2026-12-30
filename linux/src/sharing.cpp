#include "library.h"
#include "ui.h"
#include "window.h"
#include <QCheckBox>
#include <QComboBox>
#include <QDialog>
#include <QDialogButtonBox>
#include <QFileInfo>
#include <QHeaderView>
#include <QLineEdit>
#include <QMenuBar>
#include <QMessageBox>
#include <QPushButton>
#include <QTimer>

using namespace CosetUi;

namespace {
bool confirm(QWidget *owner, QString title, QString detail, QString action, bool destructive = false) {
    QMessageBox box(QMessageBox::Question, title, "", QMessageBox::Cancel, owner);
    box.setTextFormat(Qt::PlainText);
    box.setText(detail);
    auto *go = box.addButton(action, destructive ? QMessageBox::DestructiveRole : QMessageBox::AcceptRole);
    box.setDefaultButton(QMessageBox::Cancel);
    box.exec();
    return box.clickedButton() == go;
}
} // namespace
class People final : public QDialog {
public:
    People(Library *l, QWidget *owner, QString id) : QDialog(owner), library(l), room(id) {
        setObjectName("people");
        setAttribute(Qt::WA_DeleteOnClose);
        setWindowTitle("People and Access");
        resize(562, 420);
        auto *layout = new QVBoxLayout(this);
        layout->setSpacing(12);
        layout->setContentsMargins(18, 16, 18, 14);
        heading = label("", true);
        layout->addWidget(heading);
        auto *top = new QHBoxLayout;
        username = new QLineEdit;
        username->setPlaceholderText("Username or public ID");
        username->setAccessibleName("Invite by username or public ID");
        username->setObjectName("inviteName");
        username->setMaxLength(128);
        role = new QComboBox;
        role->addItems({"Editor", "Reviewer"});
        role->setAccessibleName("Role");
        role->setObjectName("inviteRole");
        invite = new QPushButton("Invite");
        invite->setObjectName("invite");
        top->addWidget(username, 1);
        top->addWidget(role);
        top->addWidget(invite);
        layout->addLayout(top);
        list = tree("People");
        list->setObjectName("members");
        list->setRootIsDecorated(false);
        list->setHeaderLabels({"Username", "Access", "Invitation"});
        list->setHeaderHidden(false);
        list->header()->setSectionResizeMode(0, QHeaderView::Stretch);
        layout->addWidget(list, 1);
        auto *row = new QHBoxLayout;
        remove = new QPushButton("Remove…");
        remove->setObjectName("removeMember");
        row->addWidget(remove);
        row->addStretch();
        refresh = new QPushButton("Refresh");
        row->addWidget(refresh);
        layout->addLayout(row);
        access = new QWidget;
        actions = new QHBoxLayout(access);
        actions->setContentsMargins(0, 0, 0, 0);
        layout->addWidget(access);
        issue = label("");
        issue->setWordWrap(true);
        issue->hide();
        layout->addWidget(issue);
        auto *buttons = new QDialogButtonBox(QDialogButtonBox::Close);
        layout->addWidget(buttons);
        QObject::connect(buttons, &QDialogButtonBox::rejected, this, &QDialog::reject);
        QObject::connect(refresh, &QPushButton::clicked, this, [this] { request("people", {}); });
        QObject::connect(invite, &QPushButton::clicked, this, [this] {
            const auto view = presentation();
            const auto target = view.value("username").toString();
            if (!view.value("canInvite").toBool() || !invite->isEnabled())
                return;
            const bool reviewer = role->currentIndex() == 1;
            if (confirm(this, "Invite @" + target, view.value("invitation").toString(), "Send Invitation") &&
                presentation() == view && invite->isEnabled())
                request("invite", {{"target", view.value("recipient")}, {"reviewer", reviewer}});
        });
        QObject::connect(remove, &QPushButton::clicked, this, [this] {
            const auto item = selected();
            const auto target = item["username"].toString();
            if (target.isEmpty() || !presentation().value("canRemove").toBool())
                return;
            if (confirm(this, "Remove @" + target,
                        item["pending"].toBool() ? "Cancel this invitation?"
                                                 : "This person loses access to future updates. Files "
                                                   "already on their computer stay there.",
                        item["pending"].toBool() ? "Cancel Invitation" : "Remove Access", true) &&
                selected() == item && remove->isEnabled())
                request("remove", {{"target", target}});
        });
        QObject::connect(username, &QLineEdit::textChanged, this, [this] { state(); });
        QObject::connect(list, &QTreeWidget::itemSelectionChanged, this, [this] { state(); });
        QObject::connect(library, &Library::updated, this, [this] {
            auto current = library->project(room);
            if (current.isEmpty()) {
                close();
                return;
            }
            if (current != paper) {
                paper = current;
                request("people", {});
            } else
                state();
        });
        // The Projects window may be closed while the first upload finishes.
        // Refresh the server list only while this dialog is waiting to invite.
        QObject::connect(&uploadRefresh, &QTimer::timeout, this, [this] {
            if (isVisible() && !busy && !library->loading() && library->active() && !library->lost())
                library->reload();
        });
        paper = library->project(room);
        state();
        request("people", {});
    }

private:
    Library *library;
    QString room;
    QTimer uploadRefresh;
    QJsonObject paper;
    QJsonArray rows;
    QTreeWidget *list;
    QLineEdit *username;
    QComboBox *role;
    QPushButton *invite, *remove, *refresh;
    QLabel *issue, *heading;
    QWidget *access;
    QHBoxLayout *actions;
    bool busy = false, loaded = false;
    QJsonObject selected() const {
        auto i = list->currentItem();
        return i ? i->data(0, Qt::UserRole).toJsonObject() : QJsonObject{};
    }
    QJsonObject presentation(QString decision = {}, QString target = {}, bool leave = false) const {
        return Features::call({{"feature", "projectAccessUI"},
                               {"project", paper},
                               {"members", rows},
                               {"viewer", library->username()},
                               {"selected", selected().value("username")},
                               {"reviewer", role->currentIndex() == 1},
                               {"username", username->text()},
                               {"decision", decision},
                               {"target", target},
                               {"leave", leave}});
    }
    void state() {
        const auto view = presentation();
        const auto available = library->available() && !busy;
        const auto current = selected();
        const int interval = view.value("refreshAfter").toInt();
        if (interval > 0) {
            if (!uploadRefresh.isActive())
                uploadRefresh.start(interval);
        } else
            uploadRefresh.stop();
        heading->setText(paper.value("name").toString());
        username->setVisible(view.value("invite").toBool());
        role->setVisible(view.value("invite").toBool() && library->supportsProjects());
        invite->setVisible(view.value("invite").toBool());
        remove->setVisible(view.value("owner").toBool());
        username->setEnabled(available);
        role->setEnabled(available);
        invite->setEnabled(available && view.value("canInvite").toBool());
        remove->setEnabled(available && view.value("canRemove").toBool());
        remove->setText(current["pending"].toBool() ? "Cancel Invitation…" : "Remove Access…");
        refresh->setEnabled(available);
        access->setEnabled(available);
    }
    void request(QString op, QJsonObject fields) {
        if (busy)
            return;
        busy = true;
        state();
        fields["room"] = room;
        issue->hide();
        library->directory(op, fields, this, [this, op](const QJsonObject &r) {
            busy = false;
            if (r.contains("error")) {
                issue->setText(r["error"].toString());
                issue->show();
                state();
                return;
            }
            if (op == "invite")
                username->clear();
            rows = r["members"].toArray();
            loaded = true;
            list->clear();
            for (auto entry : rows) {
                const auto f = entry.toObject();
                auto *row =
                    new QTreeWidgetItem(list, QStringList{"@" + f["username"].toString(),
                                                          f["username"] == paper.value("owner") ? "Owner"
                                                          : f["reviewer"].toBool()              ? "Reviewer"
                                                                                                : "Editor",
                                                          f["pending"].toBool() ? "Pending" : ""});
                row->setData(0, Qt::UserRole, f);
            }
            rebuild();
            state();
        });
    }
    void change(QString decision, QString target = {}, bool leave = false) {
        const auto reviewed = paper;
        const auto ask = presentation(decision, target, leave).value("confirmation").toObject();
        if (busy || ask.isEmpty() || !library->available() ||
            !confirm(this, ask["title"].toString(), ask["message"].toString(), ask["button"].toString(),
                     ask["destructive"].toBool()))
            return;
        if (busy || presentation(decision, target, leave).value("confirmation").toObject() != ask)
            return;
        const auto op = ask["op"].toString();
        const auto fields = ask["fields"].toObject();
        busy = true;
        state();
        issue->hide();
        library->change(op, reviewed, fields, this, [this](const QJsonObject &r) {
            busy = false;
            if (r.contains("error")) {
                issue->setText(r["error"].toString());
                issue->show();
                state();
                return;
            }
            if (library->project(room).isEmpty())
                accept();
            else {
                paper = library->project(room);
                request("people", {});
            }
        });
    }
    void rebuild() {
        while (auto item = actions->takeAt(0)) {
            if (auto w = item->widget()) {
                w->hide();
                w->deleteLater();
            }
            delete item;
        }
        if (!library->supportsProjects() || !loaded)
            return;
        auto button = [this](QString text, QString id, auto callback) {
            auto *b = new QPushButton(text);
            b->setAutoDefault(false);
            b->setObjectName(id);
            QObject::connect(b, &QPushButton::clicked, this, callback);
            actions->addWidget(b);
        };
        auto note = [this](QString text) {
            auto l = label(text);
            l->setWordWrap(true);
            actions->addWidget(l, 1);
        };
        const auto view = presentation();
        const auto notice = view.value("notice").toString();
        if (!notice.isEmpty())
            note(notice);
        if (const auto upload = view.value("uploadNotice").toString(); !upload.isEmpty())
            note(upload);
        for (auto v : view.value("access").toArray()) {
            const auto spec = v.toObject();
            const auto id = spec["id"].toString();
            const auto text = spec["label"].toString();
            if (id == "offer") {
                auto next = new QComboBox;
                for (auto candidate : view.value("editors").toArray())
                    next->addItem(candidate.toString());
                next->setAccessibleName("New owner");
                actions->addWidget(next);
                auto leave = new QCheckBox("Leave after transfer");
                actions->addWidget(leave);
                actions->addStretch();
                button(text, "offerOwner",
                       [this, next, leave] { change("offer", next->currentText(), leave->isChecked()); });
            } else {
                if (notice.isEmpty())
                    actions->addStretch();
                QString name = id == "accept"   ? "acceptOwner"
                               : id == "leave"  ? "leaveProject"
                               : id == "delete" ? "deleteProject"
                                                : "cancelOwner";
                button(text, name, [this, id] { change(id); });
            }
        }
    }
};
void Library::showPeople(QWidget *owner, const QString &room) {
    const auto item = project(room);
    if (item.isEmpty() || !available() || item["pending"].toBool()) {
        problem("Connect to your account to manage access.");
        return;
    }
    (new People(this, owner, room))->open();
}

namespace {
class ShareProject final : public QDialog {
public:
    ShareProject(Library *l, Window *w) : QDialog(w), library(l), window(w), member(l->username()) {
        setObjectName("shareDialog");
        setAttribute(Qt::WA_DeleteOnClose);
        setWindowTitle("Share Project");
        auto *body = new QVBoxLayout(this);
        body->setContentsMargins(20, 18, 20, 16);
        body->setSpacing(12);
        const auto folder = w->project.folder();
        name = new QLineEdit(l->local(folder).value("name").toString(QFileInfo(folder).fileName()));
        name->setObjectName("shareName");
        name->setAccessibleName("Project name");
        name->setMinimumWidth(390);
        body->addWidget(name);
        notice = label("");
        notice->setObjectName("shareNotice");
        notice->setWordWrap(true);
        body->addWidget(notice);
        issue = label("");
        issue->setObjectName("shareIssue");
        issue->setWordWrap(true);
        body->addWidget(issue);
        buttons = new QDialogButtonBox(QDialogButtonBox::Cancel);
        buttons->button(QDialogButtonBox::Cancel)->setAutoDefault(false);
        retry = buttons->addButton("Try Again", QDialogButtonBox::ActionRole);
        retry->setAutoDefault(false);
        share = buttons->addButton("Share Project", QDialogButtonBox::AcceptRole);
        share->setObjectName("shareProject");
        share->setDefault(true);
        body->addWidget(buttons);
        connect(buttons, &QDialogButtonBox::rejected, this, &QDialog::reject);
        connect(name, &QLineEdit::textChanged, this, &ShareProject::validate);
        connect(name, &QLineEdit::returnPressed, share, &QPushButton::click);
        connect(share, &QPushButton::clicked, this, &ShareProject::submit);
        connect(retry, &QPushButton::clicked, this, [this] { preview(); });
        name->setFocus();
        name->selectAll();
        preview();
    }

    void reject() override {
        if (!publishing)
            QDialog::reject();
    }

private:
    Library *library;
    Window *window;
    const QString member;
    QString token;
    QLineEdit *name;
    QLabel *notice, *issue;
    QDialogButtonBox *buttons;
    QPushButton *retry, *share;
    bool publishing = false;

    void validate() {
        share->setEnabled(!publishing && !token.isEmpty() && !name->text().trimmed().isEmpty());
    }

    void preview(const QString &priorError = {}) {
        token.clear();
        validate();
        const auto hints = Features::call({{"feature", "projectAccessUI"}, {"op", "share"}});
        notice->setText(hints["checking"].toString());
        issue->hide();
        retry->hide();
        window->project.request(
            {{"op", "previewProjectShare"}, {"username", member}}, this,
            [this, hints, priorError](const QJsonObject &plan) {
                const auto view =
                    plan.contains("error")
                        ? plan
                        : Features::call({{"feature", "projectAccessUI"}, {"op", "share"}, {"plan", plan}});
                token = view["token"].toString();
                if (token.isEmpty()) {
                    notice->setText(view["error"].toString("Couldn’t check Git history."));
                    issue->setText(hints["duplicate"].toString());
                    retry->show();
                } else {
                    notice->setText(view["notice"].toString());
                    issue->setText(priorError);
                }
                issue->setVisible(!issue->text().isEmpty());
                validate();
                adjustSize();
            });
    }

    void submit() {
        if (!share->isEnabled() || publishing)
            return;
        if (member != library->username()) {
            token.clear();
            validate();
            issue->setText("The account changed. Reopen Share Project.");
            issue->show();
            return;
        }
        publishing = true;
        buttons->setEnabled(false);
        name->setEnabled(false);
        issue->hide();
        library->publish(window, name->text().trimmed(), token,
                         [guard = QPointer<ShareProject>(this)](const QJsonObject &reply) {
                             if (!guard)
                                 return;
                             guard->publishing = false;
                             if (!reply.contains("error")) {
                                 guard->accept();
                                 return;
                             }
                             guard->name->setEnabled(true);
                             guard->buttons->setEnabled(true);
                             guard->preview(reply["error"].toString());
                         });
    }
};
} // namespace

void Library::promptShare(Window *w) {
    if (w->project.access().value("mode") == "project") {
        showPeople(w, w->project.access().value("room").toString());
        return;
    }
    if (!available()) {
        if (!active() || lost())
            showAccount(w);
        else {
            reload();
            w->feedback("Reconnect to your account before sharing.");
        }
        return;
    }
    (new ShareProject(this, w))->open();
}

void addLibraryTools(Window *w) {
    auto l = Library::current();
    if (!l)
        return;
    auto *menu = w->findChild<QMenu *>("fileMenu");
    auto *folder = w->findChild<QAction *>("openFolder");
    auto *projects = new QAction("Projects", w);
    projects->setShortcut(QKeySequence("Ctrl+Shift+O"));
    QObject::connect(projects, &QAction::triggered, l, &Library::showProjects);
    auto *save = menu->actions().value(menu->actions().indexOf(folder) + 1);
    auto *add = new QAction("New Project…", w);
    add->setShortcut(QKeySequence::New);
    QObject::connect(add, &QAction::triggered, w, [l, w] { l->create(w); });
    menu->insertAction(folder, add);
    auto shared = new QAction("New Shared Project…", w);
    shared->setObjectName("newSharedProject");
    QObject::connect(shared, &QAction::triggered, w, [l, w] {
        if (l->available())
            l->create(w, true);
        else
            l->showAccount(w);
    });
    menu->insertAction(folder, shared);
    menu->insertSeparator(folder)->setObjectName("afterNewProject");
    auto source = new QAction("Open LaTeX File…", w);
    QObject::connect(source, &QAction::triggered, w, [l, w] { l->openSource(w); });
    menu->insertAction(save, source);
    auto *zip = new QAction("Import ZIP…", w);
    QObject::connect(zip, &QAction::triggered, w, [l, w] { l->importPaper(w); });
    menu->insertAction(save, zip);
    auto recent = new QMenu("Open Recent", menu);
    recent->setObjectName("openRecent");
    recent->setToolTipsVisible(true);
    menu->insertMenu(save, recent);
    QObject::connect(recent, &QMenu::aboutToShow, recent, [l, recent] {
        recent->clear();
        for (const auto &item : l->recent()) {
            const auto path = item.toString();
            const auto project = l->local(path);
            if (!project["available"].toBool() || project["archived"].toBool())
                continue;
            auto name = project["name"].toString(QFileInfo(path).fileName());
            auto action = recent->addAction(name.replace("&", "&&"), l, [l, path] { l->open(path); });
            action->setToolTip(Qt::convertFromPlainText(path));
            action->setData(path);
        }
        if (recent->isEmpty())
            recent->addAction("No recent projects")->setEnabled(false);
    });
    auto invites = new QAction("Invitations", w);
    invites->setObjectName("showInvitations");
    QObject::connect(invites, &QAction::triggered, l, &Library::showInvitations);
    menu->insertSeparator(save);
    menu->insertAction(save, projects);
    menu->insertAction(save, invites);
    auto refresh = new QAction("Refresh Projects", w);
    QObject::connect(refresh, &QAction::triggered, l, &Library::reload);
    menu->insertAction(save, refresh);
    menu->insertSeparator(save);
    auto *chooser = w->findChild<QToolButton *>("openToolbar");
    QObject::disconnect(chooser, &QToolButton::clicked, folder, nullptr);
    chooser->setToolTip("Projects (Ctrl+Shift+O)");
    chooser->setAccessibleName("Projects");
    QObject::connect(chooser, &QToolButton::clicked, projects, &QAction::trigger);
    auto *people = tool(symbol("users"), "Share project");
    people->setObjectName("peopleButton");
    w->peopleTools->insertWidget(1, people);
    auto *sharing = w->findChild<QMenu *>("projectMenu");
    auto *manage = sharing->addAction("Share Project…", w, [l, w] {
        if (!l->loading() && !l->active())
            l->start();
        l->promptShare(w);
    });
    QObject::connect(people, &QToolButton::clicked, manage, &QAction::trigger);
    auto *pause = sharing->addAction("Pause Sync", w, [w] {
        const auto sync = w->project.access();
        if (sync["mode"] != "project")
            return;
        w->project.request({{"op", sync["paused"].toBool() ? "resume" : "pause"}}, w,
                           [w](const QJsonObject &r) {
                               if (r.contains("error"))
                                   w->feedback(r["error"].toString());
                           });
    });
    pause->setObjectName("pauseSync");
    sharing->addSeparator();
    sharing->addAction("Account and Devices…", w, [l, w] {
        if (!l->active() && !l->loading())
            l->start();
        l->showAccount(w);
    });
    auto update = [=] {
        const auto status = w->project.access();
        const bool shared = status["mode"] == "project", paused = status["paused"].toBool();
        const auto name = shared ? "People and Access…" : "Share Project…";
        people->setToolTip(name);
        people->setAccessibleName(name);
        manage->setText(name);
        pause->setVisible(shared);
        pause->setEnabled(shared && !status["removed"].toBool());
        pause->setText(paused ? "Resume Sync" : "Pause Sync");
        const auto can = w->project.ready() && (shared || (w->project.saved() && w->project.canEdit()));
        manage->setEnabled(can);
        people->setEnabled(can);
    };
    QObject::connect(&w->project, &Project::stateChanged, w, update);
    update();
}

void showSyncStatus(Window *w) {
    auto *dialog = new QDialog(w);
    dialog->setAttribute(Qt::WA_DeleteOnClose);
    dialog->setWindowTitle("Save and Sync");
    dialog->setMinimumWidth(404);
    auto *layout = new QVBoxLayout(dialog);
    layout->setSpacing(12);
    layout->setContentsMargins(18, 18, 18, 16);
    auto *title = label("", true), *file = label(w->project.folder()), *server = label(""),
         *details = label("");
    file->setTextInteractionFlags(Qt::TextSelectableByMouse);
    file->setWordWrap(true);
    for (auto line : {title, file, server, details}) {
        line->setWordWrap(true);
        layout->addWidget(line);
    }
    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Close);
    auto *pause = buttons->addButton("Pause Sync", QDialogButtonBox::ActionRole);
    auto *account = buttons->addButton("Account…", QDialogButtonBox::ActionRole);
    layout->addWidget(buttons);
    QObject::connect(buttons, &QDialogButtonBox::rejected, dialog, &QDialog::reject);
    QObject::connect(pause, &QPushButton::clicked, dialog, [w] {
        if (auto a = w->findChild<QAction *>("pauseSync"))
            a->trigger();
    });
    QObject::connect(account, &QPushButton::clicked, dialog, [w, dialog] {
        dialog->accept();
        if (auto l = Library::current()) {
            const auto access = w->project.access();
            if (access["signInRequired"].toBool() && l->available() &&
                l->username() == access["username"].toString()) {
                w->setProperty("keepLocal", false);
                l->sync(w);
            } else
                l->showAccount(w);
        }
    });
    auto update = [=] {
        const auto access = w->project.access();
        bool shared = access["mode"] == "project";
        title->setText(w->project.saveState());
        server->setVisible(shared);
        if (shared) {
            auto info = "@" + access["username"].toString();
            if (access["reviewer"].toBool())
                info += " · Reviewer";
            if (access["removed"].toBool())
                info += "\nLocal files and unsent edits stay here.";
            else if (access["paused"].toBool())
                info += "\nSync is paused on this computer.";
            else if (!access["online"].toBool()) {
                const auto links = access["links"].toArray();
                if (!links.isEmpty())
                    info += "\n" + links.first().toObject().value("note").toString();
            }
            if (access["pending"].isDouble()) {
                auto n = access["pending"].toInteger();
                if (n > 0)
                    info += "\n" + QString(n == 1 ? "1 pending upload" : "%1 pending uploads")
                                       .replace("%1", QString::number(n));
                if (!access["synced"].toBool() && n == 0)
                    info += "\nWaiting for server confirmation.";
            }
            const auto git = w->project.serviceStatus().value("sharedGit").toObject();
            if (git["busy"].toBool() || git["queued"].toBool() || !git["error"].toString().isEmpty()) {
                const auto ui = Features::call({{"feature", "gitUI"}, {"sharedGit", git}});
                const auto activity = ui.value("activity").toString();
                if (!activity.isEmpty())
                    info += "\n" + activity;
            }
            server->setText(info);
        }
        details->setText(w->project.warning());
        details->setVisible(!details->text().isEmpty());
        const auto library = Library::current();
        const bool login = access["signInRequired"].toBool();
        const bool sameUser =
            library && library->available() && library->username() == access["username"].toString();
        account->setText(login ? (sameUser ? "Reconnect…" : "Sign In…") : "Account…");
        pause->setVisible(shared && !login && w->findChild<QAction *>("pauseSync"));
        pause->setEnabled(!access["removed"].toBool());
        pause->setText(access["paused"].toBool() ? "Resume Sync" : "Pause Sync");
        account->setVisible(Library::current() != nullptr);
    };
    QObject::connect(&w->project, &Project::stateChanged, dialog, update);
    update();
    dialog->open();
}
