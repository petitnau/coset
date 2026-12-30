#include "library.h"
#include "account.h"
#include "desktop.h"
#include "settings.h"
#include "ui.h"
#include "window.h"
#include <QApplication>
#include <QDir>
#include <QFileInfo>
#include <QJsonDocument>
#include <QMessageBox>
#include <QPushButton>
#include <QRegularExpression>
#include <algorithm>

namespace {
QPointer<Library> currentLibrary;
void sizeNewWindow(QWidget *window) {
    // Only on first open. Bringing a paper or Projects back to the front
    // should leave the user's chosen monitor and size alone.
    if (CosetUi::fittedSize(window, window->size()) != window->size())
        window->setWindowState(Qt::WindowMaximized);
}
void raiseWindow(QWidget *window) {
    if (window->isMinimized())
        window->setWindowState(window->windowState() & ~Qt::WindowMinimized);
    window->show();
    window->raise();
    window->activateWindow();
}
} // namespace

Library *Library::current() {
    return currentLibrary;
}

Library::Library(QObject *parent) : QObject(parent) {
    Q_ASSERT(!currentLibrary);
    currentLibrary = this;
    periodic.setInterval(45000);
    connect(&periodic, &QTimer::timeout, this, [this] {
        if (!refreshing && active() && !removed && (browser && browser->isVisible()))
            reload();
    });
    const auto files = Features::call({{"feature", "catalog"}, {"op", "list"}});
    localItems = files["items"].toArray();
    recentPaths = files["recent"].toArray();
    catalogVersion = files["version"].toInteger();
    periodic.start();
}
Library::~Library() {
    if (currentLibrary == this)
        currentLibrary.clear();
    for (auto window : std::as_const(windows))
        delete window.data();
    delete sheet.data();
    delete browser.data();
}

