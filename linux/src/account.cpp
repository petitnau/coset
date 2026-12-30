#include "account.h"
#include "ui.h"
#include <QApplication>
#include <QCheckBox>
#include <QClipboard>
#include <QComboBox>
#include <QDateTime>
#include <QDialogButtonBox>
#include <QFileDialog>
#include <QFontDatabase>
#include <QHeaderView>
#include <QLineEdit>
#include <QMessageBox>
#include <QMimeData>
#include <QPushButton>
#include <QSysInfo>

using namespace CosetUi;

AccountSheet::AccountSheet(Library *l, QWidget *owner) : QDialog(owner), library(l), panel(nullptr) {
    setObjectName("accountSheet");
    setWindowTitle("Coset Account");
    setAttribute(Qt::WA_DeleteOnClose);
    setWindowModality(Qt::WindowModal);
    setMinimumWidth(476);
    setMaximumWidth(590);
    auto layout = new QVBoxLayout(this);
    layout->setContentsMargins(22, 20, 22, 18);
    layout->setSpacing(12);
    issue = label("");
    issue->setWordWrap(true);
    issue->hide();
    issue->setObjectName("accountIssue");
    layout->addWidget(issue);
    buttons = new QDialogButtonBox;
    layout->addWidget(buttons);
    dashboard();
}
void AccountSheet::reject() {
    if (busy)
        return;
    ++version;
    library->directory("cancel", {}, this, {});
    QDialog::reject();
}
void AccountSheet::page(QString heading, QString next, std::function<void()> action, bool back) {
    ++version;
    issue->hide();
    if (panel) {
        for (auto *f : panel->findChildren<QLineEdit *>())
            f->clear();
        layout()->removeWidget(panel);
        panel->hide();
        panel->deleteLater();
    }
    panel = new QWidget;
    body = stack(panel);
    body->setSpacing(10);
    auto *title = label(heading, true);
    auto font = title->font();
    font.setPointSizeF(font.pointSizeF() + 3);
    title->setFont(font);
    body->addWidget(title);
    static_cast<QVBoxLayout *>(layout())->insertWidget(0, panel, 1);
    buttons->clear();
    auto *cancel = buttons->addButton(back ? "Back" : "Close", QDialogButtonBox::RejectRole);
    connect(cancel, &QPushButton::clicked, this, [this, back] {
        if (back) {
            library->directory("cancel", {}, this, {});
            dashboard();
        } else
            reject();
    });
    if (!next.isEmpty()) {
        auto *submit = buttons->addButton(next, QDialogButtonBox::AcceptRole);
        submit->setDefault(true);
        submit->setObjectName("accountNext");
        connect(submit, &QPushButton::clicked, this, [callback = std::move(action)] {
            auto action = callback;
            if (action)
                action();
        });
    } else
        cancel->setDefault(true);
    QTimer::singleShot(0, this, [this] { adjustSize(); });
}
void AccountSheet::detail(QString text) {
    auto *line = label(text);
    line->setWordWrap(true);
    body->addWidget(line);
}
QLineEdit *AccountSheet::field(QString name, QString id, bool secret) {
    auto *entry = new QLineEdit;
    entry->setAccessibleName(name);
    entry->setObjectName(id);
    auto *key = label(name);
    key->setBuddy(entry);
    body->addWidget(key);
    body->addWidget(entry);
    if (secret) {
        entry->setEchoMode(QLineEdit::Password);
        entry->setInputMethodHints(Qt::ImhHiddenText | Qt::ImhSensitiveData | Qt::ImhNoPredictiveText);
    }
    return entry;
}
QPushButton *AccountSheet::button(QString text, QString id, std::function<void()> action) {
    auto *btn = new QPushButton(text);
    btn->setObjectName(id);
    btn->setAutoDefault(false);
    body->addWidget(btn, 0, Qt::AlignLeft);
    connect(btn, &QPushButton::clicked, this, [action = std::move(action)] {
        auto callback = action;
        callback();
    });
    return btn;
}
void AccountSheet::problem(QString text) {
    issue->setText(text);
    issue->setVisible(!text.isEmpty());
    adjustSize();
}
void AccountSheet::send(QString op, QJsonObject fields, Library::Reply reply) {
    if (busy)
        return;
    busy = true;
    panel->setEnabled(false);
    buttons->setEnabled(false);
    setCursor(Qt::BusyCursor);
    issue->hide();
    int page = version;
    library->directory(op, fields, this, [this, reply = std::move(reply), page, op](const QJsonObject &r) {
        busy = false;
        panel->setEnabled(true);
        buttons->setEnabled(true);
        unsetCursor();
        if (version != page)
            return;
        if (r.contains("error")) {
            if (op == "installDevice" || op == "activate" || op == "restore")
                library->start();
            problem(r["error"].toString());
            return;
        }
        reply(r);
    });
}
void AccountSheet::finish(QJsonObject user, bool verify) {
    library->updateAccount(user);
    if (verify)
        library->checkedRecovery();
    dashboard();
}
void AccountSheet::dashboard() {
    const auto account = library->identity();
    const auto ui =
        Features::call({{"feature", "accountUI"}, {"account", account}, {"removed", library->lost()}});
    const auto stage = ui.value("stage").toString();
    auto options = [this](QList<QPushButton *> rows) {
        auto group = settingsGroup();
        auto choices = new QVBoxLayout(group);
        choices->setContentsMargins(2, 2, 2, 2);
        choices->setSpacing(0);
        for (auto row : rows) {
            body->removeWidget(row);
            if (choices->count()) {
                auto line = new QFrame;
                line->setFixedHeight(1);
                line->setStyleSheet("background:palette(midlight);");
                choices->addWidget(line);
            }
            row->setProperty("optionRow", true);
            row->setMinimumHeight(40);
            row->setFlat(true);
            choices->addWidget(row);
        }
        body->addWidget(group);
    };
    if (!library->active()) {
        page("Coset Account", "", {}, false);
        if (!library->warning().isEmpty())
            detail(library->warning());
        if (!account["notice"].toString().isEmpty())
            detail(account["notice"].toString());
        if (stage == "activating")
            detail("Finish activation for @" + account["pendingName"].toString() + ".");
        QList<QPushButton *> entry;
        if (stage == "activating")
            entry << button(ui["activation"].toString(), "activate", [this] { activate(); });
        else {
            entry << button("Sign In…", "signIn", [this] { password("login"); });
            entry << button("Create Account…", "createAccount", [this] { password("create"); });
        }
        if (ui["restore"].toBool())
            entry << button("Use a Recovery File…", "restore", [this] { challenge("restoreCheck"); });
        options(entry);
        auto reload = button("Reload", "reloadAccount", [this] {
            send("local", {}, [this](QJsonObject result) { finish(result, false); });
        });
        reload->setIcon(symbol("refresh"));
        return;
    }
    page("@" + library->username(), "", {}, false);
    if (stage == "pending") {
        detail(ui["pendingDetail"].toString());
        button(ui["checkSetup"].toString(), "checkSetup",
               [this] { send("checkEnrollment", {}, [this](QJsonObject r) { finish(r, true); }); });
        button(ui["finishSetup"].toString(), "resumeDevice", [this] { challenge("resumeDevice"); });
        return;
    }
    const bool usesPassword = account["passwordAccount"].toBool();
    if (usesPassword && stage == "removed") {
        detail("This computer was signed out. Local files and unsent edits stay here.");
        button("Sign In Again…", "signIn", [this] { password("login"); });
        button("Forget This Sign-In", "signOut", [this] { signOut(); });
        return;
    }
    if (stage == "removed") {
        detail(ui["removedDetail"].toString());
        button(ui["restoreTitle"].toString(), "restore", [this] { challenge("restoreCheck"); });
        return;
    }
    const auto publicID = account["publicID"].toString();
    if (!publicID.isEmpty()) {
        auto copy = buttons->addButton(ui["copyID"].toString(), QDialogButtonBox::ActionRole);
        copy->setObjectName("copyPublicID");
        copy->setToolTip(ui["publicIDHelp"].toString());
        connect(copy, &QPushButton::clicked, this, [publicID] { QApplication::clipboard()->setText(publicID); });
    }
    if (usesPassword) {
        if (!account["notice"].toString().isEmpty())
            detail(account["notice"].toString());
        QList<QPushButton *> actions;
        actions << button("Manage Computers…", "devices",
                          [this] { send("devices", {}, [this](const QJsonObject &r) { devices(r); }); });
        if (account["remembered"].toBool())
            actions << button("Change Password…", "changePassword", [this] { password("change"); });
        else if (account["notice"].toString().isEmpty())
            detail("Signed in until you quit Coset. Use a remembered computer or your recovery code to "
                   "change your password.");
        actions << button("Sign Out…", "signOut", [this] { signOut(); });
        options(actions);
        return;
    }
    button("Sign In with a Password…", "signIn", [this] { password("login"); });
    body->addWidget(label("Recovery", true));
    detail(library->verified() ? "File and code checked."
                               : "Keep your recovery file and code in separate safe places.");
    QList<QPushButton *> recovery;
    if (stage == "legacy")
        recovery << button(ui["create"].toString(), "createRecovery", [this] { create(false); });
    recovery << button(ui["verify"].toString(), "verify", [this] { challenge("verify"); });
    recovery << button("Check Paper Sync…", "checkPapers", [this] { checkPapers(); });
    options(recovery);
    body->addSpacing(4);
    body->addWidget(label("Computers", true));
    if (stage == "legacy" && !library->supportsDevices()) {
        detail("Connect to Coset to check device access.");
    } else if (stage == "legacy") {
        detail("Set up individual computer access so you can remove a lost device. The first setup needs "
               "approval from the Coset operator.");
        options({button("Set Up Devices…", "protect", [this] { create(true); })});
    } else {
        detail("Use your recovery file and code to add a computer.");
        options({button("Manage Computers…", "devices",
                        [this] { send("devices", {}, [this](const QJsonObject &r) { devices(r); }); })});
    }
}
void AccountSheet::checkPapers() {
    page("Paper Sync", "Check Again", [this] { checkPapers(); });
    const auto report = library->recoveryStatus();
    auto status = label(report["title"].toString(report["error"].toString()), true);
    status->setObjectName("paperStatus");
    status->setWordWrap(true);
    body->addWidget(status);
    if (report["warning"].toBool()) {
        auto rows = tree("Shared papers");
        rows->setObjectName("paperConcerns");
        rows->setMaximumHeight(220);
        rows->setRootIsDecorated(false);
        for (auto item : report["concerns"].toArray())
            new QTreeWidgetItem(rows, {item.toString()});
        for (auto item : report["closed"].toArray())
            new QTreeWidgetItem(rows, {item.toString() + " — folder closed"});
        rows->header()->setStretchLastSection(false);
        rows->header()->setSectionResizeMode(0, QHeaderView::ResizeToContents);
        body->addWidget(rows);
        detail("Open closed folders and check Save and Sync before switching computers.");
    }
    detail("The recovery file restores account access. Back up local projects, unsent edits, drafts and "
           "private copies separately.");
}
void AccountSheet::activate() {
    page("Activate Account", "Activate", [this] {
        const auto name = panel->findChild<QLineEdit *>("username")->text().trimmed();
        auto *key = panel->findChild<QLineEdit *>("activationKey");
        send("activate", {{"name", name}, {"key", key->text()}},
             [this](QJsonObject user) { finish(user, false); });
        key->clear();
    });
    auto *user = field("Username", "username");
    user->setMaxLength(25);
    user->setText(library->identity().value("pendingName").toString());
    auto *key = field("Activation key", "activationKey", true);
    if (library->identity().value("registering").toBool())
        key->setPlaceholderText("Leave blank to retry the saved key");
    user->setFocus();
}
void AccountSheet::create(bool protect) {
    const auto health = library->recoveryStatus();
    if (protect && health["warning"].toBool()) {
        QMessageBox confirm(QMessageBox::Warning, "Set Up Devices", health["title"].toString(),
                            QMessageBox::Cancel, this);
        confirm.setInformativeText("Device setup ends access through older apps. Keep a separate copy of "
                                   "edits that haven't synced.");
        auto review = confirm.addButton("Check Papers", QMessageBox::ActionRole);
        auto proceed = confirm.addButton("Continue Setup", QMessageBox::AcceptRole);
        confirm.setDefaultButton(review);
        confirm.exec();
        if (confirm.clickedButton() == review)
            checkPapers();
        if (confirm.clickedButton() != proceed)
            return;
    }
    const QString name = library->username() + ".corec";
    QString path = QFileDialog::getSaveFileName(this, "Create Recovery File", QDir::homePath() + "/" + name,
                                                "Coset recovery files (*.corec)", nullptr,
                                                QFileDialog::DontConfirmOverwrite);
    if (path.isEmpty())
        return;
    if (!path.endsWith(".corec", Qt::CaseInsensitive))
        path += ".corec";
    send("createRecovery",
         {{"path", path}, {"protect", protect}, {"folders", QJsonArray::fromStringList(library->roots())}},
         [this, protect, path](const QJsonObject &result) {
             page("Save Your Recovery Code", "Check File and Code",
                  [this, protect, path, hash = result["hash"].toString()] {
                      challenge(protect ? "prepareDevice" : "verify", path, hash);
                  });
             detail("Store this code separately from " + QFileInfo(path).fileName() +
                    ". You need both to restore @" + library->username() + ".");
             if (protect)
                 detail("This file becomes active only after device setup is confirmed.");
             auto *code = label(result["code"].toString(), true);
             code->setObjectName("recoveryCode");
             code->setWordWrap(true);
             code->setTextInteractionFlags(Qt::TextSelectableByMouse | Qt::TextSelectableByKeyboard);
             code->setFont(QFontDatabase::systemFont(QFontDatabase::FixedFont));
             body->addWidget(code);
         });
}
void AccountSheet::challenge(QString op, QString path, QString hash, QJsonObject target) {
    bool restore = op == "restoreCheck", prepare = op == "prepareDevice", remove = op == "removeDevice";
    if (path.isEmpty())
        path = QFileDialog::getOpenFileName(this, "Choose Recovery File", QDir::homePath(),
                                            "Coset recovery files (*.corec);;All files (*)");
    if (path.isEmpty())
        return;
    page(remove                            ? "Remove Computer"
         : restore                         ? "Restore Account"
         : prepare || op == "resumeDevice" ? "Set Up This Computer"
                                           : "Check Recovery File",
         remove ? "Remove Access" : "Continue", [this, op, path, hash, target] {
             auto *entry = panel->findChild<QLineEdit *>("recoveryEntry");
             auto *name = panel->findChild<QLineEdit *>("computer");
             const auto code = entry->text();
             entry->clear();
             send(op,
                  {{"path", path},
                   {"code", code},
                   {"hash", hash},
                   {"target", target.value("id")},
                   {"computer", name ? name->text().trimmed() : QString()}},
                  [this, op, path, code](const QJsonObject &r) {
                      if (op == "verify") {
                          library->checkedRecovery();
                          dashboard();
                          return;
                      }
                      if (op == "removeDevice") {
                          devices(r);
                          return;
                      }
                      confirm(r, op, path, op == "restoreCheck" && !r.contains("nonce") ? code : QString());
                  });
         });
    if (remove)
        detail("Remove access for " + target.value("name").toString() +
               "? Local files and unsent edits on that computer remain there.");
    if (prepare)
        detail("Once setup finishes, older apps and previous recovery files will lose access. Save any "
               "unsent work on other computers first.");
    detail(QFileInfo(path).fileName());
    auto *code = field("Recovery code", "recoveryEntry", true);
    if (restore || prepare) {
        auto *computer = field("Computer name", "computer");
        computer->setMaxLength(48);
        computer->setText(QSysInfo::machineHostName().section('.', 0, 0).left(48));
    }
    code->setFocus();
}
void AccountSheet::confirm(QJsonObject plan, QString op, QString path, QString code) {
    const auto who = plan.value("name").toString();
    const auto nonce = plan.value("nonce").toString();
    if (nonce.isEmpty() && op == "restoreCheck") {
        page("Restore @" + who + "?", "Restore Account", [this, who, path, code] {
            send("restore", {{"confirm", who}, {"code", code}, {"path", path}},
                 [this](const QJsonObject &user) { finish(user, true); });
        });
        detail("Use this account on this computer. Choose where to open each paper in Projects.");
        return;
    }
    if (nonce.isEmpty()) {
        problem("Check the recovery file again.");
        return;
    }
    const bool setup = !plan.value("setup").toString().isEmpty();
    page("Confirm @" + who, setup ? "Finish Setup" : "Add Computer", [this, nonce] {
        auto *target = panel->findChild<QComboBox *>("target");
        send("installDevice",
             {{"nonce", nonce}, {"target", target ? target->currentData().toString() : QString()}},
             [this](const QJsonObject &user) { finish(user, true); });
    });
    detail("Computer name   " + plan.value("computer").toString());
    if (setup) {
        detail("Ask the Coset operator to approve this setup code for @" + who +
               ". Keep your recovery file and recovery code private.");
        auto *view = new QLineEdit(plan.value("setup").toString());
        view->setObjectName("setupCode");
        view->setReadOnly(true);
        body->addWidget(view);
        detail("Older apps and previous recovery files will lose access. Restore your other computers with "
               "the new file and code.");
    } else {
        auto *target = new QComboBox;
        target->setObjectName("target");
        target->addItem("Keep all computers", QString());
        for (auto v : plan.value("devices").toArray()) {
            const auto row = v.toObject();
            target->addItem("Remove " + row["name"].toString() + " · " + row["id"].toString().left(8),
                            row["id"].toString());
        }
        target->setCurrentIndex(qMax(0, target->findData(plan.value("target").toString())));
        target->setEnabled(!plan.value("resuming").toBool());
        body->addWidget(target);
        auto *effect = label("");
        effect->setWordWrap(true);
        body->addWidget(effect);
        auto show = [=] {
            effect->setText(
                target->currentIndex() == 0
                    ? "Open shared papers in new folders on this computer."
                    : "The selected computer will lose access. Its files and unsent edits stay there.");
        };
        connect(target, &QComboBox::currentIndexChanged, this, show);
        show();
    }
}
void AccountSheet::devices(const QJsonObject &result) {
    page("Computers", "Refresh",
         [this] { send("devices", {}, [this](const QJsonObject &r) { devices(r); }); });
    const auto list = result.value("devices").toArray();
    const auto pending = result.value("pendingRemoval").toObject();
    const auto account = library->identity();
    if (!pending.isEmpty()) {
        detail("Removal unconfirmed for " + pending.value("name").toString() + ".");
        button("Try Again…", "retryRemoval", [this, pending] { challenge("removeDevice", {}, {}, pending); });
    }
    auto *table = tree("Computers");
    table->setHeaderLabels({"Computer", "Platform", "Last seen"});
    table->setHeaderHidden(false);
    table->setRootIsDecorated(false);
    table->header()->setSectionResizeMode(0, QHeaderView::Stretch);
    table->header()->setSectionResizeMode(1, QHeaderView::ResizeToContents);
    table->header()->setStretchLastSection(false);
    table->header()->setSectionResizeMode(2, QHeaderView::ResizeToContents);
    table->setMinimumHeight(174);
    body->addWidget(table);
    const auto own = library->identity().value("device").toString();
    for (auto entry : list) {
        const auto item = entry.toObject();
        auto name = item["name"].toString() + (item["id"] == own ? " (this computer)" : "");
        const auto seen = QDateTime::fromSecsSinceEpoch(item["seen"].toInteger()).toLocalTime();
        auto *row = new QTreeWidgetItem(table, QStringList{name, item["platform"].toString(),
                                                           QLocale().toString(seen, QLocale::ShortFormat)});
        row->setData(0, Qt::UserRole, item);
        row->setToolTip(0, item["id"].toString().left(10));
    }
    const bool usesPassword = account["passwordAccount"].toBool();
    if (usesPassword && !account["remembered"].toBool())
        return;
    auto *remove =
        button(usesPassword ? "Sign Out…" : "Remove Access…", "removeDevice", [this, table, usesPassword] {
            if (auto item = table->currentItem()) {
                auto target = item->data(0, Qt::UserRole).toJsonObject();
                if (usesPassword)
                    signOut(target["id"].toString(), target["name"].toString());
                else
                    challenge("removeDevice", {}, {}, target);
            }
        });
    remove->setEnabled(false);
    connect(table, &QTreeWidget::currentItemChanged, this, [=](QTreeWidgetItem *i) {
        const auto id = i ? i->data(0, Qt::UserRole).toJsonObject().value("id").toString() : QString();
        const auto view = Features::call({{"feature", "accountUI"},
                                          {"account", account},
                                          {"selected", id},
                                          {"removing", pending.value("id")}});
        remove->setEnabled(pending.isEmpty() && view.value("canRemove").toBool());
    });
    if (usesPassword)
        return;
    button("Add a Computer…", "addDevice", [this, account] {
        const auto ui = Features::call({{"feature", "accountUI"}, {"account", account}});
        QMessageBox::information(this, "Add a Computer", ui.value("addDetail").toString());
    });
}

