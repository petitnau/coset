#include "roster.h"
#include "ui.h"
#include "window.h"
#include <QDateTime>
#include <QMenu>
#include <QUuid>

namespace {
QString username(const QJsonObject &cursor) {
    auto name = cursor["name"].toString().simplified().left(50);
    return name.isEmpty() ? QString("Coauthor") : name;
}
} // namespace

Roster::Roster(Window *window)
    : QObject(window), w(window), session(QUuid::createUuid().toString(QUuid::WithoutBraces)) {
    avatars = new QHBoxLayout;
    avatars->setSpacing(3);
    w->peopleTools->insertLayout(0, avatars);
    pending.setSingleShot(true);
    connect(&pending, &QTimer::timeout, this, &Roster::announce);
    connect(&heartbeat, &QTimer::timeout, this, [this] {
        announce();
        qint64 now = QDateTime::currentMSecsSinceEpoch();
        if (peers.removeIf([now](const auto &item) { return now - item.value().seen > 16000; }))
            render();
    });
    heartbeat.start(5000);
    connect(&w->project, &Project::peer, this, &Roster::receive);
    connect(&w->project, &Project::branchChanging, this, [this] {
        leave();
        peers.clear();
        render();
    });
    connect(&w->project, &Project::refreshed, this, &Roster::render);
    connect(&w->project, &Project::changed, this, [this] {
        if (!peers.isEmpty())
            render();
    });
    connect(w, &Window::fileOpened, this, [this] {
        render();
        pending.start(45);
    });
    connect(w->editor, &Editor::cursorPositionChanged, this, [this] {
        if (!pending.isActive() && w->project.access()["mode"] == "project")
            pending.start(45);
    });
}
void Roster::setReplacing(bool value) {
    if (replacing != value) {
        replacing = value;
        announce();
    }
}

void Roster::leave() {
    pending.stop();
    if (announced)
        w->project.announce({{"leave", true}, {"session", session}});
    announced = false;
}

void Roster::announce() {
    auto &project = w->project;
    const auto access = project.access();
    if (!project.ready() || access["mode"] != "project" || access["paused"].toBool() ||
        access["removed"].toBool() || !project.file(w->activeId()))
        return;
    auto c = w->editor->textCursor();
    auto packet = project.mark(w->activeId(), w->editor->rawPoint(c.selectionStart()),
                               w->editor->rawPoint(c.selectionEnd()));
    packet["file"] = w->activeId();
    packet["session"] = session;
    packet["seq"] = ++sequence;
    packet["name"] = access["username"];
    if (replacing)
        packet["replacing"] = true;
    project.announce(packet);
    announced = true;
}

void Roster::receive(const QJsonObject &value, const QString &branch) {
    auto key = value["session"].toString();
    if (key.isEmpty() || key.size() > 120 || key == session)
        return;
    if (value["leave"].toBool()) {
        peers.remove(key);
        render();
        return;
    }
    const bool joined = !peers.contains(key);
    if ((joined && peers.size() >= 128) ||
        (!joined && peers.value(key).cursor["seq"].toInteger() >= value["seq"].toInteger()))
        return;
    peers[key] = {value, branch, QDateTime::currentMSecsSinceEpoch()};
    render();
    if (joined)
        announce();
}

QStringList Roster::names(const QString &branch) const {
    QStringList names;
    for (const auto &peer : peers)
        if (peer.branch == branch) {
            auto name = username(peer.cursor);
            if (!names.contains(name))
                names << name;
        }
    names.sort(Qt::CaseInsensitive);
    return names;
}

void Roster::setVisibleLimit(int limit) {
    if (limit == visibleLimit)
        return;
    const bool update = peers.size() > qMin(limit, visibleLimit);
    visibleLimit = limit;
    if (update)
        render();
}

void Roster::render() {
    auto &project = w->project;
    QList<Editor::Decoration> marks;
    int index = 0;
    QSet<QString> visible;
    QStringList overflow;
    bool pendingEdit = false;
    for (auto i = peers.cbegin(); i != peers.cend(); ++i) {
        const auto key = i.key();
        const auto &peer = i.value();
        const auto &cursor = peer.cursor;
        const auto name = username(cursor);
        auto color = CosetUi::authorColor(name);
        QString location;
        bool same = peer.branch == project.draft();
        if (same) {
            pendingEdit |= cursor["replacing"].toBool();
            const auto *f = project.file(cursor["file"].toString());
            if (f) {
                location = f->path;
                auto pos = project.resolve(f->id, cursor);
                if (!pos.isEmpty()) {
                    int start = pos["start"].toInt(), end = pos["end"].toInt();
                    location +=
                        " · " +
                        QString::number(
                            1 + QStringView(f->text).left(qBound(0, start, int(f->text.size()))).count('\n'));
                    if (f->id == w->activeId())
                        marks.append({start, end, color, {}, true});
                }
            }
        } else {
            location = "Another branch";
            for (auto row : project.live()["branches"].toArray())
                if (row.toObject()["id"] == peer.branch)
                    location = row.toObject()["name"].toString();
        }
        if (++index > visibleLimit) {
            overflow.append(key);
            continue;
        }
        auto b = buttons.value(key);
        if (!b) {
            b = new QToolButton;
            b->setFixedSize(26, 26);
            b->setObjectName("peer");
            connect(b, &QToolButton::clicked, this, [this, key] { visit(key); });
            buttons.insert(key, b);
            avatars->addWidget(b);
        }
        visible.insert(key);
        const auto detail = name + (location.isEmpty() ? QString() : "\n" + location);
        b->setText(name.left(1).toUpper());
        b->setAccessibleName(detail);
        b->setToolTip(Qt::convertFromPlainText(detail));
        b->setCursor(same ? Qt::PointingHandCursor : Qt::ArrowCursor);
        const auto css = QString("QToolButton{border:none;border-radius:13px;font-weight:600;background:%1;"
                                 "color:white;} QToolButton:hover {background:%2;}")
                             .arg(same ? color.name() : "#707780", color.lighter(115).name());
        if (b->styleSheet() != css)
            b->setStyleSheet(css);
    }
    if (!overflow.isEmpty()) {
        auto b = buttons.value("");
        if (!b) {
            b = new QToolButton;
            b->setAutoRaise(true);
            b->setPopupMode(QToolButton::InstantPopup);
            b->setMenu(new QMenu(b));
            b->setObjectName("morePeers");
            b->setAccessibleName("More collaborators");
            b->setToolTip("More collaborators");
            avatars->addWidget(b);
            buttons.insert("", b);
        }
        if (!b->menu()->isVisible()) {
            b->setText("+" + QString::number(overflow.size()));
            b->menu()->clear();
            for (auto key : overflow)
                b->menu()->addAction(username(peers[key].cursor), this, [this, key] { visit(key); });
        }
        visible.insert("");
    }
    for (auto key : buttons.keys())
        if (!visible.contains(key)) {
            auto b = buttons.take(key);
            b->hide();
            b->deleteLater();
        }
    w->editor->decorate("people", marks);
    w->holdPreview(pendingEdit);
}

void Roster::visit(const QString &key) {
    if (!peers.contains(key))
        return;
    const auto peer = peers[key];
    if (peer.branch != w->project.draft()) {
        w->feedback(username(peer.cursor) + " is on another branch.");
        return;
    }
    auto file = peer.cursor["file"].toString();
    if (!w->project.file(file))
        return;
    w->openFile(file);
    auto at = w->project.resolve(file, peer.cursor);
    if (!at.isEmpty()) {
        w->editor->selectRaw(at["start"].toInt(), at["end"].toInt());
        w->editor->centerCursor();
    }
}