void Library::showProjects() {
    if (!browser) {
        browser = new Projects(this);
        sizeNewWindow(browser);
    }
    raiseWindow(browser);
    if (!loaded)
        start();
    else if (active() && !refreshing && !removed)
        reload();
}
void Library::showInvitations() {
    showProjects();
    browser->showInvites();
}
void Library::launch(const QStringList &paths) {
    if (paths.isEmpty())
        showProjects();
    for (const auto &path : paths)
        open(path);
}
void Library::showAccount(QWidget *owner) {
    if (!loaded) {
        if (!refreshing)
            start();
        connect(
            this, &Library::updated, owner, [this, owner] { showAccount(owner); }, Qt::SingleShotConnection);
        return;
    }
    if (!sheet)
        sheet = new AccountSheet(this, owner);
    raiseWindow(sheet);
}
void Library::problem(const QString &message) {
    issue = message;
    emit issueChanged(issue);
    if (!browser || !browser->isVisible()) {
        auto w = qobject_cast<Window *>(QApplication::activeWindow());
        if (w)
            w->feedback(issue);
    }
}
void Library::start() {
    if (refreshing)
        return;
    refreshing = true;
    const int token = ++refreshToken;
    emit updated();
    directory("local", {}, this, [this, token](const QJsonObject &result) {
        if (token != refreshToken)
            return;
        refreshing = false;
        loaded = true;
        if (result.contains("error")) {
            problem(result["error"].toString());
            emit updated();
            return;
        }
        updateAccount(result);
    });
}
void Library::updateAccount(QJsonObject user) {
    ++refreshToken;
    refreshing = false;
    const bool identity =
        account.value("checkID") != user.value("checkID") || account.value("device") != user.value("device");
    account = user;
    loaded = true;
    issue.clear();
    if (identity) {
        remoteItems = {};
        online = false;
        removed = false;
        restoreCache();
    }
    emit updated();
    if (active() && !account.value("pendingDevice").toBool())
        reload();
}
void Library::reload() {
    if (!loaded || !active() || account.value("pendingDevice").toBool()) {
        start();
        return;
    }
    if (refreshing)
        return;
    refreshing = true;
    const int token = ++refreshToken;
    emit updated();
    directory("list", {}, this, [this, token](const QJsonObject &result) {
        if (token != refreshToken)
            return;
        refreshing = false;
        if (result.contains("error")) {
            online = false;
            problem(result["error"].toString());
            emit updated();
        } else
            received(result);
    });
}
void Library::directory(const QString &op, QJsonObject fields, QObject *owner, Reply callback) {
    fields["feature"] = "account";
    fields["op"] = op;
    if (active())
        fields["user"] = username();
    QPointer<QObject> alive(owner);
    Features::run(this, fields, [this, alive, callback = std::move(callback)](const QJsonObject &result) {
        if (result["accessRemoved"].toBool())
            accessLost();
        if (alive && callback)
            callback(result);
    });
}
void Library::catalog(const QString &op, const QString &path, QJsonObject fields, QObject *owner,
                      Reply callback) {
    fields["feature"] = "catalog";
    fields["op"] = op;
    fields["path"] = path;
    QPointer<QObject> alive(owner);
    Features::run(this, fields, [this, alive, callback = std::move(callback)](const QJsonObject &result) {
        if (result.contains("items") && result["version"].toInteger() > catalogVersion) {
            // Catalog work finishes on background threads and may arrive out of order.
            catalogVersion = result["version"].toInteger();
            localItems = result["items"].toArray();
            recentPaths = result["recent"].toArray();
            emit updated();
        }
        if (alive && callback)
            callback(result);
    });
}
QStringList Library::roots() const {
    QStringList list;
    for (auto const &v : localItems)
        list << Desktop::path(v.toObject().value("path").toString());
    for (auto w : windows)
        if (w && !list.contains(w->project.folder(), Desktop::pathCase))
            list << w->project.folder();
    return list;
}
QJsonObject Library::local(const QString &path) const {
    for (auto const &v : localItems) {
        const auto f = v.toObject();
        if (Desktop::samePath(f["path"].toString(), path))
            return f;
    }
    return {};
}
QJsonObject Library::location(const QString &id) const {
    if (id.isEmpty())
        return {};
    for (auto const &v : localItems) {
        const auto f = v.toObject();
        if (f["room"] == id && f["member"] == username() &&
            (account.value("passwordAccount").toBool() ||
             f["computer"].toString() == account.value("device").toString() ||
             (f["computer"].toString().isEmpty() && account.value("first").toBool())))
            return f;
    }
    return {};
}
QJsonObject Library::project(const QString &id) const {
    for (auto const &v : remoteItems) {
        const auto p = v.toObject();
        if (p["id"] == id)
            return p;
    }
    return {};
}
bool Library::sharedPapersOpen() const {
    for (auto window : windows) {
        if (window && window->project.access().value("username").toString() == username() &&
            window->project.access().value("mode") == "project")
            return true;
    }
    return false;
}
bool Library::verified() const {
    return active() &&
           Settings().value("recovery/verified").toString() == account.value("checkID").toString();
}
void Library::checkedRecovery() {
    if (active())
        Settings().setValue("recovery/verified", account.value("checkID").toString());
    emit updated();
}
void Library::accessLost() {
    removed = true;
    online = false;
    cache();
    problem("Access removed. Local files and unsent edits stay on this computer.");
    emit updated();
}
void Library::cache() {
    if (!active())
        return;
    Settings store;
    store.beginGroup("directory/" + account.value("checkID").toString() + "/" +
                     account.value("device").toString());
    store.setValue("removed", removed);
    store.setValue("projects", QJsonDocument(remoteItems).toJson(QJsonDocument::Compact));
}
void Library::restoreCache() {
    if (!active())
        return;
    Settings store;
    store.beginGroup("directory/" + account.value("checkID").toString() + "/" +
                     account.value("device").toString());
    removed = store.value("removed").toBool();
    remoteItems = QJsonDocument::fromJson(store.value("projects").toByteArray()).array();
}
void Library::received(const QJsonObject &result) {
    if (result["username"] != username() || !result["projects"].isArray())
        return;
    ++refreshToken;
    refreshing = false;
    const auto old = remoteItems;
    projectSupport = result["projectAccess"].toInt() >= 1;
    deviceSupport = result["deviceAccess"].toInt() >= 1;
    remoteItems = result["projects"].toArray();
    online = true;
    removed = false;
    issue.clear();
    cache();
    // Only an authenticated, authoritative list may retire a binding.
    if (projectSupport)
        for (auto row : old) {
            const auto former = row.toObject();
            const auto id = former["id"].toString();
            if (former["pending"].toBool() || id.isEmpty() || !project(id).isEmpty())
                continue;
            retire(former);
        }
    for (auto window : windows)
        if (window)
            sync(window);
    emit updated();
}
void Library::change(const QString &op, const QJsonObject &item, QJsonObject fields, QObject *owner,
                     Reply callback) {
    const QString id = item["id"].toString();
    const auto fresh = project(id);
    if (!available() || id.isEmpty() || fresh.isEmpty() ||
        !Features::call({{"feature", "projectAccessUI"}, {"project", item}, {"latest", fresh}})
             .value("current")
             .toBool()) {
        callback({{"error", "Refresh Projects before continuing."}});
        return;
    }
    fields["room"] = id;
    if (op == "acceptOwnership")
        fields["project"] = item;
    QPointer<QObject> alive(owner);
    directory(op, fields, this,
              [this, alive, identity = account, callback = std::move(callback)](const QJsonObject &result) {
                  if (identity != account) {
                      if (alive && callback)
                          callback({{"error", "Reconnect to your account first."}});
                      return;
                  }
                  if (!result.contains("error")) {
                      if (result["projects"].isArray())
                          received(result);
                      else {
                          refreshing = false;
                          reload();
                      }
                  }
                  if (alive && callback)
                      callback(result);
              });
}

