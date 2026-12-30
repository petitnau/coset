#include "project.h"
#include "coset_features.h"
#include "desktop.h"
#include "settings.h"
#include <QCoreApplication>
#include <QDateTime>
#include <QDir>
#include <QFileInfo>
#include <QJsonDocument>
#include <algorithm>
#include <stdexcept>

namespace {
struct SessionFailure : std::runtime_error {
    using std::runtime_error::runtime_error;
};
void require(bool ok, const QString &message) {
    if (!ok)
        throw std::runtime_error(message.toStdString());
}

QJsonObject parse(const QByteArray &line) {
    const auto doc = QJsonDocument::fromJson(line);
    require(doc.isObject(), "The folder service sent an invalid message.");
    return doc.object();
}
} // namespace

Project::Project(QObject *parent) : QObject(parent) {
    connect(&service, &QProcess::readyReadStandardOutput, this, &Project::read);
    connect(&service, &QProcess::errorOccurred, this, [this](QProcess::ProcessError error) {
        if (!closing && error == QProcess::FailedToStart)
            stopEditing("Could not start the Coset folder service. Check the installation.");
    });
    connect(&service, &QProcess::finished, this, [this] {
        if (closing || stopped)
            return;
        read();
        if (stopped)
            return;
        active = false;
        pendingFailed("The service disconnected. Check the current state before retrying.");
        emit stateChanged();
        if (++attempts > 3) {
            QString msg = QString::fromUtf8(service.readAllStandardError()).trimmed();
            stopEditing(msg.isEmpty() ? "Connection lost. Reopen this folder to recover queued edits." : msg);
            return;
        }
        QTimer::singleShot(300 * attempts, this, &Project::launch);
    });
}

Project::~Project() {
    shutdown();
}

void Project::open(const QString &folder) {
    root = QFileInfo(Desktop::path(folder)).canonicalFilePath();
    if (root.isEmpty() || !QFileInfo(root).isDir()) {
        stopEditing("Choose a project folder.");
        return;
    }
    launch();
}

void Project::launch() {
    if (stopped || closing)
        return;
    buffer.clear();
    requests.clear();
    loading.clear();
    service.setProgram(Desktop::service());
    service.setArguments({"connect", root});
    service.start();
    QTimer::singleShot(25000, this, [this] {
        if (!active && !closing && !stopped && service.state() == QProcess::Running)
            stopEditing("The folder service did not open the project. Reopen this folder to try again.");
    });
}

void Project::shutdown() {
    if (closing)
        return;
    if (active && !stopped)
        flush();
    closing = true;
    if (service.state() != QProcess::NotRunning) {
        // EOF drains stdin after all queued edits. Even if the service dies
        // before responding, those deltas stay in the branch's private Outbox.
        service.closeWriteChannel();
        if (!service.waitForFinished(1800)) {
            service.terminate();
            if (!service.waitForFinished(400)) {
                service.kill();
                service.waitForFinished();
            }
        }
        read();
    }
}

void Project::flush() {
    if (active)
        send({{"op", "flush"}});
}

void Project::read() {
    buffer += service.readAllStandardOutput();
    if (stopped) {
        buffer.clear();
        return;
    }
    try {
        qsizetype start = 0, end;
        while ((end = buffer.indexOf('\n', start)) >= 0) {
            require(end - start <= 96 * 1024 * 1024, "Oversized service message.");
            auto msg = parse(buffer.mid(start, end - start));
            start = end + 1;
            if (!closing || msg["type"] == "reply")
                message(msg);
            if (stopped)
                break;
        }
        buffer.remove(0, start);
        require(buffer.size() <= 96 * 1024 * 1024, "Oversized service message.");
    } catch (const std::exception &e) {
        stopEditing(QString::fromUtf8(e.what()));
    }
}

QJsonObject Project::call(const QJsonObject &request) const {
    const auto value = session.request(request);
    if (value["fatal"].toBool())
        throw SessionFailure(value["error"].toString().toStdString());
    require(!value.contains("error"), value["error"].toString());
    return value;
}

void Project::pendingFailed(const QString &error) {
    auto pending = std::exchange(requests, {});
    switching = false;
    for (auto &item : pending)
        if (item.owner && item.callback)
            item.callback({{"error", error}});
}

