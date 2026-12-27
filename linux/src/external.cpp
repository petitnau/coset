#include "external.h"
#include "branches.h"
#include "changes.h"
#include "coset_features.h"
#include "gitpanel.h"
#include "ui.h"
#include "window.h"
#include "writing.h"
#include <QApplication>
#include <QCheckBox>
#include <QFileInfo>
#include <QMessageBox>
#include <QPushButton>
#include <QScreen>
#include <QSplitter>
#include <QTextBlock>
#include <QTextLayout>
#include <QWindow>

using namespace CosetUi;

namespace {
QJsonObject prompt(const QJsonArray &saves, const QJsonArray &shown = {}, const QString &active = {}) {
    return Features::call({{"feature", "history"}, {"op", "outsidePrompt"}, {"rows", saves},
                           {"shown", shown}, {"active", active}});
}
} // namespace

OutsidePresenter::OutsidePresenter(Window *window) : QObject(window), w(window) {
    quiet.setSingleShot(true);
    connect(&quiet, &QTimer::timeout, this, &OutsidePresenter::offer);
    connect(qApp, &QGuiApplication::focusWindowChanged, this, [this] { schedule(); }, Qt::QueuedConnection);
    connect(qApp, &QGuiApplication::applicationStateChanged, this, [this] { schedule(); }, Qt::QueuedConnection);
}

QString OutsidePresenter::update(const QJsonArray &saves, bool ready) {
    if (lastSaves.isEmpty() && saves.isEmpty())
        return {};
    if (lastSaves != saves) {
        lastSaves = saves;
        const auto plan = saves.isEmpty() ? QJsonObject() : prompt(saves, shown);
        message = plan["message"].toString();
        reviewHelp = plan["help"].toString();
        quiet.stop();
        quiet.setInterval(plan["delay"].toInt());
        if (dialog && dialog->isVisible()) {
            shown = plan["tokens"].toArray();
            pending = {};
        } else {
            pending = plan["unseen"].toArray();
        }
    }
    available = ready && !saves.isEmpty();
    schedule();
    return message;
}

bool OutsidePresenter::canOffer() const {
    return available && !pending.isEmpty() && !dialog && w->isVisible() && !w->isMinimized() &&
           QApplication::applicationState() == Qt::ApplicationActive && QApplication::activeWindow() == w &&
           !w->project.access().value("removed").toBool();
}

void OutsidePresenter::schedule() {
    if (!canOffer()) {
        quiet.stop();
        qApp->removeEventFilter(this);
        return;
    }
    if (!quiet.isActive()) {
        qApp->installEventFilter(this);
        quiet.start();
    }
}

bool OutsidePresenter::eventFilter(QObject *target, QEvent *event) {
    if (!target->isWidgetType() || static_cast<QWidget *>(target)->window() != w)
        return false;
    switch (event->type()) {
    case QEvent::KeyPress:
    case QEvent::InputMethod:
    case QEvent::MouseButtonPress:
    case QEvent::Wheel:
        quiet.start();
        break;
    default:
        break;
    }
    return false;
}

void OutsidePresenter::offer() {
    qApp->removeEventFilter(this);
    if (!canOffer())
        return;
    auto *layout = w->editor->textCursor().block().layout();
    if (QApplication::activeModalWidget() || QApplication::activePopupWidget() ||
        QApplication::mouseButtons() != Qt::NoButton || w->writing->suggestionsVisible() ||
        (layout && !layout->preeditAreaText().isEmpty())) {
        schedule();
        return;
    }
    open();
}

void OutsidePresenter::open() {
    if (!available || dialog || !w->project.saved() || !w->project.canAct() || w->project.exporting())
        return;
    const auto plan = prompt(w->project.outsideSaves(), shown, w->activeId());
    const auto first = plan["first"].toString();
    if (first.isEmpty())
        return;
    shown = plan["tokens"].toArray();
    pending = {};
    quiet.stop();
    qApp->removeEventFilter(this);
    dialog = new OutsideDialog(w, first);
    dialog->setAttribute(Qt::WA_DeleteOnClose);
    connect(dialog, &QDialog::finished, this, [this] {
        dialog = nullptr;
        schedule();
    });
    dialog->open();
    dialog->refresh();
}

