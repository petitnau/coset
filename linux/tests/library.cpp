#include "appearance.h"
// Real Projects and Account widgets, real folder services. The in-memory
// vault, relay, activation keys and home are isolated for this test alone.
#include "account.h"
#include "desktop.h"
#include "library.h"
#include "review.h"
#include "roster.h"
#include "vim.h"
#include "window.h"
#include <QApplication>
#include <QCheckBox>
#include <QComboBox>
#include <QDialogButtonBox>
#include <QDirIterator>
#include <QFile>
#include <QJsonDocument>
#include <QLabel>
#include <QLineEdit>
#include <QListWidget>
#include <QMenu>
#include <QMessageBox>
#include <QPointer>
#include <QProcess>
#include <QPushButton>
#include <QSignalSpy>
#include <QTabBar>
#include <QTemporaryDir>
#include <QTest>
#include <QToolButton>
#include <QTreeWidget>
#ifdef Q_OS_WIN
#include "fixtures.h"
using TestDirectory = WindowsTest::Directory;
#else
#include <sys/stat.h>
using TestDirectory = QTemporaryDir;
#endif

// A second application, with a different home, editor and folder service.
// The attach packet travels through a pipe and never through argv or a log.
class Reviewer : public QObject {
    Q_OBJECT
private slots:
    void work() {
        QFile input;
        QVERIFY(input.open(stdin, QIODevice::ReadOnly));
        const auto packet = QJsonDocument::fromJson(input.readLine()).object();
        QVERIFY(packet.value("op") == "attach");
        TestDirectory workspace;
        QVERIFY(workspace.isValid());
        Window window(workspace.path());
        window.show();
        auto &p = window.project;
        QTRY_VERIFY(p.saved());
        bool connected = false;
        p.request(packet, &window, [&](const QJsonObject &r) { connected = !r.contains("error"); });
        QTRY_VERIFY_WITH_TIMEOUT(
            connected && p.access().value("synced").toBool() && !window.activeId().isEmpty(), 12000);
        const auto id = window.activeId();
        auto initial = window.editor->source();
        QVERIFY(initial.startsWith("% paused\n"));
        const auto path = workspace.filePath(p.file(id)->path);
        auto savedSource = [&path] {
            QFile file(path);
            return file.open(QIODevice::ReadOnly) ? file.readAll() : QByteArray{};
        };
        QTRY_COMPARE(savedSource(), initial.toUtf8());
        auto target = initial.indexOf("\\begin{document}");
        QVERIFY(target > 0);
        window.editor->selectRaw(target, target + 6);
        QTRY_VERIFY_WITH_TIMEOUT(window.people->names(p.draft()).contains("hilbert"), 12000);
        QTRY_VERIFY_WITH_TIMEOUT(!p.file(id)->threads.isEmpty(), 15000);
        const auto thread = p.file(id)->threads.first().toObject();
        QVERIFY(thread["mentioned"].toBool());
        auto key = thread["id"].toString();
        window.discussions->reveal(key, true);
        auto reply = window.editor->findChild<QPlainTextEdit *>("replyComposer");
        QVERIFY(reply);
        reply->insertPlainText("@hilbert Looks good.");
        QTest::keyClick(reply, Qt::Key_Return);
        QTRY_COMPARE(p.thread(key)["replies"].toArray().size(), 1);
        p.setSuggesting(true);
        window.editor->selectRaw(0, 0);
        window.editor->insertPlainText("% pending\n");
        QCOMPARE(p.file(id)->approved, initial);
        QCOMPARE(savedSource(), initial.toUtf8());
        // Wait for the first writer to be looking at the pending wording.
        QTRY_COMPARE_WITH_TIMEOUT(p.thread(key)["replies"].toArray().size(), 2, 15000);
        window.editor->selectRaw(2, 9);
        window.editor->insertPlainText("reviewed");
        QCOMPARE(p.file(id)->text, "% reviewed\n" + initial);
        QCOMPARE(p.file(id)->approved, initial);
        QTRY_VERIFY_WITH_TIMEOUT(p.file(id)->approved.startsWith("% reviewed\n"), 15000);
        QCOMPARE(p.file(id)->approved, "% reviewed\n" + initial);
        QTRY_VERIFY(p.saved());
        QTRY_COMPARE(savedSource(), ("% reviewed\n" + initial).toUtf8());
        window.close();
    }
};

