#include "changes.h"
#include "coset_features.h"
#include "history.h"
#include "settings.h"
#include "ui.h"
#include "window.h"
#include <QComboBox>
#include <QFileDialog>
#include <QInputDialog>
#include <QJsonDocument>
#include <QLockFile>
#include <QMessageBox>
#include <QPushButton>
#include <QStandardPaths>

using namespace CosetUi;

QJsonObject HistoryDialog::query(QString op, QJsonObject version) const {
    return Features::call({{"feature", "history"},
                           {"op", "query"},
                           {"operation", op},
                           {"generation", generation},
                           {"heads", version.value("version")}});
}
void HistoryDialog::loadPair() {
    read(query("versionFiles", row), [this](const QJsonObject &chosen) {
        QJsonObject request = current() ? QJsonObject{{"op", "files"}} : query("versionFiles", reference);
        read(request, [this, chosen](const QJsonObject &prior) {
            baseSeq = prior["seq"].toInt();
            const auto view = Features::call({{"feature", "history"},
                                              {"op", "files"},
                                              {"before", prior["files"]},
                                              {"after", chosen["files"]}});
            if (view.contains("error")) {
                errorMessage(view["error"].toString());
                return;
            }
            int start = 0;
            {
                QSignalBlocker guard(files);
                for (auto raw : view["rows"].toArray()) {
                    const auto f = raw.toObject();
                    if (f["changed"].toBool() && f["key"] == w->activeId())
                        start = files->count();
                    auto label = f["title"].toString();
                    auto detail = f["detail"].toString();
                    if (!detail.isEmpty())
                        label += "   ·   " + detail;
                    files->addItem(label, f);
                }
                files->setCurrentIndex(start);
            }
            if (files->count())
                chooseFile();
            else
                diff->clear("No project files");
        });
    });
}