OutsideDialog::OutsideDialog(Window *window, QString first)
    : QDialog(window), w(window), branch(w->project.draft()), initial(std::move(first)) {
    setObjectName("comparison");
    setWindowTitle("External Changes");
    const auto area = w->screen()->availableGeometry().size();
    const bool single = w->project.outsideSaves().size() == 1;
    resize(qMin(single ? 840 : 1060, area.width() - 48), qMin(single ? 528 : 670, area.height() - 80));
    auto layout = new QVBoxLayout(this);
    layout->setContentsMargins(16, 14, 16, 14);
    layout->setSpacing(12);
    auto top = new QHBoxLayout;
    layout->addLayout(top);
    auto heading = new QVBoxLayout;
    heading->setSpacing(3);
    top->addLayout(heading, 1);
    title = pathLabel();
    auto headline = title->font();
    headline.setPointSizeF(headline.pointSizeF() + 2);
    title->setFont(headline);
    heading->addWidget(title);
    // Two open papers can both have a main.tex. Show which branch receives the save.
    auto context = pathLabel();
    context->setFont(font());
    context->setText(QFileInfo(w->project.folder()).fileName() + " · " + w->branches->name(branch));
    context->setToolTip(context->text());
    heading->addWidget(context);
    reload = new QPushButton("Compare Again");
    reload->setObjectName("compareAgain");
    top->addWidget(reload);
    const auto text = prompt({});
    later = new QPushButton(text["later"].toString());
    later->setObjectName("reviewLater");
    later->setToolTip(text["laterHelp"].toString());
    top->addWidget(later);
    connect(later, &QPushButton::clicked, this, &OutsideDialog::reject);
    auto split = new QSplitter;
    split->setChildrenCollapsible(false);
    layout->addWidget(split, 1);
    files = tree("Files changed outside Coset");
    files->setObjectName("outsideFiles");
    split->addWidget(files);
    diff = new Changes;
    split->addWidget(diff);
    split->setSizes({235, 785});
    split->setStretchFactor(1, 1);
    rename = new QCheckBox;
    rename->hide();
    layout->addWidget(rename);
    notice = label({});
    notice->setWordWrap(true);
    layout->addWidget(notice);
    auto buttons = new QHBoxLayout;
    buttons->setSpacing(10);
    layout->addLayout(buttons);
    chooseChanges = new QPushButton;
    chooseChanges->setObjectName("chooseChanges");
    buttons->addWidget(chooseChanges);
    count = label({});
    buttons->addWidget(count);
    buttons->addStretch();
    keep = new QPushButton;
    keep->setObjectName("keep");
    buttons->addWidget(keep);
    suggest = new QPushButton;
    suggest->setObjectName("suggestOutside");
    buttons->addWidget(suggest);
    adopt = new QPushButton;
    adopt->setObjectName("adopt");
    adopt->setProperty("primary", true);
    buttons->addWidget(adopt);
    for (auto button : {keep, suggest, adopt, reload, chooseChanges})
        button->setAutoDefault(false);
    // A review can open just as the author presses Return.
    later->setDefault(true);
    later->setFocus(Qt::OtherFocusReason);
    connect(chooseChanges, &QPushButton::clicked, this, [this] {
        if (!diff->selectable() || sending || confirming)
            return;
        selecting = !selecting;
        diff->setOutsideReview(selecting);
        controls();
    });
    connect(rename, &QCheckBox::toggled, this, &OutsideDialog::controls);
    connect(keep, &QPushButton::clicked, this, [this] { resolve("keep"); });
    connect(adopt, &QPushButton::clicked, this, [this] { resolve(diff->selectable() ? "apply" : "file"); });
    connect(suggest, &QPushButton::clicked, this, [this] { resolve("suggest"); });
    connect(reload, &QPushButton::clicked, this, &OutsideDialog::refresh);
    connect(&w->project, &Project::stateChanged, this, &OutsideDialog::controls);
    connect(&w->project, &Project::changed, this, &OutsideDialog::controls);
    connect(
        &w->project, &Project::stateChanged, this,
        [this] {
            if (!isVisible() || sending || confirming || row.isEmpty() || !w->project.ready() ||
                branch != w->project.draft())
                return;
            updateFiles(false);
        },
        Qt::QueuedConnection);
    connect(files, &QTreeWidget::currentItemChanged, this, &OutsideDialog::choose);
    connect(diff, &Changes::updated, this, &OutsideDialog::controls);
    connect(diff, &Changes::failed, this, [this](QString text) {
        problemText = text;
        controls();
    });
    controls();
}
void OutsideDialog::reject() {
    if (!sending)
        QDialog::reject();
}
void OutsideDialog::refresh() {
    updateFiles(true);
}

