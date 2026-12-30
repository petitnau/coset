#include "branches.h"
#include "changes.h"
#include "compare.h"
#include "gitpanel.h"
#include "preview.h"
#include "ui.h"
#include "window.h"
#include <QCheckBox>
#include <QDialogButtonBox>
#include <QFutureWatcher>
#include <QMessageBox>
#include <QPushButton>
#include <QSplitter>
#include <QStackedWidget>
#include <QTabBar>
#include <QtConcurrentRun>

using namespace CosetUi;

namespace {
class Figure final : public QLabel {
public:
    Figure() {
        setAlignment(Qt::AlignCenter);
        setTextFormat(Qt::PlainText);
        setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Ignored);
        setMinimumSize(86, 70);
        setText("Loading…");
    }
    void showImage(const QImage &image, const QString &fallback) {
        original = QPixmap::fromImage(image);
        if (original.isNull())
            setText(fallback);
        else
            fit();
    }

protected:
    void resizeEvent(QResizeEvent *event) override {
        QLabel::resizeEvent(event);
        fit();
    }

private:
    QPixmap original;
    void fit() {
        if (original.isNull() || size().isEmpty())
            return;
        auto pix =
            original.scaled(size() * devicePixelRatioF(), Qt::KeepAspectRatio, Qt::SmoothTransformation);
        pix.setDevicePixelRatio(devicePixelRatioF());
        setPixmap(pix);
    }
};
void clearPanel(QWidget *panel) {
    while (auto cell = panel->layout()->takeAt(0)) {
        if (auto widget = cell->widget()) {
            widget->hide();
            widget->deleteLater();
        }
        delete cell;
    }
}
QString describe(const QJsonObject &f, const QString &fallback) {
    auto path = f["path"].toString();
    if (path.isEmpty())
        return "Deleted";
    auto hash = f["blob"].toString();
    if (!hash.isEmpty())
        return path + "\n" + hash.left(14);
    return f["text"].toString(fallback);
}
} // namespace
MergeDialog::MergeDialog(Window *window, QString source, QString target)
    : QDialog(window), w(window), from(source), to(target), origin(w->project.draft()) {
    setWindowTitle("Review Merge");
    setObjectName("mergeReview");
    resize(fittedSize(this, {1110, 690}));
    setMinimumSize(820, 462);
    auto layout = new QVBoxLayout(this);
    layout->setSpacing(10);
    layout->setContentsMargins(15, 14, 15, 12);
    auto top = new QHBoxLayout;
    heading = label("", true);
    auto font = heading->font();
    font.setPointSizeF(font.pointSizeF() + 2);
    heading->setFont(font);
    top->addWidget(heading, 1);
    reverse = new QPushButton("Reverse Direction");
    reverse->setObjectName("reverse");
    reload = new QPushButton("Refresh");
    top->addWidget(reverse);
    top->addWidget(reload);
    layout->addLayout(top);
    problem = label("");
    problem->setWordWrap(true);
    problem->setObjectName("mergeError");
    problem->hide();
    layout->addWidget(problem);
    auto toggles = new QHBoxLayout;
    auto tabs = [](QStringList labels, QString name) {
        auto *bar = new QTabBar;
        bar->setObjectName(name);
        bar->setDocumentMode(true);
        bar->setExpanding(false);
        bar->setDrawBase(false);
        for (auto title : labels)
            bar->addTab(title);
        return bar;
    };
    includeGit = new QCheckBox("Also merge in Git");
    includeGit->setObjectName("includeGit");
    layer = tabs({"Live paper", "Git"}, "mergeLayer");
    toggles->addWidget(layer);
    toggles->addWidget(includeGit);
    toggles->addStretch();
    display = tabs({"Changes", "Resolve", "Result"}, "mergeDisplay");
    toggles->addWidget(display);
    pdf = new QCheckBox("Preview PDF");
    pdf->setObjectName("mergePDF");
    toggles->addWidget(pdf);
    layout->addLayout(toggles);
    auto split = new QSplitter;
    split->setChildrenCollapsible(false);
    files = tree("Files to merge");
    files->setObjectName("mergeFiles");
    files->setMinimumWidth(146);
    split->addWidget(files);
    view = new QStackedWidget;
    view->setMinimumWidth(342);
    changes = sourceView();
    changes->setObjectName("mergeChanges");
    view->addWidget(changes);
    conflicts = new QWidget;
    stack(conflicts);
    view->addWidget(conflicts);
    result = sourceView();
    result->setObjectName("mergeResult");
    view->addWidget(result);
    figures = new QWidget;
    auto figuresLayout = new QHBoxLayout(figures);
    figuresLayout->setContentsMargins(0, 0, 0, 0);
    figuresLayout->setSpacing(12);
    view->addWidget(figures);
    split->addWidget(view);
    pages = new Preview;
    pages->setObjectName("mergePreview");
    pages->hide();
    split->addWidget(pages);
    split->setStretchFactor(1, 1);
    split->setStretchFactor(2, 1);
    split->setSizes({225, 520, 395});
    layout->addWidget(split, 1);
    hint = label("");
    hint->setWordWrap(true);
    layout->addWidget(hint);
    auto tools = new QHBoxLayout;
    status = label("");
    status->setWordWrap(true);
    next = new QPushButton("Next Conflict");
    next->setObjectName("nextConflict");
    tools->addWidget(status, 1);
    tools->addWidget(next);
    auto buttons = new QDialogButtonBox(QDialogButtonBox::Cancel);
    apply = buttons->addButton("Merge", QDialogButtonBox::AcceptRole);
    apply->setObjectName("applyMerge");
    tools->addWidget(buttons);
    layout->addLayout(tools);
    connect(buttons, &QDialogButtonBox::rejected, this, &QDialog::reject);
    connect(buttons, &QDialogButtonBox::accepted, this, &MergeDialog::submit);
    connect(reload, &QPushButton::clicked, this, &MergeDialog::refresh);
    connect(reverse, &QPushButton::clicked, this, &MergeDialog::reverseDirection);
    connect(includeGit, &QCheckBox::toggled, this, [this](bool on) {
        if (!on)
            layer->setCurrentIndex(0);
        update();
    });
    connect(layer, &QTabBar::currentChanged, this, [this] {
        if (localGit())
            pdf->setChecked(false);
        update();
    });
    connect(files, &QTreeWidget::currentItemChanged, this, &MergeDialog::select);
    connect(display, &QTabBar::currentChanged, this, [this](int index) {
        view->setCurrentIndex(index);
        showFile();
    });
    connect(&w->project, &Project::stateChanged, this, &MergeDialog::controls);
    connect(w->git, &GitPanel::updated, this, &MergeDialog::controls);
    connect(next, &QPushButton::clicked, this, &MergeDialog::nextConflict);
    compile.setSingleShot(true);
    editDelay.setSingleShot(true);
    connect(&editDelay, &QTimer::timeout, this, [this] { update(false); });
    connect(&compile, &QTimer::timeout, this, &MergeDialog::buildPreview);
    connect(pdf, &QCheckBox::toggled, this, &MergeDialog::schedulePreview);
    connect(&typesetter, &Typesetter::completed, this, [this] {
        if (!pdf->isChecked() || generation != publication)
            return;
        readyPDF = pages->publish(typesetter.current());
        if (!readyPDF) {
            hint->setText("Couldn’t open the merge preview.");
            return;
        }
        pages->show();
        focus();
        controls();
    });
    connect(&typesetter, &Typesetter::failed, this, [this](const QString &reason) {
        if (pdf->isChecked() && generation == publication)
            hint->setText("Merge preview · " + reason);
    });
    controls();
}