void AccountSheet::password(const QString &action) {
    const auto ui = Features::call({{"feature", "accountUI"}, {"passwordAction", action}});
    const bool login = action == "login", change = action == "change";
    if (!change && library->active() && !library->lost() && library->sharedPapersOpen()) {
        problem("Close your shared papers before switching accounts.");
        return;
    }
    page(ui["title"].toString(), login ? "Sign In" : "Continue", [this, action, change] {
        auto value = [this](const QString &id) {
            auto *edit = panel->findChild<QLineEdit *>(id);
            return edit ? edit->text() : QString();
        };
        auto *remember = panel->findChild<QCheckBox *>("remember");
        const QJsonObject fields{{"action", action},
                                 {"name", change ? library->username() : value("username")},
                                 {"password", value("password")},
                                 {"confirm", value("confirmPassword")},
                                 {"key", value("activationKey")},
                                 {"code", value("recoveryCode")},
                                 {"computer", value("computer")},
                                 {"remember", remember && remember->isChecked()}};
        send("password", fields, [this](QJsonObject result) {
            if (result.contains("nonce"))
                keepCode(result);
            else
                finish(result, false);
        });
    });
    if (ui.value("replace").toBool())
        detail("Your other computers will be signed out and you’ll get a new recovery code.");
    if (login && library->active() && !library->identity().value("passwordAccount").toBool())
        detail("Your original account stays on this computer.");
    QLineEdit *user = nullptr;
    if (!change) {
        user = field("Username", "username");
        user->setMaxLength(25);
        if (library->identity().value("passwordAccount").toBool())
            user->setText(library->username());
    }
    if (action == "create")
        field("Activation key", "activationKey", true)->setMaxLength(128);
    if (action == "reset")
        field("Recovery code", "recoveryCode", true)->setPlaceholderText("32 characters");
    auto *secret = field(ui.value("replace").toBool() ? "New password" : "Password", "password", true);
    secret->setPlaceholderText(ui.value("passwordPrompt").toString());
    if (!login) {
        field("Confirm password", "confirmPassword", true);
    } else {
        button("Forgot password?", "forgotPassword", [this] { password("reset"); })->setFlat(true);
        if (library->active() && !library->identity().value("passwordAccount").toBool())
            button("Create Account…", "createAccount", [this] { password("create"); })->setFlat(true);
    }
    if (!change) {
        auto *computer = field("Computer name", "computer");
        computer->setMaxLength(48);
        computer->setText(QSysInfo::machineHostName().left(48));
        auto *remember = new QCheckBox("Remember me");
        remember->setObjectName("remember");
        remember->setChecked(library->warning().isEmpty());
        body->addWidget(remember);
    }
    if (user && user->text().isEmpty())
        user->setFocus();
    else
        secret->setFocus();
}