void OutsideDialog::updateFiles(bool reloadComparison) {
    if (sending || confirming || branch != w->project.draft())
        return;
    const auto saves = w->project.outsideSaves();
    if (!reloadComparison && listed == saves)
        return;
    listed = saves;
    if (saves.isEmpty()) {
        accept();
        return;
    }
    const auto previous = row.isEmpty() ? initial : row.value("id").toString();
    const auto rows = prompt(saves)["rows"].toArray();
    bool retained = false;
    {
        QSignalBlocker guard(files);
        files->clear();
        files->setVisible(rows.size() > 1);
        for (auto v : rows) {
            const auto r = v.toObject();
            auto item = new QTreeWidgetItem(files, {r["path"].toString() + "\n" + r["detail"].toString()});
            item->setData(0, Qt::UserRole, r);
            item->setToolTip(0, r["path"].toString());
            if (previous == r["id"].toString()) {
                files->setCurrentItem(item);
                retained = true;
            }
        }
        if (!retained)
            files->setCurrentItem(files->topLevelItem(0));
    }
    // Keep selections and the reviewed version intact when a second file
    // arrives. A later save of this file requires an explicit comparison.
    if (reloadComparison || !retained)
        choose();
    else
        controls();
}

void OutsideDialog::choose() {
    if (!files->currentItem() || sending)
        return;
    const int number = ++ticket;
    row = files->currentItem()->data(0, Qt::UserRole).toJsonObject();
    pair = {};
    choice = {};
    diff->clear("Comparing…");
    selecting = false;
    diff->setOutsideReview(false);
    problemText.clear();
    auto location = row.value("path").toString();
    if (row["renamed"].toBool())
        location = row["original"].toString() + " → " + location;
    title->setText(location + "   ·   " + row.value("detail").toString());
    title->setToolTip(title->text());
    loading = true;
    controls();
    w->project.request({{"op", "compareExternal"}, {"id", row.value("id")}, {"review", row.value("token")}},
                       this, [this, number](const QJsonObject &value) {
                           if (number != ticket)
                               return;
                           loading = false;
                           if (value.contains("error") || value["id"] != row.value("id") ||
                               value["token"] != row.value("token")) {
                               diff->clear();
                               problemText = value["error"].toString(
                                   "The outside file changed. Refresh and compare it again.");
                               controls();
                               return;
                           }
                           compare(value);
                       });
}
void OutsideDialog::compare(const QJsonObject &value) {
    pair = value;
    choice = Features::call(
        {{"feature", "history"}, {"op", "externalChoice"}, {"row", row}, {"file", value["file"]}});
    title->setText(choice["title"].toString());
    title->setToolTip(title->text());
    const auto file = value["file"].toObject();
    const auto original = file.value("path").toString();
    const auto path = value["path"].toString();
    if (row.value("renamed").toBool()) {
        rename->setText("Rename file");
        rename->setToolTip(original + " → " + path);
        rename->setChecked(!w->project.reviewer());
    }
    if (value["asset"].toBool() || !file.value("blob").toString().isEmpty()) {
        const auto bytes = VersionPictures::verified(value["preview"].toString(), value["hash"].toString());
        diff->assets(w->project.asset(file.value("blob").toString()), bytes, original,
                     value["deleted"].toBool() ? QString() : path, "Live", "External");
    } else {
        diff->compare(value["live"].toString(), value["externalText"].toString(), file,
                      !value["deleted"].toBool() && !file.isEmpty(), "Live", "External");
    }
    controls();
}
bool OutsideDialog::pending() const {
    const auto list = w->project.outsideSaves();
    return std::any_of(list.cbegin(), list.cend(),
                       [&](const auto item) { return item.toObject().value("token") == row.value("token"); });
}
bool OutsideDialog::changed() const {
    const auto file = pair.value("file").toObject();
    if (file.isEmpty()) {
        for (const auto &item : w->project.files())
            if (item.path == row.value("path").toString())
                return true;
        return false;
    }
    const auto f = w->project.file(file.value("id").toString());
    return !f || f->path != file.value("path").toString() ||
           (f->source() ? f->approved != pair.value("live").toString()
                        : f->hash != file.value("blob").toString());
}
QJsonObject OutsideDialog::actions(const QString &decision) const {
    const auto &p = w->project;
    const bool current = !sending && !loading && branch == p.draft() && p.saved() && p.canAct() &&
                         !p.exporting() && pending() && diff->ready() && !diff->planning() &&
                         !pair.isEmpty() && pair.value("token") == row.value("token") &&
                         pair.value("id") == row.value("id");
    QJsonObject fields{{"feature", "history"},
                       {"op", "outside"},
                       {"row", row},
                       {"file", pair.value("file")},
                       {"current", current},
                       {"reviewer", p.reviewer()},
                       {"moved", !pair.isEmpty() && changed()},
                       {"resaved", !pending()},
                       {"partial", diff->selectable()},
                       {"choosing", selecting},
                       {"tooLarge", diff->result().value("tooLarge")},
                       {"selected", !diff->edits().isEmpty()},
                       {"rename", rename->isChecked()}};
    if (!decision.isEmpty()) {
        fields["decision"] = decision;
        if (decision == "apply" || decision == "suggest") {
            if (selecting)
                fields["edits"] = diff->edits();
            else
                fields["save"] = diff->result().value("save");
        }
        fields["version"] = pair.value("version");
    }
    return Features::call(fields);
}