void Project::request(QJsonObject msg, QObject *owner, Reply callback) {
    const auto op = msg["op"].toString();
    const bool move = op == "switchBranch" || op == "createBranch" || op == "retryBranch";
    if (!active || closing || stopped || switching || (move && (!waiting.isEmpty() || exporting()))) {
        if (owner && callback)
            callback({{"error", "Wait for Coset to finish saving and try again."}});
        return;
    }
    if (move) {
        switching = true;
        emit branchChanging();
        emit stateChanged();
    }
    send(msg, {}, owner, std::move(callback));
}

void Project::announce(const QJsonObject &payload) {
    if (active && !closing && !stopped && access()["mode"] == "project")
        send({{"op", "presence"}, {"value", payload}});
}

void Project::send(QJsonObject request, const QString &key, QObject *owner, Reply callback) {
    if (!active || closing || stopped)
        return;
    request["rid"] = ++serial;
    request["branchID"] = branch;
    requests.insert(serial, {request["op"].toString(), key, owner, std::move(callback)});
    auto data = QJsonDocument(request).toJson(QJsonDocument::Compact) + '\n';
    if (service.write(data) != data.size())
        stopEditing("Could not reach the folder service. Reopen this project to replay saved edits.");
}

void Project::deliver(const QJsonObject &delta) {
    const QString token = delta["token"].toString();
    if (delta["data"].toString().isEmpty())
        return;
    refreshStamps = true;
    waiting.insert(token);
    send({{"op", "change"}, {"data", delta["data"]}, {"token", token}}, token);
}

void Project::message(const QJsonObject &msg) {
    const auto type = msg["type"].toString();
    if (type == "hello") {
        require(Desktop::samePath(msg["root"].toString(), root), "The service opened a different folder.");
        const auto next = msg["status"].toObject();
        auto id = next["live"].toObject()["id"].toString();
        require(!active && (items.isEmpty() || branch == id),
                "The active branch changed. Reopen this folder.");
        emit beforeRefresh();
        const auto pending = call({{"op", "open"}, {"hello", msg}})["pending"].toArray();
        branch = id;
        const auto storage = Desktop::path(msg["projectState"].toString());
        if (projectState != storage) {
            projectState = storage;
            tracking = Settings().value(Settings::project(storage) + "/suggesting", false).toBool();
        }
        status = next;
        if (reviewer())
            show = true;
        waiting.clear();
        attempts = 0;
        active = true;
        for (auto edit : pending)
            deliver(edit.toObject());
        rebuild();
        emit stateChanged();
        emit connected();
    } else if (type == "status") {
        setStatus(msg);
    } else if (type == "change") {
        emit beforeRefresh();
        const auto result = call({{"op", "receive"}, {"data", msg["data"]}});
        if (result["changed"].toBool())
            rebuild(true);
    } else if (type == "presence" || type == "branchPresence") {
        emit peer(type == "presence" ? msg["value"].toObject() : msg, msg["branchID"].toString(branch));
    } else if (type == "reply")
        reply(msg);
}

void Project::setStatus(const QJsonObject &msg) {
    if (!active || closing)
        return;
    call({{"op", "status"}, {"status", msg}});
    const bool rulesChanged = status.value("rules") != msg["rules"];
    const auto prev = access();
    status = msg;
    // Missing local-project fields are undefined. A mutable JSON subscript
    // inserts null, making every save receipt look like a role change.
    const auto now = access();
    if (now["reviewer"].toBool() && !prev["reviewer"].toBool())
        show = true;
    if (rulesChanged || prev["username"].toString() != now["username"].toString() ||
        prev["reviewer"].toBool() != now["reviewer"].toBool()) {
        emit beforeRefresh();
        rebuild();
    }
    emit stateChanged();
}