void AccountSheet::keepCode(QJsonObject plan) {
    const auto nonce = plan["nonce"].toString();
    page("Save your recovery code", plan["title"].toString(), [this, nonce] {
        auto *saved = panel->findChild<QCheckBox *>("savedCode");
        if (!saved || !saved->isChecked()) {
            problem("Save the recovery code before continuing.");
            return;
        }
        send("confirmPassword", {{"nonce", nonce}, {"saved", true}},
             [this](QJsonObject user) { finish(user, false); });
    });
    detail("Keep this code in your password manager. It lets you reset your password if you lose access to "
           "every signed-in computer.");
    auto *code = new QLineEdit(plan["code"].toString());
    code->setObjectName("newRecoveryCode");
    code->setReadOnly(true);
    code->setEchoMode(QLineEdit::Password);
    code->setFont(QFontDatabase::systemFont(QFontDatabase::FixedFont));
    code->setInputMethodHints(Qt::ImhHiddenText | Qt::ImhSensitiveData | Qt::ImhNoPredictiveText);
    body->addWidget(code);
    auto *actions = new QHBoxLayout;
    auto *reveal = new QPushButton("Reveal");
    auto *copy = new QPushButton("Copy Code");
    for (auto *item : {reveal, copy}) {
        item->setAutoDefault(false);
        actions->addWidget(item);
    }
    actions->addStretch();
    body->addLayout(actions);
    connect(reveal, &QPushButton::clicked, code, [code, reveal] {
        bool hidden = code->echoMode() == QLineEdit::Password;
        code->setEchoMode(hidden ? QLineEdit::Normal : QLineEdit::Password);
        reveal->setText(hidden ? "Hide" : "Reveal");
    });
    connect(copy, &QPushButton::clicked, code, [copy, code] {
        auto *clipboard = QApplication::clipboard();
        auto *data = new QMimeData;
        data->setData("x-kde-passwordManagerHint", "secret");
        data->setText(code->text());
        clipboard->setMimeData(data);
        copy->setText("Copied");
        auto clear = [clipboard, own = QPointer<QMimeData>(data)] {
            if (own && clipboard->mimeData() == own.data())
                clipboard->clear();
        };
        QTimer::singleShot(60000, code, clear);
        QObject::connect(code, &QObject::destroyed, clipboard, clear);
    });
    auto *saved = new QCheckBox("I’ve saved my recovery code");
    saved->setObjectName("savedCode");
    body->addWidget(saved);
    auto *submit = buttons->findChild<QPushButton *>("accountNext");
    submit->setEnabled(false);
    connect(saved, &QCheckBox::toggled, submit, &QPushButton::setEnabled);
}

void AccountSheet::signOut(QString target, QString name) {
    const bool here = target.isEmpty();
    if (here && library->sharedPapersOpen()) {
        problem("Close your shared papers before signing out.");
        return;
    }
    QMessageBox confirm(QMessageBox::Question, "Sign Out",
                        here ? "Sign out on this computer?" : "Sign out " + name + "?", QMessageBox::Cancel,
                        this);
    confirm.setTextFormat(Qt::PlainText);
    confirm.setInformativeText(
        "Sync will stop on that computer. Its local files and unsent edits will stay there.");
    auto *yes = confirm.addButton("Sign Out", QMessageBox::DestructiveRole);
    confirm.setDefaultButton(QMessageBox::Cancel);
    confirm.exec();
    if (confirm.clickedButton() != yes)
        return;
    if (here)
        send("signOut", {}, [this](QJsonObject result) { finish(result, false); });
    else
        send("signOutComputer", {{"target", target}}, [this](const QJsonObject &r) { devices(r); });
}