void MergeDialog::reject() {
    if (sending)
        return;
    if ((!paperChoices.isEmpty() || !gitChoices.isEmpty()) &&
        QMessageBox::question(
            this, "Close Review", Features::workspaceUI()["merge"].toObject()["discard"].toString(),
            QMessageBox::Discard | QMessageBox::Cancel, QMessageBox::Cancel) != QMessageBox::Discard)
        return;
    ++request;
    compile.stop();
    typesetter.invalidate();
    QDialog::reject();
}
void MergeDialog::issue(QString text) {
    failureText = text;
    problem->setVisible(!text.isEmpty());
    problem->setText(text);
    controls();
}
void MergeDialog::refresh() {
    if (pending || sending || w->project.draft() != origin)
        return;
    ++pictureRevision;
    ++generation;
    compile.stop();
    editDelay.stop();
    typesetter.invalidate();
    pages->hide();
    readyPDF = false;
    pending = true;
    issue({});
    auto number = ++request;
    w->project.request(
        {{"op", "previewMerge"}, {"from", from}, {"to", to}}, this, [this, number](const QJsonObject &value) {
            if (number != request)
                return;
            pending = false;
            if (value.contains("error")) {
                issue(value["error"].toString());
                return;
            }
            const auto checked =
                Features::call({{"feature", "merge"},
                                {"op", "refresh"},
                                {"plan", value},
                                {"from", from},
                                {"to", to},
                                {"priorGit", plan.value("git").toObject().value("token")},
                                {"liveKeys", QJsonArray::fromStringList(paperChoices.keys())},
                                {"gitKeys", QJsonArray::fromStringList(gitChoices.keys())}});
            if (checked.contains("error") || origin != w->project.draft()) {
                issue(checked.value("error").toString("The active branch changed."));
                return;
            }
            if (checked.value("resetGit").toBool()) {
                QSignalBlocker a(includeGit), b(layer);
                includeGit->setChecked(false);
                layer->setCurrentIndex(0);
            }
            for (auto key : paperChoices.keys())
                if (!checked.value("live").toArray().contains(key))
                    paperChoices.remove(key);
            for (auto key : gitChoices.keys())
                if (!checked.value("git").toArray().contains(key))
                    gitChoices.remove(key);
            plan = value;
            update();
            if (const auto notice = checked.value("notice").toString(); !notice.isEmpty()) {
                problem->setText(notice);
                problem->show();
            }
            if (computed.value("remaining").toInt() > 0)
                nextConflict();
            schedulePreview();
        });
}
bool MergeDialog::localGit() const {
    return includeGit->isChecked() && layer->currentIndex() == 1;
}
QString MergeDialog::selected() const {
    auto item = files->currentItem();
    return item ? item->data(0, Qt::UserRole).toString() : QString();
}
QJsonObject MergeDialog::description(const QString &id) const {
    for (auto entry : computed.value("files").toArray()) {
        const auto row = entry.toObject();
        if (row["id"] == id)
            return row;
    }
    return {};
}
QJsonObject MergeDialog::currentFile() const {
    auto id = selected();
    for (auto entry : plan.value(localGit() ? "git" : "live").toObject().value("files").toArray()) {
        const auto row = entry.toObject();
        if (row["id"] == id)
            return row;
    }
    return {};
}
QJsonObject MergeDialog::input(bool docs) const {
    auto id = w->project.mainId();
    auto file = w->project.file(id);
    return {{"feature", "merge"},
            {"plan", plan},
            {"git", localGit()},
            {"answers", paperChoices},
            {"gitAnswers", gitChoices},
            {"includeGit", includeGit->isChecked()},
            {"sharedGit", w->project.serviceStatus().value("sharedGit").toObject()["enabled"]},
            {"documents", docs},
            {"master", id},
            {"liveTarget", w->branches->name(to)},
            {"masterPath", file ? file->path : QString()}};
}
void MergeDialog::update(bool render) {
    if (pending || sending || plan.isEmpty())
        return;
    computed = Features::call(input());
    if (computed.contains("error")) {
        issue(computed.value("error").toString());
        return;
    }
    if (render) {
        QSignalBlocker b(files);
        auto id = selected();
        auto key =
            files->currentItem() ? files->currentItem()->data(0, Qt::UserRole + 1).toString() : QString();
        files->clear();
        for (auto value : computed.value("files").toArray()) {
            const auto part = value.toObject();
            auto *row = new QTreeWidgetItem(files, QStringList{part["path"].toString()});
            row->setData(0, Qt::UserRole, part["id"].toString());
            row->setToolTip(
                0, Qt::convertFromPlainText(part["action"].toString() + " · " + part["path"].toString()));
            row->setIcon(0, part["remaining"].toInt() > 0
                                ? themed("dialog-warning", QStyle::SP_MessageBoxWarning)
                                : themed("text-x-generic", QStyle::SP_FileIcon));
            row->setExpanded(true);
            if (part["id"] == id)
                files->setCurrentItem(row);
            int i = 0;
            const auto choices = localGit() ? gitChoices : paperChoices;
            for (auto entry : part["keys"].toArray()) {
                auto name = entry.toString();
                const auto mode = choices.value(name).toObject().value("choice").toString();
                bool done = !mode.isEmpty() && mode != "draft";
                auto *child = new QTreeWidgetItem(row, QStringList{QString("Conflict %1").arg(++i)});
                child->setData(0, Qt::UserRole, part["id"].toString());
                child->setData(0, Qt::UserRole + 1, name);
                if (done)
                    child->setIcon(0, themed("emblem-default", QStyle::SP_DialogApplyButton));
                if (key == name)
                    files->setCurrentItem(child);
            }
        }
        if (!files->currentItem() && files->topLevelItemCount())
            files->setCurrentItem(files->topLevelItem(0));
        select();
    }
    controls();
    emit reviewed();
}