void Project::reply(const QJsonObject &msg) {
    const auto request = requests.take(msg["rid"].toInteger(-1));
    if (request.op.isEmpty() || msg["op"] != request.op)
        return;
    const auto value = msg["result"].toObject();
    if (request.op == "mergeAsset")
        loading.remove(request.key);
    const bool move =
        request.op == "switchBranch" || request.op == "createBranch" || request.op == "retryBranch";
    if (move)
        switching = false;
    if (!msg["ok"].toBool()) {
        auto error = msg["error"].toString("The folder service refused this action.");
        if (request.op == "change")
            stopEditing(error);
        else if (!closing && request.callback) {
            if (request.owner)
                request.callback({{"error", error}});
        } else if (!closing)
            emit problem(error);
        if (move)
            emit stateChanged();
        return;
    }
    if (move) {
        require(value["type"] == "hello" && waiting.isEmpty(),
                "Reopen this folder to finish switching branches.");
        active = false;
        items.clear();
        assets.clear();
        loading.clear();
        message(value);
    } else if (request.callback && !closing) {
        if (value["type"] == "status")
            setStatus(value);
        else if (value["status"].toObject()["type"] == "status")
            setStatus(value["status"].toObject());
    }
    if (request.callback) {
        if (!closing && request.owner) {
            // Status snapshots include "error":null after a successful flush.
            // Callers reserve that key for a failure which needs attention.
            auto reply = value;
            if (value["error"].isNull())
                reply.remove("error");
            request.callback(reply);
        }
        return;
    }
    if (request.op == "paperExtras") {
        QStringList names;
        for (auto item : value["files"].toArray())
            names.append(item.toString());
        emit extraFiles(names);
    } else if (request.op == "change") {
        require(value["token"] == request.key, "Unexpected receipt. Reopen the project to recover edits.");
        call({{"op", "ack"}, {"token", request.key}, {"branchID", branch}});
        waiting.remove(request.key);
        if (!closing)
            emit stateChanged();
    } else if (!closing && request.op == "mergeAsset") {
        // mergeAsset returns hash-verified bytes from the service's immutable
        // store, never from an unreviewed save in the working directory.
        auto decoded = QByteArray::fromBase64Encoding(value["data"].toString().toLatin1(),
                                                      QByteArray::Base64UrlEncoding |
                                                          QByteArray::AbortOnBase64DecodingErrors);
        require(bool(decoded), "Invalid project asset.");
        assets.insert(request.key, std::move(decoded.decoded));
        if (hasAssets())
            emit changed();
    } else if (!closing && request.op == "compareExternal") {
        emit comparison(value);
    } else if (!closing && request.op == "resolveExternal") {
        setStatus(value["status"].toObject());
        if (!value["warning"].toString().isEmpty())
            emit problem(value["warning"].toString());
    } else if (request.op == "flush")
        setStatus(value);
}

void Project::rebuild(bool incoming) {
    const auto listing = call({{"op", "entries"}});

    const auto entries = listing["files"].toArray();
    QList<File> next;
    QSet<QString> live;
    for (auto entry : entries) {
        const auto obj = entry.toObject();
        File item{obj["id"].toString(),
                  obj["path"].toString(),
                  {},
                  obj["blob"].toString(),
                  obj["revision"].toString(),
                  {},
                  {}};
        item.conflicted = obj["conflicted"].toBool();
        if (item.source()) {
            item.approved = call({{"op", "text"}, {"id", item.id}})["text"].toString();
        } else {
            live.insert(item.hash);
            if (!assets.contains(item.hash) && !loading.contains(item.hash)) {
                loading.insert(item.hash);
                send({{"op", "mergeAsset"}, {"hash", item.hash}}, item.hash);
            }
        }
        next.append(std::move(item));
    }
    for (const auto &key : assets.keys())
        if (!live.contains(key))
            assets.remove(key);
    refreshStamps = false;
    items = std::move(next);
    settings = call({{"op", "buildSettings"}});
    reloadDiscussions();
    emit refreshed();
    emit changed(incoming);
}

const File *Project::file(const QString &id) const {
    for (const auto &f : items)
        if (f.id == id)
            return &f;
    return nullptr;
}