void HistoryDialog::readSide(QJsonObject info, QJsonObject version, Reply callback) {
    if (info.isEmpty()) {
        callback({});
        return;
    }
    auto hash = info.value("blob").toString();
    bool frozen = !version.isEmpty(), asset = !hash.isEmpty();
    const QString op = asset ? "versionAsset" : frozen ? "versionFile" : "text";
    QJsonObject request = frozen ? query(op, version) : QJsonObject{{"op", op}};
    request["id"] = info.value("id");
    if (asset)
        request["hash"] = hash;
    read(request, [this, asset, frozen, info, callback = std::move(callback)](const QJsonObject &r) {
        if (!asset && (!r["text"].isString() || (!frozen && info.value("revision") != r["stamp"]))) {
            errorMessage("The file changed during review. Refresh and compare it again.");
            return;
        }
        callback(r);
    });
}
void HistoryDialog::chooseFile() {
    if (sending)
        return;
    if (mode == Timeline)
        entry = files->currentData().toJsonObject();
    if (entry.isEmpty())
        return;
    ++ticket;
    error.clear();
    message.clear();
    diff->clear("Comparing…");
    const auto a = entry.value("before").toObject(), b = entry.value("after").toObject();
    const auto before = mode == CatchUp ? from : reference, after = mode == CatchUp ? through : row;
    if (mode == Timeline) {
        const auto origin = current()                               ? "Current"
                            : reference.value("kind") == "previous" ? row.value("before").toString()
                                                                    : reference.value("short").toString();
        caption->setText(origin + "  →  " + row.value("short").toString());
    } else {
        caption->setText(a.value("path") != b.value("path") && !a.isEmpty() && !b.isEmpty()
                             ? a.value("path").toString() + "  →  " + b.value("path").toString()
                             : entry.value("title").toString());
    }
    readSide(a, before, [this, a, b, after](const QJsonObject &left) {
        readSide(b, after, [this, a, b, left](const QJsonObject &right) {
            auto oldName = a.value("path").toString(), newName = b.value("path").toString();
            QString first = current()         ? "Current"
                            : mode == CatchUp ? "Earlier"
                                              : "Comparison",
                    second = mode == CatchUp ? "Reviewed version" : "Version";
            if (!a.value("blob").toString().isEmpty() || !b.value("blob").toString().isEmpty()) {
                diff->assets(VersionPictures::verified(left["data"].toString(), a.value("blob").toString()),
                             VersionPictures::verified(right["data"].toString(), b.value("blob").toString()),
                             oldName, newName, first, second);
            } else {
                bool writable = current() && !w->project.reviewer() && !a.isEmpty() && !b.isEmpty();
                diff->compare(left["text"].toString(), right["text"].toString(), b.isEmpty() ? a : b,
                              writable, first, second);
            }
        });
    });
}
void HistoryDialog::name(bool now) {
    if (!writable())
        return;
    if (!now && row.isEmpty())
        return;
    bool ok = false;
    const auto text = QInputDialog::getText(this, now ? "Name Current Version" : "Name Selected Version",
                                            "Name", QLineEdit::Normal, {}, &ok);
    if (ok)
        nameVersion(text, now);
}
void HistoryDialog::nameVersion(QString name, bool now) {
    if (!writable() || mode != Timeline || name.trimmed().isEmpty())
        return;
    QJsonObject command{{"op", "nameVersion"}, {"name", name.trimmed()}};
    if (!now) {
        if (row.value("version").toArray().isEmpty())
            return;
        command["version"] = row.value("version");
    }
    submit(command, [this](const QJsonObject &) {
        refresh();
        if (w->project.access().value("mode") == "project")
            message = "The name will appear after sync.";
    });
}
void HistoryDialog::saveFolder() {
    controls();
    if (mode != Timeline || !archive->isEnabled())
        return;
    submit(query("exportVersion", row), [this](const QJsonObject &result) {
        const auto folder = result.value("folder").toString();
        if (folder.isEmpty())
            return errorMessage("The copy is unavailable.");
        message = "Saved to Recovered Files   ·   " + QFileInfo(folder).fileName();
        emit copied(folder);
    });
}
void HistoryDialog::archiveVersion() {
    const auto before = row;
    auto directory = QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation);
    auto dest =
        QFileDialog::getSaveFileName(this, "Export Version",
                                     directory + "/" + QFileInfo(w->project.folder()).fileName() +
                                         QString(" v%1.zip").arg(row.value("seq").toInt()),
                                     "ZIP archives (*.zip)", nullptr, QFileDialog::DontConfirmOverwrite);
    if (dest.isEmpty() || row != before)
        return;
    if (!dest.endsWith(".zip", Qt::CaseInsensitive))
        dest += ".zip";
    exportVersion(dest);
}
void HistoryDialog::exportVersion(QString dest) {
    controls();
    if (mode != Timeline || !archive->isEnabled())
        return;
    w->project.exportPaper(dest, {}, query("stagePaper", row));
}
void HistoryDialog::revertMerge() {
    controls();
    if (mode != Timeline || row.value("kind") != "merge" || !revert->isEnabled())
        return;
    if (QMessageBox::question(
            this, "Revert Merge",
            "Restore the live paper to the version before this merge? Git commits will stay in place.",
            QMessageBox::Yes | QMessageBox::Cancel, QMessageBox::Cancel) != QMessageBox::Yes)
        return;
    controls();
    if (!revert->isEnabled())
        return;
    submit({{"op", "revertMerge"}, {"version", row.value("version")}, {"prior", row.value("prior")}},
           [this](const QJsonObject &result) {
               auto warning = result["warning"].toString();
               w->feedback(warning.isEmpty() ? "Reverted the merge" : warning);
               emit restored();
               accept();
           });
}