void MergeDialog::controls() {
    const auto source = w->branches->name(from), target = w->branches->name(to);
    const auto git = plan.value("git").toObject();
    auto title = localGit() ? git["source"].toString() + "  →  " + git["target"].toString()
                            : source + "  →  " + target;
    heading->setText(title);
    const bool free = !pending && !sending;
    includeGit->setVisible(computed.value("gitAvailable").toBool());
    includeGit->setEnabled(free);
    includeGit->setText(computed.value("gitTitle").toString());
    layer->setTabVisible(1, includeGit->isChecked());
    pdf->setEnabled(free && !localGit());
    files->setEnabled(free);
    view->setEnabled(free);
    reverse->setEnabled(free);
    layer->setEnabled(free);
    display->setEnabled(free);
    reload->setEnabled(free);
    const int count = computed.value("remaining").toInt();
    next->setVisible(count > 0);
    next->setEnabled(free);
    auto &project = w->project;
    bool shared = project.access().value("mode") == "project";
    QString action;
    if (sending)
        action = "Merging…";
    else if (pending)
        action = "Comparing branches…";
    else if (!failureText.isEmpty())
        action = "Refresh to review the latest versions.";
    else if (count > 0)
        action = count == 1 ? "One unresolved conflict" : QString("%1 unresolved conflicts").arg(count);
    else if (!computed.contains("command"))
        action = "The live paper is up to date.";
    else if (editDelay.isActive())
        action = "Updating the result…";
    else {
        const auto session =
            Features::call({{"feature", "merge"},
                            {"op", "session"},
                            {"saved", project.saved() && project.canEdit() && !w->git->busy() &&
                                          project.warning().isEmpty() &&
                                          project.serviceStatus().value("reviews").toArray().isEmpty()},
                            {"current", origin == project.draft() && !project.reviewer()},
                            {"synced", !shared || project.access().value("synced").toBool()},
                            {"unchanged", plan.value("seq") == project.serviceStatus().value("seq")}});
        action = session.value("hold").toString("Refresh the comparison.");
    }
    apply->setEnabled(free && action.isEmpty() && !plan.isEmpty());
    apply->setText(computed.value("applyTitle").toString("Merge").replace("&", "&&"));
    status->setText(action.isEmpty() ? (shared ? "This updates everyone on " + target + "."
                                               : "Ready to merge into " + target + ".")
                                     : action);
    if (pdf->isChecked() && !readyPDF) {
        hint->setText("Typesetting the live result…");
        return;
    }
    if (includeGit->isChecked()) {
        hint->setText("Git   " + git["source"].toString() + " → " + git["target"].toString() +
                      "   ·   Only committed changes are included in Git.");
    } else if (git["mode"] == "unavailable")
        hint->setText(git["reason"].toString());
    else if (computed.value("gitAvailable").toBool())
        hint->setText("The live merge includes uncommitted edits. Git history stays unchanged.");
    else
        hint->clear();
}
void MergeDialog::select() {
    auto file = currentFile();
    const auto info = description(selected());
    const bool conflict = !info.value("keys").toArray().isEmpty();
    QSignalBlocker b(display);
    display->setTabEnabled(1, conflict);
    if (files->currentItem() && files->currentItem()->parent())
        display->setCurrentIndex(1);
    else if (!conflict && display->currentIndex() == 1)
        display->setCurrentIndex(0);
    view->setCurrentIndex(display->currentIndex());
    showFile();
    focus();
}
QJsonObject MergeDialog::figureRequest(const QString &hash, bool git) const {
    QJsonObject query{{"feature", "merge"}, {"op", "figure"}, {"hash", hash}};
    if (git) {
        query["from"] = from;
        query["to"] = to;
        query["gitToken"] = plan.value("git").toObject().value("token").toString();
    }
    return Features::call(query);
}