// The fast typing path updates text in place. Resolve its history stamp
// lazily so looking at an author never requires walking the tree per key.
QString Project::currentRevision(const QString &id) {
    if (!active)
        return {};
    if (refreshStamps) {
        try {
            const auto entries = call({{"op", "entries"}}).value("files").toArray();
            QHash<QString, QString> stamps;
            for (auto raw : entries) {
                const auto entry = raw.toObject();
                stamps.insert(entry["id"].toString(), entry["revision"].toString());
            }
            for (auto &item : items)
                item.revision = stamps.value(item.id);
            refreshStamps = false;
        } catch (const std::exception &) {
            return {};
        }
    }
    const auto f = file(id);
    return f ? f->revision : QString();
}
QString Project::mainId() const {
    const auto master = settings["master"].toString();
    if (file(master))
        return master;
    auto main =
        DesktopSession::mainDocument(items, [](const File &f) { return f.source() ? f.text : QString(); });
    return main ? main->id : QString();
}

bool Project::hasAssets() const {
    for (const auto &f : items)
        if (!f.source() && !assets.contains(f.hash))
            return false;
    return true;
}

Snapshot Project::snapshot() const {
    Snapshot snap;
    const auto id = mainId();
    if (!file(id) || !hasAssets())
        return snap;
    snap.master = file(id)->path;
    snap.bibliography = settings["bibliography"].toBool(true);
    for (const auto &f : items)
        snap.files.insert(f.path, f.source() ? f.text.toUtf8() : assets.value(f.hash));
    return snap;
}

Editions Project::editions() const {
    Editions result;
    result.original = snapshot();
    result.proposed = result.original;
    for (const auto &item : items) {
        if (item.threads.isEmpty() || !item.source())
            continue;
        const auto choice = review(item, "editions");
        result.pending += choice["open"].toInt();
        result.included += choice["included"].toInt();
        result.original.files[item.path] = item.approved.toUtf8();
        result.proposed.files[item.path] = choice["text"].toString().toUtf8();
    }
    return result;
}

extern "C" bool coset_edit_allowed(bool, bool, bool, bool, bool, bool);

bool Project::canAct() const {
    return coset_edit_allowed(active && !stopped && !closing, switching, status["switchPending"].toBool(),
                              status["checkoutBlocked"].toBool(), false, true);
}

bool Project::canEdit() const {
    return coset_edit_allowed(active && !stopped && !closing, switching, status["switchPending"].toBool(),
                              status["checkoutBlocked"].toBool(), suggesting(), show);
}

bool Project::saved() const {
    return active && !stopped && waiting.isEmpty() && status["disk"] == "saved";
}

QJsonObject Project::saveStatus() const {
    const auto sync = access();
    const QJsonObject facts{{"mode", sync["mode"]},
                            {"paused", sync["paused"]},
                            {"online", sync["online"]},
                            {"pending", sync["pending"]},
                            {"removed", sync["removed"]},
                            {"synced", sync["synced"]},
                            {"signInRequired", sync["signInRequired"]},
                            {"links", sync["links"]}};
    const QJsonObject input{
        {"feature", "sessionStatus"},
        {"sync", facts},
        {"ready", active},
        {"opening", !attempts},
        {"stopped", stopped},
        {"switching", switching},
        {"blocked", status["checkoutBlocked"]},
        {"pending", status["switchPending"]},
        {"saving", !saved()},
        {"hidden", suggesting() && !show},
        {"errorState", status["disk"] == "attention" || !status["error"].toString().isEmpty()},
        {"outside", !status["reviews"].toArray().isEmpty()}};
    if (input != labelState) {
        labelState = input;
        cachedStatus = Features::call(input);
    }
    return cachedStatus;
}

QString Project::warning() const {
    if (!issue.isEmpty())
        return issue;
    if (!status["error"].toString().isEmpty())
        return status["error"].toString();
    if (status["checkoutBlocked"].toBool() || status["switchPending"].toBool())
        return "The Git checkout changed. Editing is paused.";
    if (access().value("removed").toBool())
        return "Access removed. Edits stay on this computer.";

    const auto warnings = status["warnings"].toArray();
    return warnings.isEmpty() ? QString() : warnings.first().toString();
}

void Project::stopEditing(const QString &error) {
    stopped = true;
    active = false;
    issue = error;
    pendingFailed(error);
    if (!closing)
        emit stateChanged();
}

QJsonObject Project::originalMark(const QString &id, int start, int end) {
    try {
        return call({{"op", "mark"}, {"id", id}, {"start", start}, {"end", end}});
    } catch (const std::exception &) {
        return {};
    }
}