void Library::focus(Window *w) {
    raiseWindow(w);
    w->editor->setFocus();
}
Window *Library::find(const QString &path) const {
    for (auto w : windows)
        if (w && Desktop::samePath(w->project.folder(), path) && w->isVisible())
            return w;
    return nullptr;
}

void Library::open(const QString &filePath, QJsonObject packet) {
    const auto path = QFileInfo(Desktop::path(filePath)).absoluteFilePath();
    if (QFileInfo(path).isFile() && path.endsWith(".zip", Qt::CaseInsensitive)) {
        showProjects();
        importPaper(browser, path);
        return;
    }
    if (opening.contains(path))
        return;
    opening.insert(path);
    catalog("open", path, {}, this, [this, path, packet](const QJsonObject &r) {
        opening.remove(path);
        if (r.contains("error")) {
            showProjects();
            problem(r["error"].toString());
            return;
        }
        auto root = Desktop::path(r["path"].toString());
        if (r.contains("moved")) {
            showProjects();
            promptRelink(browser, r["moved"].toObject(), root, r["file"].toString());
            return;
        }
        display(root, r["file"].toString(), packet);
    });
}
void Library::display(QString folder, QString file, QJsonObject packet) {
    if (auto w = find(folder)) {
        focus(w);
        if (!packet.isEmpty())
            w->feedback("Close this project before connecting a new folder.");
        if (!file.isEmpty()) {
            auto select = [w, file] {
                for (const auto &f : w->project.files())
                    if (Desktop::samePath(f.path, file)) {
                        w->openFile(f.id);
                        break;
                    }
            };
            if (w->project.ready())
                select();
            else
                connect(&w->project, &Project::connected, w, select, Qt::SingleShotConnection);
        }
        return;
    }
    auto *w = new Window(folder);
    sizeNewWindow(w);
    windows.removeIf([](auto item) { return item.isNull(); });
    windows.append(w);
    w->setAttribute(Qt::WA_DeleteOnClose);
    connect(
        &w->project, &Project::connected, w,
        [this, w, file, packet] {
            if (!packet.isEmpty())
                connectPaper(w, packet);
            else
                sync(w);
            if (!file.isEmpty())
                for (auto &entry : w->project.files())
                    if (Desktop::samePath(entry.path, file)) {
                        w->openFile(entry.id);
                        break;
                    }
        },
        Qt::SingleShotConnection);
    observe(w);
    focus(w);
    if (browser && browser->isVisible())
        browser->hide();
    emit opened(w);
}
void Library::observe(Window *w) {
    connect(&w->project, &Project::stateChanged, w, [this, w] {
        const auto access = w->project.access();
        if (access["mode"] == "project" && access["removed"].toBool() && access["username"] == username() &&
            !removed && access["device"].toString() == account.value("device").toString())
            accessLost();
    });
}
void Library::sync(Window *w) {
    if (!w->project.ready())
        return;
    const auto path = w->project.folder();
    const auto item = local(path);
    const auto access = w->project.access();
    const QString room = access["room"].toString();
    const auto retired = item["retired"].toString();
    if (!retired.isEmpty()) {
        if (room.isEmpty() || room == retired)
            disconnectPaper(w, retired);
        else
            w->feedback("Check which project is connected before disconnecting.");
        return;
    }
    if (room.isEmpty())
        return;
    if (!loaded && !refreshing)
        start();
    const auto member = access["username"].toString();
    if (item["room"] != room || item["member"] != member ||
        item["computer"].toString() != access["device"].toString())
        bind(w, room, member);
    if (!available() || member != username() || project(room).isEmpty() || w->property("rebinding").toBool())
        return;
    const bool password = account.value("passwordAccount").toBool();
    QJsonObject fields;
    if (password) {
        if (!access["signInRequired"].toBool() || w->property("keepLocal").toBool())
            return;
        if (access["removed"].toBool() && access["device"] == account.value("device")) {
            accessLost();
            return;
        }
        const auto decision = Features::call({{"feature", "accountUI"},
                                              {"account", account},
                                              {"reconnect", access},
                                              {"seq", w->project.serviceStatus().value("seq")}});
        if (!decision["fields"].toObject().isEmpty()) {
            w->setProperty("rebinding", true);
            QMessageBox box(QMessageBox::Question, decision["title"].toString(),
                            decision["message"].toString(), QMessageBox::NoButton, w);
            auto keep = box.addButton("Keep Local", QMessageBox::RejectRole);
            auto reconnect = box.addButton("Reconnect", QMessageBox::AcceptRole);
            box.setDefaultButton(keep);
            box.exec();
            w->setProperty("rebinding", false);
            if (box.clickedButton() != reconnect) {
                w->setProperty("keepLocal", true);
                return;
            }
            fields = decision["fields"].toObject();
        }
    } else if (!account.value("first").toBool() || !access["device"].toString().isEmpty())
        return;
    w->setProperty("rebinding", true);
    directory("access", {{"room", room}, {"rebind", !password}}, w,
              [this, w, room, fields, identity = account](const QJsonObject &r) {
                  w->setProperty("rebinding", false);
                  if (identity != account)
                      return;
                  if (r.contains("error")) {
                      w->feedback(r["error"].toString());
                      return;
                  }
                  if (w->project.access().value("room") == room) {
                      auto grant = r["packet"].toObject();
                      for (auto field = fields.begin(); field != fields.end(); ++field)
                          grant.insert(field.key(), field.value());
                      connectPaper(w, grant);
                  }
              });
}
void Library::bind(Window *w, QString room, QString member) {
    const auto path = w->project.folder();
    if (binding.contains(path))
        return;
    binding.insert(path);
    catalog("bind", path,
            {{"room", room},
             {"user", member},
             {"device", w->project.access().value("device").toString(account.value("device").toString())}},
            this, [this, path](const QJsonObject &r) {
                binding.remove(path);
                if (r.contains("error"))
                    problem(r["error"].toString());
            });
}
void Library::connectPaper(Window *w, const QJsonObject &packet) {
    if (packet["room"].toString().isEmpty() || packet["username"] != username() || packet["op"] != "attach" ||
        !available()) {
        w->feedback("Reconnect to your account before opening this paper.");
        return;
    }
    w->project.request(packet, w, [this, w, packet](const QJsonObject &reply) {
        if (reply.contains("error")) {
            w->feedback(reply["error"].toString());
            return;
        }
        bind(w, packet["room"].toString(), packet["username"].toString());
    });
}
void Library::attach(const QString &room, const QString &folder, bool requireNew) {
    auto allowed = [this, room, identity = account] {
        const auto item = project(room);
        if (available() && identity == account && !item.isEmpty() && !item["pending"].toBool() &&
            !item["uploading"].toBool() && !location(room).value("available").toBool())
            return true;
        problem("Refresh Projects before opening this paper.");
        return false;
    };
    if (!allowed())
        return;
    catalog("destination", folder, {{"requireNew", requireNew}}, this,
            [this, room, allowed](const QJsonObject &row) {
                if (!allowed())
                    return;
                if (row.contains("error")) {
                    problem(row["error"].toString());
                    return;
                }
                auto path = row["path"].toString();
                directory("access", {{"room", room}}, this, [this, path, allowed](const QJsonObject &value) {
                    if (!allowed())
                        return;
                    if (value.contains("error")) {
                        problem(value["error"].toString());
                        return;
                    }
                    open(path, value["packet"].toObject());
                });
            });
}

