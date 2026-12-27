#include "branches.h"
#include "gitpanel.h"
#include "review.h"
#include "roster.h"
#include "ui.h"
#include "window.h"
#include <QDialogButtonBox>
#include <QHeaderView>
#include <QInputDialog>
#include <QMenuBar>
#include <QPushButton>
#include <QShortcut>

using namespace CosetUi;

Branches::Branches(Window *window) : QObject(window), w(window) {
    indicator = new QToolButton;
    indicator->setObjectName("liveBranch");
    indicator->setAutoRaise(true);
    indicator->setIcon(symbol("branch"));
    indicator->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
    indicator->setPopupMode(QToolButton::InstantPopup);
    indicator->setFixedHeight(30);
    indicator->setMinimumWidth(65);
    indicator->setSizePolicy(QSizePolicy::Preferred, QSizePolicy::Fixed);
    menu = new QMenu(indicator);
    indicator->setMenu(menu);
    w->branchTools->addWidget(indicator);
    auto *branches = w->findChild<QMenu *>("projectMenu");
    if (!branches->isEmpty())
        branches->addSeparator();
    branches->addAction("Show Branches…", QKeySequence("Ctrl+Shift+B"), this, &Branches::manage);
    branches->addAction("New Branch…", this, &Branches::create);
    connect(menu, &QMenu::aboutToShow, this, &Branches::populate);
    auto update = [this] {
        auto title = name(w->project.draft());
        indicator->setAccessibleName("Live branch, " + title);
        indicator->setToolTip("Switch or merge branches · " + title);
        indicator->setText(indicator->fontMetrics().elidedText(title, Qt::ElideMiddle, 132));
        indicator->setEnabled(w->project.ready() && !requesting);
    };
    connect(&w->project, &Project::stateChanged, this, update);
    update();
    connect(this, &Branches::failure, w, &Window::feedback);
}
QString Branches::name(QString id) const {
    const auto list = w->project.live().value("branches").toArray();
    if (list != cachedBranches) {
        cachedBranches = list;
        titles = Features::call({{"feature", "branchUI"}, {"op", "titles"}, {"branches", list}})
                     .value("titles")
                     .toObject();
    }
    return titles.value(id).toString(id.isEmpty() ? "main" : id.left(6));
}
QJsonObject Branches::actions(QJsonObject fields) const {
    const auto &project = w->project;
    const auto state = project.serviceStatus();
    fields["feature"] = "branchUI";
    fields["working"] = requesting || w->git->busy() || !project.ready() || project.exporting();
    fields["pending"] = state.value("switchPending").toBool();
    fields["blocked"] = w->git->blocked() || !project.saved() || !project.outsideSaves().isEmpty() ||
                        !state.value("reviews").toArray().isEmpty();
    fields["reviewer"] = project.reviewer();
    fields["current"] = project.draft();
    return Features::call(fields);
}
bool Branches::ready() const {
    return actions().value("enabled").toBool();
}
void Branches::populate() {
    menu->clear();
    const auto list = w->project.live().value("branches").toArray();
    const auto origin = w->project.draft();
    for (auto v : list) {
        auto id = v.toObject().value("id").toString();
        QString title = name(id);
        const auto people = w->people->names(id);
        if (!people.isEmpty())
            title += "   ·   " + people.join(", ");
        auto *action = menu->addAction(title.replace("&", "&&"), this, [this, id, origin] {
            if (origin == w->project.draft() && id != origin)
                change("switchBranch", id);
        });
        action->setCheckable(true);
        action->setChecked(id == origin);
        action->setEnabled(id == origin || ready());
    }
    menu->addSeparator();
    menu->addAction("New Branch…", this, &Branches::create)->setEnabled(actions().value("create").toBool());
    if (list.size() > 1 && !w->project.reviewer()) {
        auto sub = menu->addMenu("Merge into " + name(origin) + "…");
        sub->setEnabled(ready());
        for (auto v : list) {
            auto id = v.toObject().value("id").toString();
            if (id == origin)
                continue;
            sub->addAction(name(id), this, [this, id, origin] {
                if (w->project.draft() == origin)
                    review(id, origin);
            });
        }
    }
    menu->addAction("Manage Branches…", this, &Branches::manage);
    if (w->project.serviceStatus().value("switchPending").toBool())
        menu->addAction("Finish Switch", this, [this] { change("retryBranch"); });
    if (!w->project.outsideSaves().isEmpty())
        menu->addAction("Review External Changes…", w, &Window::reviewExternal)
            ->setEnabled(w->project.canAct() && w->project.saved() && !w->project.exporting());
}
void Branches::create() {
    if (!ready() || w->project.reviewer()) {
        emit failure("Finish saving or reviewing changes before creating a branch.");
        return;
    }
    bool ok = false;
    const auto origin = w->project.draft();
    QString label = "New live branch from " + name(origin);
    auto branch = QInputDialog::getText(w, "New Branch", label, QLineEdit::Normal, {}, &ok).trimmed();
    if (ok && !branch.isEmpty() && origin == w->project.draft())
        change("createBranch", branch);
}
void Branches::change(QString op, QString value) {
    auto &project = w->project;
    if (op == "switchBranch" && value == project.draft())
        return;
    const auto req = actions({{"op", op}, {"value", value}}).value("command").toObject();
    if (req.isEmpty()) {
        emit failure("Wait for local saves and review outside changes first.");
        return;
    }
    if (!w->discussions->save()) {
        emit failure("Save your discussion drafts before switching.");
        return;
    }
    requesting = true;
    project.request(req, this, [this](const QJsonObject &r) {
        requesting = false;
        indicator->setEnabled(w->project.ready());
        if (r.contains("error")) {
            emit failure(r["error"].toString());
            return;
        }
        w->feedback("On " + name(w->project.draft()));
        w->git->refresh();
    });
}
void Branches::review(QString from, QString to) {
    if (!actions({{"op", "merge"}, {"from", from}, {"to", to}}).value("enabled").toBool()) {
        emit failure("Finish saving and reviewing changes before merging.");
        return;
    }
    auto *dialog = new MergeDialog(w, from, to);
    dialog->setAttribute(Qt::WA_DeleteOnClose);
    dialog->open();
    dialog->refresh();
}
void Branches::manage() {
    if (!w->project.ready())
        return;
    QDialog d(w);
    d.setWindowTitle("Live Branches");
    d.resize(680, 390);
    auto *layout = new QVBoxLayout(&d);
    layout->setSpacing(10);
    auto *list = tree("Live branches");
    list->setObjectName("branches");
    list->setRootIsDecorated(false);
    list->setHeaderLabels({"Branch", "Based on", "Git branch", "Online"});
    list->setHeaderHidden(false);
    auto live = w->project.live();
    auto names = live.value("gitNames").toObject();
    const auto origin = w->project.draft();
    for (auto v : live.value("branches").toArray()) {
        const auto b = v.toObject();
        const auto id = b["id"].toString();
        auto title = name(id);
        auto *row = new QTreeWidgetItem(
            list, QStringList{title, id.isEmpty() ? QString() : name(b["parent"].toString()),
                              names.value(id).toString(), w->people->names(id).join(", ")});
        row->setData(0, Qt::UserRole, id);
        if (!b["author"].toString().isEmpty())
            row->setToolTip(0, "Created by @" + b["author"].toString());
        if (id == origin) {
            row->setIcon(0, themed("emblem-default", QStyle::SP_DialogApplyButton));
            list->setCurrentItem(row);
        }
    }
    layout->addWidget(list, 1);
    auto note = label("");
    note->setWordWrap(true);
    layout->addWidget(note);
    auto buttons = new QDialogButtonBox(QDialogButtonBox::Close);
    auto *add = buttons->addButton("New…", QDialogButtonBox::ActionRole);
    auto *retry = buttons->addButton("Finish Switch", QDialogButtonBox::ActionRole);
    auto *merge = buttons->addButton("Review Merge…", QDialogButtonBox::ActionRole);
    auto *use = buttons->addButton("Switch", QDialogButtonBox::AcceptRole);
    layout->addWidget(buttons);
    auto current = [=] {
        return list->currentItem() ? list->currentItem()->data(0, Qt::UserRole).toString() : QString();
    };
    auto update = [&] {
        const bool different = current() != origin;
        const auto state = w->project.serviceStatus();
        use->setEnabled(ready() && different);
        merge->setEnabled(ready() && different && !w->project.reviewer());
        add->setEnabled(actions().value("create").toBool());
        retry->setVisible(state.value("switchPending").toBool());
        if (!w->project.warning().isEmpty())
            note->setText(w->project.warning());
        else if (!w->project.outsideSaves().isEmpty())
            note->setText("Review outside changes before switching.");
        else
            note->setText("Current branch   " + name(origin));
    };
    connect(&w->project, &Project::stateChanged, &d, update);
    connect(w->git, &GitPanel::updated, &d, update);
    connect(list, &QTreeWidget::itemSelectionChanged, &d, update);
    connect(list, &QTreeWidget::itemActivated, &d, [&] {
        if (use->isEnabled())
            d.accept();
    });
    connect(buttons, &QDialogButtonBox::rejected, &d, &QDialog::reject);
    connect(use, &QPushButton::clicked, &d, &QDialog::accept);
    connect(merge, &QPushButton::clicked, &d, [&] { d.done(3); });
    connect(retry, &QPushButton::clicked, &d, [&] { d.done(4); });
    connect(add, &QPushButton::clicked, &d, [&] { d.done(2); });
    update();
    auto response = d.exec();
    if (w->project.draft() != origin)
        return;
    if (response == 1)
        change("switchBranch", current());
    else if (response == 2)
        create();
    else if (response == 3)
        review(current(), origin);
    else if (response == 4)
        change("retryBranch");
}