QJsonObject Project::originalRange(const QString &id, const QJsonObject &anchor) {
    if (anchor.isEmpty())
        return {};
    try {
        return call({{"op", "resolve"}, {"id", id}, {"a", anchor["a"]}, {"b", anchor["b"]}});
    } catch (const std::exception &) {
        return {};
    }
}

QJsonObject Project::review(const File &item, const QString &op, QJsonObject options) const {
    options["feature"] = "review";
    options["op"] = op;
    options["source"] = item.approved;
    options["show"] = show;
    options["name"] = access()["username"].toString();
    if (!options.contains("rows"))
        options["rows"] = item.threads;
    const auto reply = Features::call(options);
    require(!reply.contains("error"), reply["error"].toString());
    return reply;
}

void Project::projectText(File &item, QJsonArray rows) {
    if (rows.isEmpty()) {
        item.text = item.approved;
        item.threads = {};
        return;
    }
    auto view = review(item, "view", {{"rows", rows}});
    item.threads = view["threads"].toArray();
    item.text = view["text"].toString();
}

void Project::reloadDiscussions() {
    QJsonArray ids;
    for (const auto &item : std::as_const(items))
        if (item.source())
            ids.append(item.id);
    QHash<QString, QJsonArray> threads;
    if (!ids.isEmpty()) {
        auto result = call({{"op", "listSuggestions"}, {"files", ids}, {"ranges", true}});
        for (auto v : result["items"].toArray()) {
            auto row = v.toObject();
            threads[row["file"].toString()].append(row);
        }
    }
    for (auto &item : items)
        if (item.source())
            projectText(item, threads.value(item.id));
    emit discussionsChanged();
}

QJsonObject Project::thread(const QString &key) const {
    for (const auto &item : items)
        for (auto value : item.threads)
            if (value.toObject()["id"] == key)
                return value.toObject();
    return {};
}

void Project::setSuggesting(bool enabled) {
    if (!canAct() || (reviewer() && !enabled))
        return;
    if (!reviewer()) {
        tracking = enabled;
        Settings().setValue(Settings::project(projectState) + "/suggesting", enabled);
    }
    if (suggesting())
        setSuggestionsVisible(true);
    emit stateChanged();
}

void Project::setSuggestionsVisible(bool enabled) {
    if (show == enabled)
        return;
    emit beforeRefresh();
    show = enabled;
    try {
        bool changedSource = false;
        for (auto &item : items)
            if (!item.threads.isEmpty()) {
                auto previous = item.text;
                projectText(item, item.threads);
                changedSource |= previous != item.text;
            }
        emit discussionsChanged();
        emit refreshed();
        if (changedSource)
            emit changed();
        emit stateChanged();
    } catch (const std::exception &e) {
        stopEditing(QString::fromUtf8(e.what()));
    }
}

QJsonObject Project::mark(const QString &id, int start, int end) {
    const auto item = file(id);
    if (!item || item->threads.isEmpty() || !show)
        return originalMark(id, start, end);
    try {
        const auto at = review(*item, "mark", {{"start", start}, {"end", end}});
        auto mark = originalMark(id, at["start"].toInt(), at["end"].toInt());
        if (!mark.isEmpty()) {
            if (at.contains("startPin"))
                mark["first"] = at["startPin"];
            if (at.contains("endPin"))
                mark["last"] = at["endPin"];
        }
        return mark;
    } catch (const std::exception &) {
        return {};
    }
}

QJsonObject Project::resolve(const QString &id, const QJsonObject &anchor) {
    auto range = originalRange(id, anchor);
    const auto item = file(id);
    if (!item || item->threads.isEmpty() || !show || range.isEmpty())
        return range;
    try {
        range["startPin"] = anchor["first"];
        range["endPin"] = anchor["last"];
        return review(*item, "resolve", range);
    } catch (const std::exception &) {
        return {};
    }
}