class AccountCheck : public QObject {
    Q_OBJECT
    TestDirectory home;
    QProcess relay, peer;
    QString bin, db;
    static void stopFixture(QProcess &process) {
        if (process.state() == QProcess::NotRunning)
            return;
#ifndef Q_OS_WIN
        process.terminate();
        if (process.waitForFinished(2500))
            return;
#endif
        // QProcess::terminate posts WM_CLOSE on Windows. The relay has no windows.
        process.kill();
        process.waitForFinished(3000);
    }
    QString issue() {
        QProcess tool;
        tool.start(bin, {"issue-activation", "--store", db});
        if (!tool.waitForFinished(6000) || tool.exitCode())
            return {};
        return QString::fromUtf8(tool.readAllStandardOutput()).trimmed();
    }
    QJsonObject other(QString op, QJsonObject fields = {}) {
        fields["feature"] = "account";
        fields["op"] = op;
        peer.write(QJsonDocument(fields).toJson(QJsonDocument::Compact) + '\n');
#ifdef Q_OS_WIN
        constexpr int timeout = WindowsTest::launchTimeout;
#else
        constexpr int timeout = 7000;
#endif
        while (!peer.canReadLine())
            if (!peer.waitForReadyRead(timeout))
                return {{"error", peer.state() == QProcess::NotRunning
                                      ? QString("Peer exited with code %1").arg(peer.exitCode())
                                      : QString("No peer reply")}};
        return QJsonDocument::fromJson(peer.readLine()).object();
    }
    template <class T> T *surface(QString object) {
        for (auto window : qApp->topLevelWidgets())
            if (window->objectName() == object && window->isVisible())
                return qobject_cast<T *>(window);
        return nullptr;
    }
    void capture(QWidget *view, QString name) {
        auto path = qEnvironmentVariable("COSET_SCREEN_DIR");
        if (path.isEmpty())
            return;
        QTest::qWait(60);
        QVERIFY(view->grab().save(path + "/" + name + ".png"));
    }
private slots:
    void initTestCase() {
        QVERIFY(home.isValid());
        qputenv("HOME", home.path().toUtf8());
#ifdef Q_OS_WIN
        QVERIFY(WindowsTest::useHome(home.filePath("local-data")));
        QVERIFY2(WindowsTest::loopbackOnly(), "Use the QA builds of the Windows service and feature library");
#else
        qputenv("COSET_HOME", home.filePath("local-data").toUtf8());
#endif
        qputenv("XDG_CONFIG_HOME", home.filePath("settings").toUtf8());
        bin = Desktop::service();
        db = home.filePath("relay.sqlite");
        relay.start(bin, {"relay", "--port", "0", "--store", db});
        QVERIFY(relay.waitForReadyRead(6000));
        auto port = relay.readLine().trimmed().split(':').last().split('/').first();
        QVERIFY(port.toInt() > 1024);
        qputenv("COSET_TEST_PORT", port);
        auto env = QProcessEnvironment::systemEnvironment();
        env.insert("COSET_HOME", home.filePath("other-data"));
        peer.setProcessEnvironment(env);
        peer.start(Desktop::executable("coset-bridge"), QStringList{});
        QVERIFY(peer.waitForStarted());
        auto user = other("activate", {{"name", "noether"}, {"key", issue()}});
        QVERIFY2(user.value("active").toBool(), qPrintable(user.value("error").toString()));
    }
    void settingsBeforeOpeningPaper() {
        Library library;
        library.showProjects();
        QTRY_VERIFY(!library.loading());
        auto projects = surface<Projects>("projects");
        QVERIFY(projects);
        auto welcome = projects->findChild<QWidget *>("welcome");
        auto create = projects->findChild<QPushButton *>("newProject");
        QVERIFY(welcome && welcome->isVisible() && create && create->isVisible());
        QVERIFY(welcome->isAncestorOf(create));
        capture(projects, "EmptyProjects");
        bool entered = false;
        QTimer::singleShot(40, projects, [&] {
            auto dialog = qobject_cast<QDialog *>(QApplication::activeModalWidget());
            if (!dialog)
                return;
            if (auto name = dialog->findChild<QLineEdit *>("projectName")) {
                entered = true;
                name->setText("Algebra");
                auto templates = dialog->findChild<QComboBox *>("projectTemplate");
                auto destinations = dialog->findChild<QComboBox *>("projectDestination");
                entered = templates && destinations && templates->count() == 2 &&
                          templates->findData("blank") >= 0 && destinations->count() == 1;
                capture(dialog, "NewProject");
            }
            dialog->reject();
        });
        create->click();
        QVERIFY(entered);
        auto categories = projects->findChild<QListWidget *>("projectSections");
        QVERIFY(categories);
        categories->setCurrentRow(3);
        QTRY_VERIFY(!welcome->isVisible() && !welcome->isAncestorOf(create) && create->isVisible());
        categories->setCurrentRow(0);
        QTRY_VERIFY(welcome->isAncestorOf(create) && create->isVisible());
        auto settings = projects->findChild<QToolButton *>("projectPreferences");
        QVERIFY(settings);
        auto initial = VimInput::configure();
        const auto path = initial.value("personal").toString();
        QVERIFY(path.startsWith(home.path() + "/") && !QFileInfo::exists(path));
        auto restore = qScopeGuard([&] {
            VimInput::configure({{"enabled", initial.value("enabled")}, {"file", path}, {"remove", true}});
        });
        bool opened = false, edited = false, checked = false, account = false;
        QTimer::singleShot(40, projects, [&] {
            auto panel = surface<QDialog>("editorSettings");
            if (!panel)
                return;
            auto vim = panel->findChild<QPushButton *>("openVimSettings");
            if (vim) {
                QTimer::singleShot(40, panel, [&] {
                    auto options = surface<QDialog>("vimSettings");
                    if (!options)
                        return;
                    auto enable = options->findChild<QCheckBox *>("enableVim");
                    auto personal = options->findChild<QPushButton *>("editPersonalVimrc");
                    if (enable && personal) {
                        opened = true;
                        enable->setChecked(true);
                        QTimer::singleShot(40, options, [&] {
                            auto edit = qobject_cast<QDialog *>(QApplication::activeModalWidget());
                            if (!edit)
                                return;
                            auto body = edit->findChild<QPlainTextEdit *>("vimrc");
                            auto buttons = edit->findChild<QDialogButtonBox *>();
                            if (!body || !buttons) {
                                edit->reject();
                                return;
                            }
                            body->setPlainText("set relativenumber\ninoremap jk <Esc>\n");
                            edited = true;
                            buttons->button(QDialogButtonBox::Save)->click();
                        });
                        personal->click();
                        auto list = options->findChild<QTreeWidget *>("vimFiles");
                        checked = list && list->topLevelItemCount() == 1 &&
                                  list->topLevelItem(0)->checkState(0) == Qt::Checked;
                        capture(options, "VimSettings");
                    }
                    options->reject();
                });
                vim->click();
            }
            if (auto openAccount = panel->findChild<QPushButton *>("openAccountSettings")) {
                openAccount->click();
                if (auto sheet = surface<AccountSheet>("accountSheet")) {
                    account = sheet->parentWidget() == panel && sheet->isEnabled();
                    sheet->reject();
                }
            }
            panel->accept();
        });
        settings->click();
        QVERIFY(opened && edited && checked && account);
        QTRY_VERIFY(!surface<AccountSheet>("accountSheet"));
        QFile config(path);
        QVERIFY(config.open(QIODevice::ReadOnly));
        QCOMPARE(config.readAll(), "set relativenumber\ninoremap jk <Esc>\n");
        TestDirectory a, b;
        QVERIFY(a.isValid() && b.isValid());
        Window left(a.path()), right(b.path());
        QVERIFY(left.vim->active() && right.vim->active());
        VimInput::configure({{"enabled", false}});
        QVERIFY(!left.vim->active() && !right.vim->active());
        projects->close();
    }