QByteArray HistoryDialog::savedPoint() const {
    Settings local;
    local.sync();
    return local.value(scope).toByteArray();
}
void HistoryDialog::bookmark() {
    controls();
    if (mode != CatchUp || !mark->isEnabled())
        return;
    // Check membership of the frozen heads again. A new tip must remain unread.
    submit(query("versionFiles", through), [this](const QJsonObject &) {
        Settings local;
        QDir().mkpath(QFileInfo(local.fileName()).dir().path());
        QLockFile lock(local.fileName() + ".reviews.lock");
        if (!lock.tryLock(0)) {
            errorMessage("Another review is being saved. Try again.");
            return;
        }
        local.sync();
        if (local.value(scope).toByteArray() != marker) {
            errorMessage("This review point moved in another window. Reopen Since Last Review.");
            return;
        }
        const auto packet = QJsonDocument(through).toJson(QJsonDocument::Compact);
        local.setValue(scope, packet);
        local.sync();
        if (local.status() != QSettings::NoError || savedPoint() != packet) {
            errorMessage("Couldn’t save your review point.");
            return;
        }
        marker = packet;
        emit reviewed(through.value("seq").toInt());
        w->feedback(QString("Reviewed through version %1").arg(through.value("seq").toInt()));
        accept();
    });
}
void HistoryDialog::readPoint() {
    if (mode != CatchUp || sending)
        return;
    ++listing;
    ++ticket;
    {
        QSignalBlocker guard(items);
        items->clear();
    }
    rows = {};
    row = {};
    entry = {};
    through = {};
    reference = {};
    error.clear();
    message.clear();
    diff->clear("Comparing…");
    caption->clear();
    loadMore->hide();
    listingBusy = false;
    QJsonObject request{{"op", "reviewPoint"}};
    if (!from.isEmpty()) {
        request["generation"] = from.value("generation");
        request["version"] = from.value("version");
    }
    busy = true;
    controls();
    w->project.request(request, this, [this, n = ticket](const QJsonObject &r) {
        if (n != ticket)
            return;
        busy = false;
        if (r.contains("error")) {
            if (!from.isEmpty()) {
                // The old baseline may no longer be reachable. Do not silently
                // record a different one when the user asks for an older review.
                QSignalBlocker block(basis);
                basis->clear();
                basis->addItem("Choose a start");
                basis->addItem("Current version", QJsonObject{});
            }
            diff->clear();
            errorMessage(r["error"].toString());
            return;
        }
        const auto result = Features::call({{"feature", "history"}, {"op", "point"}, {"data", r}});
        if (result.contains("error")) {
            diff->clear();
            errorMessage(result["error"].toString());
            return;
        }
        generation = r["generation"].toString();
        through = r;
        through.remove("files");
        through["label"] = result["label"];
        title->setText("Through " + result["label"].toString());
        readStarts(false);
        QTreeWidgetItem *focus = nullptr;
        for (auto raw : result["rows"].toArray()) {
            const auto v = raw.toObject();
            auto node = new QTreeWidgetItem(items, {v["title"].toString() + "\n" + v["detail"].toString()});
            node->setData(0, Qt::UserRole, v);
            node->setSizeHint(0, QSize(100, 45));
            node->setToolTip(0, v["title"].toString());
            if (!focus || v["key"] == w->activeId())
                focus = node;
        }
        if (focus)
            items->setCurrentItem(focus);
        else
            diff->clear(from.isEmpty() ? "Choose an earlier version or mark this one reviewed."
                                       : "No changes since this version");
        controls();
    });
}
void HistoryDialog::readStarts(bool older) {
    if (sending || listingBusy || through.isEmpty())
        return;
    if (!older) {
        QSignalBlocker guard(basis);
        basis->clear();
        if (!from.isEmpty())
            basis->addItem(from.value("label").toString("Last review"), from);
        basis->addItem("Current version", QJsonObject{});
        basis->setCurrentIndex(0);
    }
    int before = older && !rows.isEmpty() ? rows.last().toObject().value("first").toInt()
                                          : through.value("seq").toInt() + 1;
    listingBusy = true;
    controls();
    w->project.request(
        {{"op", "timeline"}, {"sessions", true}, {"before", before}, {"generation", generation}}, this,
        [this, n = listing](const QJsonObject &r) {
            if (n != listing)
                return;
            listingBusy = false;
            if (r.contains("error")) {
                message = r["error"].toString();
                controls();
                return;
            }
            const auto result =
                Features::call({{"feature", "history"}, {"op", "versions"}, {"rows", r["versions"]}});
            QSignalBlocker guard(basis);
            for (auto raw : result["rows"].toArray()) {
                auto version = raw.toObject();
                rows.append(version);
                if (version.value("version") == from.value("version") ||
                    version.value("version") == through.value("version"))
                    continue;
                QJsonObject value{{"version", version.value("version")},
                                  {"generation", generation},
                                  {"label", version.value("short")}};
                basis->addItem(version.value("short").toString(), value);
            }
            loadMore->setVisible(r["more"].toBool() && !rows.isEmpty());
            controls();
        });
}
void HistoryDialog::visit(QJsonObject change) {
    if (mode != CatchUp || sending || busy || change.isEmpty())
        return;
    const auto file = fileId();
    auto f = w->project.file(file);
    if (!f || !f->source() || entry.value("after").toObject().isEmpty() ||
        f->approved != diff->replacement()) {
        message = "This file has changed. Refresh to visit the passage.";
        controls();
        return;
    }
    const auto at = change.value("destination").toObject();
    int start = at.value("start").toInt(), end = at.value("end").toInt();
    if (w->project.showSuggestions()) {
        for (auto raw : f->threads) {
            const auto span = raw.toObject();
            if (span["highlight"].toBool() && span["start"].toInt() < end && span["end"].toInt() > start) {
                message = "This passage has a pending suggestion. Open the original text to visit it.";
                controls();
                return;
            }
        }
        auto mark = w->project.originalMark(file, start, end);
        const auto mapped = w->project.resolve(file, mark);
        if (mapped.isEmpty())
            return;
        start = mapped["start"].toInt();
        end = mapped["end"].toInt();
    }
    w->remember();
    w->openFile(file);
    if (file != w->activeId())
        return;
    w->showSource();
    w->editor->selectRaw(start, end);
    w->editor->centerCursor();
    accept();
}