void OutsideDialog::controls() {
    auto &project = w->project;
    const bool ready =
        branch == project.draft() && project.saved() && project.canAct() && !project.exporting() && !sending;
    const bool partial = diff->selectable();
    const auto allowed = actions();
    const bool deleted = row.value("deleted").toBool();
    files->setEnabled(!sending);
    later->setEnabled(!sending);
    reload->setVisible(!problemText.isEmpty() || (!row.isEmpty() && !allowed["notice"].toString().isEmpty()));
    reload->setEnabled(ready && !loading);
    const bool alreadyDeleted = choice.value("alreadyDeleted").toBool();
    chooseChanges->setVisible(partial);
    chooseChanges->setEnabled(!sending);
    chooseChanges->setText(allowed["chooseTitle"].toString());
    count->setVisible(selecting);
    if (selecting)
        count->setText(QString("%1 of %2 selected")
                           .arg(diff->edits().size())
                           .arg(diff->result()["changes"].toArray().size()));
    keep->setVisible(!selecting && diff->ready());
    keep->setEnabled(allowed.value("keep").toBool());
    keep->setText(allowed["keepTitle"].toString());
    keep->setToolTip(choice.value("keepMessage").toString());
    suggest->setVisible(allowed["showSuggestion"].toBool());
    suggest->setToolTip(allowed["suggestHelp"].toString());
    suggest->setEnabled(allowed.value("suggest").toBool());
    suggest->setText(allowed.value("suggestTitle").toString());
    adopt->setVisible(diff->ready() &&
                      ((partial && !project.reviewer()) || allowed.value("showFile").toBool()));
    adopt->setToolTip(partial ? allowed["applyHelp"].toString() : choice["adoptMessage"].toString());
    adopt->setEnabled(allowed.value(partial ? "apply" : "file").toBool());
    rename->setVisible(allowed.value("rename").toBool());
    rename->setEnabled(!sending);
    adopt->setText(partial ? allowed.value("applyTitle").toString()
                           : choice.value("adopt").toString("Apply") + "…");
    diff->setEnabled(!sending);
    auto text = problemText;
    if (text.isEmpty() && !sending && !row.isEmpty()) {
        if (!allowed.value("notice").toString().isEmpty())
            text = allowed.value("notice").toString();
        else if (!ready)
            text = "Wait for the current save to finish.";
        else if (project.reviewer() && deleted && !alreadyDeleted)
            text = "Only an editor can delete a file from this branch.";
        else
            text = choice.value("notice").toString();
    }
    notice->setText(text);
    notice->setVisible(!text.isEmpty());
}
void OutsideDialog::resolve(QString decision) {
    controls();
    if (confirming)
        return;
    const auto policy = actions(decision);
    const auto command = policy.value("command").toObject();
    if (command.isEmpty())
        return;
    const bool keeping = decision == "keep";
    if (decision == "file" || (keeping && policy["confirmKeep"].toBool())) {
        const auto title = choice.value(keeping ? "keep" : "adopt").toString();
        const bool deleting = !keeping && row.value("deleted").toBool();
        const auto name = choice.value("name").toString();
        QMessageBox confirm(deleting ? QMessageBox::Warning : QMessageBox::Question, title + " · " + name,
                            choice.value(keeping ? "keepMessage" : "adoptMessage").toString(),
                            QMessageBox::Cancel, this);
        confirm.setTextFormat(Qt::PlainText);
        auto ok = confirm.addButton(deleting ? QString("Delete File") : title,
                                    deleting ? QMessageBox::DestructiveRole : QMessageBox::AcceptRole);
        ok->setObjectName(keeping ? "confirmKeep" : "confirmFile");
        confirm.setDefaultButton(QMessageBox::Cancel);
        confirming = true;
        confirm.exec();
        confirming = false;
        updateFiles(false);
        if (confirm.clickedButton() != ok)
            return;
        // A save, a permission change or a new selection can arrive while
        // the native confirmation runs its own event loop.
        if (command != actions(decision).value("command").toObject()) {
            controls();
            return;
        }
    }
    sending = true;
    problemText.clear();
    controls();
    w->project.request(command, this, [this, decision](const QJsonObject &reply) {
        sending = false;
        if (reply.contains("error")) {
            problemText = reply["error"].toString();
            updateFiles(false);
            controls();
            return;
        }
        emit resolved(decision);
        w->git->refresh();
        auto warning = reply["warning"].toString();
        if (!warning.isEmpty()) {
            w->feedback(warning);
            accept();
            return;
        }
        if (w->project.outsideSaves().isEmpty()) {
            accept();
            return;
        }
        refresh();
    });
}