void Library::retire(const QJsonObject &prior) {
    const auto room = prior["id"].toString();
    const auto item = location(room);
    if (item.isEmpty() || retiring.contains(room))
        return;
    retiring.insert(room);
    auto path = item["path"].toString();
    catalog("retire", path,
            {{"key", item["key"]}, {"room", room}, {"user", username()}, {"name", prior["name"]}}, this,
            [this, path, room](const QJsonObject &r) {
                retiring.remove(room);
                if (r.contains("error")) {
                    problem(r["error"].toString());
                    return;
                }
                if (auto w = find(path))
                    disconnectPaper(w, room);
            });
}
void Library::disconnectPaper(Window *w, QString room) {
    if (w->property("disconnecting").toBool())
        return;
    w->setProperty("disconnecting", true);
    auto done = [this, w, room](const QJsonObject &reply) {
        w->setProperty("disconnecting", false);
        if (reply.contains("error")) {
            w->feedback(reply["error"].toString());
            return;
        }
        catalog("detach", w->project.folder(), {{"room", room}}, w, [w](const QJsonObject &r) {
            w->feedback(r["error"].toString("Disconnected. This copy stays on your computer."));
        });
    };
    if (w->project.access().value("mode") == "local")
        done({});
    else
        w->project.request({{"op", "disconnect"}, {"room", room}}, w, done);
}
void Library::publish(Window *w, const QString &name, const QString &gitReview, Reply callback) {
    auto &project = w->project;
    if (!available() || !projectSupport || !project.saved() || !project.canEdit() ||
        project.access().value("mode") != "local") {
        callback({{"error", "Wait for local saves and the account connection to finish."}});
        return;
    }
    if (gitReview.isEmpty() || name.trimmed().isEmpty()) {
        callback({{"error", "Check the project name and Git history before sharing."}});
        return;
    }
    const auto member = username();
    project.request(
        {{"op", "prepareShare"}, {"name", name}, {"username", member}, {"gitReview", gitReview}}, w,
        [this, w, member, gitReview, callback](const QJsonObject &seed) {
            if (seed.contains("error")) {
                callback(seed);
                return;
            }
            if (seed["gitReview"] != gitReview || username() != member) {
                callback({{"error", "Reopen the paper to check its Git history before sharing."}});
                return;
            }
            directory("publish", {{"seed", seed}}, w,
                      [this, w, member, gitReview, callback](const QJsonObject &r) {
                          if (r.contains("error")) {
                              callback(r);
                              return;
                          }
                          const auto packet = r["packet"].toObject();
                          if (username() != member || packet["username"] != member ||
                              packet["op"] != "publish" || packet["gitReview"] != gitReview) {
                              callback({{"error", "The account changed. Refresh Projects."}});
                              return;
                          }
                          w->project.request(packet, w,
                                             [this, w, member, packet, callback](const QJsonObject &result) {
                                                 if (!result.contains("error")) {
                                                     bind(w, packet["room"].toString(), member);
                                                     reload();
                                                 }
                                                 callback(result);
                                             });
                      });
        });
}