    void passwordSignIn() {
        Library library;
        library.showProjects();
        QTRY_VERIFY(!library.loading());
        auto projects = surface<Projects>("projects");
        QVERIFY(projects);
        library.showAccount(projects);
        auto sheet = surface<AccountSheet>("accountSheet");
        QVERIFY(sheet);
        auto choice = sheet->findChild<QPushButton *>("createAccount");
        QVERIFY(choice);
        choice->click();
        auto entry = [sheet](const QString &id) { return sheet->findChild<QLineEdit *>(id); };
        QTRY_VERIFY(entry("username") && entry("password") && entry("confirmPassword") && entry("computer") &&
                    entry("activationKey"));
        entry("computer")->setText("Writing computer");
        capture(sheet, "Account-create");
        QCOMPARE(entry("password")->placeholderText(), "At least 12 characters");
        const QString pass = "ink fog rain";
        entry("username")->setText("galois");
        entry("activationKey")->setText("wrong key");
        QVERIFY(entry("password")->echoMode() == QLineEdit::Password);
        entry("password")->setText(pass);
        entry("confirmPassword")->setText(pass);
        QTest::keyClick(entry("confirmPassword"), Qt::Key_Return);
        QTRY_VERIFY(sheet->findChild<QLabel *>("accountIssue")->isVisible());
        QVERIFY(!entry("newRecoveryCode"));
        entry("activationKey")->setText(issue());
        QTest::keyClick(entry("confirmPassword"), Qt::Key_Return);
        QTRY_VERIFY_WITH_TIMEOUT(entry("newRecoveryCode") && entry("newRecoveryCode")->isVisible(), 30000);
        QCOMPARE(entry("newRecoveryCode")->echoMode(), QLineEdit::Password);
        QVERIFY(entry("newRecoveryCode")->text().size() == 39);
        auto saved = sheet->findChild<QCheckBox *>("savedCode");
        auto submit = sheet->findChild<QPushButton *>("accountNext");
        QVERIFY(saved && submit && !submit->isEnabled());
        saved->setChecked(true);
        submit->click();
        QTRY_VERIFY_WITH_TIMEOUT(library.available(), 30000);
        QVERIFY(library.identity().value("passwordAccount").toBool());
        QVERIFY(library.identity().value("remembered").toBool());
        QCOMPARE(library.username(), "galois");
        QVERIFY(!library.identity().contains("password") && !library.identity().contains("code"));
        capture(sheet, "Account-password");
        const auto first = library.identity().value("device");
        auto result = Features::call({{"feature", "account"}, {"op", "signOut"}});
        QVERIFY2(!result.contains("error"), qPrintable(result.value("error").toString()));
        library.updateAccount(result);
        sheet->reject();
        QTRY_VERIFY(!surface<AccountSheet>("accountSheet"));
        Features::call({{"feature", "account"}, {"op", "deny"}, {"deny", true}});
        library.start();
        QTRY_VERIFY(!library.loading() && !library.warning().isEmpty());
        library.showAccount(projects);
        sheet = surface<AccountSheet>("accountSheet");
        QVERIFY(sheet && sheet->findChild<QPushButton *>("signIn"));
        sheet->findChild<QPushButton *>("signIn")->click();
        auto *user = sheet->findChild<QLineEdit *>("username");
        auto *secret = sheet->findChild<QLineEdit *>("password");
        auto *remember = sheet->findChild<QCheckBox *>("remember");
        auto *computer = sheet->findChild<QLineEdit *>("computer");
        QVERIFY(user && secret && remember && computer && !remember->isChecked());
        QVERIFY(secret->placeholderText().isEmpty());
        computer->setText("Visiting computer");
        capture(sheet, "Account-login");
        user->setText("@GALOIS");
        secret->setText(pass);
        QTest::keyClick(secret, Qt::Key_Return);
        QTRY_VERIFY_WITH_TIMEOUT(library.available(), 30000);
        QVERIFY(library.identity().value("device") != first);
        QVERIFY(!library.identity().value("remembered").toBool());
        QCOMPARE(library.username(), "galois");
        QVERIFY(!Features::call({{"feature", "account"}, {"op", "signOut"}}).contains("error"));
        Features::call({{"feature", "account"}, {"op", "deny"}, {"deny", false}});
        Features::call({{"feature", "account"}, {"op", "reset"}});
        sheet->reject();
        projects->close();
    }