QJsonObject Project::apply(QJsonObject command) {
    const auto op = command.value("op").toString();
    // A proposed replacement changes the projected document, while a
    // comment or reply can update the conversation alone.
    const bool discussion = (op == "propose" && command.value("original") == command.value("replacement")) ||
                            op == "replySuggestion" || op == "reattachComment";
    const bool reviewAction =
        discussion || op == "acceptSuggestion" || op == "closeSuggestion" || op == "reopenSuggestion";
    if (!canAct() || (!canEdit() && !reviewAction))
        return {{"error", "Editing is paused."}};
    command["time"] = QDateTime::currentMSecsSinceEpoch();
    bool applied = false;
    try {
        if (!discussion)
            emit beforeRefresh();
        auto delta = call({{"op", "apply"}, {"command", command}});
        applied = true;
        deliver(delta);
        if (discussion)
            reloadDiscussions();
        else
            rebuild();
        emit stateChanged();
        return delta;
    } catch (const std::exception &e) {
        const auto error = QString::fromUtf8(e.what());
        if (applied || dynamic_cast<const SessionFailure *>(&e))
            stopEditing(error);
        return {{"error", error}};
    }
}

bool Project::edit(const QString &id, int start, const QString &before, const QString &after, qint64 group) {
    if (!canEdit())
        return false;
    bool applied = false;
    for (auto &item : items)
        if (item.id == id && item.source()) {
            try {
                require(start >= 0 && start <= item.text.size() &&
                            item.text.mid(start, before.size()) == before,
                        "The document changed. Check the latest text before editing.");
                int offset = start;
                QJsonObject delta;
                if (suggesting() || (show && !item.threads.isEmpty())) {
                    auto plan = review(
                        item, "plan",
                        {{"track", suggesting()},
                         {"edits", QJsonArray{QJsonObject{
                                       {"start", start}, {"end", start + before.size()}, {"text", after}}}}});
                    if (suggesting()) {
                        QJsonArray patches;
                        for (auto v : plan["patches"].toArray()) {
                            auto patch = v.toObject();
                            if (!patch["withdraw"].toBool()) {
                                auto mark = originalMark(id, patch["start"].toInt(), patch["end"].toInt());
                                require(!mark.isEmpty(), "The selection changed.");
                                patch["a"] = mark["a"];
                                patch["b"] = mark["b"];
                            }
                            patches.append(patch);
                        }
                        QJsonObject command{{"op", "track"},
                                            {"id", id},
                                            {"edits", patches},
                                            {"group", group},
                                            {"time", QDateTime::currentMSecsSinceEpoch()},
                                            {"caret", start + before.size()},
                                            {"after", start + after.size()}};
                        delta = call({{"op", "apply"}, {"command", command}});
                    } else {
                        auto edits = plan["edits"].toArray();
                        require(edits.size() == 1, "The selection changed.");
                        auto direct = edits.first().toObject();
                        offset = direct["start"].toInt();
                        require(direct["end"].toInt() - offset == before.size(),
                                "Review this suggestion first.");
                    }
                }
                if (!suggesting()) {
                    delta = call({{"op", "edit"},
                                  {"id", id},
                                  {"start", offset},
                                  {"before", before},
                                  {"text", after},
                                  {"group", group}});
                    item.approved.replace(offset, before.size(), after);
                }
                applied = true;
                deliver(delta);
                if (suggesting() || !item.threads.isEmpty()) {
                    auto rows =
                        call({{"op", "listSuggestions"}, {"files", QJsonArray{id}}, {"ranges", true}});
                    projectText(item, rows["items"].toArray());
                    emit discussionsChanged();
                } else
                    item.text = item.approved;
                emit changed(false, before.size() >= 32 && after.isEmpty());
                emit stateChanged();
                return true;
            } catch (const std::exception &e) {
                if (applied || dynamic_cast<const SessionFailure *>(&e))
                    stopEditing(QString::fromUtf8(e.what()));
                else
                    emit problem(QString::fromUtf8(e.what()));
            }
            break;
        }
    return false;
}