QWidget *MergeDialog::figure(const QJsonObject &document, const QString &name) {
    auto panel = new QWidget;
    auto box = stack(panel);
    box->setSpacing(6);
    box->addWidget(label(name, true));
    const auto path = document.value("path").toString();
    const auto hash = document.value("blob").toString();
    if (hash.isEmpty()) {
        box->addWidget(sourceView(describe(document, {})), 1);
        return panel;
    }
    auto image = new Figure;
    image->setObjectName("mergeFigure");
    image->setAccessibleName(name + " · " + path);
    box->addWidget(image, 1);
    auto caption = label(path);
    caption->setAlignment(Qt::AlignCenter);
    caption->setTextFormat(Qt::PlainText);
    caption->setToolTip(Qt::convertFromPlainText(path + "\n" + hash));
    caption->setVisible(path != description(selected()).value("path").toString());
    box->addWidget(caption);
    const auto git = localGit();
    const auto ticket = pictureRevision;
    // The owner limits the callback to this panel. The ticket also covers
    // delayed replies while Qt is replacing a view or refreshing a plan.
    w->project.request(
        figureRequest(hash, git), image, [this, image, git, ticket, hash](const QJsonObject &response) {
            if (ticket != pictureRevision)
                return;
            const auto digest = git ? response.value("digest").toString() : hash;
            const auto data = response.value("data").toString();
            auto job = new QFutureWatcher<QImage>(image);
            connect(job, &QFutureWatcher<QImage>::finished, image, [this, job, image, hash, ticket] {
                if (ticket == pictureRevision)
                    image->showImage(job->result(), "No preview\n" + hash.left(12));
                job->deleteLater();
            });
            job->setFuture(QtConcurrent::run([data, digest] {
                return VersionPictures::thumbnail(VersionPictures::verified(data, digest));
            }));
        });
    return panel;
}