    void lifecycle() {
        // An activation already staged by an older client can still finish
        // without converting that account or discarding a recovery file.
        const auto priorKey = issue();
        const auto pending = Features::call(
            {{"feature", "account"}, {"op", "stageLegacy"}, {"name", "hilbert"}, {"key", priorKey}});
        QVERIFY(pending.value("registering").toBool());
        Library library;
        library.showProjects();
        QTRY_VERIFY(!library.loading());
        auto projects = surface<Projects>("projects");
        QVERIFY(projects);
        auto button = projects->findChild<QPushButton *>("account");
        QVERIFY(button);
        button->click();
        auto sheet = surface<AccountSheet>("accountSheet");
        QVERIFY(sheet);
        auto activate = sheet->findChild<QPushButton *>("activate");
        QVERIFY(activate);
        capture(sheet, "AccountStart");
        activate->click();
        auto *user = sheet->findChild<QLineEdit *>("username"),
             *key = sheet->findChild<QLineEdit *>("activationKey");
        QVERIFY(user && key);
        capture(sheet, "Activate");
        user->setText("hilbert");
        QVERIFY(key->echoMode() == QLineEdit::Password);
        key->setText(priorKey);
        QTest::keyClick(key, Qt::Key_Return);
        QTRY_VERIFY_WITH_TIMEOUT(library.active() || !sheet->findChild<QLabel *>("accountIssue")->isHidden(),
                                 9000);
        QVERIFY2(library.active(), qPrintable(sheet->findChild<QLabel *>("accountIssue")->text()));
        QTRY_VERIFY2(library.available(), qPrintable(library.warning()));
        QCOMPARE(library.username(), "hilbert");
        capture(sheet, "Account");
        sheet->reject();
        QTRY_VERIFY(!surface<AccountSheet>("accountSheet"));
        // A recovery file must never be written into private state or
        // inside a project moved on the same volume, even through an alias.
        const auto initialPath = home.filePath("Previous"), moved = home.filePath("Moved");
        const auto prior = Features::call(
            {{"feature", "catalog"}, {"op", "new"}, {"path", initialPath}, {"name", "Previous"}});
        QVERIFY2(!prior.contains("error"), qPrintable(prior.value("error").toString()));
        const auto opened = Features::call({{"feature", "catalog"}, {"op", "open"}, {"path", initialPath}});
        QVERIFY2(!opened.value("items").toArray().isEmpty(), qPrintable(opened.value("error").toString()));
        QVERIFY(QDir().rename(initialPath, moved));
#ifdef Q_OS_WIN
        // Default Windows volumes resolve this case variant to the same folder.
        // Creating a directory symlink would require elevation or developer mode.
        const auto shortcut = home.filePath("MOVED");
        QVERIFY(QFileInfo(shortcut).isDir());
#else
        const auto shortcut = home.filePath("Alias");
        QVERIFY(QFile::link(moved, shortcut));
#endif
        QVERIFY(QDir().mkpath(home.filePath("local-data")));
        for (const auto &folder : {moved, shortcut, home.filePath("local-data")}) {
            const auto path = folder + "/hilbert.corec";
            auto invalid = Features::call({{"feature", "account"}, {"op", "createRecovery"}, {"path", path}});
            QVERIFY2(invalid.contains("error"), qPrintable(folder));
            QVERIFY(!QFileInfo::exists(path));
        }
        const auto cleared =
            Features::call({{"feature", "catalog"}, {"op", "forget"}, {"path", initialPath}});
        QVERIFY(!cleared.contains("error"));
        const auto local = home.filePath("Algebra");
        auto made =
            Features::call({{"feature", "catalog"}, {"op", "new"}, {"path", local}, {"name", "Groups"}});
        QVERIFY(!made.contains("error"));
        library.open(local);
        QTRY_VERIFY(library.find(local));
        auto w = library.find(local);
        auto cleanup = qScopeGuard([&] {
            for (auto view : QApplication::topLevelWidgets())
                if (auto doc = qobject_cast<Window *>(view))
                    doc->close();
        });
        QTRY_VERIFY(w->project.saved());
        QVERIFY(!w->activeId().isEmpty());
        auto original = w->editor->source();
        bool done = false;
        QString error;
        auto finish = [&](const QJsonObject &r) {
            done = true;
            error = r["error"].toString();
        };
        // Reviewing a local project doesn't publish it. Even the first commit
        // made while the dialog is open must be disclosed before it can leave.
        library.promptShare(w);
        auto *dialog = surface<QDialog>("shareDialog");
        QVERIFY(dialog);
        auto *publish = dialog->findChild<QPushButton *>("shareProject");
        auto *shareName = dialog->findChild<QLineEdit *>("shareName");
        auto *notice = dialog->findChild<QLabel *>("shareNotice");
        auto *issue = dialog->findChild<QLabel *>("shareIssue");
        QVERIFY(publish && shareName && notice && issue);
        QTRY_VERIFY_WITH_TIMEOUT(publish->isEnabled(), 12000);
        QCOMPARE(notice->text(), "Project history will be shared, including deleted files.");
        shareName->setText("  ");
        QVERIFY(!publish->isEnabled());
        shareName->setText("Groups");
        auto git = [&](QStringList args) {
#ifdef Q_OS_WIN
            const auto program = WindowsTest::git();
#else
            const auto program = QStringLiteral("/usr/bin/git");
#endif
            const QStringList options{"-C", local,
                                      "-c", "user.name=Hilbert",
                                      "-c", "user.email=h@example.invalid",
                                      "-c", "commit.gpgSign=false",
                                      "-c", "core.hooksPath=/dev/null"};
            return QProcess::execute(program, options + args) == 0;
        };
        QVERIFY(git({"init", "-b", "trunk"}));
        QVERIFY(git({"add", "main.tex"}));
        QVERIFY(git({"commit", "-m", "Opening"}));
        QVERIFY(git({"branch", "private-notes"}));
        publish->click();
        QTRY_VERIFY_WITH_TIMEOUT(issue->isVisible() && publish->isEnabled(), 15000);
        QVERIFY2(issue->text().contains("history changed"), qPrintable(issue->text()));
        QCOMPARE(w->project.access().value("mode").toString(), "local");
        QVERIFY(notice->isVisible());
        QCOMPARE(notice->text(), "Git history will be shared, including deleted files.");
        QVERIFY(!dialog->findChild<QPlainTextEdit *>());
        dialog->reject();
        QTRY_VERIFY(!surface<QDialog>("shareDialog"));
        QCOMPARE(w->project.access().value("mode").toString(), "local");

        library.promptShare(w);
        dialog = surface<QDialog>("shareDialog");
        QVERIFY(dialog);
        publish = dialog->findChild<QPushButton *>("shareProject");
        shareName = dialog->findChild<QLineEdit *>("shareName");
        QVERIFY(publish && shareName);
        QTRY_VERIFY_WITH_TIMEOUT(publish->isEnabled(), 12000);
        capture(dialog, "ShareProjectGit");
        shareName->setText("Groups");
        QSignalSpy accepted(dialog, &QDialog::accepted);
        QSignalSpy submitted(publish, &QPushButton::clicked);
        QTest::keyClick(shareName, Qt::Key_Return);
        QTRY_VERIFY_WITH_TIMEOUT(!surface<QDialog>("shareDialog"), 20000);
        QCOMPARE(accepted.count(), 1);
        QCOMPARE(submitted.count(), 1);
        QTRY_COMPARE(w->project.access().value("mode").toString(), "project");
        const auto gitState = [&] { return w->project.serviceStatus().value("sharedGit").toObject(); };
        QTRY_VERIFY_WITH_TIMEOUT(gitState()["enabled"].toBool() && !gitState()["tag"].toString().isEmpty(),
                                 20000);
        const auto room = w->project.access().value("room").toString();
        QTRY_VERIFY(!library.project(room).isEmpty());
        QTRY_VERIFY(!library.location(room).isEmpty());
        QTRY_VERIFY_WITH_TIMEOUT(w->project.access().value("synced").toBool(), 12000);
        QTRY_COMPARE(library.recoveryStatus().value("checked").toInt(), 1);
        QTRY_VERIFY(!library.recoveryStatus().value("warning").toBool());

        // A private draft is encrypted for this account, folder, room and branch.
        // Closing and reopening from Projects must restore it with the same anchor.
        const QByteArray unsent("Private draft 57: not for the other writer");
        w->editor->selectRaw(0, 7);
        w->discussions->compose();
        auto composer = w->findChild<QPlainTextEdit *>("commentComposer");
        QVERIFY(composer);
        composer->setPlainText(QString::fromUtf8(unsent));
        QTest::keyClick(composer, Qt::Key_Escape);
        QVERIFY(w->discussions->save());
        const QDir storage(w->project.storage());
        const auto files = storage.entryList({"reviews-*.sealed"}, QDir::Files);
        QCOMPARE(files.size(), 1);
        QFile notebook(storage.filePath(files.first()));
        QVERIFY(notebook.open(QIODevice::ReadOnly));
        const auto blob = notebook.readAll();
        notebook.close();
        QVERIFY(!blob.isEmpty() && !blob.contains(unsent));
#ifdef Q_OS_WIN
        QVERIFY(WindowsTest::privateFile(notebook.fileName()));
#else
        QVERIFY(!(notebook.permissions() & (QFile::ReadGroup | QFile::ReadOther)));
#endif
        QDirIterator entries(storage.path(), QDir::Files | QDir::Hidden | QDir::NoSymLinks,
                             QDirIterator::Subdirectories);
        while (entries.hasNext()) {
            QFile f(entries.next());
            if (f.open(QIODevice::ReadOnly))
                QVERIFY(!f.readAll().contains(unsent));
        }
        QVERIFY(w->project.file(w->activeId())->threads.isEmpty());
        const auto accountInfo = library.identity();
        QJsonObject request{{"op", "open"},
                            {"feature", "privateReviews"},
                            {"user", library.username()},
                            {"room", room},
                            {"folder", storage.dirName()},
                            {"branch", w->project.draft()},
                            {"identity", accountInfo.value("checkID").toString().section('.', -1)},
                            {"blob", QString::fromLatin1(blob.toBase64())}};
        auto check = Features::call(request);
        QVERIFY(check.value("content").toObject().contains("drafts"));
        for (auto field : {"branch", "room", "folder", "blob", "identity", "user"}) {
            auto different = request;
            different[field] = "changed";
            QVERIFY(!Features::call(different).contains("content"));
        }
        const auto denied = Features::call({{"feature", "account"}, {"op", "deny"}, {"deny", true}});
        QVERIFY(!denied.contains("error"));
        QVERIFY(!Features::call(request).contains("content"));
        Features::call({{"feature", "account"}, {"op", "deny"}, {"deny", false}});
        QVERIFY(Features::call({{"feature", "account"}, {"op", "local"}}).value("active").toBool());
        QVERIFY(w->close());
        QTRY_VERIFY(!library.find(local));
        library.open(local);
        QTRY_VERIFY(library.find(local));
        w = library.find(local);
        QTRY_VERIFY_WITH_TIMEOUT(w->project.saved() && w->project.access().value("synced").toBool(), 12000);
        w->showPanel("review");
        auto threads = w->findChild<QListWidget *>("threadList");
        w->findChild<QTabBar *>("discussionTabs")->setCurrentIndex(2);
        QTRY_VERIFY(threads->item(0)->text().contains("Private draft"));
        w->discussions->reveal(threads->item(0)->data(Qt::UserRole).toString(), true);
        auto restored = w->findChild<QPlainTextEdit *>("commentComposer");
        QVERIFY(restored);
        QCOMPARE(restored->toPlainText().toUtf8(), unsent);
        restored->parentWidget()->findChild<QPushButton *>("discard")->click();
        QTRY_VERIFY(threads->item(0)->text().contains("No drafts"));
        QTRY_VERIFY(!w->findChild<QPlainTextEdit *>("commentComposer"));
        w->findChild<QTabBar *>("discussionTabs")->setCurrentIndex(0);
        // Corruption or a second window changing the stored bytes can never
        // cause us to overwrite an existing notebook.
        ReviewNotebook parallel;
        QJsonObject data;
        QString errorMessage;
        QVERIFY(parallel.select(w->project, data, errorMessage, [] {}));
        QVERIFY(parallel.persistent() && errorMessage.isEmpty());
        QVERIFY(notebook.open(QIODevice::ReadOnly));
        const auto intact = notebook.readAll();
        notebook.close();
        QVERIFY(notebook.open(QIODevice::WriteOnly));
        QCOMPARE(notebook.write("broken"), 6);
        notebook.close();
        QVERIFY(!parallel.write(data));
        ReviewNotebook damaged;
        QVERIFY(damaged.select(w->project, data, errorMessage, [] {}));
        QVERIFY(!damaged.persistent() && !errorMessage.isEmpty());
        QVERIFY(damaged.write({{"drafts", QJsonObject{}}}));
        QVERIFY(notebook.open(QIODevice::ReadOnly));
        QCOMPARE(notebook.readAll(), QByteArray("broken"));
        notebook.close();
        QVERIFY(notebook.open(QIODevice::WriteOnly));
        QCOMPARE(notebook.write(intact), intact.size());
        notebook.close();
        auto pause = w->findChild<QAction *>("pauseSync");
        QVERIFY(pause);
        pause->trigger();
        QTRY_VERIFY(w->project.access().value("paused").toBool());
        w->editor->selectRaw(0, 0);
        w->editor->insertPlainText("% paused\n");
        QTRY_VERIFY(w->project.saved());
        QTRY_VERIFY(!library.recoveryStatus().value("concerns").toArray().isEmpty());
        library.showAccount(w);
        auto health = surface<AccountSheet>("accountSheet");
        QTRY_VERIFY(health && health->findChild<QPushButton *>("checkPapers"));
        health->findChild<QPushButton *>("checkPapers")->click();
        auto concerns = health->findChild<QTreeWidget *>("paperConcerns");
        QVERIFY(concerns);
        QVERIFY(concerns->topLevelItemCount() > 0);
        health->reject();
        QTRY_VERIFY(!surface<AccountSheet>("accountSheet"));
        auto copy = w->findChild<QAction *>("savePrivateCopy");
        QVERIFY(copy);
        QTRY_VERIFY(copy->isEnabled());
        QSignalSpy localCopy(&w->project, &Project::privateCopySaved);
        copy->trigger();
        QTRY_VERIFY(localCopy.count() == 1);
        auto path = localCopy.first().first().toString();
        QVERIFY(!path.startsWith(local + "/"));
        QFile savedFile(path + "/main.tex");
        QVERIFY(savedFile.open(QIODevice::ReadOnly));
        QCOMPARE(QString::fromUtf8(savedFile.readAll()), "% paused\n" + original);
        auto message = w->findChild<QMessageBox *>("savedPrivateCopy");
        QVERIFY(message);
        message->accept();
        QVERIFY(w->project.access().value("paused").toBool());
        pause->trigger();
        QTRY_VERIFY_WITH_TIMEOUT(!w->project.access().value("paused").toBool() &&
                                     w->project.access().value("synced").toBool(),
                                 15000);
        QTRY_VERIFY(!library.recoveryStatus().value("warning").toBool());
        library.showPeople(w, room);
        auto people = surface<QDialog>("people");
        QVERIFY(people);
        auto members = people->findChild<QTreeWidget *>("members");
        QTRY_VERIFY(members->topLevelItemCount() > 0);
        // First upload may complete while only People is open.
        auto inviteName = people->findChild<QLineEdit *>("inviteName");
        QTRY_VERIFY_WITH_TIMEOUT(inviteName->isVisible() && inviteName->isEnabled(), 12000);
        inviteName->setText("noether");
        QTRY_VERIFY(people->findChild<QPushButton *>("invite")->isEnabled());
        const auto verified = other("local")["publicID"].toString();
        QVERIFY(verified.startsWith("@noether#") && verified.size() == 73);
        inviteName->setText(verified.chopped(1));
        QVERIFY(!people->findChild<QPushButton *>("invite")->isEnabled());
        inviteName->setText(verified);
        QCOMPARE(inviteName->text(), verified);
        QVERIFY(people->findChild<QPushButton *>("invite")->isEnabled());
        people->findChild<QComboBox *>("inviteRole")->setCurrentIndex(0);
        QTimer::singleShot(40, people, [] {
            if (auto box = qobject_cast<QMessageBox *>(QApplication::activeModalWidget()))
                for (auto b : box->buttons())
                    if (box->buttonRole(b) == QMessageBox::AcceptRole)
                        b->click();
        });
        people->findChild<QPushButton *>("invite")->click();
        QTRY_COMPARE(members->topLevelItemCount(), 2);
        auto accept = other("accept", {{"room", room}});
        QVERIFY2(!accept.contains("error"), qPrintable(accept.value("error").toString()));
        people->close();

        // Both editors get authenticated cursor identities, mentions and
        // the same suggestion. Only acceptance changes the saved paper.
        auto packet = other("access", {{"room", room}}).value("packet").toObject();
        QVERIFY(packet.value("username") == "noether");
        QProcess coauthor;
        coauthor.setProcessEnvironment(peer.processEnvironment());
        coauthor.setProcessChannelMode(QProcess::ForwardedChannels);
        coauthor.start(QCoreApplication::applicationFilePath(), QStringList{"--coauthor"});
        QVERIFY(coauthor.waitForStarted());
        auto stop = qScopeGuard([&] { stopFixture(coauthor); });
        coauthor.write(QJsonDocument(packet).toJson(QJsonDocument::Compact) + '\n');
        coauthor.closeWriteChannel();
        QTRY_VERIFY_WITH_TIMEOUT(w->people->names(w->project.draft()).contains("noether"), 13000);
        // Adding a button to an already visible Qt layout schedules its
        // first show for a later event, after the peer enters the roster.
        QPointer<QToolButton> avatar;
        QTRY_VERIFY((avatar = w->findChild<QToolButton *>("peer")) && avatar->isVisible());
        QVERIFY(avatar->toolTip().contains("noether"));
        QTRY_VERIFY_WITH_TIMEOUT(avatar && (avatar->click(), w->editor->textCursor().selectedText() == "\\begin"),
                                 6000);
        w->discussions->compose();
        auto comment = w->findChild<QPlainTextEdit *>("commentComposer");
        QVERIFY(comment);
        auto mention = comment->parentWidget()->findChild<QToolButton *>("mention");
        QVERIFY(mention);
        mention->click();
        auto choices = mention->findChild<QMenu *>("coauthorChoices");
        QVERIFY(choices);
        QTRY_VERIFY(!choices->actions().isEmpty() && choices->actions().front()->text() == "@noether");
        QCOMPARE(choices->actions().size(), 1);
        choices->actions().front()->trigger();
        choices->close();
        QCOMPARE(comment->toPlainText(), "@noether ");
        comment->insertPlainText("Can you take a look?");
        QTest::keyClick(comment, Qt::Key_Return);
        const auto id = w->activeId();
        QTRY_COMPARE_WITH_TIMEOUT(w->project.file(id)->threads.size(), 2, 12000);
        bool mentioned = false;
        QString change;
        QJsonObject conversation;
        for (auto item : w->project.file(id)->threads) {
            const auto t = item.toObject();
            if (t["tracked"].toBool())
                change = t["id"].toString();
            if (!t["replies"].toArray().isEmpty()) {
                conversation = t;
                mentioned = t["mentioned"].toBool();
            }
        }
        QVERIFY(mentioned);
        QVERIFY(!change.isEmpty());
        QCOMPARE(w->project.file(id)->approved, "% paused\n" + original);
        w->discussions->reveal(change);
        auto activeCard = [&]() -> QFrame * {
            for (auto card : w->editor->findChildren<QFrame *>("discussion"))
                if (!card->isHidden() && card->property("threadID").toString() == change)
                    return card;
            return nullptr;
        };
        QTRY_VERIFY(activeCard() && activeCard()->findChild<QPushButton *>("acceptSuggestion"));
        QCOMPARE(w->editor->source(), "% pending\n% paused\n" + original);
        auto draftReply = activeCard()->findChild<QPlainTextEdit *>("replyComposer");
        draftReply->setFocus();
        draftReply->insertPlainText("In progress");
        draftReply->moveCursor(QTextCursor::Start);
        draftReply->moveCursor(QTextCursor::NextWord);
        auto startCursor = draftReply->textCursor().position();
        auto reminder = w->project.apply({{"op", "replySuggestion"},
                                          {"thread", conversation["id"]},
                                          {"id", id},
                                          {"round", conversation["round"]},
                                          {"version", conversation["version"]},
                                          {"comment", "Ready to revise."}});
        QVERIFY2(!reminder.contains("error"), qPrintable(reminder.value("error").toString()));
        QTRY_VERIFY_WITH_TIMEOUT(activeCard() && activeCard()->findChild<QPushButton *>("reviewLatest"),
                                 9000);
        QVERIFY(!activeCard()->findChild<QPushButton *>("acceptSuggestion"));
        auto revised = activeCard()->findChild<QPlainTextEdit *>("replyComposer");
        QCOMPARE(revised->toPlainText(), "In progress");
        QCOMPARE(revised->textCursor().position(), startCursor);
        QTest::keyClick(revised, Qt::Key_Return);
        QCOMPARE(w->project.thread(change).value("replies").toArray().size(), 0);
        QCOMPARE(w->project.file(id)->approved, "% paused\n" + original);
        activeCard()->findChild<QPushButton *>("reviewLatest")->click();
        QTRY_VERIFY(activeCard() && !activeCard()->findChild<QPushButton *>("reviewLatest"));
        auto currentReply = activeCard()->findChild<QPlainTextEdit *>("replyComposer");
        QCOMPARE(currentReply->toPlainText(), "In progress");
        currentReply->clear();
        auto acceptNow = activeCard()->findChild<QPushButton *>("acceptSuggestion");
        QVERIFY(acceptNow && acceptNow->isVisible() && acceptNow->isEnabled());
        acceptNow->click();
        QTRY_VERIFY_WITH_TIMEOUT(coauthor.state() == QProcess::NotRunning, 15000);
        QCOMPARE(coauthor.exitStatus(), QProcess::NormalExit);
        QCOMPARE(coauthor.exitCode(), 0);
        original = "% paused\n" + original;
        original.prepend("% reviewed\n");
        QTRY_COMPARE(w->project.file(id)->approved, original);
        QTRY_VERIFY(w->project.saved() && w->project.access().value("synced").toBool());
        done = false;
        library.change("archive", library.project(room), {{"archived", true}}, this, finish);
        QTRY_VERIFY(done);
        QVERIFY2(error.isEmpty(), qPrintable(error));
        QTRY_VERIFY(library.project(room).value("archived").toBool());
        done = false;
        library.change("archive", library.project(room), {{"archived", false}}, this, finish);
        QTRY_VERIFY(done);
        QVERIFY2(error.isEmpty(), qPrintable(error));
        done = false;
        library.change("offerOwnership", library.project(room), {{"target", "noether"}, {"leave", false}},
                       this, finish);
        QTRY_VERIFY(done);
        QVERIFY2(error.isEmpty(), qPrintable(error));
        const auto incoming = other("list").value("projects").toArray().first().toObject();
        auto takeover = other("acceptOwnership", {{"project", incoming}});
        QVERIFY2(!takeover.contains("error"), qPrintable(takeover.value("error").toString()));
        library.reload();
        QTRY_COMPARE(library.project(room).value("owner").toString(), "noether");
        done = false;
        library.change("leave", library.project(room), {}, this, finish);
        QTRY_VERIFY(done);
        QVERIFY2(error.isEmpty(), qPrintable(error));
        QTRY_COMPARE(w->project.access().value("mode").toString(), "local");
        QCOMPARE(w->editor->source(), original);
        QFile main(local + "/main.tex");
        QVERIFY(main.open(QIODevice::ReadOnly));
        QCOMPARE(QString::fromUtf8(main.readAll()), original);
        w->close();
        library.showProjects();
        QTRY_VERIFY(!library.loading());
        auto creation = other("create", {{"name", "Cosets of a subgroup"}});
        const QString second = creation.value("room").toString();
        QVERIFY(!second.isEmpty());
        auto invite = other("invite", {{"room", second}, {"target", "hilbert"}, {"reviewer", true}});
        QVERIFY2(!invite.contains("error"), qPrintable(invite.value("error").toString()));
        library.reload();
        QTRY_VERIFY(library.project(second).value("pending").toBool());
        projects->showInvites();
        projects->select(second);
        auto join = projects->findChild<QPushButton *>("openProject");
        QCOMPARE(join->text(), "Accept");
        auto search = projects->findChild<QLineEdit *>("projectSearch");
        QVERIFY(search);
        search->setText("cosets @noether");
        QTest::keyClick(search, Qt::Key_Return);
        QTest::qWait(50);
        QVERIFY(library.project(second).value("pending").toBool());
        join->click();
        QTRY_VERIFY(!library.project(second).value("pending").toBool());
        QVERIFY(library.project(second).value("reviewer").toBool());
        const auto remote = home.filePath("Coauthored");
        library.attach(second, remote);
        QTRY_VERIFY2(library.find(remote), qPrintable(library.warning()));
        w = library.find(remote);
        QTRY_VERIFY_WITH_TIMEOUT(w->project.reviewer() && w->project.access().value("synced").toBool() &&
                                     !w->activeId().isEmpty(),
                                 15000);
        auto initial = w->editor->source();
        QVERIFY(initial.contains("Cosets of a subgroup"));
        QVERIFY(w->project.suggesting());
        w->project.setSuggestionsVisible(false);
        w->project.setSuggesting(false);
        QVERIFY(w->project.suggesting() && w->editor->isReadOnly());
        w->editor->selectRaw(0, 1);
        w->discussions->compose();
        auto hidden = w->findChild<QPlainTextEdit *>("commentComposer");
        QVERIFY(hidden);
        QTest::keyClicks(hidden, "Reviewer comment");
        QTest::keyClick(hidden, Qt::Key_Return);
        QTRY_COMPARE(w->project.file(w->activeId())->threads.size(), 1);
        QCOMPARE(w->project.file(w->activeId())->approved, initial);
        w->project.setSuggestionsVisible(true);
        QVERIFY(w->project.edit(w->activeId(), 0, "", "% review\n", 1));
        QTRY_VERIFY(w->project.saved());
        QCOMPARE(w->project.file(w->activeId())->approved, initial);
        QTRY_VERIFY_WITH_TIMEOUT(w->project.access().value("synced").toBool(), 8000);
        QTRY_VERIFY(!library.location(second).isEmpty());
        library.showProjects();
        QTRY_VERIFY(!library.loading());
        auto sections = projects->findChild<QListWidget *>("projectSections");
        QVERIFY(sections);
        sections->setCurrentRow(0);
        auto start = projects->findChild<QWidget *>("welcome");
        QVERIFY(start && !start->isVisible());
        QVERIFY(projects->findChild<QPushButton *>("newProject")->isVisible());
        auto paperRows = projects->findChild<QTreeWidget *>("papers");
        auto pinned = projects->findChild<QListWidget *>("favorites");
        auto options = projects->findChild<QToolButton *>("projectActions");
        auto sort = projects->findChild<QToolButton *>("sortProjects");
        QVERIFY(paperRows && pinned && options && sort);
        QCOMPARE(paperRows->topLevelItemCount(), 2);
        auto choose = [](QToolButton *button, QString id) {
            bool triggered = false;
            QObject lifetime;
            QTimer::singleShot(40, &lifetime, [&] {
                auto popup = qobject_cast<QMenu *>(QApplication::activePopupWidget());
                if (!popup) {
                    for (auto window : QApplication::topLevelWidgets())
                        if (auto menu = qobject_cast<QMenu *>(window); menu && menu->isVisible())
                            menu->close();
                    return;
                }
                for (auto action : popup->actions()) {
                    if (action->data() != id && action->text() != id)
                        continue;
                    popup->setActiveAction(action);
                    QTest::keyClick(popup, Qt::Key_Return);
                    triggered = true;
                    return;
                }
                popup->close();
            });
            button->click();
            return triggered;
        };
        QVERIFY(choose(sort, "Paper"));
        QCOMPARE(paperRows->topLevelItem(0)->text(0), "Cosets of a subgroup");
        projects->select(second);
        QVERIFY(choose(options, "favorite"));
        QTRY_COMPARE(pinned->count(), 1);
        QCOMPARE(pinned->item(0)->text(), "Cosets of a subgroup");
        sections->setCurrentRow(1);
        QCOMPARE(paperRows->topLevelItemCount(), 1);
        search->setText(" @NOETHER  subgroup ");
        QTRY_COMPARE(paperRows->topLevelItemCount(), 1);
        search->setText("no such paper");
        QCOMPARE(paperRows->topLevelItemCount(), 0);
        projects->showLocal();
        QVERIFY(search->text().isEmpty());
        QCOMPARE(paperRows->topLevelItemCount(), 2);
        sections->setCurrentRow(0);
        projects->select(second);
        capture(projects, "Projects");
        projects->resize(680, 420);
        capture(projects, "ProjectsCompact");
        QCOMPARE(projects->width(), 680);
        QCOMPARE(projects->height(), 420);
        QVERIFY(pinned->viewport()->rect().contains(pinned->visualItemRect(pinned->item(0))));
        QVERIFY(choose(options, "unfavorite"));
        QTRY_COMPARE(pinned->count(), 0);
        QVERIFY(projects->rect().contains(
            projects->findChild<QPushButton *>("newProject")->mapTo(projects, QPoint(0, 0))));
        stopFixture(relay);
        QCOMPARE(relay.state(), QProcess::NotRunning);
        library.reload();
        QTRY_VERIFY(!library.loading());
        QVERIFY(!library.available());
        QVERIFY(!library.location(second).isEmpty());
        QCOMPARE(w->project.access().value("room").toString(), second);
        w->close();
        QTRY_COMPARE(library.recoveryStatus().value("checked").toInt(), 0);
        QVERIFY(!library.recoveryStatus().value("closed").toArray().isEmpty());
        QVERIFY(!library.find(remote));
        projects->close();
    }
    void cleanupTestCase() {
        peer.closeWriteChannel();
        if (peer.state() != QProcess::NotRunning && !peer.waitForFinished(3000))
            stopFixture(peer);
        stopFixture(relay);
    }
};

int main(int argc, char **argv) {
#ifndef Q_OS_WIN
    umask(0077);
#endif
    QApplication app(argc, argv);
    app.setWindowIcon(QIcon(":/icon.png"));
#ifdef Q_OS_WIN
    WindowsTest::prepareCapture();
#endif
    Appearance::install();
    app.setQuitOnLastWindowClosed(false);
    Typesetter::Drain drain;
    if (argc == 2 && !strcmp(argv[1], "--coauthor")) {
        Reviewer peer;
        return QTest::qExec(&peer, 1, argv);
    }
    AccountCheck check;
    return QTest::qExec(&check, argc, argv);
}
#include "library.moc"