bool Project::editMany(const QString &focus, const QJsonArray &groups, int caret, int after) {
    if (!canEdit() || groups.isEmpty())
        return false;
    QJsonArray commands;
    try {
        for (auto g : groups) {
            const auto group = g.toObject();
            const auto id = group["id"].toString();
            const auto *f = file(id);
            require(f && f->source(), "A source file moved. Try again.");
            const auto plan = review(*f, "plan", {{"track", suggesting()}, {"edits", group["edits"]}});
            QJsonArray changes;
            if (suggesting()) {
                for (auto v : plan["patches"].toArray()) {
                    auto patch = v.toObject();
                    if (!patch.value("withdraw").toBool()) {
                        const auto a = originalMark(id, patch["start"].toInt(), patch["end"].toInt());
                        require(!a.isEmpty(), "The selection changed.");
                        patch["a"] = a["a"];
                        patch["b"] = a["b"];
                    }
                    changes.append(patch);
                }
            } else {
                for (auto v : plan["edits"].toArray()) {
                    auto edit = v.toObject();
                    int start = edit["start"].toInt();
                    int size = edit["end"].toInt() - start;
                    require(start >= 0 && size >= 0 && start + size <= f->approved.size(),
                            "The passage changed.");
                    edit["delete"] = size;
                    edit["before"] = f->approved.mid(start, size);
                    changes.append(edit);
                }
            }
            if (!changes.isEmpty())
                commands.append(QJsonObject{{"id", id}, {"edits", changes}});
        }
        if (commands.isEmpty())
            return true;
        QJsonObject cmd{{"id", focus}, {"caret", caret}, {"after", after}};
        if (commands.size() == 1) {
            cmd["op"] = suggesting() ? "track" : "batchEdit";
            cmd["id"] = commands.first().toObject()["id"];
            cmd["edits"] = commands.first().toObject()["edits"];
        } else {
            cmd["op"] = suggesting() ? "trackFiles" : "editFiles";
            cmd["files"] = commands;
        }
        const auto result = apply(cmd);
        if (result.contains("error")) {
            emit problem(result["error"].toString());
            return false;
        }
        return true;
    } catch (const std::exception &error) {
        emit problem(QString::fromUtf8(error.what()));
        return false;
    }
}

QJsonObject Project::paper() const {
    QJsonArray sources;
    for (const auto &f : items) {
        QJsonObject row{{"id", f.id}, {"path", f.path}, {"revision", f.revision}, {"blob", f.hash}};
        if (f.source()) {
            row["source"] = f.approved;
            row["rows"] = f.threads;
        }
        sources.append(row);
    }
    return {{"master", mainId()},
            {"files", sources},
            {"show", show},
            {"name", access()["username"]},
            {"tracking", suggesting()}};
}

int Project::undo(const QString &id, bool redo) {
    if (!canEdit())
        return -1;
    bool applied = false;
    for (auto &item : items)
        if (item.id == id && item.source()) {
            try {
                auto delta = call({{"op", redo ? "redo" : "undo"},
                                   {"id", id},
                                   {"time", QDateTime::currentMSecsSinceEpoch()}});
                applied = true;
                deliver(delta);
                if (delta.value("batch").toBool()) {
                    for (auto &f : items)
                        if (f.source())
                            f.approved = call({{"op", "text"}, {"id", f.id}})["text"].toString();
                } else
                    item.approved = call({{"op", "text"}, {"id", id}})["text"].toString();
                reloadDiscussions();
                auto at = delta["caret"].toInt(-1);
                if (!delta["tracked"].toBool() && show && !item.threads.isEmpty())
                    at = review(item, "resolve", {{"start", at}, {"end", at}})["start"].toInt();
                emit changed();
                emit stateChanged();
                return at;
            } catch (const std::exception &e) {
                if (applied || dynamic_cast<const SessionFailure *>(&e))
                    stopEditing(QString::fromUtf8(e.what()));
                else
                    emit problem(QString::fromUtf8(e.what()));
            }
            break;
        }
    return -1;
}

void Project::undoGroup(const QString &id, bool begin) {
    if (!active || id.isEmpty())
        return;
    try {
        call({{"op", begin ? "beginCommand" : "endCommand"}, {"id", id}});
        if (!begin)
            emit stateChanged();
    } catch (const std::exception &error) {
        emit problem(QString::fromUtf8(error.what()));
    }
}
QJsonObject Project::history(const QString &id) {
    if (!active)
        return {};
    try {
        return call({{"op", "historyState"}, {"id", id}});
    } catch (const std::exception &) {
        return {};
    }
}

