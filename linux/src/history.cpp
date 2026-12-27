#include "history.h"
#include "changes.h"
#include "coset_features.h"
#include "review.h"
#include "settings.h"
#include "ui.h"
#include "window.h"
#include <QCheckBox>
#include <QComboBox>
#include <QCryptographicHash>
#include <QDialogButtonBox>
#include <QFileInfo>
#include <QJsonDocument>
#include <QMenu>
#include <QMessageBox>
#include <QPushButton>
#include <QSplitter>
#include <QTabBar>

using namespace CosetUi;
namespace {
QTreeWidgetItem *item(const QJsonObject &row) {
    auto entry = new QTreeWidgetItem({row["title"].toString() + "\n" + row["detail"].toString()});
    entry->setData(0, Qt::UserRole, row);
    auto help = row["label"].toString();
    if (!row["help"].toString().isEmpty())
        help += "\n" + row["help"].toString();
    entry->setToolTip(0, help.trimmed());
    entry->setSizeHint(0, QSize(100, 45));
    return entry;
}
} // namespace
HistoryDialog::HistoryDialog(Window *window, Mode m, QString fileID, int revision, bool grouped)
    : QDialog(window), mode(m), w(window), branch(w->project.draft()), id(fileID), target(revision) {
    setWindowTitle(mode == Timeline       ? "Project History"
                   : mode == FileVersions ? "File History"
                                          : "Since Last Review");
    setObjectName(mode == Timeline ? "timeline" : mode == FileVersions ? "fileVersions" : "catchUp");
    resize(fittedSize(this, {1100, 705}));
    auto root = new QVBoxLayout(this);
    auto header = new QHBoxLayout;
    root->addLayout(header);
    title = label(windowTitle(), true);
    header->addWidget(title, 1);
    basis = new QComboBox;
    basis->setObjectName("historyBasis");
    basis->setAccessibleName(mode == CatchUp ? "Start from" : "Compare with");
    basis->setSizeAdjustPolicy(QComboBox::AdjustToMinimumContentsLengthWithIcon);
    basis->setMinimumContentsLength(18);
    basis->setMaximumWidth(375);
    header->addWidget(label(mode == CatchUp ? "Since" : "Compare with"));
    header->addWidget(basis);
    reload = new QPushButton("Refresh");
    reload->setObjectName("refreshHistory");
    header->addWidget(reload);
    naming = tool(themed("bookmark-new", QStyle::SP_FileDialogNewFolder), "Name a version");
    naming->setVisible(mode == Timeline);
    auto names = new QMenu(naming);
    names->addAction("Name Current Version…", this, [this] { name(true); });
    names->addAction("Name Selected Version…", this, [this] { name(false); });
    naming->setPopupMode(QToolButton::InstantPopup);
    naming->setMenu(names);
    archive = tool(themed("document-save-as", QStyle::SP_DialogSaveButton), "Export selected version");
    archive->setVisible(mode == Timeline);
    header->addWidget(naming);
    header->addWidget(archive);
    conversations = tool(symbol("discussions"), "Pending suggestions and unread discussions");
    conversations->setObjectName("reviewConversations");
    conversations->setPopupMode(QToolButton::InstantPopup);
    conversations->hide();
    auto threads = new QMenu(conversations);
    conversations->setMenu(threads);
    header->addWidget(conversations);
    if (mode == CatchUp) {
        auto refreshThreads = [this] {
            const auto snapshots = w->discussions->followUps();
            conversations->setVisible(!snapshots.isEmpty());
            conversations->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
            conversations->setText(QString::number(snapshots.size()));
        };
        connect(&w->project, &Project::discussionsChanged, this, refreshThreads);
        connect(threads, &QMenu::aboutToShow, this, [this, threads] {
            threads->clear();
            for (auto raw : w->discussions->followUps()) {
                const auto snapshot = raw.toObject();
                auto action = threads->addAction(snapshot["title"].toString().replace("&", "&&"));
                action->setToolTip(snapshot["text"].toString());
                connect(action, &QAction::triggered, this, [this, snapshot] {
                    const auto key = snapshot["thread"].toObject().value("id").toString();
                    if (w->project.thread(key) != snapshot["thread"].toObject()) {
                        message = "This discussion changed. Reopen it to see the latest replies.";
                        controls();
                        return;
                    }
                    w->discussions->reveal(key, true);
                    accept();
                });
            }
        });
        refreshThreads();
    }
    auto split = new QSplitter;
    split->setChildrenCollapsible(false);
    root->addWidget(split, 1);
    auto side = new QWidget;
    auto left = stack(side);
    left->setSpacing(6);
    split->addWidget(side);
    items = tree("Versions");
    items->setObjectName("versions");
    items->setUniformRowHeights(false);
    items->setRootIsDecorated(false);
    left->addWidget(items, 1);
    loadMore = new QPushButton("Show Older Versions");
    loadMore->setObjectName("moreVersions");
    loadMore->hide();
    left->addWidget(loadMore);
    sessions = new QCheckBox("Group edits");
    sessions->setToolTip(
        "Group edits by one writer up to ten minutes apart. Expand a group to inspect individual edits.");
    sessions->setObjectName("sessions");
    sessions->setChecked(!revision || grouped);
    sessions->setVisible(mode != CatchUp);
    named = new QCheckBox("Named only");
    named->setObjectName("namedOnly");
    named->setVisible(mode == Timeline);
    auto filters = new QHBoxLayout;
    filters->addWidget(sessions);
    filters->addWidget(named);
    filters->addStretch();
    left->addLayout(filters);
    auto right = new QWidget;
    auto panel = stack(right);
    panel->setSpacing(6);
    files = new QComboBox;
    files->setObjectName("versionFiles");
    files->setAccessibleName("File to compare");
    files->setVisible(mode == Timeline);
    files->setMinimumContentsLength(16);
    files->setSizeAdjustPolicy(QComboBox::AdjustToMinimumContentsLengthWithIcon);
    caption = label({});
    caption->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    panel->addWidget(files);
    panel->addWidget(caption);
    diff = new Changes;
    panel->addWidget(diff, 1);
    split->addWidget(right);
    split->setSizes({258, 820});
    split->setStretchFactor(1, 1);
    notice = label({});
    notice->setWordWrap(true);
    root->addWidget(notice);
    auto bottom = new QDialogButtonBox(QDialogButtonBox::Close);
    auto add = [&](QString name, QString text) {
        auto b = bottom->addButton(text, QDialogButtonBox::ActionRole);
        b->setObjectName(name);
        b->setAutoDefault(false);
        return b;
    };
    keep = add("keepCurrent", "Keep Current");
    privateCopy = add("saveCopy", "Save Private Copy");
    apply = add("restoreSelection", "Restore Selection…");
    file = add("restoreFile", "Restore File…");
    mark = add("markReviewed", "Mark Reviewed");
    revert = add("revertMerge", "Revert Merge…");
    bottom->button(QDialogButtonBox::Close)->setDefault(true);
    root->addWidget(bottom);
    const auto access = w->project.access();
    auto room = access.value("room").toString();
    const auto key = QJsonDocument(QJsonArray{access.value("username").toString(),
                                              room.isEmpty() ? w->project.storage() : room, branch})
                         .toJson(QJsonDocument::Compact);
    scope = "reviewPoints/v1/" + QCryptographicHash::hash(key, QCryptographicHash::Sha256).toHex();
    marker = savedPoint();
    if (mode == CatchUp && !marker.isEmpty())
        from = QJsonDocument::fromJson(marker).object();
    connect(bottom, &QDialogButtonBox::rejected, this, &HistoryDialog::reject);
    connect(reload, &QPushButton::clicked, this, &HistoryDialog::refresh);
    connect(loadMore, &QPushButton::clicked, this, [this] {
        if (mode == CatchUp)
            readStarts(true);
        else
            load(true);
    });
    connect(sessions, &QCheckBox::toggled, this, [this] {
        target = 0;
        refresh();
    });
    connect(named, &QCheckBox::toggled, this, [this] {
        target = 0;
        refresh();
    });
    connect(items, &QTreeWidget::currentItemChanged, this, &HistoryDialog::clicked);
    connect(items, &QTreeWidget::itemExpanded, this, &HistoryDialog::addMembers);
    connect(files, &QComboBox::currentIndexChanged, this, &HistoryDialog::chooseFile);
    connect(basis, &QComboBox::currentIndexChanged, this, [this](int i) {
        if (i < 0 || sending)
            return;
        if (mode == CatchUp) {
            from = basis->currentData().toJsonObject();
            readPoint();
        } else {
            readingPrevious = i == 0;
            compare();
        }
    });
    connect(&w->project, &Project::stateChanged, this, &HistoryDialog::controls);
    connect(&w->project, &Project::changed, this, &HistoryDialog::controls);
    connect(diff, &Changes::updated, this, &HistoryDialog::controls);
    connect(diff, &Changes::failed, this, &HistoryDialog::errorMessage);
    connect(diff, &Changes::activate, this, &HistoryDialog::visit);
    connect(mark, &QPushButton::clicked, this, &HistoryDialog::bookmark);
    if (mode == Timeline) {
        auto menu = new QMenu(archive);
        const auto exports = Features::call({{"feature", "history"}, {"op", "exports"}});
        for (const auto &v : exports.value("actions").toArray()) {
            const auto spec = v.toObject();
            auto action = menu->addAction(spec["title"].toString());
            action->setObjectName("saveVersion_" + spec["id"].toString());
            if (spec["id"] == "folder")
                connect(action, &QAction::triggered, this, &HistoryDialog::saveFolder);
            else if (spec["id"] == "archive")
                connect(action, &QAction::triggered, this, &HistoryDialog::archiveVersion);
        }
        archive->setPopupMode(QToolButton::InstantPopup);
        archive->setMenu(menu);
    }
    connect(privateCopy, &QPushButton::clicked, this, &HistoryDialog::saveCopy);
    connect(keep, &QPushButton::clicked, this, &HistoryDialog::dismiss);
    connect(apply, &QPushButton::clicked, this, [this] { restore(false); });
    connect(file, &QPushButton::clicked, this, [this] { restore(true); });
    connect(revert, &QPushButton::clicked, this, &HistoryDialog::revertMerge);
    controls();
}
void HistoryDialog::reject() {
    if (!sending)
        QDialog::reject();
}
void HistoryDialog::errorMessage(QString text) {
    error = text;
    busy = false;
    controls();
}
QString HistoryDialog::fileId() const {
    return mode == FileVersions ? id : entry.value("key").toString();
}
bool HistoryDialog::writable() const {
    auto &p = w->project;
    return !busy && !sending && !listingBusy && !p.reviewer() && p.draft() == branch && p.saved() &&
           p.canEdit() && !p.exporting() && p.warning().isEmpty();
}
bool HistoryDialog::current() const {
    return mode != CatchUp && reference.isEmpty();
}
bool HistoryDialog::stale() const {
    if (!current() || !diff->ready())
        return false;
    auto before = entry.value("before").toObject();
    auto f = w->project.file(fileId());
    if (f)
        return w->project.currentRevision(fileId()) != before.value("revision").toString();
    return !before.isEmpty() || baseSeq != w->project.serviceStatus().value("seq").toInt();
}
void HistoryDialog::controls() {
    bool writer = writable(), live = current(), project = mode == Timeline, catching = mode == CatchUp;
    bool valid = !busy && !sending && w->project.draft() == branch && w->project.ready() && !row.isEmpty();
    bool ready = valid && diff->ready() && !diff->planning() && error.isEmpty();
    const auto a = entry.value("before").toObject(), b = entry.value("after").toObject();
    bool asset = !a.value("blob").toString().isEmpty() || !b.value("blob").toString().isEmpty();
    const auto sequence = w->project.access().value("mode") == "project"
                              ? w->project.access().value("historyThrough")
                              : w->project.serviceStatus().value("seq");
    const bool latest = !rows.isEmpty() && row.value("seq") == rows.first().toObject().value("seq") &&
                        !named->isChecked() && sequence.toInt() <= listedThrough;
    const auto actions =
        Features::call({{"feature", "history"},
                        {"op", "actions"},
                        {"ready", ready},
                        {"writer", writer},
                        {"current", live},
                        {"stale", stale()},
                        {"conflicted", a.value("conflicted").toBool() || b.value("conflicted").toBool()},
                        {"selected", !b.isEmpty()},
                        {"different", asset ? a.value("blob") != b.value("blob")
                                            : a.isEmpty() || diff->initial() != diff->replacement()},
                        {"sourcePair", !asset && !a.isEmpty() && !b.isEmpty()},
                        {"merge", row.value("kind") == "merge"},
                        {"singleHead", row.value("version").toArray().size() == 1},
                        {"latest", latest},
                        {"hasPrior", !row.value("prior").toArray().isEmpty()},
                        {"previous", reference.value("kind") == "previous"},
                        {"changedFiles", row.value("fileCount").toInt() > 0}});
    items->setEnabled(!sending);
    sessions->setEnabled(!sending);
    named->setEnabled(!sending);
    files->setEnabled(!sending && !listingBusy);
    basis->setEnabled(!sending && !listingBusy && (!row.isEmpty() || catching) &&
                      (!row.contains("token") || catching));
    reload->setEnabled(!sending);
    loadMore->setEnabled(!sending && !listingBusy);
    diff->setEnabled(!sending);
    naming->setEnabled(writer);
    archive->setEnabled(valid && project && !w->project.exporting() && w->project.saved());
    keep->setVisible(row.contains("token"));
    keep->setEnabled(!sending && w->project.saved() && w->project.canEdit() && row.contains("token"));
    privateCopy->setVisible(!catching && !asset);
    privateCopy->setEnabled(ready && !b.isEmpty());
    apply->setVisible(live && !asset && !w->project.reviewer());
    apply->setEnabled(actions.value("restoreSelection").toBool() && !diff->edits().isEmpty());
    file->setVisible(project && live && !w->project.reviewer());
    file->setEnabled(actions.value("restoreFile").toBool());
    conversations->setEnabled(!sending);
    mark->setVisible(catching);
    mark->setEnabled(!busy && !sending && (row.isEmpty() || diff->ready()) && error.isEmpty() &&
                     !through.isEmpty() &&
                     through.value("version").toArray() !=
                         QJsonDocument::fromJson(marker).object().value("version").toArray());
    revert->setVisible(project && row.value("kind") == "merge" && !w->project.reviewer());
    revert->setEnabled(writer && ready && actions.value("revert").toBool());
    auto text = error.isEmpty() ? message : error;
    if (text.isEmpty() && stale())
        text = "The current file changed. Refresh to compare it again.";
    if (text.isEmpty() && catching && !through.isEmpty()) {
        if (sequence.toInt() > through.value("through").toInt())
            text = "Newer edits arrived. Mark Reviewed stops at the version shown.";
    }
    notice->setText(text);
    notice->setVisible(!text.isEmpty());
}
void HistoryDialog::read(QJsonObject request, Reply callback) {
    if (branch != w->project.draft())
        return;
    busy = true;
    controls();
    w->project.request(request, this,
                       [this, n = ticket, callback = std::move(callback)](const QJsonObject &r) {
                           if (n != ticket || branch != w->project.draft())
                               return;
                           if (r.contains("error")) {
                               errorMessage(r["error"].toString());
                               return;
                           }
                           busy = false;
                           callback(r);
                           controls();
                       });
}
void HistoryDialog::submit(QJsonObject request, Reply callback) {
    if (sending || branch != w->project.draft())
        return;
    sending = true;
    error.clear();
    controls();
    w->project.request(request, this, [this, callback = std::move(callback)](const QJsonObject &r) {
        sending = false;
        if (r.contains("error")) {
            errorMessage(r["error"].toString());
            return;
        }
        callback(r);
        controls();
    });
}
void HistoryDialog::refresh() {
    if (sending)
        return;
    ++ticket;
    ++listing;
    busy = listingBusy = false;
    row = {};
    entry = {};
    reference = {};
    through = {};
    rows = {};
    more = false;
    baseSeq = 0;
    generation.clear();
    message.clear();
    error.clear();
    {
        QSignalBlocker a(items), b(files), c(basis);
        items->clear();
        files->clear();
        basis->clear();
    }
    caption->clear();
    loadMore->hide();
    diff->clear("Loading…");
    if (mode == CatchUp) {
        readPoint();
        return;
    }
    if (mode == FileVersions) {
        if (auto f = w->project.file(id))
            title->setText("File History   ·   " + f->path);
    } else {
        title->setText(w->project.access().value("mode") == "project" ? "Project History" : "Local History");
    }
    load(false);
}
void HistoryDialog::load(bool older) {
    if (sending || listingBusy)
        return;
    listingBusy = true;
    QJsonObject request{{"op", mode == FileVersions ? "history" : "timeline"},
                        {"sessions", true},
                        {"expanded", !sessions->isChecked()}};
    if (mode == FileVersions) {
        request["id"] = id;
        request["members"] = sessions->isChecked();
        if (target)
            request["before"] = target + 1;
    } else {
        request["named"] = named->isChecked();
        if (older)
            request["generation"] = generation;
    }
    if (older && !rows.isEmpty())
        request["before"] = rows.last().toObject().value("first");
    controls();
    w->project.request(request, this, [this, older, n = listing](const QJsonObject &r) {
        if (n != listing)
            return;
        listingBusy = false;
        if (r.contains("error")) {
            diff->clear();
            errorMessage(r["error"].toString());
            return;
        }
        if (!older) {
            generation = r["generation"].toString();
            listedThrough = r["through"].toInt();
        }
        more = r["more"].toBool();
        loadMore->setVisible(more);
        QJsonArray page;
        if (!older && !target && mode == FileVersions) {
            for (auto raw : w->project.serviceStatus().value("reviews").toArray()) {
                const auto hold = raw.toObject();
                if (!hold["external"].toBool() && hold["id"] == id)
                    page.append(raw);
            }
        }
        for (auto raw : r[mode == FileVersions ? "revisions" : "versions"].toArray())
            page.append(raw);
        if (target && !older && (page.isEmpty() || page.first().toObject().value("seq").toInt() != target)) {
            diff->clear();
            errorMessage("This edit is no longer available.");
            return;
        }
        addRows(page);
        controls();
    });
}
void HistoryDialog::addRows(QJsonArray values) {
    const bool project = mode == Timeline;
    const auto data = Features::call({{"feature", "history"},
                                      {"op", project ? "versions" : "revisions"},
                                      {"rows", values},
                                      {"expanded", !sessions->isChecked()},
                                      {"shared", w->project.access().value("mode") == "project"}});
    if (data.contains("error")) {
        errorMessage(data["error"].toString());
        return;
    }
    auto page = data["rows"].toArray();
    QString prior = rows.isEmpty() ? QString() : rows.last().toObject().value("day").toString();
    QTreeWidgetItem *focus = nullptr;
    for (auto raw : page) {
        const auto r = raw.toObject();
        auto day = r["day"].toString();
        if (day != prior && !day.isEmpty()) {
            auto heading = new QTreeWidgetItem(items, {day});
            heading->setFlags(Qt::ItemIsEnabled);
            auto font = items->font();
            font.setBold(true);
            heading->setFont(0, font);
            prior = day;
        }
        auto node = item(r);
        items->addTopLevelItem(node);
        if (!focus)
            focus = node;
        if (r["count"].toInt() > 1) {
            auto children = r["members"].toArray();
            for (auto child : children)
                node->addChild(item(child.toObject()));
            if (children.size() < r["count"].toInt()) {
                auto placeholder = new QTreeWidgetItem(node, {"Earlier Edits…"});
                placeholder->setData(0, Qt::UserRole + 1, true);
            }
        }
        rows.append(r);
    }
    items->setRootIsDecorated(sessions->isChecked());
    if (!items->currentItem() && focus)
        items->setCurrentItem(focus);
    else if (rows.isEmpty())
        diff->clear(named->isChecked() ? "No named versions" : "No versions yet");
    else if (project) {
        QSignalBlocker guard(basis);
        for (auto raw : page) {
            const auto v = raw.toObject();
            if (v["seq"] != row.value("seq"))
                basis->addItem(v["short"].toString(), v);
        }
    }
}
void HistoryDialog::addMembers(QTreeWidgetItem *node) {
    if (!node || sending || !node->childCount() || !node->isExpanded())
        return;
    auto last = node->child(node->childCount() - 1);
    if (!last->data(0, Qt::UserRole + 1).toBool() || last->data(0, Qt::UserRole + 2).toBool())
        return;
    last->setText(0, "Loading…");
    last->setData(0, Qt::UserRole + 2, true);
    const auto group = node->data(0, Qt::UserRole).toJsonObject();
    int before =
        node->childCount() == 1
            ? group.value("seq").toInt() + 1
            : node->child(node->childCount() - 2)->data(0, Qt::UserRole).toJsonObject().value("seq").toInt();
    QJsonObject command{
        {"op", mode == Timeline ? "timeline" : "history"}, {"expanded", true}, {"before", before}};
    if (mode == Timeline)
        command["generation"] = generation;
    else
        command["id"] = id;
    w->project.request(command, this, [this, node, last, n = listing, group](const QJsonObject &r) {
        // The list owns these nodes. A new list invalidates this entire callback.
        if (n != listing)
            return;
        last->setData(0, Qt::UserRole + 2, false);
        last->setText(0, "Earlier Edits…");
        if (r.contains("error")) {
            errorMessage(r["error"].toString());
            return;
        }
        auto key = mode == Timeline ? "versions" : "revisions";
        const auto data = Features::call({{"feature", "history"},
                                          {"op", key},
                                          {"rows", r[key]},
                                          {"expanded", true},
                                          {"shared", w->project.access().value("mode") == "project"}});
        QSignalBlocker quiet(items);
        if (items->currentItem() == last)
            items->setCurrentItem(node);
        node->removeChild(last);
        const int count = node->childCount();
        for (auto value : data["rows"].toArray()) {
            const auto r = value.toObject();
            if (r["seq"].toInt() < group.value("first").toInt())
                break;
            node->addChild(item(r));
        }
        if (node->childCount() == count)
            last->setText(0, "Refresh to see these edits.");
        if (node->childCount() < group.value("count").toInt())
            node->addChild(last);
        else
            delete last;
    });
}
void HistoryDialog::clicked() {
    auto current = items->currentItem();
    if (!current || sending)
        return;
    if (current->data(0, Qt::UserRole + 1).toBool()) {
        addMembers(current->parent());
        return;
    }
    auto value = current->data(0, Qt::UserRole).toJsonObject();
    if (value.isEmpty())
        return;
    row = value;
    if (mode == CatchUp) {
        entry = row;
        chooseFile();
        return;
    }
    {
        QSignalBlocker block(basis);
        auto pinned = basis->currentIndex() > 1 ? basis->currentData().toJsonObject() : QJsonObject();
        basis->clear();
        basis->addItem(row.value("before").toString("Previous edit"));
        basis->addItem("Current");
        int selected = readingPrevious && !row.contains("token") ? 0 : 1;
        if (mode == Timeline) {
            if (row.value("prior").toArray().isEmpty() || row.value("kind") == "named")
                selected = 1;
            for (auto raw : rows) {
                const auto r = raw.toObject();
                if (r["seq"] == row.value("seq"))
                    continue;
                basis->addItem(r["short"].toString(), r);
                if (!pinned.isEmpty() && pinned.value("seq") == r["seq"])
                    selected = basis->count() - 1;
            }
        }
        basis->setCurrentIndex(selected);
    }
    compare();
}
void HistoryDialog::compare() {
    ++ticket;
    entry = {};
    reference = {};
    baseSeq = 0;
    message.clear();
    error.clear();
    diff->clear("Comparing…");
    caption->clear();
    {
        QSignalBlocker block(files);
        files->clear();
    }
    const int index = basis->currentIndex();
    if (index == 0) {
        reference = {{"kind", "previous"}};
        if (mode == Timeline) {
            if (row.value("prior").toArray().isEmpty()) {
                basis->setCurrentIndex(1);
                return;
            }
            reference["version"] = row.value("prior");
        }
    } else if (index > 1)
        reference = basis->currentData().toJsonObject();
    if (mode == FileVersions)
        readFile();
    else
        loadPair();
}
void HistoryDialog::readFile() {
    const bool held = row.contains("token");
    const auto seq = row.value("seq");
    QJsonObject command{{"op", held ? "review" : "revision"}, {"id", id}};
    if (held)
        command["review"] = row.value("token");
    else
        command["revision"] = seq;
    read(command, [this, held, seq](const QJsonObject &r) {
        if (!r["text"].isString() || (!held && r["revision"] != seq)) {
            diff->clear();
            errorMessage("This revision is unavailable.");
            return;
        }
        const QString text = r["text"].toString();
        QJsonObject selected{{"id", id}, {"path", row.value("path")}};
        entry = {{"key", id}, {"after", selected}};
        if (current()) {
            if (!w->project.file(id) && held) {
                baseSeq = r["seq"].toInt();
                diff->compare({}, text, selected, false, "Current", "Private copy");
                return;
            }
            read({{"op", "text"}, {"id", id}}, [this, text, selected](const QJsonObject &live) {
                if (!live["text"].isString() || live["stamp"].toString().isEmpty()) {
                    errorMessage("Refresh to compare this file.");
                    return;
                }
                baseSeq = live["seq"].toInt();
                entry["before"] = QJsonObject{{"id", id}, {"revision", live["stamp"]}};
                caption->setText("Current  →  " + row.value("label").toString());
                diff->compare(live["text"].toString(), text, selected, !w->project.reviewer(), "Current",
                              row.contains("token") ? "Private copy" : "Version");
            });
            return;
        }
        // Project sequence numbers can include unrelated files. Always find
        // the predecessor of this file before the first edit in the group.
        read({{"op", "history"}, {"id", id}, {"expanded", true}, {"before", row.value("first")}},
             [this, text, selected, seq](const QJsonObject &prior) {
                 const auto list = prior["revisions"].toArray();
                 if (list.isEmpty()) {
                     caption->setText("First available revision");
                     diff->compare(text, text, selected, false);
                     diff->findChild<QTabBar *>("changeDisplay")->setCurrentIndex(2);
                     return;
                 }
                 const auto before = list.first().toObject().value("seq");
                 read({{"op", "revision"}, {"id", id}, {"revision", before}},
                      [this, text, selected, seq, before](const QJsonObject &result) {
                          if (!result["text"].isString() || result["revision"] != before) {
                              errorMessage("This revision is unavailable.");
                              return;
                          }
                          caption->setText(
                              QString("Revision %1  →  %2").arg(before.toInt()).arg(seq.toInt()));
                          diff->compare(result["text"].toString(), text, selected, false);
                      });
             });
    });
}
void HistoryDialog::saveCopy() {
    controls();
    if (!privateCopy->isEnabled())
        return;
    const auto path = entry.value("after").toObject().value("path").toString();
    if (path.isEmpty())
        return;
    const int n = ticket;
    privateCopy->setEnabled(false);
    Features::run(this,
                  {{"feature", "history"},
                   {"op", "copy"},
                   {"home", w->project.storage()},
                   {"text", diff->replacement()},
                   {"path", path}},
                  [this, n](const QJsonObject &r) {
                      if (n != ticket)
                          return;
                      if (r.contains("error")) {
                          message = r["error"].toString();
                          controls();
                          return;
                      }
                      message =
                          "Saved to Recovered Files   ·   " + QFileInfo(r["path"].toString()).fileName();
                      emit copied(r["path"].toString());
                      controls();
                  });
}
void HistoryDialog::restore(bool whole) {
    controls();
    if (whole ? mode != Timeline || !file->isEnabled() : !apply->isEnabled())
        return;
    QJsonObject command{{"feature", "history"},
                        {"op", "target"},
                        {"seq", baseSeq},
                        {"id", fileId()},
                        {"stamp", entry.value("before").toObject().value("revision").toString()}};
    if (whole)
        command["version"] = row.value("version");
    else
        command["edits"] = diff->edits();
    if (row.contains("token"))
        command["review"] = row.value("token");
    const auto name = entry.value("after").toObject().value("path").toString();
    const QString text = whole ? "Restore the entire file " + name + " as a new version?"
                               : "Apply the checked changes to " + name + " as a new version?";
    const int n = ticket;
    if (QMessageBox::question(this, whole ? "Restore File" : "Restore Selection", text,
                              QMessageBox::Yes | QMessageBox::Cancel,
                              QMessageBox::Cancel) != QMessageBox::Yes)
        return;
    if (n != ticket || stale() || !writable()) {
        controls();
        return;
    }
    auto packet = Features::call(command);
    if (packet.contains("error"))
        return errorMessage(packet.value("error").toString());
    submit(packet, [this](const QJsonObject &) { afterRestore(); });
}
void HistoryDialog::afterRestore() {
    emit restored();
    w->feedback("Restored as a new version");
    accept();
}
void HistoryDialog::dismiss() {
    if (!keep->isEnabled() || !row.contains("token"))
        return;
    auto f = w->project.file(id);
    QJsonObject cmd{{"feature", "history"},
                    {"op", "target"},
                    {"dismiss", true},
                    {"seq", w->project.serviceStatus().value("seq")},
                    {"id", id},
                    {"review", row.value("token")}};
    if (f)
        cmd["stamp"] = w->project.currentRevision(id);
    auto packet = Features::call(cmd);
    if (packet.contains("error"))
        return errorMessage(packet.value("error").toString());
    submit(packet, [this](const QJsonObject &) {
        w->feedback("Kept current file");
        accept();
    });
}