// Recovery describes only already-open services. Reading this sheet never
// starts an agent for a closed folder or requires an online computer.
QJsonObject Library::recoveryStatus() const {
    QJsonObject saved;
    QJsonArray open;
    const auto user = username();
    for (auto entry : localItems) {
        const auto item = entry.toObject();
        auto id = item["room"].toString();
        if (id.isEmpty() || item["member"] != user)
            continue;
        saved[id] = project(id).value("name").toString(item["name"].toString());
    }
    for (auto w : windows) {
        if (!w || !w->isVisible())
            continue;
        const auto &paper = w->project;
        const auto sync = paper.access();
        const auto item = local(paper.folder());
        const auto status = paper.serviceStatus();
        const auto room = sync["room"].toString(item["room"].toString());
        if (room.isEmpty() || sync["username"].toString(item["member"].toString()) != user)
            continue;
        const auto ok = paper.ready() && paper.saved() && !paper.changingBranch() &&
                        !status["checkoutBlocked"].toBool() && !status["switchPending"].toBool() &&
                        status["error"].toString().isEmpty() && sync["online"].toBool() &&
                        sync["synced"].toBool() && !sync["removed"].toBool() && !sync["paused"].toBool();
        open.append(QJsonObject{{"id", room},
                                {"title", saved.value(room).toString(QFileInfo(paper.folder()).fileName())},
                                {"pending", paper.ready() ? sync["pending"] : QJsonValue()},
                                {"unsent", paper.unsent()},
                                {"held", paper.outsideSaves().size()},
                                {"confirmed", ok}});
    }
    return Features::call({{"feature", "recoveryStatus"}, {"open", open}, {"saved", saved}});
}