QJsonArray Project::outsideSaves() const {
    QJsonArray rows;
    for (auto entry : status["reviews"].toArray())
        if (entry.toObject()["external"].toBool())
            rows.append(entry);
    return rows;
}

void Project::compare(const QJsonObject &row) {
    if (saved())
        send({{"op", "compareExternal"}, {"id", row["id"]}, {"review", row["token"]}});
}

void Project::decide(const QJsonObject &view, bool useFile) {
    if (canAct() && saved())
        send({{"op", "resolveExternal"},
              {"id", view["id"]},
              {"review", view["token"]},
              {"version", view["version"]},
              {"decision", useFile ? "file" : "keep"}});
}

void Project::listExtras() {
    if (saved() && canAct())
        send({{"op", "paperExtras"}});
    else
        emit problem("Wait for the local save to finish.");
}

bool Project::canSavePrivateCopy() const {
    return active && !stopped && !closing && waiting.isEmpty() && !switching && status["disk"] != "writing" &&
           !exporting();
}
void Project::savePrivateCopy() {
    if (!canSavePrivateCopy()) {
        emit problem("Wait for the local save to finish.");
        return;
    }
    request({{"op", "exportLocalCopy"}}, this, [this](const QJsonObject &r) {
        const auto folder = r["folder"].toString();
        if (folder.isEmpty() || !QFileInfo(folder).isDir())
            emit problem(r["error"].toString("Could not save a private copy."));
        else
            emit privateCopySaved(folder);
        emit stateChanged();
    });
    emit stateChanged();
}

bool Project::exporting() const {
    if (packing)
        return true;
    if (!active)
        return false;
    return std::any_of(requests.cbegin(), requests.cend(), [](const auto &v) {
        return v.op == "stagePaper" || v.op == "exportLocalCopy" || v.op == "exportVersion";
    });
}

void Project::exportPaper(const QString &destination, const QStringList &extras, QJsonObject version,
                          bool duplicate) {
    if (exporting()) {
        emit problem("Wait for the current export to finish.");
        return;
    }
    if (!saved() || !canAct()) {
        emit problem("Wait for the local save to finish.");
        return;
    }
    const auto parent = QFileInfo(destination).dir().canonicalPath();
    if (parent.isEmpty() || Desktop::insideProject(parent, root) || !QDir::isAbsolutePath(destination) ||
        QFileInfo::exists(destination)) {
        emit problem(duplicate ? "Choose a new folder name outside the project."
                               : "Choose a new ZIP filename outside the project.");
        return;
    }
    QJsonObject request{{"op", "stagePaper"}};
    if (version.isEmpty())
        request["extras"] = QJsonArray::fromStringList(extras);
    else {
        if (version.value("version").toArray().isEmpty() ||
            version.value("generation").toString().isEmpty()) {
            emit problem("Choose a version to export.");
            return;
        }
        request["version"] = version.value("version");
        request["generation"] = version.value("generation");
    }
    this->request(request, this, [this, destination, duplicate](const QJsonObject &reply) {
        if (reply.contains("error")) {
            emit problem(reply["error"].toString());
            return;
        }
        pack(Desktop::path(reply["folder"].toString()), destination, duplicate);
    });
}

void Project::pack(const QString &snapshot, const QString &destination, bool duplicate) {
    const QFileInfo dir(snapshot);
    const QString allowed = QDir(projectState + "/Exports").canonicalPath();
    if (projectState.isEmpty() || allowed.isEmpty() || !dir.isDir() || dir.isSymLink() ||
        !dir.fileName().startsWith("Coset version ") ||
        !Desktop::samePath(dir.dir().canonicalPath(), allowed)) {
        emit problem("Could not verify the export folder.");
        return;
    }
    packing = true;
    Features::run(this,
                  {{"feature", "catalog"},
                   {"op", "deliver"},
                   {"stage", snapshot},
                   {"storage", projectState},
                   {"copy", duplicate},
                   {"path", destination}},
                  [this, duplicate, destination](const QJsonObject &result) {
                      packing = false;
                      if (result.contains("error"))
                          emit problem(result["error"].toString());
                      else if (duplicate)
                          emit duplicated(destination);
                      else
                          emit exported(destination);
                  });
}