void MergeDialog::showFile() {
    ++pictureRevision;
    clearPanel(figures);
    view->setCurrentIndex(display->currentIndex());
    const auto file = currentFile();
    if (file.isEmpty()) {
        changes->setPlainText("No changed files");
        result->clear();
        return;
    }
    const auto info = description(selected());
    const auto before = file["ours"].toObject(), after = info["resolved"].toObject();
    if (info["asset"].toBool() && display->currentIndex() != 1) {
        if (display->currentIndex() == 0)
            figures->layout()->addWidget(figure(before, "Destination"));
        figures->layout()->addWidget(figure(after, "Result"));
        view->setCurrentWidget(figures);
    } else if (display->currentIndex() == 0) {
        if (before.isEmpty() || after.isEmpty() || info["action"] == "Renamed") {
            auto name = info["action"].toString() + " · " + info["path"].toString();
            if (after.isEmpty())
                name += "\n\n" + before["text"].toString();
            else
                name += "\n\n" + after["text"].toString();
            changes->setPlainText(name);
        } else
            difference(changes, before["text"].toString(), after["text"].toString());
    } else if (display->currentIndex() == 2)
        result->setPlainText(describe(after, ""));
    else {
        auto key = files->currentItem()->data(0, Qt::UserRole + 1).toString();
        if (key.isEmpty() && !info["keys"].toArray().isEmpty())
            key = info["keys"].toArray().first().toString();
        showConflict(file, info, key);
    }
}
void MergeDialog::showConflict(QJsonObject f, QJsonObject item, QString key) {
    auto layout = static_cast<QVBoxLayout *>(conflicts->layout());
    layout->setSpacing(8);
    clearPanel(conflicts);
    const auto planGit = plan.value("git").toObject();
    const auto dest = localGit() ? planGit["target"].toString() : w->branches->name(to);
    const auto src = localGit() ? planGit["source"].toString() : w->branches->name(from);
    bool whole = f.value("key") == key;
    QJsonObject part;
    for (auto raw : f.value("parts").toArray())
        if (raw.toObject().value("key") == key)
            part = raw.toObject();
    if (!whole && part.isEmpty())
        return;
    const auto choice = (localGit() ? gitChoices : paperChoices).value(key).toObject();
    auto head =
        label(whole ? item.value("path").toString()
                    : item.value("path").toString() + QString(" · Line %1").arg(part.value("line").toInt()),
              true);
    layout->addWidget(head);
    auto split = new QSplitter(Qt::Horizontal);
    split->setHandleWidth(8);
    auto side = [&](QString labelText, QString value) {
        auto panel = new QWidget;
        auto box = stack(panel);
        box->setSpacing(6);
        auto document = f.value(value).toObject();
        if (whole && item.value("asset").toBool())
            box->addWidget(figure(document, labelText), 1);
        else
            box->addWidget(sourceView(whole ? describe(document, {}) : part.value(value).toString()), 1);
        auto action = new QPushButton("Use " + labelText);
        action->setObjectName("choose" + value);
        action->setCheckable(true);
        action->setChecked(choice["choice"] == value);
        connect(action, &QPushButton::clicked, this,
                [this, key, value](bool checked) { resolve(key, checked ? value : QString()); });
        box->addWidget(action);
        split->addWidget(panel);
    };
    side(dest, "ours");
    side(src, "theirs");
    split->setSizes({400, 400});
    layout->addWidget(split, 1);
    if (whole)
        return;
    const auto old = part.value("base").toString();
    if (!old.isEmpty()) {
        auto *base = new QPushButton("Show Common Version");
        auto *text = sourceView(old);
        text->setMaximumHeight(96);
        text->hide();
        base->setCheckable(true);
        connect(base, &QPushButton::toggled, text, &QWidget::setVisible);
        connect(base, &QPushButton::toggled, base,
                [base](bool on) { base->setText(on ? "Hide Common Version" : "Show Common Version"); });
        layout->addWidget(base, 0, Qt::AlignLeft);
        layout->addWidget(text);
    }
    auto edit = new QPlainTextEdit;
    edit->setFont(sourceFont());
    textPanel(edit);
    edit->setAccessibleName("Edited text");
    edit->setObjectName("mergeText");
    const auto draft = choice["choice"] == "theirs" ? part.value("theirs").toString()
                                                    : choice["text"].toString(part.value("ours").toString());
    edit->setPlainText(draft);
    layout->addWidget(edit, 1);
    auto foot = new QWidget;
    auto row = new QHBoxLayout(foot);
    row->setContentsMargins(0, 0, 0, 0);
    if (localGit() && item.value("paper").toObject().contains(key)) {
        auto live = new QPushButton("Use Live Wording");
        row->addWidget(live);
        connect(live, &QPushButton::clicked, this, [this, key, item] {
            resolve(key, "edit", item.value("paper").toObject().value(key).toString());
        });
    }
    row->addStretch();
    auto use = new QPushButton("Use Edited Text");
    use->setObjectName("useEdit");
    use->setCheckable(true);
    use->setChecked(choice["choice"] == "edit");
    row->addWidget(use);
    layout->addWidget(foot);
    auto text = [edit, draft] {
        auto value = edit->toPlainText();
        if (draft.contains("\r\n"))
            value.replace("\n", "\r\n");
        return value;
    };
    connect(edit, &QPlainTextEdit::textChanged, this, [this, key, text, use] {
        use->setChecked(false);
        resolve(key, "draft", text());
    });
    connect(use, &QPushButton::clicked, this, [this, key, text] { resolve(key, "edit", text()); });
}
void MergeDialog::resolve(QString key, QString choice, QString text) {
    if (pending || sending)
        return;
    auto valid = computed.value(localGit() ? "gitKeys" : "liveKeys").toArray();
    if (!valid.contains(key))
        return;
    auto &answers = localGit() ? gitChoices : paperChoices;
    QJsonObject value{{"choice", choice}};
    if (choice == "edit" || choice == "draft")
        value["text"] = text;
    if (choice.isEmpty())
        answers.remove(key);
    else
        answers[key] = value;
    if (choice == "draft") {
        editDelay.start(120);
        computed.remove("command");
        controls();
    } else {
        editDelay.stop();
        update();
    }
    if (!localGit())
        schedulePreview();
}
void MergeDialog::nextConflict() {
    auto packet = input();
    packet["op"] = "next";
    if (files->currentItem())
        packet["after"] = files->currentItem()->data(0, Qt::UserRole + 1).toString();
    const auto next = Features::call(packet);
    if (!next.contains("key"))
        return;
    if (next.value("git").toBool() != localGit())
        layer->setCurrentIndex(next.value("git").toBool() ? 1 : 0);
    for (QTreeWidgetItemIterator it(files); *it; ++it) {
        if ((*it)->parent() && (*it)->data(0, Qt::UserRole).toString() == next.value("file").toString() &&
            (*it)->data(0, Qt::UserRole + 1).toString() == next.value("key").toString()) {
            files->setCurrentItem(*it);
            display->setCurrentIndex(1);
            return;
        }
    }
}
void MergeDialog::reverseDirection() {
    if (!paperChoices.isEmpty() || !gitChoices.isEmpty()) {
        if (QMessageBox::question(
                this, "Reverse Direction", Features::workspaceUI()["merge"].toObject()["reverse"].toString(),
                QMessageBox::Yes | QMessageBox::Cancel, QMessageBox::Cancel) != QMessageBox::Yes)
            return;
    }
    std::swap(from, to);
    plan = {};
    computed = {};
    paperChoices = {};
    gitChoices = {};
    files->clear();
    changes->clear();
    result->clear();
    layer->setCurrentIndex(0);
    includeGit->setChecked(false);
    refresh();
}

void MergeDialog::schedulePreview() {
    ++generation;
    readyPDF = false;
    typesetter.invalidate();
    compile.stop();
    pages->hide();
    if (pdf->isChecked() && !pending && !plan.isEmpty())
        compile.start(260);
    controls();
}
void MergeDialog::buildPreview() {
    if (!pdf->isChecked() || pending)
        return;
    const auto value = Features::call(input(true));
    if (value.contains("error")) {
        hint->setText(value["error"].toString());
        return;
    }
    Snapshot candidate;
    candidate.master = value["masterPath"].toString();
    candidate.bibliography = w->project.buildOptions().value("bibliography").toBool(true);
    QMap<QString, QString> assets;
    for (auto raw : value["documents"].toArray()) {
        const auto doc = raw.toObject();
        auto path = doc["path"].toString();
        if (path.isEmpty() || candidate.files.contains(path) || assets.contains(path)) {
            hint->setText("Choose a single result for each path.");
            return;
        }
        if (doc.contains("text")) {
            candidate.files[path] = doc["text"].toString().toUtf8();
            if (candidate.master.isEmpty() && doc["text"].toString().contains("\\documentclass"))
                candidate.master = path;
        } else if (!doc["blob"].toString().isEmpty())
            assets[path] = doc["blob"].toString();
    }
    if (!candidate.files.contains(candidate.master)) {
        hint->setText("The live result has no main file.");
        return;
    }
    fetchAssets(std::move(candidate), std::move(assets), generation);
}
void MergeDialog::fetchAssets(Snapshot candidate, QMap<QString, QString> assets, int current) {
    if (current != generation || !pdf->isChecked())
        return;
    if (assets.isEmpty()) {
        publication = current;
        typesetter.compile(std::move(candidate), true);
        return;
    }
    const auto path = assets.firstKey(), hash = assets.take(path);
    w->project.request(figureRequest(hash, false), this,
                       [this, current, assets = std::move(assets), candidate = std::move(candidate), path,
                        hash](const QJsonObject &r) mutable {
                           if (current != generation)
                               return;
                           if (r.contains("error") || !r["data"].isString()) {
                               hint->setText(r["error"].toString("A figure isn’t available yet."));
                               return;
                           }
                           auto bytes = VersionPictures::verified(r["data"].toString(), hash);
                           if (bytes.isNull()) {
                               hint->setText("Couldn’t load the figure in the merge result.");
                               return;
                           }
                           candidate.files[path] = std::move(bytes);
                           fetchAssets(std::move(candidate), std::move(assets), current);
                       });
}
void MergeDialog::focus() {
    if (!readyPDF || !pdf->isChecked() || !typesetter.current() || localGit())
        return;
    auto path = description(selected()).value("resolved").toObject().value("path").toString();
    if (path.isEmpty())
        return;
    int line = 1;
    const auto key =
        files->currentItem() ? files->currentItem()->data(0, Qt::UserRole + 1).toString() : QString();
    for (auto part : currentFile().value("parts").toArray()) {
        const auto f = part.toObject();
        if (f["key"] == key) {
            line = f["line"].toInt(1);
            break;
        }
    }
    const auto point = typesetter.current()->forward(path, line, 0);
    if (point.page >= 0)
        pages->jump(point, 0.38);
}
void MergeDialog::submit() {
    controls();
    if (!apply->isEnabled())
        return;
    const auto command = computed.value("command").toObject();
    if (command.isEmpty() || command.value("from") != from || command.value("to") != to)
        return;
    sending = true;
    issue({});
    w->project.request(command, this, [this](const QJsonObject &response) {
        sending = false;
        if (response.contains("error")) {
            issue(response["error"].toString());
            return;
        }
        auto msg = response["warning"].toString();
        if (msg.isEmpty())
            msg = response["live"].toBool() ? "Merged into " + w->branches->name(to) : "Updated Git history";
        w->feedback(msg);
        w->git->refresh();
        emit applied(response);
        accept();
    });
}
