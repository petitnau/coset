#include "appearance.h"
#include "branches.h"
#include "changes.h"
#include "compare.h"
#include "coset_features.h"
#include "desktop.h"
#include "external.h"
#include "fileio.h"
#include "files.h"
#include "gitpanel.h"
#include "history.h"
#include "launch.h"
#include "library.h"
#include "output.h"
#include "preferences.h"
#include "reading.h"
#include "review.h"
#include "samplepdf.h"
#include "search.h"
#include "settings.h"
#include "support.h"
#include "ui.h"
#include "vim.h"
#include "window.h"
#include "writing.h"
#include <QApplication>
#include <QCheckBox>
#include <QClipboard>
#include <QComboBox>
#include <QDesktopServices>
#ifndef Q_OS_WIN
#include <QDBusConnectionInterface>
#include <QDBusReply>
#endif
#include <QDialog>
#include <QDialogButtonBox>
#include <QDirIterator>
#include <QHBoxLayout>
#include <QInputDialog>
#include <QInputMethodEvent>
#include <QJsonDocument>
#include <QLabel>
#include <QLineEdit>
#include <QListWidget>
#include <QMenu>
#include <QMenuBar>
#include <QMessageBox>
#include <QMimeData>
#include <QPainter>
#include <QPdfDocument>
#include <QPdfSelection>
#include <QPlainTextDocumentLayout>
#include <QProgressBar>
#include <QPushButton>
#include <QSaveFile>
#include <QScopeGuard>
#include <QScreen>
#include <QScrollArea>
#include <QScrollBar>
#include <QSignalSpy>
#include <QSpinBox>
#include <QStyleOptionSlider>
#include <QTabBar>
#include <QTemporaryDir>
#include <QTest>
#include <QTextBlock>
#include <QTextBrowser>
#include <QTextEdit>
#include <QToolButton>
#include <QTreeWidget>
#include <QUrl>
#include <QWheelEvent>
#include <cstdlib>
#ifdef Q_OS_WIN
#include "fixtures.h"
using TestDirectory = WindowsTest::Directory;
#else
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
using TestDirectory = QTemporaryDir;
#endif

namespace {
#ifdef Q_OS_WIN
constexpr int appLaunchTimeout = WindowsTest::launchTimeout;
// A cold TeX Live installation may build a format or refresh package data
// before the first full document and its bibliography can be published.
constexpr int previewTimeout = 60000;
#else
constexpr int appLaunchTimeout = 7000;
constexpr int previewTimeout = 12000;
#endif

// TCG executes x64 Git and TeX under CPU emulation. Only an explicitly
// marked test VM gets additional wall time. Keep all result checks intact.
int externalWait(int milliseconds) {
#ifdef Q_OS_WIN
    if (qEnvironmentVariableIntValue("COSET_TEST_EMULATED") == 1)
        return milliseconds * 5;
#endif
    return milliseconds;
}

QString fixture() {
    return qEnvironmentVariable("COSET_FIXTURE", QCoreApplication::applicationDirPath() + "/Example");
}

bool hasForkedWorker() {
#ifdef Q_OS_WIN
    // Windows can preview a page but never forks a process to resume the
    // complete document from that page.
    return false;
#else
    return QFileInfo::exists(Desktop::executable("coset-tex"));
#endif
}

QString gitExecutable() {
#ifdef Q_OS_WIN
    return WindowsTest::git();
#else
    return "/usr/bin/git";
#endif
}

bool linkFile(const QString &source, const QString &alias) {
#ifdef Q_OS_WIN
    return WindowsTest::linkFile(source, alias);
#else
    return QFile::link(source, alias);
#endif
}

QByteArray read(const QString &name) {
    QFile f(name);
    if (!f.open(QIODevice::ReadOnly))
        return {};
    return f.readAll();
}

bool save(const QString &name, QByteArray bytes) {
    QSaveFile f(name);
    return f.open(QIODevice::WriteOnly) && f.write(bytes) == bytes.size() && f.commit();
}

QString branchGit(const QString &root, QStringList args) {
    QProcess proc;
    proc.start(gitExecutable(),
               QStringList{"-C", root, "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null"} +
                   args);
    if (!proc.waitForFinished(6000) || proc.exitCode() != 0) {
        qWarning() << args << proc.readAllStandardError();
        return "FAILED";
    }
    return QString::fromUtf8(proc.readAllStandardOutput()).trimmed();
}

QString paper(TestDirectory &home) {
    if (!home.isValid())
        return {};
    const auto place = home.filePath("Cosets");
    QDir origin(fixture());
    QDirIterator input(origin.absolutePath(), QDir::Files, QDirIterator::Subdirectories);
    while (input.hasNext()) {
        auto source = input.next();
        auto target = place + "/" + origin.relativeFilePath(source);
        if (!QDir().mkpath(QFileInfo(target).path()) || !QFile::copy(source, target))
            return {};
    }
    return place;
}

QString pdfText(const PublicationPtr &pdf, int page = -1) {
    QPdfDocument document;
    if (document.load(pdf->pdf) != QPdfDocument::Error::None)
        return {};
    QString text;
    for (int i = 0; i < document.pageCount(); ++i)
        if (page < 0 || page == i)
            text += document.getAllText(i).text();
    return text;
}

QString pending() {
    QDirIterator it(qEnvironmentVariable("COSET_HOME"), {"*.pending"}, QDir::Files,
                    QDirIterator::Subdirectories);
    return it.hasNext() ? it.next() : QString();
}
} // namespace

// Prototype the layout contract needed for inline threads before adding
// review UI. The annotation is a real widget outside the document content.
class GapLayout final : public QPlainTextDocumentLayout {
public:
    using QPlainTextDocumentLayout::QPlainTextDocumentLayout;
    QTextCursor passage;
    int gap = 0;
    QRectF blockBoundingRect(const QTextBlock &block) const override {
        auto r = QPlainTextDocumentLayout::blockBoundingRect(block);
        if (!passage.isNull() && block == passage.block())
            r.setHeight(r.height() + gap);
        return r;
    }
};

#ifdef Q_OS_WIN
class SetupLinks final : public QObject {
    Q_OBJECT
public:
    QList<QUrl> opened;
public slots:
    void capture(const QUrl &page) { opened << page; }
};
#endif

class Workspace final : public QObject {
    Q_OBJECT
private slots:
    void initTestCase() {
        QVERIFY(home.isValid());
        QVERIFY(QFileInfo(fixture() + "/main.tex").isFile());
#ifdef Q_OS_WIN
        QVERIFY(WindowsTest::useHome(home.path()));
        QVERIFY2(WindowsTest::loopbackOnly(), "Use the QA builds of the Windows service and feature library");
#else
        qputenv("COSET_HOME", home.path().toUtf8());
#endif
        qputenv("XDG_CONFIG_HOME", home.filePath("UserSettings").toUtf8());
    }

#ifdef COSET_QA
    void sharedParity() {
        const auto result = Features::call({{"feature", "desktopParity"}});
        QVERIFY2(!result.contains("error"), qPrintable(result.value("error").toString()));
        const auto checks = result.value("passed").toArray();
        QVERIFY(!checks.isEmpty());
        for (auto item : checks)
            qInfo().noquote() << "Shared desktop check" << item.toString();
    }
#endif

    void inlineDiscussions() {
        TestDirectory d;
        const auto root = paper(d);
        const auto path = root + "/main.tex";
        const auto start = read(path);
        auto boxes = [](Window &w) {
            QList<QFrame *> active;
            for (auto card : w.editor->findChildren<QFrame *>("discussion"))
                if (card->isVisible())
                    active << card;
            return active;
        };
        {
            Window w(root);
            w.resize(1430, 920);
            w.show();
            QTRY_VERIFY_WITH_TIMEOUT(w.project.ready(), 6000);
            auto &p = w.project;
            auto id = w.activeId();
            auto e = w.editor;
            auto menu = w.findChild<QMenu *>("reviewMenu");
            QVERIFY(menu);
            auto commands = Features::workspaceUI()["discussion"].toObject()["commands"].toArray();
            int position = 0;
            for (auto action : menu->actions()) {
                if (action->isSeparator())
                    continue;
                QVERIFY(position < commands.size());
                const auto spec = commands.at(position++).toObject();
                if (spec["id"] != "suggest") {
                    QCOMPARE(action->text(), spec["title"].toString());
                    QCOMPARE(action->shortcut(), QKeySequence(spec["shortcut"].toString()));
                }
            }
            QCOMPARE(position, commands.size());
            auto post = [&](int line, const QString &text, bool ctrl) {
                auto block = e->document()->findBlockByNumber(line);
                QVERIFY(block.isValid());
                QTextCursor c(block);
                c.movePosition(QTextCursor::EndOfBlock, QTextCursor::KeepAnchor);
                e->setTextCursor(c);
                QTest::keyClick(e, Qt::Key_M, Qt::ControlModifier | Qt::AltModifier);
                QTRY_VERIFY(w.focusWidget() && w.focusWidget()->objectName() == "commentComposer");
                auto box = qobject_cast<QPlainTextEdit *>(w.focusWidget());
                QVERIFY(box);
                auto send = box->parentWidget()->findChild<QPushButton *>("propose");
                QVERIFY(send && !send->isEnabled());
                auto longNote = QString::fromUtf8("🙂").repeated(2048);
                box->setPlainText(longNote);
                QVERIFY(send->isEnabled());
                box->setPlainText(longNote + "!");
                QVERIFY(!send->isEnabled());
                QVERIFY(send->toolTip().contains("8 KiB"));
                box->clear();
                QTest::keyClicks(box, text);
                if (!ctrl) {
                    QTest::keyClick(box, Qt::Key_Return, Qt::ShiftModifier);
                    QTest::keyClicks(box, "second line");
                    QCOMPARE(box->blockCount(), 2);
                }
                QTest::keyClick(box, Qt::Key_Return, ctrl ? Qt::ControlModifier : Qt::NoModifier);
            };
            post(1, "First point", false);
            QTRY_COMPARE(p.file(id)->threads.size(), 1);
            QTRY_COMPARE(boxes(w).size(), 1);
            post(3, "Second point", true);
            QTRY_COMPARE(p.file(id)->threads.size(), 2);
            QTRY_COMPARE(boxes(w).size(), 2);
            auto open = boxes(w);
            QVERIFY(!open[0]->geometry().intersects(open[1]->geometry()));
            for (auto card : open) {
                QVERIFY(card->findChild<QPlainTextEdit *>("replyComposer"));
                QVERIFY(!card->geometry().intersects(
                    e->cursorRect(QTextCursor(e->document()->findBlockByNumber(5)))));
            }
            QCOMPARE(e->source().toUtf8(), start);
            QCOMPARE(e->toPlainText().toUtf8(), start);
            auto key = open.first()->property("threadID").toString();
            auto reply = open.first()->findChild<QPlainTextEdit *>("replyComposer");
            reply->setFocus();
            QTest::keyClicks(reply, "I agree");
            QTest::keyClick(reply, Qt::Key_Return, Qt::ControlModifier);
            QTRY_COMPARE(p.thread(key)["replies"].toArray().size(), 1);
            auto search = w.findChild<QLineEdit *>("discussionSearch");
            auto results = w.findChild<QListWidget *>("threadList");
            auto filter = w.findChild<QComboBox *>("discussionFilter");
            QVERIFY(search && results && filter);
            w.showPanel("review");
            search->setText("  MAIN.tex   agree ");
            QTRY_COMPARE(results->count(), 1);
            QTRY_COMPARE(results->item(0)->data(Qt::UserRole).toString(), key);
            QTRY_VERIFY(results->item(0)->text().contains("I agree"));
            search->setText("agree");
            filter->setCurrentIndex(filter->findData("edits"));
            QTRY_COMPARE(results->item(0)->text(), "No matches");
            filter->setCurrentIndex(filter->findData("comments"));
            QTRY_COMPARE(results->item(0)->data(Qt::UserRole).toString(), key);
            filter->setCurrentIndex(filter->findData("all"));
            search->clear();
            QTRY_COMPARE(results->count(), 2);
            w.panelIndicator("review", 2, 1, 0);
            auto reviewPanel = w.findChild<QToolButton *>("reviewPanel");
            auto badge = reviewPanel->findChild<QWidget *>("indicator");
            QVERIFY(badge && badge->isHidden());
            QCOMPARE(reviewPanel->accessibleName(), "Discussions, 2 open, 1 unread");
            w.showPanel("files");
            QVERIFY(!badge->isHidden());
            w.panelIndicator("review", 2, 0, 0);
            QVERIFY(badge->isHidden());
            auto capture = qEnvironmentVariable("COSET_THREAD_CAPTURE");
            w.showPanel("review");
            if (!capture.isEmpty()) {
                QTest::qWait(350);
                QVERIFY(w.grab().save(capture));
            }
            for (auto card : boxes(w))
                if (card->property("threadID").toString() == key) {
                    auto replyBox = card->findChild<QPlainTextEdit *>("replyComposer");
                    QVERIFY(replyBox && replyBox->toPlainText().isEmpty());
                }
            int pos = e->textCursor().position();
            for (auto card : boxes(w))
                if (card->property("threadID").toString() == key) {
                    auto resolve = card->findChild<QPushButton *>("closeSuggestion");
                    QVERIFY(resolve);
                    resolve->click();
                }
            QTRY_COMPARE(p.thread(key)["state"].toString(), QString("closed"));
            QTRY_COMPARE(boxes(w).size(), 1);
            QCOMPARE(e->textCursor().position(), pos);
            e->setTextCursor(QTextCursor(e->document()->findBlockByNumber(1)));
            w.discussions->compose();
            QTRY_VERIFY(w.focusWidget() && w.focusWidget()->objectName() == "commentComposer");
            QTest::keyClicks(w.focusWidget(), "unsent");
            QTest::keyClick(w.focusWidget(), Qt::Key_Escape);
            QTRY_VERIFY(p.saved());
            QCOMPARE(read(path), start);
            w.showPanel("review");
            auto tabs = w.findChild<QTabBar *>("discussionTabs");
            auto list = w.findChild<QListWidget *>("threadList");
            search->setText("First point");
            tabs->setCurrentIndex(2);
            QVERIFY(search->text().isEmpty());
            QTRY_VERIFY(list->item(0)->text().contains("unsent"));
            search->setText("main.TeX UNsent");
            QTRY_VERIFY(list->item(0)->text().contains("unsent"));
            search->clear();
            auto draftId = list->item(0)->data(Qt::UserRole).toString();
            w.discussions->reveal(draftId, true);
            QTRY_VERIFY(w.focusWidget() && w.focusWidget()->objectName() == "commentComposer");
            auto discard = w.focusWidget()->parentWidget()->findChild<QPushButton *>("discard");
            QVERIFY(discard);
            discard->click();
            QTRY_VERIFY(list->item(0)->text().contains("No drafts"));
            w.discussions->compose();
            QTRY_VERIFY(w.focusWidget() && w.focusWidget()->objectName() == "commentComposer");
            QTest::keyClicks(w.focusWidget(), "Local drafts stay in memory");
            QTest::keyClick(w.focusWidget(), Qt::Key_Escape);
            QVERIFY(w.discussions->save());
            QTRY_VERIFY(list->item(0)->text().contains("Local draft"));
            QVERIFY(QDir(p.storage()).entryList({"reviews-*"}, QDir::Files).isEmpty());
            QCOMPARE(read(path), start);
        }
        {
            Window w(root);
            w.show();
            QTRY_VERIFY_WITH_TIMEOUT(w.project.ready(), 6000);
            w.showPanel("review");
            w.findChild<QTabBar *>("discussionTabs")->setCurrentIndex(2);
            auto list = w.findChild<QListWidget *>("threadList");
            QTRY_VERIFY(list->item(0)->text().contains("No drafts"));
            QCOMPARE(read(path), start);
        }
    }

    void cursorAndBranchIsolation() {
        TestDirectory d;
        Window w(paper(d));
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.project.ready(), 6000);
        auto f = w.project.file(w.activeId());
        auto m = w.project.mark(f->id, 4, 8);
        m["session"] = "peer-x";
        m["name"] = "Jan";
        m["seq"] = 3;
        m["file"] = f->id;
        w.project.peer(m, w.project.draft());
        auto b = w.findChild<QToolButton *>("peer");
        QVERIFY(b);
        b->click();
        QCOMPARE(w.editor->textCursor().selectionStart(), 4);
        QCOMPARE(w.editor->textCursor().selectionEnd(), 8);
        m["seq"] = 4;
        w.project.peer(m, "other");
        w.editor->selectRaw(14, 14);
        b->click();
        QCOMPARE(w.editor->textCursor().position(), 14);
        m["leave"] = true;
        w.project.peer(m, "other");
        QVERIFY(b->isHidden());
    }

    void interruptedUpload() {
        auto row = [](bool upload, bool bound, bool offline) {
            const QJsonObject paper{{"key", "shared"},
                                    {"owner", "me"},
                                    {"name", "Paper"},
                                    {"uploading", upload},
                                    {"path", bound ? "/original" : ""},
                                    {"available", bound}};
            const auto view = Features::call({{"feature", "projectsUI"},
                                              {"viewer", "me"},
                                              {"active", true},
                                              {"available", !offline},
                                              {"rows", QJsonArray{paper}}});
            return view.value("rows").toArray().at(0).toObject();
        };
        auto resume = row(true, true, true).value("primary").toObject();
        QCOMPARE(resume["id"].toString(), "open");
        QVERIFY(resume["enabled"].toBool());
        for (bool upload : {false, true}) {
            auto paper = row(upload, false, false);
            auto first = paper["primary"].toObject();
            QCOMPARE(first["id"].toString(), "download");
            QCOMPARE(first["enabled"].toBool(), !upload);
            bool existing = false;
            for (const auto &v : paper["menu"].toArray())
                if (v.toObject().value("id") == "existing")
                    existing = true;
            QCOMPARE(existing, !upload);
        }
    }

    void projectCatalog() {
        TestDirectory d;
        const QString first = d.filePath("One");
        auto call = [](QString op, QString path, QJsonObject fields = QJsonObject()) {
            fields["feature"] = "catalog";
            fields["op"] = op;
            fields["path"] = path;
            return Features::call(fields);
        };
        auto target = d.filePath("Empty");
        QVERIFY(!call("destination", target, {{"requireNew", true}}).contains("error"));
        QVERIFY(call("destination", target, {{"requireNew", true}}).contains("error"));
        QVERIFY(!call("destination", target).contains("error"));
        QVERIFY(save(target + "/local.tex", "Keep"));
        QVERIFY(call("destination", target).contains("error"));
        QCOMPARE(read(target + "/local.tex"), QByteArray("Keep"));
        auto made = call("new", first, {{"name", "Subgroups"}});
        QVERIFY2(!made.contains("error"), qPrintable(made.value("error").toString()));
        auto firstText = read(first + "/main.tex");
        QVERIFY(firstText.contains("\\title{Subgroups}"));
        QVERIFY(call("new", first).contains("error"));
        QCOMPARE(read(first + "/main.tex"), firstText);
        QVERIFY(QDir().mkpath(first + "/content"));
        QVERIFY(save(first + "/content/appendix.tex", "%!TEX root = ../main.tex\nProof."));
        auto opened = call("open", first + "/content/appendix.tex");
        QVERIFY2(!opened.contains("error"), qPrintable(opened.value("error").toString()));
        QCOMPARE(opened.value("path").toString(), first);
        QCOMPARE(opened.value("file").toString(), QString("content/appendix.tex"));
        QVERIFY(!opened.contains("moved"));
        QVERIFY(!opened.value("items").toArray().isEmpty());
        auto stored = opened.value("items").toArray().first().toObject();
        QVERIFY(stored.value("available").toBool());
        QVERIFY(call("new", first + "/x").contains("error"));
        QVERIFY(call("destination", first).contains("error"));
        QVERIFY(!call("rename", first, {{"name", "My notes"}}).contains("error"));
        QVERIFY(!call("archive", first, {{"archived", true}}).contains("error"));
        Project p;
        p.open(first);
        QTRY_VERIFY(p.ready());
        QTRY_VERIFY(p.saved());
        QSignalSpy exported(&p, &Project::exported);
        auto archive = d.filePath("Subgroups.zip");
        p.exportPaper(archive, {});
        QTRY_COMPARE(exported.count(), 1);
        p.shutdown();
        auto moved = d.filePath("Moved");
        QVERIFY(QDir().rename(first, moved));
        QVERIFY(QDir().mkdir(first));
        QVERIFY(call("open", first).contains("error"));
        QVERIFY(call("relink", first, {{"to", first}}).contains("error"));
        auto check = call("open", moved);
        QCOMPARE(check.value("moved").toObject().value("key"), stored.value("key"));
        auto result = call("relink", first, {{"to", moved}});
        QVERIFY2(!result.contains("error"), qPrintable(result.value("error").toString()));
        auto location = result.value("items").toArray().first().toObject();
        QCOMPARE(location.value("name").toString(), "My notes");
        QVERIFY(location.value("archived").toBool());
        QCOMPARE(stored.value("key"), location.value("key"));
        auto imported = d.filePath("Imported");
        auto res = call("import", imported, {{"archive", archive}});
        QVERIFY2(!res.contains("error"), qPrintable(res.value("error").toString()));
        QCOMPARE(read(imported + "/main.tex"), firstText);
        QVERIFY(call("forget", moved).contains("items"));
        QCOMPARE(read(moved + "/main.tex"), firstText);
        auto example = d.filePath("Cosets");
        QVERIFY(!call("example", example).contains("error"));
        QCOMPARE(read(example + "/main.tex"), read(fixture() + "/main.tex"));
    }

    void vimEditing() {
        TestDirectory d;
        const auto root = paper(d);
        QVERIFY(save(root + "/main.tex", R"(Alpha beta
Gamma delta
\begin{proof}
Here
\end{proof}
)"));
        QVERIFY(save(root + "/other.tex", "Second\n"));
        Window w(root);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.writing->ready(), 6000);
        auto e = w.editor;
        w.activateWindow();
        e->setFocus();
        QTRY_VERIFY(e->hasFocus());
        auto vim = w.vim;
        auto initial = vim->configure();
        auto restore = qScopeGuard([&] { vim->configure({{"enabled", initial.value("enabled")}}); });
        auto file = d.filePath("custom.vim");
        QVERIFY(save(file, "set nu rnu nowrap sw=3 ts=6\ninoremap jk <Esc>\n"));
        vim->configure({{"enabled", true}, {"paths", QJsonArray{file}}});
        auto detach = qScopeGuard([&] { vim->configure({{"file", file}, {"remove", true}}); });
        QCOMPARE(vim->mode(), QString("NORMAL"));
        QVERIFY(e->relativeNumbers);
        QCOMPARE(e->lineWrapMode(), QPlainTextEdit::NoWrap);
        QCOMPARE(w.writing->indent, 3);
        auto stroke = [&](QString text) { QTest::keyClicks(e, text); };
        auto esc = [&] { QTest::keyClick(e, Qt::Key_Escape); };
        auto original = e->source();
        stroke("gg0");
        stroke("i");
        QCOMPARE(vim->mode(), QString("INSERT"));
        stroke("Start jk");
        QCOMPARE(vim->mode(), QString("NORMAL"));
        QVERIFY2(e->source().startsWith("Start Alpha"), qPrintable(e->source()));
        stroke("u");
        QCOMPARE(e->source(), original);
        QTest::keyClick(e, Qt::Key_R, Qt::ControlModifier);
        QVERIFY(e->source().startsWith("Start Alpha"));
        stroke("u");
        stroke("gg0ysiw)");
        QVERIFY2(e->source().startsWith("(Alpha) beta"), qPrintable(e->source()));
        stroke("ds)");
        QCOMPARE(e->source(), original);
        stroke("gg0qaA!");
        esc();
        stroke("qj@a");
        QVERIFY2(e->source().startsWith("Alpha beta!\nGamma delta!\n"), qPrintable(e->source()));
        stroke("u");
        QCOMPARE(e->source(), QString(original).replace("Alpha beta", "Alpha beta!"));
        stroke("u");
        QCOMPARE(e->source(), original);
        stroke("gg0qbI#");
        esc();
        stroke("A!");
        esc();
        stroke("qj@b");
        QVERIFY2(e->source().startsWith("#Alpha beta!\n#Gamma delta!"), qPrintable(e->source()));
        stroke("u");
        QCOMPARE(e->source(), QString(original).replace("Alpha beta", "#Alpha beta!"));
        stroke("u");
        stroke("u");
        QCOMPARE(e->source(), original);
        Preferences::set("writing/pair", false);
        QVERIFY(!w.writing->pairHighlight);
        stroke("ggjj0%");
        QCOMPARE(e->textCursor().blockNumber(), 4);
        stroke("%");
        QCOMPARE(e->textCursor().blockNumber(), 2);
        Preferences::set("writing/pair", true);
        stroke("ggj0mA");
        auto main = w.activeId();
        auto id = QString();
        for (auto f : w.project.files())
            if (f.path == "other.tex")
                id = f.id;
        QVERIFY(!id.isEmpty());
        w.openFile(id);
        QCOMPARE(w.openIds(), QStringList({main, id}));
        stroke("gt");
        QCOMPARE(w.activeId(), main);
        stroke("gT");
        QCOMPARE(w.activeId(), id);
        Project other;
        other.open(root);
        QTRY_VERIFY(other.ready());
        QTRY_COMPARE(other.file(main)->text, original);
        QVERIFY(other.edit(main, 0, "", "% earlier\n", 1));
        QTRY_VERIFY(w.project.file(main)->text.startsWith("% earlier\n"));
        stroke("\x60"
               "A");
        QCOMPARE(w.activeId(), main);
        QCOMPARE(e->textCursor().block().text(), QString("Gamma delta"));
        QCOMPARE(e->textCursor().blockNumber(), 2);
        w.openFile(id);
        w.revisit();
        QCOMPARE(w.activeId(), main);
        QCOMPARE(e->textCursor().block().text(), QString("Gamma delta"));
        w.revisit(true);
        QCOMPARE(w.activeId(), id);
        vim->configure({{"file", file}, {"use", false}});
        QVERIFY(!e->relativeNumbers);
        stroke("gg0ijk");
        esc();
        QCOMPARE(e->source(), QString("jkSecond\n"));
        vim->configure({{"enabled", false}});
        stroke("a");
        QVERIFY(e->source().contains("a"));
        QTRY_VERIFY(w.project.saved());
    }

    void writingTools() {
        TestDirectory d;
        const auto root = paper(d);
        const auto name = root + "/main.tex";
        QVERIFY(save(name, R"(\documentclass{article}
\usepackage{amsmath,xcolor}
\newtheorem{lemma}{Lemma}
\newcommand{\myoperation}[2]{#1+#2}
\begin{document}
\begin{lemma}[First]\label{lem:one}
Given an alphabet, there are words.
\end{lemma}
\begin{proof}
A proof.
\end{proof}
\input{second}
\section{Here}
Here.
\bibliographystyle{plain}
\bibliography{references}
\end{document}
)"));
        QVERIFY(save(root + "/second.tex", R"(\begin{lemma}[Cosets of a group]
For every subgroup of finite index a transversal exists.
\end{lemma}
)"));
        Window w(root);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.writing->ready(), 6000);
        auto e = w.editor;
        w.activateWindow();
        e->setFocus();
        QTRY_VERIFY(e->hasFocus());
        auto gotoText = [e](const QString &text) {
            int at = e->source().indexOf(text);
            QVERIFY(at >= 0);
            e->selectRaw(at, at);
        };
        auto type = [&](const QString &text) { QTest::keyClicks(e, text); };
        auto choose = [&](const QString &key, Qt::Key accept = Qt::Key_Return) {
            w.writing->complete(true);
            auto view = e->findChild<QListWidget *>("completion");
            QVERIFY(view);
            auto results = w.writing->rows();
            int row = -1;
            for (int i = 0; i < results.size(); i++)
                if (results[i].toObject()["key"] == key) {
                    row = i;
                    break;
                }
            QVERIFY2(row >= 0,
                     qPrintable(
                         key + " missing in " +
                         QString::fromUtf8(QJsonDocument(results).toJson(QJsonDocument::Compact)).left(300)));
            view->setCurrentRow(row);
            QTest::keyClick(e, accept);
        };
        gotoText("Here.");
        type("\\ref{Given an");
        choose("lem:one");
        QVERIFY(e->source().contains("\\ref{lem:one}Here."));
        type(" \\cite{judson");
        choose("judson", Qt::Key_Tab);
        QVERIFY(e->source().contains("\\cite{judson}Here."));
        type(" \\myop");
        choose("\\myoperation");
        type("x");
        QTest::keyClick(e, Qt::Key_Tab);
        type("y");
        QTest::keyClick(e, Qt::Key_Tab);
        type(" ");
        QVERIFY2(e->source().contains("\\myoperation{x}{y} Here."),
                 qPrintable(e->source().mid(e->source().indexOf("Here}"), 118)));
        type("\\textcol");
        choose("\\textcolor");
        QVERIFY(e->source().contains("\\textcolor{"));
        w.writing->clear();
        gotoText("Here.");
        type("\\begin{itemi");
        choose("itemize");
        type("one");
        QTest::keyClick(e, Qt::Key_Return);
        type("two");
        QVERIFY(e->source().contains("\\item one\n    \\item two\n\\end{itemize}Here."));
        gotoText("\\section{Here}");
        type("\\[");
        QVERIFY(e->source().contains("\\[\\section{Here}"));
        QTest::keyClick(e, Qt::Key_Return);
        QVERIFY(e->source().contains("\\[\n    \n\\]\n\\section{Here}"));
        Preferences::set("writing/pair", false);
        auto pos = e->source().indexOf("proof}");
        e->selectRaw(pos, pos + 5);
        e->insertPlainText("equation");
        QVERIFY(e->source().contains("\\begin{equation}\nA proof.\n\\end{equation}"));
        QTest::keyClick(e, Qt::Key_Z, Qt::ControlModifier);
        QVERIFY(e->source().contains("\\begin{proof}\nA proof.\n\\end{proof}"));
        gotoText("\\begin{proof}");
        auto pairAction = w.findChild<QAction *>("jumpPair");
        QVERIFY(pairAction && pairAction->text() == "Jump to Matching Delimiter");
        pairAction->trigger();
        QCOMPARE(e->textCursor().position(), e->source().indexOf("\\end{proof}"));
        pairAction->trigger();
        QCOMPARE(e->textCursor().position(), e->source().indexOf("\\begin{proof}"));
        Preferences::set("writing/pair", true);
        gotoText("Here.");
        type("\\ref{transversal");
        w.writing->complete(true);
        auto rows = w.writing->rows();
        QVERIFY(!rows.isEmpty());
        auto target = rows.first().toObject();
        QVERIFY(target.contains("target"));
        auto second = w.project.file(target["target"].toString());
        QVERIFY(second);
        auto secondID = second->id;
        QTimer::singleShot(0, &w, [&w] {
            if (auto dialog = w.findChild<QInputDialog *>()) {
                dialog->setTextValue("lem:transversal");
                dialog->accept();
            }
        });
        QTest::keyClick(e, Qt::Key_Return);
        QVERIFY(e->source().contains("\\ref{lem:transversal}Here."));
        QVERIFY(w.project.file(secondID)->text.contains("\\label{lem:transversal}"));
        QTest::keyClick(e, Qt::Key_Z, Qt::ControlModifier);
        QVERIFY(e->source().contains("\\ref{transversalHere."));
        QVERIFY(!w.project.file(secondID)->text.contains("\\label{lem:transversal}"));
        QTest::keyClick(e, Qt::Key_Z, Qt::ControlModifier | Qt::ShiftModifier);
        QTRY_VERIFY(w.project.saved());
        QTRY_VERIFY(read(root + "/second.tex").contains("\\label{lem:transversal}"));
        QTRY_VERIFY(read(name).contains("\\ref{lem:transversal}Here."));
    }

    void reviewFlow() {
        TestDirectory d;
        const auto root = paper(d);
        const auto path = root + "/main.tex";
        const auto old = read(path);
        const auto start = QString::fromUtf8(old).indexOf("Cosets and index");
        QVERIFY(start > 0);
        {
            Window w(root);
            w.show();
            QTRY_VERIFY_WITH_TIMEOUT(w.project.ready(), 6000);
            auto &p = w.project;
            auto id = w.activeId();
            p.setSuggesting(true);
            w.editor->selectRaw(start, start + 6);
            w.editor->insertPlainText("Classes");
            QTRY_VERIFY(p.file(id)->text.contains("Classes and index"));
            QCOMPARE(p.file(id)->approved.toUtf8(), old);
            QCOMPARE(p.file(id)->threads.size(), 1);
            QCOMPARE(w.editor->source(), p.file(id)->text);
            QTRY_VERIFY(p.saved());
            QCOMPARE(read(path), old);
            const auto pinned = p.mark(id, start + 1, start + 4);
            QCOMPARE(p.resolve(id, pinned)["end"].toInt(), start + 4);
            p.setSuggestionsVisible(false);
            QVERIFY(p.suggesting());
            QVERIFY(p.canAct());
            QVERIFY(!p.canEdit());
            QVERIFY(w.editor->isReadOnly());
            QTest::keyClick(w.editor, Qt::Key_F);
            QVERIFY(!p.edit(id, 0, "", "Oops", 8));
            QCOMPARE(w.editor->source().toUtf8(), old);
            w.editor->selectRaw(0, 3);
            w.discussions->compose();
            QTRY_VERIFY(w.focusWidget() && w.focusWidget()->objectName() == "commentComposer");
            QTest::keyClick(w.focusWidget(), Qt::Key_Escape);
            p.setSuggestionsVisible(true);
            QVERIFY(p.suggesting());
            QVERIFY(!w.editor->isReadOnly());
            QVERIFY(w.editor->source().contains("Classes and index"));
            QTest::keyClick(w.editor, Qt::Key_Z, Qt::ControlModifier);
            QCOMPARE(w.editor->source().toUtf8(), old);
            QTest::keyClick(w.editor, Qt::Key_Z, Qt::ControlModifier | Qt::ShiftModifier);
            QVERIFY(w.editor->source().contains("Classes and index"));
            QTRY_VERIFY(p.saved());
            QCOMPARE(read(path), old);
        }
        {
            Window w(root);
            w.show();
            QTRY_VERIFY_WITH_TIMEOUT(w.project.ready(), 6000);
            auto &p = w.project;
            auto id = w.activeId();
            QVERIFY(p.suggesting());
            auto rows = p.file(id)->threads;
            QCOMPARE(rows.size(), 1);
            auto row = rows.first().toObject();
            w.editor->selectRaw(start + 1, start + 1);
            w.discussions->compose();
            QTRY_VERIFY(w.focusWidget() && w.focusWidget()->objectName() == "replyComposer");
            QTest::keyClick(w.focusWidget(), Qt::Key_Escape);
            QJsonObject cmd{{"op", "replySuggestion"},   {"thread", row["id"]},
                            {"version", row["version"]}, {"id", id},
                            {"round", row["round"]},     {"comment", "How about this wording?"}};
            auto reply = p.apply(cmd);
            QVERIFY2(!reply.contains("error"), qPrintable(reply.value("error").toString()));
            QCOMPARE(p.thread(row["id"].toString())["replies"].toArray().size(), 1);
            cmd["op"] = "acceptSuggestion";
            cmd.remove("comment");
            auto accept = p.apply(cmd);
            QVERIFY2(!accept.contains("error"), qPrintable(accept.value("error").toString()));
            QTRY_VERIFY(p.saved());
            QTRY_VERIFY(read(path).contains("Classes and index"));
            QVERIFY(p.apply(cmd).contains("error"));
            QVERIFY(p.ready());
        }
    }

    void inlineLayoutTrial() {
        Editor editor;
        auto layout = new GapLayout(editor.document());
        editor.document()->setDocumentLayout(layout);
        editor.resize(340, 500);
        QString text = "First\n" + QString("This is a wrapped passage. ").repeated(4) + "\nLast\n";
        editor.display(text, true);
        editor.show();
        layout->passage = editor.document()->find("wrapped");
        QTRY_VERIFY(layout->passage.block().lineCount() > 1);
        auto last = editor.document()->find("Last");
        int before = editor.cursorRect(last).top();
        QLabel comment("Can we shorten this?", editor.viewport());
        layout->gap = 72;
        layout->requestUpdate();
        auto position = [&] {
            auto end = layout->passage;
            end.movePosition(QTextCursor::EndOfBlock);
            comment.setGeometry(10, editor.cursorRect(end).bottom() + 4, editor.viewport()->width() - 20, 60);
            comment.show();
        };
        position();
        QCOMPARE(editor.cursorRect(last).top() - before, layout->gap);
        QVERIFY(comment.geometry().bottom() < editor.cursorRect(last).top());
        int top = comment.y();
        QTextCursor start(editor.document());
        start.insertText("New line\n");
        position();
        QVERIFY(comment.y() > top);
        QCOMPARE(editor.cursorForPosition(editor.cursorRect(last).center()).block(), last.block());
        editor.selectAll();
        QCOMPARE(editor.textCursor().selectedText().replace(QChar::ParagraphSeparator, '\n'),
                 "New line\n" + text);
        QCOMPARE(editor.source(), "New line\n" + text);
    }

    void repeatedCharactersKeepPosition() {
        Editor editor;
        editor.display("aaaaaa", true);
        editor.show();
        QSignalSpy operations(&editor, &Editor::replace);
        editor.selectRaw(2, 2);
        QTest::keyClick(&editor, Qt::Key_Delete);
        QCOMPARE(operations.size(), 1);
        QCOMPARE(operations[0][0].toInt(), 2);
        QTest::keyClicks(&editor, "a");
        QCOMPARE(operations.size(), 2);
        QCOMPARE(operations[1][0].toInt(), 2);
        QCOMPARE(editor.source(), QString("aaaaaa"));
    }

    // Also cover the real Qt page renderer on hosts without a TeX installation.
    // These are successive immutable publications, just as a build would supply.
    void previewRevisions() {
        auto document = [](int count) {
            auto result = std::make_shared<Publication>();
            result->pdf = result->directory.filePath("main.pdf");
            save(result->pdf, samplePDF(false, false, count));
            return result;
        };
        Preview preview;
        preview.resize(560, 440);
        preview.show();
        QVERIFY(preview.publish(document(3)));
        QTRY_VERIFY_WITH_TIMEOUT(preview.drawn(), 10000);
        QCOMPARE(preview.pageNumber(), 1);
        preview.setPercent(125);
        preview.goTo(2);
        QTRY_COMPARE(preview.pageNumber(), 3);
        QVERIFY(preview.publish(document(4)));
        QTRY_VERIFY_WITH_TIMEOUT(preview.drawn(), 10000);
        QCOMPARE(preview.pageNumber(), 3);
        QCOMPARE(preview.percent(), 125);
        auto shorter = document(2);
        QVERIFY(preview.publish(shorter));
        QTRY_VERIFY_WITH_TIMEOUT(preview.drawn(), 10000);
        QCOMPARE(preview.pageNumber(), 2);
        QCOMPARE(preview.percent(), 125);
        const auto invalid = std::make_shared<Publication>();
        invalid->pdf = invalid->directory.filePath("broken.pdf");
        QVERIFY(save(invalid->pdf, "incomplete"));
        QVERIFY(!preview.publish(invalid));
        QCOMPARE(preview.publication(), shorter);
        QCOMPARE(preview.pageNumber(), 2);
        QVERIFY(preview.find("Introduction", 1));
        QTRY_COMPARE(preview.pageNumber(), 1);
        preview.fitWidth();
        QVERIFY(preview.publish(document(3)));
        QTRY_VERIFY_WITH_TIMEOUT(preview.drawn(), 10000);
        QVERIFY(preview.fitted());
        preview.clear();
        QCOMPARE(preview.pageCount(), 0);
        QVERIFY(preview.publish(document(2)));
        QTRY_VERIFY_WITH_TIMEOUT(preview.drawn(), 10000);
        QCOMPARE(preview.pageNumber(), 1);
    }

    void documentAndNavigation() {
        TestDirectory d;
        const auto root = paper(d);
        QVERIFY(!root.isEmpty());
        Window w(root);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.project.ready(), 6000);
        QVERIFY(w.project.file(w.activeId()));
        QCOMPARE(w.project.file(w.activeId())->path, QString("main.tex"));
        QCOMPARE(w.project.files().size(), 5);
        QTRY_VERIFY_WITH_TIMEOUT(w.preview->drawn(), previewTimeout);
        QCOMPARE(w.preview->pageNumber(), 1);
        auto publication = w.typesetter.current();
        // TeX Live 2025 can put the bibliography on a third page.
        QPdfDocument document;
        QCOMPARE(document.load(publication->pdf), QPdfDocument::Error::None);
        QCOMPARE(w.preview->pageCount(), document.pageCount());
        QVERIFY(document.pageCount() >= 2);
        QVERIFY(document.getAllText(document.pageCount() - 1).text().contains("Judson"));
        QVERIFY(pdfText(publication).contains("Cosets and index"));
        QVERIFY(!pdfText(publication).contains("??"));
        QVERIFY(QFileInfo::exists(QDir(w.typesetter.buildFolder()).filePath("main.bbl")));
        QVERIFY(!QFileInfo::exists(root + "/main.pdf"));
        auto p = publication->forward("sections/counting.tex", 10, 0);
        QVERIFY(p.page >= 0);
        auto at = publication->inverse(p.page, p.point);
        QCOMPARE(at.file, QString("sections/counting.tex"));
        QVERIFY(at.line > 0);
        auto pane = w.findChild<QTreeWidget *>("outline");
        QTRY_VERIFY(pane->topLevelItemCount() > 1);
        QCOMPARE(pane->topLevelItem(0)->text(0), QString("Cosets and index"));
        auto capture = qEnvironmentVariable("COSET_CAPTURE");
        if (!capture.isEmpty())
            QVERIFY(w.grab().save(capture));
        const auto previous = w.activeId();
        for (auto f : w.project.files())
            if (f.path == "figures/cosets.pdf")
                w.openFile(f.id);
        QTRY_VERIFY(w.findChild<QDialog *>("figure"));
        w.findChild<QDialog *>("figure")->reject();
        QCOMPARE(w.activeId(), previous);
        w.showLayout(2);
        emit w.preview->locate(p.page, p.point, .65);
        QCOMPARE(w.project.file(w.activeId())->path, at.file);
        QCOMPARE(w.editor->textCursor().blockNumber(), at.line - 1);
        QVERIFY(w.editor->isVisible());
        w.showLayout(0);
        emit w.editor->navigate(at.line, 0, .65);
        QVERIFY(w.preview->isVisible());
        w.close();
    }

    void citationsInsideInclude() {
        Typesetter tex;
        Snapshot input;
        input.master = "main.tex";
        input.files["main.tex"] = R"(\documentclass{article}
\begin{document}
\include{parts/body}
\bibliographystyle{plain}
\bibliography{refs}
\end{document}
)";
        input.files["refs.bib"] =
            R"(@book{alpha,author={FirstAuthor},title={Algebra},publisher={Test},year={2025}}
@book{beta,author={SecondAuthor},title={Geometry},publisher={Test},year={2026}}
)";
        input.files["parts/body.tex"] = "Read \\cite{alpha}.\\par\n";
        tex.compile(input);
        QTRY_VERIFY_WITH_TIMEOUT(!tex.busy(), previewTimeout);
        const auto first = tex.current();
        QVERIFY2(first, qPrintable(tex.lastLog()));
        const auto rootAux = read(QDir(tex.buildFolder()).filePath("main.aux"));
        QVERIFY(rootAux.contains("\\@input{parts/body.aux}"));
        QVERIFY(read(QDir(tex.buildFolder()).filePath("main.bbl")).contains("FirstAuthor"));
        QVERIFY(!pdfText(first).contains("[?]"));

        input.files["parts/body.tex"] = "Read \\cite{beta}.\\par\n";
        tex.compile(input);
        QTRY_VERIFY_WITH_TIMEOUT(!tex.busy(), previewTimeout);
        const auto second = tex.current();
        QVERIFY2(second != first, qPrintable(tex.lastLog()));
        const auto entries = read(QDir(tex.buildFolder()).filePath("main.bbl"));
        QVERIFY2(entries.contains("SecondAuthor"), qPrintable(tex.lastLog()));
        QVERIFY(!entries.contains("FirstAuthor"));
        QVERIFY(!pdfText(second).contains("[?]"));
        QVERIFY(!pdfText(second).contains("FirstAuthor"));
        QVERIFY(pdfText(second).contains("SecondAuthor"));
    }

    void transientWatcherStatusSettles() {
        TestDirectory d;
        auto root = paper(d);
        Project p;
        p.open(root);
        // The figure arrives independently of the first disk status. Begin
        // counting source invalidations only once that initial load finished.
        QTRY_VERIFY(p.saved() && p.hasAssets());
        const auto path = root + "/main.tex";
        const auto text = read(path);
        const auto seq = p.serviceStatus().value("seq");
        QSignalSpy reloads(&p, &Project::refreshed);
        QSignalSpy sources(&p, &Project::changed);
        // Save the identical bytes. A new editor can join between the
        // watcher firing and reconciliation, without any revision change.
        bool writing = false;
        for (int i = 0; i < 8 && !writing; i++) {
            QVERIFY(save(path, text));
            QTest::qWait(12);
            bool arrived = false;
            p.request({{"op", "status"}}, &p, [&](const QJsonObject &s) {
                writing = s["disk"] == "writing";
                arrived = true;
            });
            QTRY_VERIFY_WITH_TIMEOUT(arrived, 1500);
        }
        QVERIFY(writing);
        QTRY_VERIFY_WITH_TIMEOUT(p.saved(), 2000);
        QCOMPARE(p.serviceStatus()["seq"], seq);
        QCOMPARE(read(path), text);
        QVERIFY(p.outsideSaves().isEmpty());
        QCOMPARE(reloads.size(), 0);
        QCOMPARE(sources.size(), 0);
        QVERIFY(p.edit(p.mainId(), 0, "", "% edit\n", 23));
        QTRY_VERIFY(p.saved());
        QCOMPARE(reloads.size(), 0);
        QCOMPARE(sources.size(), 1);
    }

    void unicodePasteAndRealSave() {
        TestDirectory d;
        auto root = paper(d);
        auto path = root + "/sections/counting.tex";
        QByteArray initial = "one\r\nA😀é\r\nthree\r\n";
        QVERIFY(save(path, initial));
        {
            Window w(root);
            w.show();
            QTRY_VERIFY_WITH_TIMEOUT(w.project.ready(), 6000);
            for (const auto &f : w.project.files())
                if (f.path == "sections/counting.tex")
                    w.openFile(f.id);
            QCOMPARE(w.editor->source().toUtf8(), initial);
            auto text = w.editor->textCursor();
            text.setPosition(5);
            text.setPosition(7, QTextCursor::KeepAnchor);
            w.editor->setTextCursor(text);
            QApplication::clipboard()->setText("λ🌳\ninsert");
            w.editor->paste();
            QCOMPARE(w.editor->source(), QString("one\r\nAλ🌳\r\ninserté\r\nthree\r\n"));
            QInputMethodEvent preedit("a", {});
            QApplication::sendEvent(w.editor, &preedit);
            QInputMethodEvent commit;
            commit.setCommitString("漢");
            QApplication::sendEvent(w.editor, &commit);
            const auto result = QString("one\r\nAλ🌳\r\ninsert漢é\r\nthree\r\n");
            QCOMPARE(w.editor->source(), result);
            QTRY_COMPARE_WITH_TIMEOUT(read(path), result.toUtf8(), 5000);
            QTRY_VERIFY(w.project.saved());
            QTest::keyClick(w.editor, Qt::Key_Z, Qt::ControlModifier);
            QVERIFY(!w.editor->source().contains("漢"));
            QTest::keyClick(w.editor, Qt::Key_Z, Qt::ControlModifier | Qt::ShiftModifier);
            QCOMPARE(w.editor->source(), result);
            w.close();
        }
        Project p;
        p.open(root);
        QTRY_VERIFY(p.ready());
        QTRY_VERIFY2(p.saved(), qPrintable(p.saveState() + " " + p.warning()));
        QCOMPARE(read(path), QByteArray("one\r\nAλ🌳\r\ninsert漢é\r\nthree\r\n"));
        QVERIFY(p.outsideSaves().isEmpty());
    }

    void incomingAndUndo() {
        TestDirectory d;
        auto root = paper(d);
        Window w(root);
        w.show();
        QTRY_VERIFY(w.project.ready());
        Project second;
        second.open(root);
        QTRY_VERIFY(second.ready());
        auto id = w.activeId();
        auto original = w.editor->source();
        auto cursor = w.editor->textCursor();
        cursor.setPosition(70);
        w.editor->setTextCursor(cursor);
        QTest::keyClicks(w.editor, "mine");
        QTRY_COMPARE(second.file(id)->text, w.editor->source());
        QVERIFY(second.edit(id, 0, "", "% other\n", 1));
        QTRY_VERIFY(w.editor->source().startsWith("% other\n"));
        QCOMPARE(w.editor->textCursor().position(), 82);
        QTest::keyClick(w.editor, Qt::Key_Z, Qt::ControlModifier);
        QCOMPARE(w.editor->source(), "% other\n" + original);
        QTRY_COMPARE(second.file(id)->text, w.editor->source());
        QTRY_COMPARE(read(root + "/main.tex"), w.editor->source().toUtf8());
        QTRY_VERIFY(pending().isEmpty());
        second.shutdown();
        w.close();
    }

    void failedBuildKeepsPageAndZoom() {
        TestDirectory d;
        auto root = paper(d);
        Window w(root);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.preview->drawn(), previewTimeout);
        auto initial = w.typesetter.current();
        w.preview->zoomBy(1.7);
        w.preview->goTo(1);
        const int zoom = w.preview->percent();
        const int top = w.preview->verticalScrollBar()->value();
        auto cursor = w.editor->textCursor();
        cursor.setPosition(0);
        w.editor->setTextCursor(cursor);
        QSignalSpy failure(&w.typesetter, &Typesetter::failed);
        w.editor->insertPlainText("\\definitelyNotATeXCommand\n");
        QTRY_COMPARE_WITH_TIMEOUT(failure.size(), 1, 10000);
        QVERIFY(w.typesetter.current() == initial);
        QCOMPARE(w.preview->percent(), zoom);
        QCOMPARE(w.preview->verticalScrollBar()->value(), top);
        QSignalSpy success(&w.typesetter, &Typesetter::completed);
        QTest::keyClick(w.editor, Qt::Key_Z, Qt::ControlModifier);
        QTRY_VERIFY_WITH_TIMEOUT(success.size() > 0, 10000);
        QVERIFY(w.typesetter.current() != initial);
        QCOMPARE(w.preview->percent(), zoom);
        QCOMPARE(w.preview->verticalScrollBar()->value(), top);
        QTRY_VERIFY(w.preview->drawn());
        QVERIFY(!w.findChild<QToolButton *>("buildError")->isVisible());
        w.close();
    }

    void helperRestartAndOfflineSave() {
        TestDirectory d;
        const auto root = paper(d);
        Window w(root);
        w.show();
        QTRY_VERIFY(w.project.ready());
        const auto start = w.editor->source();
        const auto id = w.activeId();
        auto cursor = w.editor->textCursor();
        cursor.setPosition(70);
        w.editor->setTextCursor(cursor);
        // The helper is private to this test's COSET_HOME and folder.
        QSignalSpy state(&w.project, &Project::stateChanged);
        QCOMPARE(QProcess::execute(Desktop::service(), {"stop", root}), 0);
        QTRY_VERIFY_WITH_TIMEOUT(!w.project.ready(), 2000);
        QVERIFY(w.editor->isReadOnly());
        QTRY_VERIFY_WITH_TIMEOUT(w.project.canEdit(), 7000);
        QCOMPARE(w.activeId(), id);
        QCOMPARE(w.editor->textCursor().position(), 70);
        QCOMPARE(w.editor->source(), start);
        w.editor->moveCursor(QTextCursor::Start);
        QTest::keyClicks(w.editor, "% hello");
        w.editor->insertPlainText("\n");
        QTRY_COMPARE(read(root + "/main.tex"), ("% hello\n" + start).toUtf8());
        QTRY_VERIFY(w.project.saved());
        QVERIFY(!state.isEmpty());
        w.close();
        QVERIFY(save(root + "/main.tex", "outside while closed\n"));
        Project reopened;
        reopened.open(root);
        QTRY_VERIFY(reopened.ready());
        QTRY_COMPARE(reopened.outsideSaves().size(), 1);
        QCOMPARE(reopened.file(id)->text, "% hello\n" + start);
        QCOMPARE(read(root + "/main.tex"), QByteArray("outside while closed\n"));
    }

    void gitOperations() {
        TestDirectory d;
        const QString root = d.filePath("Paper"), server = d.filePath("Local remote.git"),
                      peer = d.filePath("Other");
        QVERIFY(QDir().mkdir(root));
        QVERIFY(save(root + "/main.tex", "Paper.\n"));
        auto git = [](QString where, QStringList args) {
            QStringList options{"-C", where,
                                "-c", "user.name=Local peer",
                                "-c", "user.email=peer@example.invalid",
                                "-c", "commit.gpgSign=false",
                                "-c", "core.hooksPath=/dev/null"};
            return QProcess::execute(gitExecutable(), options + args) == 0;
        };
        Window w(root);
        w.show();
        QTRY_VERIFY(w.project.saved());
        auto pane = w.git;
        w.showPanel("git");
        QTRY_VERIFY(!pane->busy() && !pane->state().isEmpty());
        QVERIFY(!pane->state().value("repository").toBool());
        auto run = [&](QString op, QJsonObject fields = QJsonObject()) {
            std::optional<QJsonObject> result;
            QEventLoop loop;
            // A guard can reject a command before it gets sent. Preserve its
            // explanation instead of timing out waiting for a worker reply.
            connect(pane, &GitPanel::problem, &loop, [&](const QString &reason) {
                result = QJsonObject{{"error", reason}};
                loop.quit();
            });
            QTimer::singleShot(externalWait(9000), &loop, &QEventLoop::quit);
            QPointer<QObject> token(&loop);
            pane->execute(op, fields, [&, token](auto value) {
                if (token) {
                    result = value;
                    loop.quit();
                }
            });
            if (!result)
                loop.exec();
            return result.value_or(QJsonObject{{"error", "Git action timed out"}});
        };
        auto repo = run("init");
        QVERIFY2(repo.value("repository").toBool(), qPrintable(repo.value("error").toString()));
        auto tree = w.findChild<QTreeWidget *>("gitFiles");
        auto stage = w.findChild<QPushButton *>("stage");
        auto unstage = w.findChild<QPushButton *>("unstage");
        QVERIFY(stage && unstage && tree);
        QVERIFY(tree->topLevelItemCount() > 0);
        tree->setCurrentItem(tree->topLevelItem(0)->child(0));
        QVERIFY(stage->isEnabled());
        stage->click();
        QTRY_VERIFY_WITH_TIMEOUT(!pane->busy(), externalWait(5000));
        QCOMPARE(pane->state().value("changes").toArray().first().toObject().value("area").toString(),
                 "staged");
        tree->setCurrentItem(tree->topLevelItem(0)->child(0));
        QVERIFY(unstage->isEnabled());
        unstage->click();
        QTRY_VERIFY_WITH_TIMEOUT(!pane->busy(), externalWait(5000));
        QCOMPARE(pane->state().value("changes").toArray().first().toObject().value("area").toString(),
                 "working");
        auto file = pane->state().value("changes").toArray().first().toObject();
        auto patch = run("diff", {{"id", file.value("id")}});
        QVERIFY2(patch.value("text").toString().contains("+Paper."),
                 qPrintable(patch.value("error").toString()));
        auto index = run("index", {{"files", QJsonArray{file.value("id")}}});
        QVERIFY2(!index.contains("error"), qPrintable(index.value("error").toString()));
        QJsonObject details{
            {"message", "First draft"}, {"author", "Local writer"}, {"email", "writer@example.invalid"}};
        auto first = run("commit", details);
        QVERIFY2(!first.contains("error"), qPrintable(first.value("error").toString()));
        QCOMPARE(first.value("history").toArray().size(), 1);
        auto commit = run("diff", {{"commit", true}, {"id", first.value("head")}});
        QVERIFY(commit.value("text").toString().contains("First draft"));
        QVERIFY(git(d.path(), {"init", "--bare", "-q", "-b", "main", server}));
        QVERIFY(
            run("addRemote", {{"name", "bad"}, {"address", "https://example:token@example.invalid/paper"}})
                .contains("error"));
        auto remote = run("addRemote", {{"name", "origin"}, {"address", server}});
        QVERIFY2(!remote.contains("error"), qPrintable(remote.value("error").toString()));
        QJsonObject target{{"remote", "origin"}, {"branch", "main"}, {"track", true}};
        auto review = run("outgoing", target);
        QCOMPARE(review.value("count").toInt(), 1);
        QVERIFY(run("push", target).contains("error"));
        target["nonce"] = review.value("nonce");
        auto pushed = run("push", target);
        QVERIFY2(!pushed.contains("error"), qPrintable(pushed.value("error").toString()));
        QCOMPARE(pushed.value("tracking").toString(), "origin/main");
        QVERIFY(git(d.path(), {"clone", "-q", server, peer}));
        QVERIFY(save(peer + "/main.tex", "Incoming.\n"));
        QVERIFY(git(peer, {"commit", "-q", "-a", "-m", "Add new section"}));
        QVERIFY(git(peer, {"push", "-q"}));
        auto fetched = run("fetch", target);
        QVERIFY2(!fetched.contains("error"), qPrintable(fetched.value("error").toString()));
        QCOMPARE(fetched.value("behind").toInt(), 1);
        auto compare = [&] {
            auto info = run("incoming", target);
            info["state"] = pane->state().value("token");
            info["live"] = w.project.draft();
            info["shared"] = w.project.access().value("room");
            return info;
        };
        auto pull = compare();
        QVERIFY2(pull.value("text").toString().contains("+Incoming."),
                 qPrintable(pull.value("error").toString()));
        QCOMPARE(w.editor->source(), "Paper.\n");
        QSignalSpy applied(pane, &GitPanel::finished);
        pane->applyPull(pull);
        QTRY_VERIFY2_WITH_TIMEOUT(applied.count(), qPrintable(w.project.warning()), externalWait(5000));
        QTRY_COMPARE(w.editor->source(), QString("Incoming.\n"));
        QTRY_VERIFY_WITH_TIMEOUT(!pane->busy() && w.project.saved(), externalWait(5000));
        QCOMPARE(read(root + "/main.tex"), QByteArray("Incoming.\n"));
        QVERIFY(save(peer + "/main.tex", "Even newer.\n"));
        QVERIFY(git(peer, {"commit", "-q", "-a", "-m", "Another change"}));
        QVERIFY(git(peer, {"push", "-q"}));
        QVERIFY(!run("fetch", target).contains("error"));
        auto stale = compare();
        QVERIFY(stale.value("packet").isObject());
        Project other;
        other.open(root);
        QTRY_VERIFY(other.ready());
        QVERIFY(other.edit(w.activeId(), 0, "", "Peer. ", 1));
        QTRY_COMPARE(w.editor->source(), QString("Peer. Incoming.\n"));
        QTRY_VERIFY_WITH_TIMEOUT(!pane->busy() && w.project.saved(), externalWait(5000));
        QSignalSpy warning(pane, &GitPanel::problem);
        pane->applyPull(stale);
        QTRY_VERIFY(warning.count() > 0);
        QCOMPARE(read(root + "/main.tex"), QByteArray("Peer. Incoming.\n"));
        auto changed = run("inspect").value("changes").toArray().first().toObject();
        QVERIFY(!run("index", {{"files", QJsonArray{changed.value("id")}}}).contains("error"));
        QTest::keyClicks(w.editor, "local ");
        QTRY_VERIFY(w.project.saved());
        auto both = run("inspect");
        QCOMPARE(both.value("changes").toArray().size(), 2);
        QVERIFY(git(root, {"add", "main.tex"}));
        auto staleCommit = run("commit", details);
        QVERIFY2(staleCommit.value("error").toString().contains("Staged content changed"),
                 qPrintable(staleCommit.value("error").toString()));
        QCOMPARE(run("inspect").value("history").toArray().size(), 2);
    }

    void mergeFigures() {
        TestDirectory d;
        const QString root = d.filePath("Paper"), path = root + "/main.tex";
        QVERIFY(QDir().mkdir(root));
        QVERIFY(save(path, "\\documentclass{article}\n\\begin{document}\nFigures.\n\\end{document}\n"));
        auto git = [&](QStringList args) { return branchGit(root, args); };
        QVERIFY(git({"init", "-b", "trunk"}) != "FAILED");
        QCOMPARE(git({"config", "user.name", "Writer"}), "");
        QCOMPARE(git({"config", "user.email", "writer@example.invalid"}), "");
        QCOMPARE(git({"add", "main.tex"}), "");
        QVERIFY(git({"commit", "-m", "Initial"}) != "FAILED");
        Window w(root);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.project.saved() && !w.editor->toPlainText().isEmpty() && !w.git->busy(),
                                 externalWait(5000));
        w.branches->change("createBranch", "proof");
        QTRY_VERIFY_WITH_TIMEOUT(!w.project.draft().isEmpty(), externalWait(7500));
        const auto proof = w.project.draft();
        const auto outside = d.filePath("diagram.png");
        const auto inside = root + "/diagram.png";
        const QColor red("#b73643"), blue("#2458ba");
        auto diagram = [&](QColor color) {
            QImage plot(380, 240, QImage::Format_RGB32);
            plot.fill(Qt::white);
            QPainter paint(&plot);
            paint.setRenderHint(QPainter::Antialiasing);
            paint.setPen(QPen(QColor("#aab2bb"), 2));
            const QVector<QPoint> ring{{65, 120}, {190, 40}, {315, 120}, {190, 200}};
            for (auto v : ring)
                for (auto u : ring)
                    if (u != v && (color == red || u.x() != v.x()))
                        paint.drawLine(v, u);
            paint.setPen(Qt::NoPen);
            paint.setBrush(color);
            for (auto v : ring)
                paint.drawEllipse(v, 18, 18);
            paint.drawEllipse(QPoint(190, 120), 20, 20);
            paint.end();
            return plot.save(outside);
        };
        QVERIFY(diagram(red));
        w.projectFiles->importFiles({outside});
        QTRY_VERIFY(w.project.saved() && read(inside) == read(outside));
        QCOMPARE(git({"add", "diagram.png"}), "");
        QVERIFY(git({"commit", "-m", "Red diagram"}) != "FAILED");
        QTRY_VERIFY_WITH_TIMEOUT(!w.git->busy() && w.project.saved(), externalWait(5000));
        w.branches->change("switchBranch", "");
        QTRY_VERIFY_WITH_TIMEOUT(
            w.project.draft().isEmpty() && w.project.saved() && !QFileInfo::exists(inside), externalWait(8000));
        QVERIFY(diagram(blue));
        w.projectFiles->importFiles({outside});
        QTRY_VERIFY(w.project.saved() && read(inside) == read(outside));
        QCOMPARE(git({"add", "diagram.png"}), "");
        QVERIFY(git({"commit", "-m", "Blue diagram"}) != "FAILED");
        QTRY_VERIFY_WITH_TIMEOUT(!w.git->busy() && w.project.saved(), externalWait(5000));
        MergeDialog dialog(&w, proof, "");
        dialog.show();
        dialog.refresh();
        auto display = dialog.findChild<QTabBar *>("mergeDisplay");
        auto layer = dialog.findChild<QTabBar *>("mergeLayer");
        auto opt = dialog.findChild<QCheckBox *>("includeGit");
        auto error = dialog.findChild<QLabel *>("mergeError");
        QVERIFY(display && layer && opt && error);
        QTRY_VERIFY_WITH_TIMEOUT(!dialog.preview().isEmpty() || !error->text().isEmpty(), externalWait(5000));
        QVERIFY2(!dialog.preview().isEmpty(), qPrintable(error->text()));
        QCOMPARE(dialog.review().value("remaining").toInt(), 1);
        auto colors = [&] {
            // QSplitter raises its children and can reverse QObject order.
            // Compare what the writer sees, from left to right.
            QMap<int, QColor> found;
            for (auto image : dialog.findChildren<QLabel *>("mergeFigure")) {
                if (!image->isVisible() || image->pixmap().isNull())
                    continue;
                auto picture = image->pixmap().toImage();
                found.insert(image->mapTo(&dialog, QPoint()).x(),
                             picture.pixelColor(picture.width() / 2, picture.height() / 2));
            }
            return found.values();
        };
        const QList<QColor> both{blue, red};
        QTRY_COMPARE_WITH_TIMEOUT(colors(), both, externalWait(8000));
        if (auto capture = qEnvironmentVariable("COSET_FIGURES_CAPTURE"); !capture.isEmpty())
            QVERIFY(dialog.grab().save(capture));
        auto incoming = [&]() -> QPushButton * {
            for (auto *choice : dialog.findChildren<QPushButton *>("choosetheirs"))
                if (choice->isVisible())
                    return choice;
            return nullptr;
        };
        for (auto remaining : {0, 1, 0}) {
            QTRY_VERIFY(incoming() && incoming()->isEnabled());
            incoming()->click();
            QCOMPARE(dialog.review().value("remaining").toInt(), remaining);
        }
        display->setCurrentIndex(0);
        QTRY_COMPARE_WITH_TIMEOUT(colors(), both, externalWait(8000));
        display->setCurrentIndex(2);
        QTRY_COMPARE_WITH_TIMEOUT(colors(), QList<QColor>{red}, externalWait(8000));
        opt->setChecked(true);
        layer->setCurrentIndex(1);
        display->setCurrentIndex(1);
        QTRY_COMPARE_WITH_TIMEOUT(colors(), both, externalWait(8000));
        dialog.resolve(dialog.review().value("gitKeys").toArray().first().toString(), "ours");
        display->setCurrentIndex(2);
        QTRY_COMPARE_WITH_TIMEOUT(colors(), QList<QColor>{blue}, externalWait(8000));
        layer->setCurrentIndex(0);
        display->setCurrentIndex(0);
        display->setCurrentIndex(2);
        QTRY_COMPARE_WITH_TIMEOUT(colors(), QList<QColor>{red}, externalWait(8000));
        QCOMPARE(read(inside), read(outside));
        dialog.hide();
        QVERIFY(w.close());
    }

    void liveBranchesAndMerge() {
        TestDirectory d;
        const QString root = d.filePath("Paper"), path = root + "/main.tex";
        QVERIFY(QDir().mkdir(root));
        const auto source = [](QString phrase, QString rest = "Closing.") {
            return QString("\\documentclass{article}\n\\begin{document}\n%1\nContext.\n%2\n\\end{document}\n")
                .arg(phrase, rest);
        };
        QVERIFY(save(path, source("Original.").toUtf8()));
        auto git = [&](QStringList args) { return branchGit(root, args); };
        QVERIFY(git({"init", "-b", "trunk"}) != "FAILED");
        QCOMPARE(git({"config", "user.name", "Writer"}), "");
        QCOMPARE(git({"config", "user.email", "writer@example.invalid"}), "");
        QCOMPARE(git({"add", "main.tex"}), "");
        QVERIFY(git({"commit", "-m", "Initial"}) != "FAILED");
        Window w(root);
        w.show();
        QSignalSpy failure(w.branches, &Branches::failure);
        QTRY_VERIFY_WITH_TIMEOUT(w.project.saved() && !w.editor->toPlainText().isEmpty() && !w.git->busy(),
                                 externalWait(5000));
        w.branches->change("createBranch", "proof");
        QTRY_VERIFY_WITH_TIMEOUT(!w.project.draft().isEmpty() || !failure.isEmpty(), externalWait(7500));
        QVERIFY2(failure.isEmpty(), failure.isEmpty() ? "" : qPrintable(failure.last().first().toString()));
        const auto proof = w.project.draft();
        QTRY_VERIFY_WITH_TIMEOUT(w.project.saved() && !w.git->busy() && !w.editor->isReadOnly(),
                                 externalWait(5000));
        QCOMPARE(w.branches->name(proof), "proof");
        QCOMPARE(git({"branch", "--show-current"}), "proof");
        auto replace = [&](QString before, QString after) {
            const auto idx = w.editor->toPlainText().indexOf(before);
            QVERIFY(idx >= 0);
            w.editor->selectRaw(idx, idx + before.size());
            w.editor->insertPlainText(after);
        };
        replace("Original.", "Proof.");
        QTRY_VERIFY(w.project.saved() && read(path) == source("Proof.").toUtf8());
        QVERIFY(git({"commit", "-am", "Proof"}) != "FAILED");
        const auto right = git({"rev-parse", "HEAD"});
        QTRY_VERIFY_WITH_TIMEOUT(!w.git->busy() && w.project.saved(), externalWait(5000));
        w.branches->change("switchBranch", "");
        QTRY_VERIFY_WITH_TIMEOUT(w.project.draft().isEmpty() || !failure.isEmpty(), externalWait(7500));
        QVERIFY2(failure.isEmpty(), failure.isEmpty() ? "" : qPrintable(failure.last().first().toString()));
        QTRY_VERIFY_WITH_TIMEOUT(w.project.saved() && w.editor->toPlainText() == source("Original.") &&
                                     !w.git->busy() && !w.editor->isReadOnly(),
                                 externalWait(5000));
        QCOMPARE(git({"branch", "--show-current"}), "trunk");
        replace("Original.", "Main.");
        QTRY_VERIFY(w.project.saved() && read(path) == source("Main.").toUtf8());
        QVERIFY(git({"commit", "-am", "Main"}) != "FAILED");
        const auto left = git({"rev-parse", "HEAD"});
        QTRY_VERIFY_WITH_TIMEOUT(!w.git->busy() && w.project.saved(), externalWait(5000));
        MergeDialog dialog(&w, proof, "");
        dialog.show();
        auto error = dialog.findChild<QLabel *>("mergeError");
        auto submit = dialog.findChild<QPushButton *>("applyMerge");
        auto previews = dialog.findChild<Preview *>("mergePreview");
        auto opt = dialog.findChild<QCheckBox *>("includeGit");
        auto layer = dialog.findChild<QTabBar *>("mergeLayer");
        QVERIFY(error && submit && opt && layer && previews);
        dialog.refresh();
        QTRY_VERIFY_WITH_TIMEOUT(!dialog.preview().isEmpty() || !error->text().isEmpty(), externalWait(5000));
        QVERIFY2(!dialog.preview().isEmpty(), qPrintable(error->text()));
        QCOMPARE(dialog.review().value("remaining").toInt(), 1);
        QVERIFY(!submit->isEnabled());
        QVERIFY(!opt->isChecked());
        auto key = dialog.review().value("liveKeys").toArray().first().toString();
        QVERIFY(!key.isEmpty());
        if (auto capture = qEnvironmentVariable("COSET_MERGE_CAPTURE"); !capture.isEmpty()) {
            QTest::qWait(100);
            QVERIFY(dialog.grab().save(capture));
        }
        dialog.resolve(key, "draft", "Joint.\n");
        QTest::qWait(155);
        QVERIFY(!submit->isEnabled());
        dialog.resolve(key, "edit", "Joint.\n");
        QTRY_VERIFY_WITH_TIMEOUT(submit->isEnabled(), externalWait(5000));
        // A coauthor can still edit while a modal review is open.
        replace("Closing.", "Later.");
        QTRY_VERIFY(w.project.saved() && read(path) == source("Main.", "Later.").toUtf8());
        QTRY_VERIFY(!submit->isEnabled());
        dialog.submit();
        QCOMPARE(git({"rev-parse", "HEAD"}), left);
        const auto token = dialog.preview().value("token");
        dialog.refresh();
        QTRY_VERIFY_WITH_TIMEOUT(dialog.preview().value("token") != token, externalWait(5000));
        if (dialog.review().value("remaining").toInt() > 0) {
            key = dialog.review().value("liveKeys").toArray().first().toString();
            dialog.resolve(key, "edit", "Joint.\n");
        }
        QTRY_VERIFY_WITH_TIMEOUT(submit->isEnabled(), externalWait(5000));
        auto pdf = dialog.findChild<QCheckBox *>("mergePDF");
        QVERIFY(pdf);
        pdf->setChecked(true);
        QTRY_VERIFY_WITH_TIMEOUT(previews->pageCount() == 1 || !error->text().isEmpty(), previewTimeout);
        QVERIFY2(previews->pageCount() == 1, qPrintable(error->text()));
        QTRY_VERIFY_WITH_TIMEOUT(w.typesetter.current() && pdfText(w.typesetter.current()).contains("Main."), externalWait(5000));
        QVERIFY(!pdfText(w.typesetter.current()).contains("Joint."));
        QVERIFY(opt->isEnabled());
        opt->setChecked(true);
        QVERIFY(!submit->isEnabled());
        layer->setCurrentIndex(1);
        auto gitKey = dialog.review().value("gitKeys").toArray().first().toString();
        QVERIFY(!gitKey.isEmpty());
        QCOMPARE(dialog.review()
                     .value("files")
                     .toArray()
                     .first()
                     .toObject()
                     .value("paper")
                     .toObject()
                     .value(gitKey)
                     .toString(),
                 "Joint.\n");
        dialog.resolve(gitKey, "theirs");
        QTRY_VERIFY_WITH_TIMEOUT(submit->isEnabled(), externalWait(5000));
        QSignalSpy applied(&dialog, &MergeDialog::applied);
        submit->click();
        QTRY_VERIFY_WITH_TIMEOUT(!applied.isEmpty() || !error->text().isEmpty(), externalWait(9000));
        QVERIFY2(!applied.isEmpty(), qPrintable(error->text()));
        QTRY_VERIFY(w.project.saved() && w.editor->toPlainText() == source("Joint.", "Later."));
        QCOMPARE(read(path), source("Joint.", "Later.").toUtf8());
        QCOMPARE(git({"log", "-1", "--format=%P"}), left + " " + right);
        QCOMPARE(git({"show", "HEAD:main.tex"}), source("Proof.").trimmed());
        QCOMPARE(git({"diff", "--cached"}), "");
        QCOMPARE(git({"rev-parse", "proof"}), right);
        QVERIFY(!dialog.isVisible());
        const auto commit = git({"rev-parse", "HEAD"});
        HistoryDialog history(&w, HistoryDialog::Timeline);
        history.show();
        history.refresh();
        auto revert = history.findChild<QPushButton *>("revertMerge");
        QTRY_VERIFY(revert && revert->isVisible() && revert->isEnabled());
        QSignalSpy undone(&history, &HistoryDialog::restored);
        QTimer::singleShot(60, &history, [] {
            if (auto msg = qobject_cast<QMessageBox *>(QApplication::activeModalWidget()))
                msg->button(QMessageBox::Yes)->click();
        });
        revert->click();
        QTRY_COMPARE_WITH_TIMEOUT(undone.size(), 1, externalWait(5000));
        QTRY_COMPARE(w.editor->source(), source("Main.", "Later."));
        QTRY_VERIFY(w.project.saved());
        QCOMPARE(git({"rev-parse", "HEAD"}), commit);
        QVERIFY(w.close());
    }

    void automaticOutsideReview() {
        TestDirectory d;
        const auto root = paper(d), path = root + "/main.tex", other = root + "/aaa.tex";
        const auto live = read(path), second = "% Second\n" + live;
        auto first = live;
        first.replace("\\begin{proposition}", "\\begin{proposition}[Equality of cosets]");
        first.replace("Now $b", "Conversely, $b");
        first.replace("The distinct left cosets", "The left cosets");
        const auto delay = Features::call({{"feature", "history"}, {"op", "outsidePrompt"}})["delay"].toInt();
        QVERIFY(delay > 0);
        Window w(root);
        w.resize(1020, 675);
        w.show();
        QTRY_VERIFY(w.project.saved() && w.editor->source().toUtf8() == live);
        QDialog blocker(&w);
        blocker.open();
        QTRY_VERIFY(QApplication::activeModalWidget() == &blocker);
        QVERIFY(save(path, first));
        w.project.flush();
        QTRY_COMPARE(w.project.outsideSaves().size(), 1);
        auto current = [&] { return w.findChild<OutsideDialog *>(); };
        QTest::qWait(delay + 200);
        QVERIFY(!current());
        blocker.reject();
        w.activateWindow();
        QTRY_VERIFY(w.isActiveWindow());
        QTest::qWait(delay / 2);
        QTest::keyClick(w.editor, Qt::Key_Shift);
        QTest::qWait(delay * 3 / 4);
        QVERIFY(!current());
        QTRY_VERIFY(current() && current()->comparison()["externalText"].toString().toUtf8() == first);
        auto *later = current()->findChild<QPushButton *>("reviewLater");
        QVERIFY(later && later->isVisible());
        auto *all = current()->findChild<QPushButton *>("checkAll");
        auto *choose = current()->findChild<QPushButton *>("chooseChanges");
        auto *primary = current()->findChild<QPushButton *>("adopt");
        QTRY_VERIFY(choose && choose->isVisible() && primary && primary->isEnabled());
        QVERIFY(all && !all->isVisible());
        QVERIFY(!all->autoDefault() && !all->isDefault());
        QVERIFY(!primary->autoDefault() && !primary->isDefault());
        QVERIFY(!current()->findChild<QTabBar *>("changeDisplay")->isVisible());
        QVERIFY(!current()->findChild<QPushButton *>("suggestOutside")->isVisible());
        QCOMPARE(current()->findChild<QListWidget *>("diffList")->count(), 3);
        auto capture = qEnvironmentVariable("COSET_OUTSIDE_PREVIEW");
        if (!capture.isEmpty())
            QVERIFY(current()->grab().save(capture + "/overview.png"));
        QVERIFY(later->isDefault());
        QTest::keyClick(current()->focusWidget() ? current()->focusWidget() : current(), Qt::Key_Return);
        QTRY_VERIFY(!current());
        w.activateWindow();
        w.project.flush();
        QTest::qWait(delay * 2);
        QVERIFY(!current());
        QCOMPARE(read(path), first);
        QCOMPARE(w.editor->source().toUtf8(), live);
        auto *review = w.findChild<QPushButton *>("review");
        QVERIFY(review && review->isVisible() && review->isEnabled());
        if (!capture.isEmpty())
            QVERIFY(w.grab().save(capture + "/later.png"));

        QVERIFY(save(path, second));
        w.project.flush();
        QTRY_VERIFY(current() && current()->comparison()["externalText"].toString().toUtf8() == second);
        auto *panel = current();
        auto *diff = panel->findChild<Changes *>();
        QTRY_VERIFY(diff && diff->selectable());
        QVERIFY(diff->edits().isEmpty());
        panel->findChild<QPushButton *>("chooseChanges")->click();
        QTRY_VERIFY(panel->findChild<QPushButton *>("checkAll")->isVisible());
        QVERIFY(panel->findChild<QPushButton *>("reviewLater")->isDefault());
        diff->selectAll(true);
        auto *apply = panel->findChild<QPushButton *>("adopt");
        QTRY_VERIFY(apply->isEnabled());
        QVERIFY(save(other, "% Another file\n"));
        w.project.flush();
        auto *files = panel->findChild<QTreeWidget *>("outsideFiles");
        QTRY_VERIFY(files->isVisible() && files->topLevelItemCount() == 2);
        QCOMPARE(current(), panel);
        QCOMPARE(w.findChildren<OutsideDialog *>().size(), 1);
        QVERIFY(files->currentItem()->text(0).startsWith("main.tex"));
        QCOMPARE(diff->edits().size(), 1);
        QVERIFY(apply->isEnabled());
        if (!capture.isEmpty())
            QVERIFY(panel->grab().save(capture + "/several.png"));
        QVERIFY(save(path, first));
        w.project.flush();
        QTRY_VERIFY(!apply->isEnabled());
        QCOMPARE(panel->comparison()["externalText"].toString().toUtf8(), second);
        panel->refresh();
        QTRY_VERIFY(panel->comparison()["externalText"].toString().toUtf8() == first && diff->ready());
        QVERIFY(diff->edits().isEmpty());
        QVERIFY(!panel->findChild<QPushButton *>("checkAll")->isVisible() && apply->isEnabled());
        panel->reject();
        QTRY_VERIFY(!current());
        w.activateWindow();
        QTest::qWait(delay + 200);
        QVERIFY(!current());
        auto *status = w.findChild<QToolButton *>("saveStatus");
        QVERIFY(status && status->accessibleName() == "Review external changes");
        status->click();
        QTRY_VERIFY(current() && current()->comparison()["path"] == "main.tex");
        auto *defer = current()->findChild<QPushButton *>("reviewLater");
        QVERIFY(defer && defer->isEnabled());
        defer->click();
        QTRY_VERIFY(!current());
        QCOMPARE(w.editor->source().toUtf8(), live);
        QVERIFY(w.close());
    }

    void partialOutsideSave() {
        TestDirectory d;
        const auto root = d.filePath("Paper"), path = root + "/main.tex";
        QVERIFY(QDir().mkdir(root));
        const QString base = "\\documentclass{article}\n\\begin{document}\nA 🌲 grows.\nMiddle.\nOn the "
                             "other side.\n\\end{document}\n";
        QString outside = QString(base).replace("grows", "grew").replace("other", "opposite");
        QVERIFY(save(path, base.toUtf8()));
        Window w(root);
        w.show();
        QTRY_VERIFY(w.project.saved() && w.editor->source() == base);
        QVERIFY(save(path, outside.toUtf8()));
        w.project.flush();
        QTRY_COMPARE(w.project.outsideSaves().size(), 1);
        OutsideDialog review(&w);
        review.show();
        review.refresh();
        auto diff = review.findChild<Changes *>();
        auto list = review.findChild<QListWidget *>("diffList");
        auto apply = review.findChild<QPushButton *>("adopt");
        auto suggest = review.findChild<QPushButton *>("suggestOutside");
        auto display = review.findChild<QTabBar *>("changeDisplay");
        QVERIFY(diff && list && apply && suggest && display);
        QTRY_VERIFY(diff->ready());
        QCOMPARE(list->count(), 2);
        QTextDocument sample;
        QTextCursor rendered(&sample);
        CosetUi::appendHunk(rendered, list->item(0)->data(Qt::UserRole).toJsonObject(), false);
        QCOMPARE(sample.find("ows").charFormat().fontWeight(), int(QFont::Bold));
        QCOMPARE(sample.find("ew").charFormat().fontWeight(), int(QFont::Bold));
        QVERIFY(sample.find("gr").charFormat().fontWeight() < QFont::Bold);
        QVERIFY(sample.toPlainText().contains("− A 🌲 grows.\n+ A 🌲 grew.\n"));
        auto choose = review.findChild<QPushButton *>("chooseChanges");
        auto keep = review.findChild<QPushButton *>("keep");
        QVERIFY(choose && choose->isVisible() && keep && keep->isVisible());
        QCOMPARE(choose->text(), "Choose Changes…");
        QCOMPARE(keep->text(), "Ignore Changes");
        QCOMPARE(apply->text(), "Apply Changes");
        QVERIFY(apply->isEnabled() && !suggest->isVisible() && !display->isVisible());
        QVERIFY(!(list->item(0)->flags() & Qt::ItemIsUserCheckable));
        if (auto capture = qEnvironmentVariable("COSET_OUTSIDE_PREVIEW"); !capture.isEmpty())
            QVERIFY(review.grab().save(capture + "/whole.png"));
        choose->click();
        QCOMPARE(choose->text(), "Back");
        QVERIFY(!keep->isVisible() && display->isVisible() && suggest->isVisible());
        QVERIFY(!apply->isEnabled());
        auto r = list->visualItemRect(list->item(0));
        QTest::mouseClick(list->viewport(), Qt::LeftButton, Qt::NoModifier, r.topLeft() + QPoint(13, 17));
        QTRY_VERIFY(apply->isEnabled());
        QCOMPARE(diff->edits().size(), 1);
        auto expected = QString(base).replace("grows", "grew");
        QCOMPARE(diff->patch().value("result").toString(), expected);
        if (auto capture = qEnvironmentVariable("COSET_OUTSIDE_CAPTURE"); !capture.isEmpty())
            QVERIFY(review.grab().save(capture));
        display->setCurrentIndex(3);
        QCOMPARE(review.findChild<QPlainTextEdit *>("versionSource")->toPlainText(), expected);
        choose->click();
        QVERIFY(!display->isVisible() && keep->isVisible() && list->isVisible());
        QVERIFY(!(list->item(0)->flags() & Qt::ItemIsUserCheckable));
        QCOMPARE(apply->text(), "Apply Changes");
        choose->click();
        QCOMPARE(list->item(0)->checkState(), Qt::Checked);
        QCOMPARE(list->item(1)->checkState(), Qt::Unchecked);
        QCOMPARE(diff->edits().size(), 1);
        auto start = base.indexOf("other");
        w.editor->selectRaw(start, start + 5);
        w.editor->insertPlainText("far");
        QTRY_VERIFY(w.project.saved() && apply->isEnabled());
        QCOMPARE(read(path), outside.toUtf8());
        QSignalSpy resolved(&review, &OutsideDialog::resolved);
        apply->click();
        QTRY_COMPARE(resolved.size(), 1);
        expected.replace("other", "far");
        QTRY_COMPARE(w.editor->source(), expected);
        QTRY_COMPARE(read(path), expected.toUtf8());
        QVERIFY(w.project.outsideSaves().isEmpty());
        QVERIFY(save(path, QString(expected).replace("far", "next").toUtf8()));
        w.project.flush();
        QTRY_COMPARE(w.project.outsideSaves().size(), 1);
        review.show();
        review.refresh();
        QTRY_VERIFY(diff->ready());
        choose->click();
        diff->selectAll(true);
        QTRY_VERIFY(suggest->isEnabled());
        // The external editor saves again after the writer checked a passage.
        auto second = QString(expected).replace("far", "sunny");
        QVERIFY(save(path, second.toUtf8()));
        w.project.flush();
        QTRY_VERIFY(!suggest->isEnabled() && !review.findChild<QPushButton *>("keep")->isEnabled());
        review.resolve("suggest");
        QCOMPARE(resolved.size(), 1);
        QCOMPARE(read(path), second.toUtf8());
        QCOMPARE(w.editor->source(), expected);
        QTRY_VERIFY(review.findChild<QTreeWidget *>("outsideFiles") && w.project.saved());
        review.refresh();
        QTRY_VERIFY(diff->ready() && diff->replacement() == second);
        choose->click();
        diff->selectAll(true);
        QTRY_VERIFY(suggest->isEnabled());
        suggest->click();
        QTRY_COMPARE(resolved.size(), 2);
        QTRY_VERIFY(w.project.saved() && w.project.outsideSaves().isEmpty());
        QTRY_COMPARE(read(path), expected.toUtf8());
        QTRY_VERIFY(!w.project.file(w.activeId())->threads.isEmpty());
        QCOMPARE(w.project.file(w.activeId())->approved, expected);
        w.project.setSuggestionsVisible(true);
        QTRY_COMPARE(w.editor->source(), second);
        QVERIFY(w.close());
    }

    void fileHistoryAndLineAuthors() {
        TestDirectory d;
        const auto root = d.filePath("Paper"), path = root + "/main.tex";
        QVERIFY(QDir().mkdir(root));
        const QString base =
            "\\documentclass{article}\n\\begin{document}\nA 🌲 grows.\nMiddle.\nClosing.\n\\end{document}\n";
        QVERIFY(save(path, base.toUtf8()));
        Window w(root);
        w.show();
        QTRY_VERIFY(w.project.saved() && w.editor->source() == base);
        auto replace = [&](QString before, QString after) {
            int start = w.editor->source().indexOf(before);
            QVERIFY(start >= 0);
            w.editor->newGroup();
            w.editor->selectRaw(start, start + before.size());
            w.editor->insertPlainText(after);
        };
        auto id = w.activeId();
        auto authors = w.findChild<QAction *>("showAuthors");
        QVERIFY(authors);
        authors->setChecked(true);
        replace("grows", "grew");
        QTRY_VERIFY(w.project.saved() && read(path).contains("grew"));
        const auto first = w.editor->source();
        replace("Closing", "Last");
        QTRY_VERIFY(w.project.saved() && read(path).contains("Last"));
        const auto second = w.editor->source();
        QTRY_VERIFY(!w.editor->contributors(2).isEmpty() && !w.editor->contributors(4).isEmpty());
        auto credit = w.editor->contributors(2).first().toObject();
        auto seq = credit.value("seq").toInt();
        QVERIFY(seq > 0);
        QVERIFY(seq != w.editor->contributors(4).first().toObject().value("seq").toInt());
        auto margin = w.findChild<QWidget *>("lineNumbers");
        QVERIFY(margin && margin->width() > 90);
        w.editor->selectRaw(first.indexOf("grew"), first.indexOf("grew"));
        QTest::mouseClick(margin, Qt::LeftButton, Qt::NoModifier,
                          QPoint(16, w.editor->cursorRect().center().y()));
        if (w.editor->contributors(2).size() > 1) {
            auto menu = qobject_cast<QMenu *>(QApplication::activePopupWidget());
            QVERIFY(menu && !menu->actions().isEmpty());
            QCOMPARE(menu->actions().first()->text(), credit.value("title").toString());
            menu->actions().first()->trigger();
            menu->close();
        }
        QTRY_VERIFY(w.findChild<HistoryDialog *>("fileVersions"));
        auto h = w.findChild<HistoryDialog *>("fileVersions");
        auto diff = h->findChild<Changes *>();
        auto session = h->findChild<QCheckBox *>("sessions");
        auto basis = h->findChild<QComboBox *>("historyBasis");
        auto list = h->findChild<QTreeWidget *>("versions");
        QVERIFY(diff && basis && list && session);
        QTRY_VERIFY(diff->ready());
        QCOMPARE(h->selected().value("seq").toInt(), seq);
        QCOMPARE(diff->initial(), base);
        QCOMPARE(diff->replacement(), first);
        QVERIFY(!diff->selectable());
        session->setChecked(true);
        QTRY_VERIFY(diff->ready() && h->selected().value("count").toInt() == 2);
        QCOMPARE(diff->initial(), base);
        QCOMPARE(diff->replacement(), second);
        QCOMPARE(diff->result().value("changes").toArray().size(), 2);
        auto current = list->currentItem();
        QVERIFY(current->childCount() >= 2);
        current->setExpanded(true);
        if (auto capture = qEnvironmentVariable("COSET_HISTORY_CAPTURE"); !capture.isEmpty())
            QVERIFY(h->grab().save(capture));
        list->setCurrentItem(current->child(0));
        QTRY_VERIFY(diff->ready());
        QCOMPARE(diff->initial(), first);
        QCOMPARE(diff->replacement(), second);
        QCOMPARE(diff->result().value("changes").toArray().size(), 1);
        list->setCurrentItem(current->child(1));
        QTRY_VERIFY(diff->ready());
        QCOMPARE(diff->initial(), base);
        QCOMPARE(diff->replacement(), first);
        QSignalSpy copied(h, &HistoryDialog::copied);
        h->saveCopy();
        QTRY_COMPARE(copied.size(), 1);
        auto saved = copied.first().first().toString();
        QVERIFY(saved.startsWith(w.project.storage() + "/Recovered/"));
        QCOMPARE(read(saved), first.toUtf8());
#ifdef Q_OS_WIN
        QVERIFY(WindowsTest::privateFile(saved));
        QVERIFY(WindowsTest::privateFile(QFileInfo(saved).absolutePath()));
#else
        QVERIFY(!(QFileInfo(saved).permissions() & (QFileDevice::ReadGroup | QFileDevice::ReadOther)));
#endif
        basis->setCurrentIndex(1);
        QTRY_VERIFY(diff->ready() && diff->selectable());
        auto restore = h->findChild<QPushButton *>("restoreSelection");
        QCOMPARE(diff->initial(), second);
        diff->selectAll(true);
        QTRY_VERIFY(restore->isEnabled());
        replace("Middle", "Changed");
        QTRY_VERIFY(w.project.saved() && !restore->isEnabled());
        h->refresh();
        QTRY_VERIFY(diff->ready() && list->currentItem());
        auto group = list->currentItem();
        group->setExpanded(true);
        QTRY_VERIFY(group->childCount() >= 3);
        list->setCurrentItem(group->child(2));
        QTRY_VERIFY(diff->ready() && diff->selectable() && diff->replacement() == first);
        QCOMPARE(diff->initial(), w.editor->source());
        diff->selectAll(true);
        QTRY_VERIFY(restore->isEnabled());
        QSignalSpy restored(h, &HistoryDialog::restored);
        QTimer::singleShot(60, h, [] {
            if (auto msg = qobject_cast<QMessageBox *>(QApplication::activeModalWidget()))
                msg->button(QMessageBox::Yes)->click();
        });
        restore->click();
        QTRY_COMPARE(restored.size(), 1);
        QTRY_COMPARE(w.editor->source(), first);
        QTRY_VERIFY(w.project.saved() && read(path) == first.toUtf8());
        authors->setChecked(false);
        QVERIFY(w.editor->contributors(2).isEmpty());
        QVERIFY(w.close());
    }

    void projectHistoryAndReviewPoint() {
        TestDirectory d;
        const auto root = d.filePath("Paper"), path = root + "/main.tex";
        QVERIFY(QDir().mkdir(root));
        const QString base =
            "\\documentclass{article}\n\\begin{document}\n\\section{Maps}\nStart.\n\\end{document}\n";
        QVERIFY(save(path, base.toUtf8()));
        QVERIFY(save(root + "/refs.bib", "@book{notes,title={Notes}}\n"));
        Window w(root);
        w.show();
        QTRY_VERIFY(w.project.saved() && w.editor->source() == base);
        auto replace = [&](QString before, QString after) {
            int start = w.editor->source().indexOf(before);
            QVERIFY(start >= 0);
            w.editor->newGroup();
            w.editor->selectRaw(start, start + before.size());
            w.editor->insertPlainText(after);
        };
        {
            HistoryDialog first(&w, HistoryDialog::CatchUp);
            first.show();
            first.refresh();
            QTRY_VERIFY(!first.point().isEmpty());
            auto mark = first.findChild<QPushButton *>("markReviewed");
            QTRY_VERIFY(mark->isEnabled());
            QSignalSpy saved(&first, &HistoryDialog::reviewed);
            mark->click();
            QTRY_COMPARE(saved.size(), 1);
            QVERIFY(!first.savedPoint().isEmpty());
        }
        replace("Start.", "Middle.");
        QTRY_VERIFY(w.project.saved() && read(path).contains("Middle."));
        const auto middle = w.editor->source();
        {
            HistoryDialog catchup(&w, HistoryDialog::CatchUp);
            catchup.show();
            catchup.refresh();
            auto diff = catchup.findChild<Changes *>();
            QTRY_VERIFY(diff->ready());
            QCOMPARE(diff->initial(), base);
            QCOMPARE(diff->replacement(), middle);
            QVERIFY(!diff->selectable());
            const auto heads = catchup.point().value("version");
            replace("Middle.", "Later.");
            QTRY_VERIFY(w.project.saved() && read(path).contains("Later."));
            QCOMPARE(diff->replacement(), middle);
            QSignalSpy saved(&catchup, &HistoryDialog::reviewed);
            catchup.bookmark();
            QTRY_COMPARE(saved.size(), 1);
            QCOMPARE(QJsonDocument::fromJson(catchup.savedPoint()).object().value("version"), heads);
        }
        auto later = w.editor->source();
        {
            HistoryDialog again(&w, HistoryDialog::CatchUp);
            again.show();
            again.refresh();
            auto diff = again.findChild<Changes *>();
            QTRY_VERIFY(diff->ready());
            QCOMPARE(diff->initial(), middle);
            QCOMPARE(diff->replacement(), later);
            auto first = diff->result().value("changes").toArray().first().toObject();
            QVERIFY(first.value("passage").toString().contains("Maps"));
            emit diff->activate(first);
            QTRY_VERIFY(!again.isVisible());
            QVERIFY(w.editor->textCursor().selectedText().contains("Later"));
        }
        HistoryDialog timeline(&w, HistoryDialog::Timeline);
        timeline.show();
        timeline.refresh();
        auto diff = timeline.findChild<Changes *>();
        auto basis = timeline.findChild<QComboBox *>("historyBasis");
        auto versions = timeline.findChild<QTreeWidget *>("versions");
        auto files = timeline.findChild<QComboBox *>("versionFiles");
        QTRY_VERIFY(diff->ready());
        QCOMPARE(files->count(), 2);
        QCOMPARE(diff->replacement(), later);
        QCOMPARE(diff->initial(), base);
        QCOMPARE(timeline.selected().value("count").toInt(), 2);
        auto group = versions->currentItem();
        group->setExpanded(true);
        QTRY_VERIFY(group->childCount() >= 2 && group->child(1)->data(0, Qt::UserRole).isValid());
        versions->setCurrentItem(group->child(1));
        QTRY_VERIFY(diff->ready());
        QCOMPARE(diff->initial(), base);
        QCOMPARE(diff->replacement(), middle);
        auto name = timeline.selected().value("version");
        timeline.nameVersion("To discuss", false);
        QTRY_VERIFY(diff->ready() && timeline.selected().value("kind") == "named");
        QCOMPARE(timeline.selected().value("version"), name);
        QCOMPARE(timeline.selected().value("title").toString(), "To discuss");
        QCOMPARE(diff->initial(), later);
        QCOMPARE(diff->replacement(), middle);
        QVERIFY(diff->selectable());
        auto named = timeline.findChild<QCheckBox *>("namedOnly");
        named->setChecked(true);
        QTRY_VERIFY(diff->ready() && timeline.selected().value("kind") == "named");
        QSignalSpy exported(&w.project, &Project::exported);
        auto saveFolder = timeline.findChild<QAction *>("saveVersion_folder");
        QVERIFY(saveFolder && timeline.findChild<QAction *>("saveVersion_archive"));
        QSignalSpy folderSaved(&timeline, &HistoryDialog::copied);
        saveFolder->trigger();
        QTRY_COMPARE_WITH_TIMEOUT(folderSaved.size(), 1, 9000);
        const auto copy = folderSaved.constFirst().constFirst().toString();
        QVERIFY(QDir(copy).absolutePath().startsWith(w.project.storage() + "/Recovered/"));
        QCOMPARE(read(copy + "/main.tex"), middle.toUtf8());
        QCOMPARE(read(path), later.toUtf8());
        auto zip = d.filePath("Middle.zip");
        timeline.exportVersion(zip);
        QTRY_COMPARE_WITH_TIMEOUT(exported.size(), 1, 9000);
#ifdef Q_OS_WIN
        const auto extracted = d.filePath("Extracted");
        QCOMPARE(QProcess::execute(Desktop::service(), {"import-paper", zip, extracted}), 0);
        QCOMPARE(read(extracted + "/main.tex"), middle.toUtf8());
#else
        QProcess reader;
        reader.start("/usr/bin/unzip", {"-p", zip, "*main.tex"});
        QVERIFY(reader.waitForFinished(4500));
        QCOMPARE(reader.readAllStandardOutput(), middle.toUtf8());
#endif
        QCOMPARE(read(path), later.toUtf8());
        auto restore = timeline.findChild<QPushButton *>("restoreFile");
        QTRY_VERIFY(restore->isEnabled());
        QSignalSpy done(&timeline, &HistoryDialog::restored);
        QTimer::singleShot(60, &timeline, [] {
            if (auto msg = qobject_cast<QMessageBox *>(QApplication::activeModalWidget()))
                msg->button(QMessageBox::Yes)->click();
        });
        restore->click();
        QTRY_COMPARE(done.size(), 1);
        QTRY_VERIFY(w.project.saved() && read(path) == middle.toUtf8());
        QVERIFY(w.close());
    }

    void fileOperations() {
        TestDirectory d;
        const auto root = d.filePath("Paper");
        QVERIFY(QDir().mkdir(root));
        const QByteArray tex = "\\documentclass{article}\n\\begin{document}\nPaper.\n\\end{document}\n";
        QVERIFY(save(root + "/main.tex", tex));
        QVERIFY(save(root + "/.cosetignore", "private/\n"));
        Window w(root);
        w.show();
        auto files = w.projectFiles;
        QSignalSpy failure(files, &ProjectFiles::issue);
        QTRY_VERIFY(w.project.saved());
        const auto main = w.activeId();
        QVERIFY(!main.isEmpty());
        QVERIFY(files->create("private/notes.tex").isEmpty());
        QVERIFY(files->create("../other.tex").isEmpty());
        QVERIFY(files->create("main.tex").isEmpty());
        QCOMPARE(failure.size(), 3);
        auto included = files->create("sections/Introduction.tex", "Part.\r\n");
        QVERIFY(!included.isEmpty());
        QCOMPARE(w.activeId(), included);
        QTRY_VERIFY(w.project.saved() && read(root + "/sections/Introduction.tex") == "Part.\r\n");
        QVERIFY(!files->rename(included, "chapter.pdf"));
        QVERIFY(files->rename(included, "sections/First.tex"));
        QTRY_VERIFY(w.project.saved() && read(root + "/sections/First.tex") == "Part.\r\n");
        QVERIFY(!QFileInfo::exists(root + "/sections/Introduction.tex"));
        auto refs = d.filePath("notes.bib"), picture = d.filePath("figure.png"),
             link = d.filePath("alias.tex");
        const auto bib = QByteArray("@book{test,title={Example}}\n");
        QVERIFY(save(refs, bib));
        QImage small(40, 40, QImage::Format_RGB32);
        small.fill(Qt::darkBlue);
        QVERIFY(small.save(picture));
        QSignalSpy added(files, &ProjectFiles::imported);
        files->importFiles({refs, picture});
        QTRY_VERIFY(!files->importing() && added.size() == 2);
        QTRY_VERIFY(w.project.saved() && w.project.hasAssets() &&
                    read(root + "/figure.png") == read(picture));
        QCOMPARE(read(root + "/notes.bib"), bib);
        // A Windows hard link also makes the original ineligible for
        // import. Keep the second name only for the rejection check.
        QVERIFY(linkFile(refs, link));
        files->importFiles({link});
        QTRY_VERIFY(!files->importing());
        QVERIFY(!QFileInfo::exists(root + "/alias.tex"));
        QVERIFY(QFile::remove(link));
        QCOMPARE(added.size(), 2);
        files->importFiles({refs});
        QTRY_VERIFY(!files->importing());
        QCOMPARE(added.size(), 2);
        QCOMPARE(failure.size(), 6);
        auto appendix = files->create("appendix.tex", QString::fromUtf8(tex).replace("Paper.", "Appendix."));
        QVERIFY(!appendix.isEmpty());
        QVERIFY(files->setMain(appendix, false));
        QTRY_VERIFY(w.project.saved() && w.project.mainId() == appendix);
        QCOMPARE(w.project.snapshot().bibliography, false);
        QTRY_VERIFY_WITH_TIMEOUT(
            w.typesetter.current() && pdfText(w.typesetter.current()).contains("Appendix."), 10000);
        auto published = w.typesetter.current();
        files->setAutomatic(false);
        w.editor->selectRaw(0, 0);
        w.editor->insertPlainText("% change\n");
        QTRY_VERIFY(w.project.saved() && read(root + "/appendix.tex").startsWith("% change"));
        QTest::qWait(320);
        QCOMPARE(w.typesetter.current(), published);
        QVERIFY(!w.typesetter.busy());
        files->setAutomatic(true);
        QTRY_VERIFY(w.typesetter.current() != published);
        QVERIFY(files->setMain(main, true));
        QTRY_VERIFY(w.project.saved());
        QTimer::singleShot(60, &w, [] {
            if (auto msg = qobject_cast<QMessageBox *>(QApplication::activeModalWidget()))
                msg->findChild<QPushButton *>("confirmDelete")->click();
        });
        QVERIFY(files->remove(included));
        QTRY_VERIFY(w.project.saved() && !QFileInfo::exists(root + "/sections/First.tex"));
        QVERIFY(w.close());
        Window check(root);
        check.show();
        QTRY_VERIFY(check.project.saved());
        QCOMPARE(check.project.mainId(), main);
        QVERIFY(check.project.snapshot().bibliography);
        QCOMPARE(check.project.outsideSaves().size(), 0);
        QCOMPARE(check.project.files().size(), 4);
        QVERIFY(check.close());
    }

    void projectSearchAndRename() {
        TestDirectory d;
        const auto root = d.filePath("Paper"), path = root + "/main.tex", chapter = root + "/part.tex";
        QVERIFY(QDir().mkdir(root));
        const QString base = "\\documentclass{article}\n\\begin{document}\n\\section{Blue}\\label{sec:blue}"
                             "\nSee \\ref{sec:blue}. % \\ref{sec:blue}\n\\input{part}\n\\end{document}\n";
        const QString part = "A blue sky. 🍀 See \\ref{sec:blue} and \\cite{sec:blue}.\r\n";
        QVERIFY(save(path, base.toUtf8()));
        QVERIFY(save(chapter, part.toUtf8()));
        Window w(root);
        w.show();
        QTRY_VERIFY(w.project.saved() && w.writing->ready() && w.editor->source() == base);
        const auto main = w.activeId();
        auto panel = w.finder;
        auto at = base.indexOf("sec:blue") + 3;
        w.editor->selectRaw(at, at);
        panel->renameLabel();
        auto query = w.findChild<QLineEdit *>("projectQuery");
        auto replacement = w.findChild<QLineEdit *>("replacement");
        auto scope = w.findChild<QComboBox *>("searchScope");
        auto list = w.findChild<QTreeWidget *>("searchResults");
        auto submit = w.findChild<QPushButton *>("replaceMatches");
        QVERIFY(query && replacement && scope && list && submit);
        QCOMPARE(scope->currentIndex(), 2);
        QCOMPARE(query->text(), "sec:blue");
        replacement->setText("sec:green");
        QTRY_COMPARE(panel->result().value("rows").toArray().size(), 3);
        QVERIFY(submit->isEnabled());
        QSignalSpy applied(panel, &Search::applied);
        auto confirm = [&] {
            QTimer::singleShot(60, &w, [] {
                if (auto msg = qobject_cast<QMessageBox *>(QApplication::activeModalWidget()))
                    msg->findChild<QPushButton *>("confirmReplacement")->click();
            });
            submit->click();
        };
        confirm();
        QTRY_COMPARE(applied.size(), 1);
        QTRY_VERIFY(w.project.saved());
        QCOMPARE(read(path).count("sec:green"), 2);
        QVERIFY(read(path).contains("% \\ref{sec:blue}"));
        QVERIFY(read(chapter).contains("\\ref{sec:green} and \\cite{sec:blue}.\r\n"));
        w.history(false);
        QTRY_VERIFY(w.project.saved() && read(path) == base.toUtf8() && read(chapter) == part.toUtf8());
        panel->open(true, false);
        query->setText("blue");
        replacement->setText("new");
        QTRY_VERIFY(list->topLevelItemCount() == 2 && submit->isEnabled());
        auto r = panel->result().value("rows").toArray();
        QCOMPARE(r.size(), 7);
        w.editor->selectRaw(0, 0);
        w.editor->insertPlainText("% Blue\n");
        QTRY_VERIFY(w.project.saved() && read(path).startsWith("% Blue\n"));
        auto prior = read(path);
        confirm();
        QTest::qWait(250);
        QCOMPARE(applied.size(), 1);
        QCOMPARE(read(path), prior);
        QCOMPARE(read(chapter), part.toUtf8());
        panel->refresh();
        QTRY_COMPARE(panel->result().value("rows").toArray().size(), 8);
        for (QTreeWidgetItemIterator it(list); *it; ++it) {
            if ((*it)->parent())
                (*it)->setCheckState(0, Qt::Unchecked);
        }
        QVERIFY(!submit->isEnabled());
        for (QTreeWidgetItemIterator it(list); *it; ++it) {
            const auto v = (*it)->data(0, Qt::UserRole).toJsonObject();
            if (v.value("path") == "part.tex" && v.value("start").toInt() == 2)
                (*it)->setCheckState(0, Qt::Checked);
        }
        QVERIFY(submit->isEnabled());
        confirm();
        QTRY_COMPARE(applied.size(), 2);
        QTRY_VERIFY(w.project.saved() && read(chapter).startsWith("A new sky"));
        QCOMPARE(read(path), prior);
        QVERIFY(w.activeId() != main);
        panel->open(false, false);
        query->setText("Blue");
        QTRY_COMPARE(panel->result().value("rows").toArray().size(), 7);
        panel->advance(false);
        QCOMPARE(w.editor->textCursor().selectedText().toLower(), "blue");
        w.project.setSuggesting(true);
        panel->open(true, false, "sec:blue");
        replacement->setText("sec:proposed");
        QTRY_COMPARE(panel->result().value("rows").toArray().size(), 3);
        confirm();
        QTRY_COMPARE(applied.size(), 3);
        QTRY_VERIFY(w.project.saved());
        QCOMPARE(read(path), prior);
        auto suggestions = [&] {
            int count = 0;
            for (const auto &f : w.project.files())
                count += f.text.count("sec:proposed");
            return count;
        };
        QCOMPARE(suggestions(), 3);
        w.history(false);
        QTRY_COMPARE(suggestions(), 0);
        w.history(true);
        QTRY_COMPARE(suggestions(), 3);
        QTRY_VERIFY(w.project.saved());
        QCOMPARE(read(path), prior);
        QVERIFY(w.close());
    }

    void linkedScrolling_data() {
        QTest::addColumn<int>("windowWidth");
        QTest::newRow("default") << 1280;
        QTest::newRow("narrow") << 820;
        QTest::newRow("wide") << 1500;
    }

    void linkedScrolling() {
        QFETCH(int, windowWidth);
        TestDirectory d;
        const QString root = d.filePath("Scroll"), master = root + "/main.tex";
        QVERIFY(QDir().mkpath(root));
        QString tex = "\\documentclass{article}\n\\begin{document}\n";
        for (int i = 1; i <= 350; ++i) {
            tex += QString("Paragraph %1. The left cosets partition the group.").arg(i);
            if (i % 9 == 0)
                tex += QString(" We can choose one representative from each class.").repeated(4);
            tex += "\\par\n";
        }
        tex += "\\end{document}\n";
        QVERIFY(save(master, tex.toUtf8()));
        Window w(root);
        w.resize(windowWidth, 790);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.preview->drawn(), previewTimeout);
        QVERIFY(w.preview->pageCount() >= 7);
        auto publication = w.typesetter.current();
        QVERIFY(publication->indexed());
        auto chain = w.findChild<QToolButton *>("linkViews");
        auto menu = w.findChild<QAction *>("linkScrolling");
        QVERIFY(chain && menu && !chain->isChecked() && !menu->isChecked());
        QVERIFY(!w.findChild<QToolButton *>("holdView") && !w.findChild<QAction *>("holdPDF"));
        chain->click();
        QVERIFY(w.reading->linked() && chain->isChecked() && menu->isChecked());
        QSignalSpy observed(w.reading, &Reading::followed);
        QSignalSpy jumped(w.reading, &Reading::jumped);
        auto source = w.editor->verticalScrollBar();
        auto pdf = w.preview->verticalScrollBar();
        // Programmatic movements must never start feedback loops.
        source->setValue(12);
        QTest::qWait(70);
        QCOMPARE(observed.size(), 0);
        auto wheel = [](QWidget *viewport, int dy) {
            const auto local = viewport->rect().center();
            QWheelEvent event(local, viewport->mapToGlobal(local), {}, QPoint(0, dy), Qt::NoButton,
                              Qt::NoModifier, Qt::NoScrollPhase, false);
            QApplication::sendEvent(viewport, &event);
            QTest::qWait(25);
        };
        // A wheel tick scrolls visual rows, not paragraphs. A narrow
        // editor wraps a paragraph more often than a wide one. Exercise
        // at least 34 ticks and a whole PDF viewport in either case.
        QList<double> offsets;
        auto measure = [&] {
            auto line = w.editor->cursorForPosition(w.editor->viewport()->rect().center());
            auto hit = publication->forward("main.tex", line.blockNumber() + 1, line.positionInBlock());
            if (hit.page < 0)
                return;
            auto position = w.preview->pageRect(hit.page).top() + hit.point.y() * w.preview->factor();
            offsets << qAbs(position / w.preview->viewport()->height() - .5);
        };
        for (int i = 0; i < 245 && (i < 34 || pdf->value() <= w.preview->height()); ++i) {
            int y = pdf->value();
            wheel(w.editor->viewport(), -120);
            if (i >= 12)
                measure();
            QVERIFY2(pdf->value() >= y - 1,
                     qPrintable(QString("PDF jumped up from %1 to %2").arg(y).arg(pdf->value())));
        }
        QVERIFY(observed.size() >= 16);
        QVERIFY(pdf->value() > w.preview->height());
        // Both views should show the same text despite wrapping, initial
        // clipping at the start of the PDF, and smoothing across page breaks.
        std::sort(offsets.begin(), offsets.end());
        QVERIFY(offsets.size() >= 16);
        QVERIFY2(offsets[offsets.size() / 2] < .05,
                 qPrintable(QString("Median center offset %1").arg(offsets[offsets.size() / 2])));
        QVERIFY2(offsets.back() < .5,
                 qPrintable(
                     QString("Matching paragraph outside the PDF viewport by %1").arg(offsets.back() - .5)));
        int before = source->value();
        for (int i = 0; i < 20; i++) {
            int y = source->value();
            wheel(w.preview->viewport(), -120);
            QVERIFY2(source->value() >= y - 1,
                     qPrintable(QString("Editor jumped up from %1 to %2").arg(y).arg(source->value())));
        }
        QVERIFY(source->value() > before);
        int last = observed.size();
        QTest::qWait(270);
        QVERIFY(observed.size() <= last + 1);
        auto where = [](Preview *view, PagePosition p) {
            return view->pageRect(p.page).topLeft() + p.point * view->factor();
        };
        for (int i = 0; i < 6; ++i) {
            w.showLayout(0);
            QCoreApplication::processEvents();
            int line = 112 + i * 7;
            double height = (i % 2) ? .22 : .8;
            w.editor->jump(line, height);
            auto point = w.editor->cursorRect().center();
            auto fraction = point.y() / double(w.editor->viewport()->height());
            QVERIFY(qAbs(fraction - height) < .05);
            QTest::mouseClick(w.editor->viewport(), Qt::LeftButton, Qt::ControlModifier, point);
            QCoreApplication::processEvents();
            QCOMPARE(jumped.size(), i * 2 + 1);
            QVERIFY(w.preview->isVisible());
            const auto hit = publication->forward("main.tex", line, 0);
            QVERIFY(hit.page >= 0);
            const auto y = where(w.preview, hit).y() / w.preview->viewport()->height();
            QVERIFY2(qAbs(y - fraction) < .045,
                     qPrintable(QString("Click %1 became %2").arg(fraction).arg(y)));
            w.showLayout(2);
            QCoreApplication::processEvents();
            w.preview->align(hit.page, hit.point.y(), height);
            auto word = where(w.preview, hit);
            word.rx() += 3;
            QTest::mouseClick(w.preview->viewport(), Qt::LeftButton, Qt::ControlModifier, word.toPoint());
            QCoreApplication::processEvents();
            QCOMPARE(jumped.size(), i * 2 + 2);
            QVERIFY(w.editor->isVisible());
            QCOMPARE(w.editor->textCursor().blockNumber(), line - 1);
            QVERIFY2(qAbs(w.editor->cursorHeight() - height) < .045,
                     qPrintable(QString("PDF click %1 became %2").arg(height).arg(w.editor->cursorHeight())));
            if (i < 2) {
                // A later gesture at a different page still uses the clicked
                // height. The source cursor must stay where the jump left it.
                const auto selection = w.editor->textCursor().position();
                QTest::qWait(180);
                for (int n : {211, 235, 179, 250}) {
                    const int target = tex.indexOf(QString("Paragraph %1.").arg(n));
                    const auto away = publication->forward("main.tex", n + 2, 0);
                    const auto beforeFollow = observed.size();
                    w.reading->input(Reading::Source);
                    w.editor->keepRaw(target, height);
                    QTRY_VERIFY(observed.size() > beforeFollow);
                    const auto aligned = where(w.preview, away).y() / w.preview->viewport()->height();
                    QVERIFY2(
                        qAbs(aligned - height) < .065,
                        qPrintable(
                            QString("Follow %1 became %2 at paragraph %3").arg(height).arg(aligned).arg(n)));
                    // Laying out wrapped blocks can emit more than one
                    // source frame. Wait specifically for the return gesture.
                    const auto beforeReturn = observed.size();
                    w.reading->input(Reading::Paper);
                    w.preview->align(hit.page, hit.point.y(), height);
                    QTRY_VERIFY(observed.size() > beforeReturn);
                    // The clicked paragraph can wrap onto several editor rows.
                    double progress;
                    QCOMPARE(w.editor->lineAtHeight(height, &progress), line);
                }
                QCOMPARE(w.editor->textCursor().position(), selection);
            }
        }
        w.preview->setPercent(119);
        auto hit = publication->forward("main.tex", 146, 0);
        w.preview->align(hit.page, hit.point.y(), .5);
        auto y = pdf->value();
        menu->trigger();
        QVERIFY(!w.reading->linked() && !chain->isChecked() && !menu->isChecked());
        QCOMPARE(y, pdf->value());
        wheel(w.editor->viewport(), -120);
        QCOMPARE(y, pdf->value());
        auto offset = tex.indexOf("Paragraph 1.");
        w.editor->selectRaw(offset, offset);
        w.editor->insertPlainText("An inserted page.\\newpage\n");
        QTRY_VERIFY_WITH_TIMEOUT(w.typesetter.current() != publication && w.preview->drawn(), previewTimeout);
        QTRY_COMPARE(w.preview->percent(), 119);
        auto after = w.typesetter.current()->forward("main.tex", 147, 0);
        QCOMPARE(after.page, hit.page + 1);
        QVERIFY2(qAbs(where(w.preview, after).y() - w.preview->viewport()->height() * .5) < 4,
                 qPrintable(QString("Held line at y=%1 vs %2")
                                .arg(where(w.preview, after).y())
                                .arg(w.preview->viewport()->height() * .5)));
        if (auto file = qEnvironmentVariable("COSET_READING_CAPTURE"); !file.isEmpty())
            QVERIFY(w.grab().save(file));
        chain->click();
        QVERIFY(w.reading->linked() && menu->isChecked());
        QTRY_VERIFY(w.preview->pageNumber() <= 2);
        // Only a successful definition jump temporarily unlinks the panes.
        w.reading->toPdf(147, 0, .32, false, w.activeId());
        QVERIFY(!w.reading->linked() && !chain->isChecked() && !menu->isChecked());
        QVERIFY(Settings().value(w.projectFiles->scope() + "/link").toBool());
        w.close();
    }

    void pdfTextAndLinks() {
        TestDirectory d;
        const QString root = d.filePath("Annotated");
        QVERIFY(QDir().mkpath(root));
        const QByteArray text = R"(\documentclass{article}
\usepackage{hyperref}
\begin{document}
Glorious maps and actions.

\hyperlink{dest}{Orbit}

\href{https://example.org/paper}{Example}
\newpage
\hypertarget{dest}{Second page}

The stabilizer yields a subgroup.
\end{document}
)";
        QVERIFY(save(root + "/main.tex", text));
        Window w(root);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.preview->drawn(), previewTimeout);
        auto p = w.preview;
        QCOMPARE(p->pageCount(), 2);
        w.showLayout(2);
        QCoreApplication::processEvents();
        p->setPercent(131);
        QPdfDocument doc;
        QCOMPARE(doc.load(w.typesetter.current()->pdf), QPdfDocument::Error::None);
        auto bounds = [&](QString phrase) {
            auto index = doc.getAllText(0).text().indexOf(phrase);
            if (index < 0)
                return QRectF();
            auto rect = doc.getSelectionAtIndex(0, index, phrase.size()).boundingRectangle();
            return QRectF(p->pageRect(0).topLeft() + rect.topLeft() * p->factor(), rect.size() * p->factor());
        };
        auto viewport = p->viewport();
        const auto first = bounds("Glorious");
        QVERIFY(!first.isEmpty());
        QTest::mouseDClick(viewport, Qt::LeftButton, Qt::NoModifier, first.center().toPoint());
        QCOMPARE(p->selection(), QString("Glorious"));
        QTest::keyClick(p, Qt::Key_C, Qt::ControlModifier);
        QTRY_COMPARE(QApplication::clipboard()->text(), QString("Glorious"));
        auto phrase = bounds("maps and actions");
        QVERIFY(!phrase.isEmpty());
        auto left = QPoint(qRound(phrase.left() + 2), qRound(phrase.center().y()));
        auto right = QPoint(qRound(phrase.right() - 2), qRound(phrase.center().y()));
        QTest::mousePress(viewport, Qt::LeftButton, Qt::NoModifier, left);
        QTest::mouseMove(viewport, right);
        QTest::mouseRelease(viewport, Qt::LeftButton, Qt::NoModifier, right);
        QVERIFY2(p->selection().contains("aps and action"), qPrintable(p->selection()));
        auto orbit = bounds("Orbit");
        QVERIFY(!orbit.isEmpty());
        QTest::mouseClick(viewport, Qt::LeftButton, Qt::NoModifier, orbit.center().toPoint());
        QTRY_COMPARE(p->pageNumber(), 2);
        QVERIFY(p->hasBack());
        QTest::keyClick(p, Qt::Key_Left, Qt::AltModifier);
        QTRY_COMPARE(p->pageNumber(), 1);
        auto example = bounds("Example");
        QVERIFY(!example.isEmpty());
        bool confirmed = false;
        QTimer::singleShot(100, &w, [&] {
            if (auto box = w.findChild<QMessageBox *>()) {
                confirmed = box->informativeText() == "https://example.org/paper";
                box->reject();
            }
        });
        QTest::mouseClick(viewport, Qt::LeftButton, Qt::NoModifier, example.center().toPoint());
        QVERIFY(confirmed);
        if (QApplication::platformName() == "offscreen")
            w.activateWindow();
        p->setFocus();
        QTRY_VERIFY(p->hasFocus());
        QTest::keyClick(p, Qt::Key_F, Qt::ControlModifier);
        auto search = w.findChild<QLineEdit *>("pdfQuery");
        QTRY_VERIFY(search->isVisible());
        QTest::keyClicks(search, "stabilizer");
        QTest::keyClick(search, Qt::Key_Return);
        QTRY_COMPARE(p->pageNumber(), 2);
        QCOMPARE(p->selection(), QString("stabilizer"));
        search->selectAll();
        w.findChild<QAction *>("copySelection")->trigger();
        QTRY_COMPARE(QApplication::clipboard()->text(), QString("stabilizer"));
        auto scale = p->factor();
        search->selectAll();
        QTest::keyClicks(search, "GLORIOUS");
        QTest::keyClick(search, Qt::Key_Return);
        QTRY_COMPARE(p->pageNumber(), 1);
        QCOMPARE(p->selection(), QString("Glorious"));
        search->selectAll();
        QTest::keyClicks(search, "a subgroup.");
        QTest::keyClick(search, Qt::Key_Return, Qt::ShiftModifier);
        QTRY_COMPARE(p->pageNumber(), 2);
        QCOMPARE(p->selection(), QString("a subgroup."));
        search->selectAll();
        QTest::keyClicks(search, "Glorious");
        auto next = w.findChild<QAction *>("nextMatch");
        QVERIFY(next);
        next->trigger();
        QTRY_COMPARE(p->pageNumber(), 1);
        QCOMPARE(p->selection(), QString("Glorious"));
        QCOMPARE(p->factor(), scale);
        QTest::keyClick(search, Qt::Key_Escape);
        QTRY_VERIFY(!search->isVisible());
        QTest::keyClick(p, Qt::Key_A, Qt::ControlModifier);
        QVERIFY(p->selection().contains("Glorious") && p->selection().contains("subgroup"));
        QCOMPARE(w.editor->source().toUtf8(), text);
        QVERIFY(!w.editor->textCursor().hasSelection());
        w.close();
    }

    void frozenPdfEditions() {
        TestDirectory d;
        const auto root = paper(d);
        Window w(root);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.preview->drawn(), previewTimeout);
        const auto before = read(root + "/main.tex");
        const auto original = w.editor->source();
        const int start = original.indexOf("Cosets and index");
        QVERIFY(start > 0);
        auto &p = w.project;
        p.setSuggesting(true);
        w.editor->selectRaw(start, start + 6);
        w.editor->insertPlainText("Classes");
        QTRY_VERIFY(p.file(w.activeId())->text.contains("Classes and index"));
        p.setSuggesting(false);
        p.setSuggestionsVisible(false);
        auto editions = p.editions();
        QCOMPARE(editions.pending, 1);
        QCOMPARE(editions.included, 1);
        QCOMPARE(editions.original.files["main.tex"], before);
        QVERIFY(editions.proposed.files["main.tex"].contains("Classes and index"));
        QCOMPARE(w.editor->source(), original);
        QSignalSpy finished(w.output, &PdfOutput::finished);
        for (bool proposed : {true, false}) {
            QTimer::singleShot(30, &w, [&w, proposed] {
                if (auto box = w.findChild<QMessageBox *>("pdfEdition")) {
                    if (auto choice = box->findChild<QPushButton *>(proposed ? "proposedPDF" : "originalPDF"))
                        choice->click();
                    else
                        box->reject();
                }
            });
            w.output->request(PdfOutput::Copy);
            QVERIFY(w.output->busy());
            if (proposed) {
                w.editor->moveCursor(QTextCursor::Start);
                w.editor->insertPlainText("% Continuing to edit\n");
            }
            QTRY_VERIFY_WITH_TIMEOUT(!finished.isEmpty(), externalWait(15000));
            QVERIFY(finished.takeFirst().at(0).toBool());
            auto data = QApplication::clipboard()->mimeData()->data("application/pdf");
            QVERIFY(data.startsWith("%PDF"));
            PublicationPtr snapshot = std::make_shared<Publication>();
            snapshot->pdf = snapshot->directory.filePath("version.pdf");
            QVERIFY(save(snapshot->pdf, data));
            auto result = pdfText(snapshot);
            QVERIFY(result.contains(proposed ? "Classes and index" : "Cosets and index"));
            QVERIFY(!result.contains(proposed ? "Cosets and index" : "Classes and index"));
            QVERIFY(!p.showSuggestions());
            QString why;
            auto dest = d.filePath(proposed ? "Proposed.pdf" : "Original.pdf");
            QVERIFY(PdfOutput::save(snapshot->pdf, dest, root, PdfOutput::stamp(dest), why));
            QCOMPARE(read(dest), data);
            auto earlier = PdfOutput::stamp(dest);
            QVERIFY(save(dest, "other content"));
            QVERIFY(!PdfOutput::save(snapshot->pdf, dest, root, earlier, why));
            QCOMPARE(read(dest), QByteArray("other content"));
            auto internal = root + "/published.pdf";
            QVERIFY(!PdfOutput::save(snapshot->pdf, internal, root, PdfOutput::stamp(internal), why));
            auto linked = dest + ".link.pdf";
            QVERIFY(linkFile(dest, linked));
            QVERIFY(PdfOutput::stamp(linked).isEmpty());
            QVERIFY(QFile::remove(linked));
        }
        QCOMPARE(p.editions().pending, 1);
        QVERIFY(!QFileInfo::exists(root + "/published.pdf"));
        QTRY_VERIFY(p.saved());
        QCOMPARE(read(root + "/main.tex"), "% Continuing to edit\n" + before);
        w.close();
    }

#ifndef Q_OS_WIN
    void pdfDialogs() {
        if (qEnvironmentVariableIsEmpty("COSET_TEST_PORTAL"))
            QSKIP("Run inside the private test bus");
        const auto bus = QDBusConnection::sessionBus();
        QVERIFY(bus.interface());
        QCOMPARE(bus.interface()->serviceOwner("org.freedesktop.portal.Desktop").value(),
                 qEnvironmentVariable("COSET_TEST_PORTAL"));
        const auto initial = qApp->palette();
        Appearance appearance;
        appearance.followDesktop();
        QTRY_VERIFY(qApp->palette().color(QPalette::Base).lightness() < 100);
        TestDirectory d;
        auto paper = std::make_shared<Publication>();
        paper->pdf = d.filePath("paper.pdf");
        QVERIFY(save(paper->pdf, "%PDF-Test fixture"));
        for (auto kind : {PdfOutput::Print, PdfOutput::Email, PdfOutput::Open}) {
            auto portal = new PdfPortal(this);
            QSignalSpy reply(portal, &PdfPortal::finished);
            portal->start(kind, paper, "Paper name.pdf");
            QTRY_COMPARE_WITH_TIMEOUT(reply.size(), 1, 5000);
            QVERIFY2(reply.first().first().toString().isEmpty(),
                     qPrintable(reply.first().first().toString()));
        }
        QTRY_COMPARE(qApp->palette().color(QPalette::Base), initial.color(QPalette::Base));
    }

#endif

    void dictionarySelection() {
        const QStringList installed{"en-GB", "en-US", "fi-FI", "fil-PH", "pt-BR", "pt-PT"};
        QCOMPARE(Preferences::selectDictionary(installed, "pt_PT", "en_GB"), "pt-PT");
        QCOMPARE(Preferences::selectDictionary(installed, "fr-FR", "en_US"), "en-US");
        QCOMPARE(Preferences::selectDictionary(installed, {}, "fil"), "fil-PH");
        QCOMPARE(Preferences::selectDictionary(installed, {}, "fr_CA"), "en-US");
        QCOMPARE(Preferences::selectDictionary({"fr_FR", "en_US"}, "EN-us", "fr_FR"), "en_US");
        QVERIFY(Preferences::selectDictionary({}, {}, "en_US").isEmpty());
    }

    void settingsOnShortScreens() {
        Library library;
        QWidget owner;
        owner.show();
        const auto room = owner.screen()->availableGeometry().size();
        const auto bounded = CosetUi::fittedSize(&owner, room * 2);
        QVERIFY(bounded.width() < room.width() && bounded.height() < room.height());
        QCOMPARE(CosetUi::fittedSize(&owner, {320, 240}), QSize(320, 240));

        bool inspected = false;
        QTimer::singleShot(40, &owner, [&] {
            auto panel = owner.findChild<QDialog *>("editorSettings");
            auto close = qScopeGuard([&] {
                if (auto active = QApplication::activeModalWidget())
                    active->close();
            });
            QVERIFY(panel);
            auto fields = panel->findChild<QScrollArea *>("settingsFields");
            auto actions = panel->findChild<QDialogButtonBox *>();
            auto vim = panel->findChild<QPushButton *>("openVimSettings");
            auto account = panel->findChild<QPushButton *>("openAccountSettings");
            QVERIFY(fields && actions && vim && account);
            QVERIFY(panel->height() <= bounded.height());
            if (panel->sizeHint().height() <= bounded.height())
                QCOMPARE(fields->verticalScrollBar()->maximum(), 0);

            panel->resize(454, 390);
            QTRY_VERIFY(fields->verticalScrollBar()->maximum() > 0);
            QCOMPARE(fields->horizontalScrollBar()->maximum(), 0);
            auto box = [panel](QWidget *w) {
                return QRect(w->mapTo(panel, QPoint()), w->size());
            };
            const auto bar = box(actions);
            for (auto action : {vim, account, actions->button(QDialogButtonBox::Save),
                                actions->button(QDialogButtonBox::Cancel)}) {
                QVERIFY(action && action->isVisible());
                QVERIFY(panel->rect().contains(box(action)));
                QVERIFY(!box(fields).intersects(box(action)));
            }
            auto dictionary = fields->findChild<QComboBox *>("dictionary");
            QVERIFY(dictionary);
            fields->verticalScrollBar()->setValue(fields->verticalScrollBar()->maximum());
            QVERIFY(box(fields).contains(box(dictionary)));
            QCOMPARE(box(actions), bar);
            inspected = true;
        });
        Preferences::open(&owner);
        QVERIFY(inspected);
    }

    void preferencesAndFormatting() {
        TestDirectory d;
        const auto root = d.filePath("Writing");
        QVERIFY(QDir().mkpath(root));
        const auto source = QString::fromUtf8(R"(\documentclass{article}
\begin{document}
The group acts on this mispelleed set.
The map is a homomorphism.
\label{mispelleed}
\cite{mispelleed}
% mispelleed
$\mispelleed+x$
\texttt{mispelleed}
\end{document}
)")
                                .replace("\n", "\r\n");
        QVERIFY(save(root + "/main.tex", source.toUtf8()));
        Settings().setValue("editor/dictionary", "en_US");
        Window w(root);
        w.show();
        auto e = w.editor;
        QTRY_VERIFY(w.project.ready());
        QTRY_VERIFY(w.writing->ready());
        QTRY_VERIFY(e->hasFocus());
        QCOMPARE(e->source(), source);
        auto select = [&](QString text) {
            int at = e->source().indexOf(text);
            QVERIFY(at >= 0);
            e->selectRaw(at, at + text.size());
        };
        select("group");
        QTest::keyClick(e, Qt::Key_B, Qt::ControlModifier);
        QTRY_VERIFY(e->source().contains("The \\textbf{group} acts"));
        QCOMPARE(e->textCursor().selectedText(), "group");
        QTest::keyClick(e, Qt::Key_Z, Qt::ControlModifier);
        QTRY_COMPARE(e->source(), source);
        select("group");
        QTest::keyClick(e, Qt::Key_I, Qt::ControlModifier);
        QTRY_VERIFY(e->source().contains("The \\emph{group} acts"));
        w.history(false);
        QTRY_COMPARE(e->source(), source);
        int start = source.indexOf("The group");
        int end = source.indexOf("\\label");
        e->selectRaw(start, end);
        QTest::keyClick(e, Qt::Key_Slash, Qt::ControlModifier);
        QTRY_VERIFY(e->source().contains("\r\n% The group"));
        QVERIFY(e->source().contains("\r\n% The map"));
        QVERIFY(e->source().contains("\r\n\\label"));
        w.preferences->format("comment");
        QTRY_COMPARE(e->source(), source);
        auto later = Features::call({{"feature", "writing"},
                                     {"op", "format"},
                                     {"session", "formatTest"},
                                     {"command", "textbf"},
                                     {"id", "a"},
                                     {"text", "π🧮 proof"},
                                     {"start", 1},
                                     {"end", 3}});
        QCOMPARE(later["edit"].toObject()["text"].toString(), QString::fromUtf8("\\textbf{🧮}"));
        QCOMPARE(later["select"].toObject()["end"].toInt(), 11);
        Features::call({{"feature", "writing"}, {"op", "release"}, {"session", "formatTest"}});
        QTRY_VERIFY(w.preferences->count() > 12);
        w.project.setSuggesting(true);
        select("map");
        QTest::keyClick(e, Qt::Key_M, Qt::ControlModifier);
        QTRY_VERIFY(e->source().contains("The $map$ is"));
        QTRY_COMPARE(w.project.editions().included, 1);
        w.history(false);
        QTRY_COMPARE(e->source(), source);
        w.project.setSuggesting(false);
        QTRY_VERIFY(w.project.saved());
        QCOMPARE(read(root + "/main.tex"), source.toUtf8());
        bool opened = false;
        QTimer::singleShot(60, &w, [&] {
            auto panel = w.findChild<QDialog *>("editorSettings");
            if (!panel)
                return;
            opened = true;
            panel->findChild<QSpinBox *>("editorSize")->setValue(15);
            if (auto checks = panel->findChild<QCheckBox *>("updates/automatic"))
                checks->setChecked(false);
            for (auto key : {"editor/numbers", "editor/wrap", "editor/spelling", "writing/automatic",
                             "writing/lists", "writing/mirror"})
                panel->findChild<QCheckBox *>(key)->toggle();
            if (auto path = qEnvironmentVariable("COSET_PREFERENCES_CAPTURE"); !path.isEmpty())
                panel->grab().save(path);
            panel->accept();
        });
        w.findChild<QAction *>("preferences")->trigger();
        QVERIFY(opened);
        QCOMPARE(e->font().pointSize(), 15);
#ifdef Q_OS_WIN
        QVERIFY(!Settings().contains("updates/automatic"));
#else
        QVERIFY(!Settings().value("updates/automatic", true).toBool());
#endif
        QCOMPARE(e->lineWrapMode(), QPlainTextEdit::NoWrap);
        QVERIFY(!e->showNumbers);
        QVERIFY(!w.writing->automatic && !w.writing->lists && !w.writing->mirror);
        auto hasMark = [&](int at) {
            for (auto v : w.preferences->spelling())
                if (v.toObject()["start"].toInt() == at)
                    return true;
            return false;
        };
        auto miss = source.indexOf("mispelleed");
        QTRY_VERIFY_WITH_TIMEOUT(hasMark(miss), 4000);
        for (int p = source.indexOf("mispelleed", miss + 1); p >= 0; p = source.indexOf("mispelleed", p + 1))
            QVERIFY(!hasMark(p));
        w.preferences->replace(miss, miss + 10, "misspelled");
        QTRY_VERIFY(e->source().contains("this misspelled set"));
        w.history(false);
        QTRY_COMPARE(e->source(), source);
        QVERIFY(w.findChild<QAction *>("writing/lists"));
        w.findChild<QAction *>("writing/lists")->trigger();
        QVERIFY(w.writing->lists);
        for (auto key : {"editor/size", "editor/numbers", "editor/wrap", "editor/spelling",
                         "editor/dictionary", "writing/automatic", "writing/lists", "writing/mirror"})
            Settings().remove(key);
        Preferences::reload();
        QCOMPARE(e->lineWrapMode(), QPlainTextEdit::WidgetWidth);
        QVERIFY(e->showNumbers && w.writing->automatic && w.writing->mirror);
        w.close();
    }

    void buildDiagnostics() {
        TestDirectory d;
        const auto root = paper(d);
        Window w(root);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.preview->drawn(), previewTimeout);
        const auto anchor = w.findChild<QPushButton *>("typeset")->geometry();
        const auto zoom = w.preview->percent();
        QString id;
        for (const auto &file : w.project.files())
            if (file.path == "sections/counting.tex")
                id = file.id;
        QVERIFY(!id.isEmpty());
        w.openFile(id);
        const auto body = w.editor->source();
        const int offset = body.indexOf("Let $G=");
        QVERIFY(offset > 0);
        const int line = body.left(offset).count('\n') + 1;
        w.editor->selectRaw(offset, offset);
        w.editor->insertPlainText("\\undefinedCosetMacro ");
        w.openFile(w.project.mainId());
        auto issue = w.findChild<QToolButton *>("buildError");
        QTRY_VERIFY_WITH_TIMEOUT(issue->isVisible(), 12000);
        QCOMPARE(w.findChild<QPushButton *>("typeset")->geometry(), anchor);
        issue->click();
        auto dialog = w.findChild<QDialog *>("buildLog");
        QVERIFY(dialog);
        auto items = dialog->findChild<QTreeWidget *>("buildIssues");
        QTRY_VERIFY(items && items->isVisible() && items->topLevelItemCount() > 0);
        auto row = items->topLevelItem(0);
        QCOMPARE(row->data(0, Qt::UserRole).toString(), "sections/counting.tex");
        QCOMPARE(row->data(1, Qt::UserRole).toInt(), line);
        QVERIFY(dialog->findChild<QPlainTextEdit *>("compilerOutput")
                    ->toPlainText()
                    .contains("undefinedCosetMacro"));
        emit items->itemActivated(row, 0);
        QCOMPARE(w.activeId(), id);
        QCOMPARE(w.editor->textCursor().blockNumber(), line - 1);
        w.history(false);
        QTRY_VERIFY_WITH_TIMEOUT(!issue->isVisible(), 10000);
        QCOMPARE(w.preview->percent(), zoom);
        QCOMPARE(w.editor->source(), body);
        w.close();
    }

    void unicodeSourceNavigation() {
        // pdfTeX on Windows keeps these names in the UTF-8 recorder but
        // can write 'a', a single-byte accent and '??' in SyncTeX.
        const QStringList paths{"chapters/argument α.ltx", "chapters/Été.tex", "chapters/中文.tex"};
        Snapshot input;
        input.master = "main.tex";
        input.bibliography = false;
        QByteArray master = "\\documentclass{article}\n\\begin{document}\n";
        for (const auto &path : paths) {
            input.files[path] = "A passage in an included chapter.\n\n";
            master += "\\input{" + path.toUtf8() + "}\n\\newpage\n";
        }
        input.files[input.master] = master + "\\end{document}\n";
        Typesetter job;
        for (bool full : {false, true}) {
            job.compile(input, full);
            QTRY_VERIFY_WITH_TIMEOUT(!job.busy(), previewTimeout);
            auto result = job.current();
            QVERIFY2(result && result->indexed(), qPrintable(job.lastLog().left(500)));
            for (int page = 0; page < paths.size(); ++page) {
                const auto hit =
                    result->hit({{"op", "forward"}, {"path", paths[page]}, {"line", 1}, {"progress", .5}});
                QCOMPARE(hit.value("page").toInt(-1), page);
                const auto reverse =
                    result->hit({{"op", "reverse"}, {"page", page}, {"x", hit["x"]}, {"y", hit["y"]}});
                QCOMPARE(reverse.value("path").toString(), paths[page]);
                QCOMPARE(reverse.value("line").toInt(), 1);
            }
        }
    }

#ifdef Q_OS_WIN
    void windowsPreviewInputNames() {
        // On a Western Windows code page the two names can both appear as
        // "part-a.tex" in SyncTeX. Rotate the actual input in the document
        // body while the same cached format and scratch folders are reused.
        const QString greek = "chapters/part-α.tex", latin = "chapters/part-a.tex";
        Snapshot input;
        input.master = "main.tex";
        input.bibliography = false;
        input.files[greek] = "A passage in the first chapter.\n";
        input.files[latin] = "Text from another chapter.\n";
        Typesetter job;
        job.useLivePreview();
        for (const auto &path : {greek, latin, greek}) {
            const bool warm = bool(job.current());
            input.files[input.master] = "\\documentclass{article}\n\\begin{document}\n\\input{" +
                                        path.toUtf8() + "}\n\\end{document}\n";
            job.compile(input);
            QTRY_VERIFY_WITH_TIMEOUT(!job.busy(), previewTimeout);
            const auto paper = job.current();
            QVERIFY2(paper && paper->indexed(), qPrintable(job.lastLog().left(500)));
            if (warm)
                QVERIFY(job.report()["accelerated"].toBool() || job.report()["matched"].toBool());
            const auto hit = paper->forward(path, 1, 0);
            QCOMPARE(hit.page, 0);
            QCOMPARE(paper->inverse(hit.page, hit.point).file, path);
            QCOMPARE(paper->forward(path == greek ? latin : greek, 1, 0).page, -1);
            if (warm) {
                QTRY_VERIFY_WITH_TIMEOUT(job.report()["matched"].toBool(), previewTimeout);
                QCOMPARE(job.current(), paper);
            } else {
                QTRY_VERIFY_WITH_TIMEOUT(job.readiness() & 1, previewTimeout);
            }
        }
    }

    void windowsPagePreview() {
        // Windows TeX Live renders a short-lived first page through its own
        // process. It cannot supply the source map or the final document.
        Typesetter job;
        job.useLivePreview();
        Snapshot input;
        input.master = "main.tex";
        input.bibliography = false;
        // A CRLF after the document header must not leave the preview
        // hook halfway through a line break. TeX Live also writes CRLF .aux files.
        input.files[input.master] = "\\documentclass{article}\r\n"
                                    "\\begin{document}\r\n"
                                    "Original page.\r\n"
                                    "\\newpage\r\n"
                                    "\\section{Conclusion}\\label{sec:last}\r\n"
                                    "Last page.\r\n"
                                    "\\end{document}\r\n";
        job.anticipate(input.master, 3);
        job.compile(input);
        QTRY_VERIFY_WITH_TIMEOUT(!job.busy(), previewTimeout);
        const auto whole = job.current();
        QVERIFY2(whole && whole->indexed(), qPrintable(job.lastLog().left(480)));
        QVERIFY(pdfText(whole, 1).contains("Last page"));
        QCOMPARE(job.report()["numbers"].toObject()["sec:last"].toString(), "1");
        QCOMPARE(whole->forward(input.master, 6, 0).page, 1);
        int first = -1, last = -1;
        QTRY_VERIFY_WITH_TIMEOUT((job.readiness(&first, &last) & 2) && first == 0 && last >= 0,
                                 previewTimeout);

        PublicationPtr temporary;
        connect(&job, &Typesetter::pageReady, this, [&](PublicationPtr page, int from, int to) {
            if (from == 0 && to == 0)
                temporary = page;
        });
        input.files[input.master].replace("Original", "Revised");
        job.invalidate();
        QVERIFY(job.preview(input, 0, 0));
        QTRY_VERIFY_WITH_TIMEOUT(temporary, previewTimeout);
        QVERIFY(pdfText(temporary).contains("Revised page"));
        QVERIFY(!pdfText(temporary).contains("Last page"));
        QVERIFY(!temporary->indexed());
        QCOMPARE(job.current(), whole);
        QVERIFY(pdfText(whole).contains("Original page"));

        // A second pass must use the latest snapshot. The previous frame
        // and the canonical two-page PDF remain independently readable.
        const auto revised = temporary;
        temporary.reset();
        input.files[input.master].replace("Revised", "Second");
        job.invalidate();
        QVERIFY(job.preview(input, 0, 0));
        QTRY_VERIFY_WITH_TIMEOUT(temporary, previewTimeout);
        QVERIFY(pdfText(temporary).contains("Second page"));
        QVERIFY(!pdfText(temporary).contains("Revised page"));
        QVERIFY(!temporary->indexed());
        QVERIFY(pdfText(revised).contains("Revised page"));
        QCOMPARE(job.current(), whole);

        job.compile(input);
        QTRY_VERIFY_WITH_TIMEOUT(!job.busy(), previewTimeout);
        QVERIFY(job.current() != whole && job.current() && job.current()->indexed());
        QVERIFY(pdfText(job.current(), 0).contains("Second page"));
        QVERIFY(pdfText(job.current(), 1).contains("Last page"));
        QCOMPARE(job.current()->forward(input.master, 6, 0).page, 1);
    }

    void windowsPreparedPage_data() {
        QTest::addColumn<bool>("collision");
        QTest::newRow("appendix") << false;
        QTest::newRow("existing-tail-file") << true;
    }

    void windowsPreparedPage() {
        QFETCH(bool, collision);
        Typesetter job;
        job.useLivePreview();
        Snapshot input;
        input.master = "main.tex";
        input.bibliography = false;
        input.files[input.master] = "\\documentclass{article}\r\n\\begin{document}\r\n"
                                    "\\input{notes}\r\n\\newpage\r\n";
        if (collision) {
            input.files["CosetPageTail.tex"] = "Author's final page.\r\n";
            input.files[input.master] += "\\input{CosetPageTail}\r\n";
        } else {
            input.files[input.master] += "Author's final page.\r\n";
        }
        input.files[input.master] += "\\end{document}\r\n";
        input.files["notes.tex"] = "First page.\r\n% Second line.\r\n% Third line.\r\n"
                                   "\\clearpage\r\n% Heading.\r\nOriginal on line \\the\\inputlineno.\r\n";
        job.anticipate("notes.tex", 6);
        job.compile(input);
        QTRY_VERIFY_WITH_TIMEOUT(!job.busy(), previewTimeout);
        const auto whole = job.current();
        QVERIFY2(whole && whole->indexed(), qPrintable(job.lastLog().left(480)));
        int first = -1, last = -1;
        QTRY_VERIFY_WITH_TIMEOUT((job.readiness(&first, &last) & 2) && last >= 1, previewTimeout);
        QVERIFY(pdfText(whole, 1).contains("Original on line 6"));
        // Prefix edits and simultaneous changes to a second file must not
        // wake a process which has already read those bytes.
        auto earlier = input;
        earlier.files["notes.tex"].replace("First", "Other");
        job.invalidate();
        QVERIFY(!job.preview(earlier, 1, 1));
        auto different = input;
        different.files[input.master].append("% new main\r\n");
        QVERIFY(!job.preview(different, 1, 1));
        PublicationPtr temporary;
        connect(&job, &Typesetter::pageReady, this, [&](PublicationPtr page, int from, int to) {
            if (from == 1 && to == 1)
                temporary = page;
        });
        input.files["notes.tex"].replace("Original", "Revised");
        QVERIFY(job.preview(input, 1, 1));
        QTRY_VERIFY_WITH_TIMEOUT(temporary, previewTimeout);
        QVERIFY(pdfText(temporary, 1).contains("Revised on line 6"));
        QVERIFY(!temporary->indexed());
        QCOMPARE(job.current(), whole);
        if (collision)
            QVERIFY(!temporary->usedPreparedInput);
        else if (!WindowsTest::savingPower())
            QVERIFY(temporary->usedPreparedInput);
        job.compile(input);
        QTRY_VERIFY_WITH_TIMEOUT(!job.busy(), previewTimeout);
        QVERIFY(job.current() && job.current()->indexed());
        QVERIFY(pdfText(job.current(), 2).contains("final page"));
        QCOMPARE(job.current()->forward("notes.tex", 6, 0).page, 1);
    }
#endif

    void fastTypesetting() {
        TestDirectory d;
        const auto root = paper(d);
        Window w(root);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.preview->drawn(), previewTimeout);
        const auto original = w.typesetter.current();
        QVERIFY(original->indexed());
        QVERIFY(!w.typesetter.packages().toArray().isEmpty());
        QVERIFY(!w.typesetter.report().value("numbers").toObject().isEmpty());
        const int offset = w.editor->source().indexOf("Let $m$");
        QVERIFY(offset > 0);
        const bool worker = hasForkedWorker();
        w.editor->selectRaw(offset, offset);
        w.preview->setPercent(117);
        QTRY_VERIFY_WITH_TIMEOUT(w.typesetter.readiness() & 1, externalWait(12000));
        if (worker)
            QTRY_VERIFY_WITH_TIMEOUT(w.typesetter.readiness() & 4, 12000);
        QSignalSpy confirmed(&w.typesetter, &Typesetter::verified);
        QSignalSpy updates(&w.typesetter, &Typesetter::completed);
        QSignalSpy pages(&w.typesetter, &Typesetter::pageReady);
        const auto before = w.editor->source();
        w.editor->selectRaw(offset, offset + 3);
        w.editor->insertPlainText("Take");
        QTRY_VERIFY_WITH_TIMEOUT(updates.size() >= 1, 7500);
        auto result = w.typesetter.current();
        QVERIFY(result && result != original && result->indexed());
        const auto meta = w.typesetter.report();
        QVERIFY2(meta["accelerated"].toBool(), qPrintable(w.typesetter.lastLog().left(480)));
        if (worker) {
            QVERIFY(meta["checkpoint"].toBool());
            QVERIFY(pages.size() > 0);
        }
        QCOMPARE(w.preview->percent(), 117);
        QVERIFY(pdfText(result, 0).contains("Take"));
        QTRY_VERIFY_WITH_TIMEOUT(confirmed.size() >= 1, 10000);
        QCOMPARE(w.typesetter.current(), result);
        QCOMPARE(w.typesetter.report().value("matched").toBool(), true);
        QCOMPARE(updates.size(), 1);
        QCOMPARE(w.preview->percent(), 117);
        // Failing input must never replace a navigable PDF. Recovery
        // immediately after a failed job must use the settled source.
        auto problem = QSignalSpy(&w.typesetter, &Typesetter::failed);
        w.editor->selectRaw(offset, offset);
        w.editor->insertPlainText("\\undefinedCosetMacro ");
        QTRY_VERIFY_WITH_TIMEOUT(problem.size() >= 1, 10000);
        QCOMPARE(w.typesetter.current(), result);
        w.editor->selectRaw(offset, offset + int(QStringLiteral("\\undefinedCosetMacro Take").size()));
        w.editor->insertPlainText("Let");
        QCOMPARE(w.editor->source(), before);
        QTRY_VERIFY_WITH_TIMEOUT(w.typesetter.current() != result, 10000);
        QVERIFY(!pdfText(w.typesetter.current(), 0).contains("Take"));
        QCOMPARE(w.preview->percent(), 117);
        w.close();
    }

    void concurrentTypesetting() {
        TestDirectory d;
        const auto root = paper(d);
        Window w(root);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.preview->drawn(), previewTimeout);
        const int offset = w.editor->source().indexOf("Let $m$");
        w.editor->selectRaw(offset, offset);
        const bool worker = hasForkedWorker();
        QTRY_VERIFY_WITH_TIMEOUT(w.typesetter.readiness() & (worker ? 4 : 1), externalWait(12000));
        // Parked TeX processes must not block other windows or export.
        Typesetter exportJob;
        exportJob.compile(w.project.snapshot(), true);
        QTRY_VERIFY_WITH_TIMEOUT(!exportJob.busy(), externalWait(8000));
        QVERIFY2(exportJob.current(), qPrintable(exportJob.lastLog()));
        const auto first = w.typesetter.current();
        QSignalSpy updates(&w.typesetter, &Typesetter::completed);
        QSignalSpy tentative(w.preview, &Preview::renderedPreview);
        w.editor->selectRaw(offset, offset + 3);
        w.editor->insertPlainText("A");
        QTest::keyClicks(w.editor, " sequence of letters. Take", Qt::NoModifier, 8);
        QTRY_VERIFY_WITH_TIMEOUT(w.typesetter.current() != first, 7500);
        QTRY_VERIFY_WITH_TIMEOUT(pdfText(w.typesetter.current(), 0).contains("sequence of letters."), 5000);
        if (worker)
            QVERIFY(tentative.count() > 0);
        QCOMPARE(w.preview->publication(), w.typesetter.current());
        QTRY_VERIFY_WITH_TIMEOUT(w.project.saved(), 5000);
        // A job invalidated while still in flight cannot overwrite a
        // new project's pages or introduce diagnostics from the old job.
        auto other = w.project.snapshot();
        other.files["main.tex"] =
            "\\documentclass{article}\n\\begin{document}\n\\loop\\iftrue\\repeat\n\\end{document}";
        exportJob.compile(other, true);
        QTest::qWait(300);
        QElapsedTimer time;
        time.start();
        exportJob.reset();
        other.files["main.tex"] = "\\documentclass{article}\n\\begin{document}\nNext project.\\end{document}";
        exportJob.compile(other, true);
        QTRY_VERIFY_WITH_TIMEOUT(!exportJob.busy(), 5000);
        QVERIFY(time.elapsed() < 5000);
        QVERIFY(exportJob.current());
        QVERIFY(pdfText(exportJob.current()).contains("Next project."));
        w.close();
    }

    void relatedSuggestions() {
        TestDirectory d;
        const auto root = paper(d);
        Window w(root);
        w.resize(1430, 920);
        w.show();
        auto &p = w.project;
        QTRY_VERIFY(p.ready() && w.writing->ready());
        const auto id = p.mainId();
        auto original = p.file(id)->approved;
        auto at = original.indexOf("Thus");
        QVERIFY(at > 0);
        QString chapter;
        for (const auto &file : p.files())
            if (file.path == "sections/counting.tex")
                chapter = file.id;
        QVERIFY(!chapter.isEmpty());
        p.setSuggesting(true);
        QVERIFY(p.edit(chapter, 0, "", "\\label{prop:proposed}\n", 1));
        w.editor->selectRaw(at, at);
        w.editor->insertPlainText("See \\ref{prop:proposed}. ");
        QTRY_COMPARE(p.file(id)->threads.size(), 1);
        auto thread = p.file(id)->threads.first().toObject()["id"].toString();
        QVERIFY(!thread.isEmpty());
        auto open = [&] {
            w.discussions->reveal(thread);
            auto btn = w.editor->findChild<QPushButton *>("acceptSuggestion");
            QTRY_VERIFY(btn && btn->isVisible() && btn->isEnabled());
            btn->click();
            QTRY_VERIFY(w.findChild<QMessageBox *>("pendingDefinitions"));
        };
        open();
        auto alert = w.findChild<QMessageBox *>("pendingDefinitions");
        QVERIFY(alert);
        QVERIFY(alert->informativeText().contains("prop:proposed"));
        alert->findChild<QPushButton *>("inspectDefinition")->click();
        QTRY_COMPARE(w.currentPanel(), "references");
        QCOMPARE(w.findChild<QLineEdit *>("referenceQuery")->text(), "prop:proposed");
        QCOMPARE(p.file(id)->approved, original);
        QTRY_VERIFY(!w.findChild<QMessageBox *>("pendingDefinitions"));
        open();
        alert = w.findChild<QMessageBox *>("pendingDefinitions");
        QVERIFY(alert);
        // A new edit while the dialog is up invalidates its snapshot.
        p.setSuggesting(false);
        QVERIFY(p.edit(chapter, p.file(chapter)->text.size(), "", "\n% later\n", 3));
        alert->findChild<QPushButton *>("acceptOnly")->click();
        QTRY_VERIFY(!w.findChild<QMessageBox *>("pendingDefinitions"));
        QCOMPARE(p.file(id)->approved, original);
        open();
        alert = w.findChild<QMessageBox *>("pendingDefinitions");
        QVERIFY(alert);
        alert->findChild<QPushButton *>("acceptOnly")->click();
        QTRY_VERIFY(p.file(id)->approved.contains("\\ref{prop:proposed}"));
        QVERIFY(!p.file(chapter)->approved.contains("prop:proposed"));
        QCOMPARE(p.file(chapter)->threads.first().toObject().value("state").toString(), "open");
        QVERIFY(p.file(chapter)->approved.contains("% later"));
        w.close();
    }

    void mentioningCoauthors() {
        auto people =
            Features::call({{"feature", "mentions"},
                            {"text", "@Ada and @BETH, a@ada.test, https://x/@beth, \\@ada, @@ada."}});
        QCOMPARE(people.value("names").toArray(), QJsonArray({"ada", "beth"}));
        auto insert = [](QString text) {
            return Features::call(
                       {{"feature", "mentions"}, {"op", "address"}, {"name", "noether"}, {"text", text}})
                .value("text")
                .toString();
        };
        QCOMPARE(insert("See @"), "See @noether ");
        QCOMPARE(insert("Read this"), "@noether Read this");
        QCOMPARE(insert("Please check @noether"), "Please check @noether");
    }

    void navigator() {
        TestDirectory d;
        const auto root = d.filePath("Topics");
        QVERIFY(QDir().mkdir(root));
        QVERIFY(save(root + "/main.tex",
                     "\\documentclass{article}\n\\begin{document}\n\\section{Groups}\n\\input{notes}"
                     "\n\\section{Quotients}\nSee \\ref{thm:first}.\n\\end{document}\n"));
        QVERIFY(save(root + "/notes.tex", "\\subsection{Subgroups}\nSome text.\n"));
        Window w(root);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(
            w.project.saved() && w.writing->issueCount() == 1 && w.preview->pageCount() == 1, 12000);
        const auto main = w.activeId();
        auto menu = w.findChild<QMenu *>("navigatorMenu");
        QVERIFY(menu);
        QCOMPARE(menu->actions().size(), 8);
        auto ui = Features::workspaceUI();
        auto panes = ui["sidebar"].toObject()["panes"].toArray();
        QCOMPARE(panes.count(), menu->actions().size());
        QVERIFY(!w.findChild<QToolButton *>("referencesPanel"));
        auto referenceAction = w.findChild<QAction *>("referencesNavigator");
        QVERIFY(referenceAction);
        QCOMPARE(referenceAction->shortcut(), QKeySequence("Ctrl+Alt+4"));
        referenceAction->trigger();
        QCOMPARE(w.currentPanel(), "references");
        QVERIFY(!w.findChild<QToolButton *>("filesPanel")->isChecked());
        w.showPanel("files");
        QVERIFY(w.findChild<QToolButton *>("filesPanel")->isChecked());
        int index = 0;
        for (auto action : menu->actions()) {
            auto spec = panes.at(index++).toObject();
            QCOMPARE(action->text(), spec["title"].toString());
            QCOMPARE(action->shortcut(), QKeySequence(spec["shortcut"].toString()));
            QCOMPARE(action->objectName(), spec["id"].toString() + "Navigator");
        }
        auto zoom = w.findChild<QToolButton *>("zoomMenu");
        auto page = w.findChild<QToolButton *>("pageMenu");
        QVERIFY(zoom && page);
        auto reader = ui["reading"].toObject();
        auto levels = reader["percentages"].toArray();
        QCOMPARE(zoom->menu()->actions().size(), levels.size() + reader["fit"].toArray().size() + 1);
        QVERIFY(QMetaObject::invokeMethod(page->menu(), "aboutToShow"));
        QVERIFY(page->menu()->actions().first() == w.findChild<QAction *>("goToPage"));
        QCOMPARE(page->menu()->actions().last()->text(), "Page 1");
        auto groups = Features::call({{"feature", "pageRanges"}, {"pages", 81}}).value("groups").toArray();
        QCOMPARE(groups.size(), 3);
        QCOMPARE(groups.last().toObject()["first"].toInt(), 81);
        QCOMPARE(groups.last().toObject()["last"].toInt(), 81);
        QJsonArray sample;
        for (const auto &path : {"text/z.tex", "paper/section10.tex", "paper/section2.tex", "paper/main.tex"})
            sample.append(QJsonObject{{"path", path}, {"id", path}});
        const auto tree =
            Features::call({{"feature", "sidebarFiles"}, {"master", "paper/main.tex"}, {"files", sample}})
                .value("rows")
                .toArray();
        QCOMPARE(tree.size(), 6);
        QCOMPARE(tree.at(1).toObject()["name"].toString(), "main.tex");
        QCOMPARE(tree.at(2).toObject()["name"].toString(), "section2.tex");
        QCOMPARE(tree.at(3).toObject()["name"].toString(), "section10.tex");
        auto files = w.findChild<QTreeWidget *>("files");
        QVERIFY(files && files->topLevelItemCount() == 2);
        auto notes = files->topLevelItem(1);
        QCOMPARE(notes->text(0), "notes.tex");
        QStringList actions;
        QTimer::singleShot(40, &w, [&] {
            for (auto window : QApplication::topLevelWidgets()) {
                auto popup = qobject_cast<QMenu *>(window);
                if (!popup || !popup->isVisible())
                    continue;
                for (auto command : popup->actions()) {
                    if (command->isEnabled() && !command->isSeparator())
                        actions.append(command->data().toString());
                }
                popup->close();
            }
        });
        emit files->customContextMenuRequested(files->visualItemRect(notes).center());
        QCOMPARE(actions, QStringList({"open", "history", "main", "reveal", "rename", "delete"}));
        auto reviewer = Features::call({{"feature", "sidebarFileMenu"},
                                        {"id", "fig"},
                                        {"path", "fig.pdf"},
                                        {"blob", "asset"},
                                        {"reviewer", true},
                                        {"available", true}})["items"]
                            .toArray();
        QCOMPARE(reviewer.count(), 2);
        QCOMPARE(reviewer.first().toObject()["id"].toString(), "open");
        QCOMPARE(reviewer.last().toObject()["id"].toString(), "reveal");
        int right = 0, visibleTabs = 0;
        for (auto action : menu->actions()) {
            QString key = action->objectName().chopped(9);
            auto b = w.findChild<QToolButton *>(key + "Panel");
            if (action == referenceAction) {
                QVERIFY(!b);
                continue;
            }
            QVERIFY2(b && b->isVisible(), qPrintable(key));
            ++visibleTabs;
            QVERIFY(b->x() >= right);
            right = b->geometry().right();
            QVERIFY(right < b->parentWidget()->width());
        }
        QCOMPARE(visibleTabs, 7);
        w.findChild<QAction *>("outlineNavigator")->trigger();
        QCOMPARE(w.currentPanel(), "outline");
        auto outline = w.findChild<QTreeWidget *>("outline");
        QTRY_COMPARE(outline->topLevelItemCount(), 2);
        auto group = outline->topLevelItem(0);
        QCOMPARE(group->text(0), "Groups");
        QCOMPARE(group->childCount(), 1);
        auto part = group->child(0);
        QVERIFY(group->isExpanded());
        QTest::mouseClick(outline->viewport(), Qt::LeftButton, {}, outline->visualItemRect(part).center());
        QTRY_VERIFY(w.activeId() != main);
        const auto file = w.activeId();
        QCOMPARE(w.project.file(file)->path, "notes.tex");
        QCOMPARE(w.editor->textCursor().blockNumber(), 0);
        outline->collapseItem(outline->topLevelItem(0));
        w.editor->moveCursor(QTextCursor::End);
        w.editor->insertPlainText("New text.\n");
        QTRY_VERIFY(w.project.saved());
        QTRY_VERIFY(outline->currentItem() && outline->currentItem()->text(0) == "Groups");
        w.findChild<QToolButton *>("issuesPanel")->click();
        auto issues = w.findChild<QTreeWidget *>("issueList");
        auto unresolved = [&]() -> QTreeWidgetItem * {
            for (int i = 0; i < issues->topLevelItemCount(); i++)
                if (issues->topLevelItem(i)->data(0, Qt::UserRole).toJsonObject().value("key") == "thm:first")
                    return issues->topLevelItem(i);
            return nullptr;
        };
        QTRY_VERIFY(unresolved());
        QVERIFY(unresolved()->text(0).contains("main.tex · 6"));
        QTest::mouseClick(issues->viewport(), Qt::LeftButton, {},
                          issues->visualItemRect(unresolved()).center());
        QTRY_COMPARE(w.currentPanel(), "references");
        QCOMPARE(w.findChild<QLineEdit *>("referenceQuery")->text(), "thm:first");
        w.showPanel("history");
        auto edits = w.findChild<QTreeWidget *>("recentEdits");
        auto recent = [&]() -> QTreeWidgetItem * {
            for (int i = 0; i < edits->topLevelItemCount(); i++)
                if (edits->topLevelItem(i)->data(0, Qt::UserRole).isValid())
                    return edits->topLevelItem(i);
            return nullptr;
        };
        QTRY_VERIFY(recent());
        QTRY_VERIFY(recent()->text(0).contains("+1"));
        auto version = recent()->data(0, Qt::UserRole).toJsonObject().value("seq").toInt();
        QTest::mouseClick(edits->viewport(), Qt::LeftButton, {}, edits->visualItemRect(recent()).center());
        auto dialog = w.findChild<HistoryDialog *>("fileVersions");
        QVERIFY(dialog);
        QTRY_COMPARE(dialog->selected().value("seq").toInt(), version);
        QVERIFY(dialog->findChild<QCheckBox *>("sessions")->isChecked());
        dialog->reject();
        QTRY_VERIFY(!w.findChild<HistoryDialog *>("fileVersions"));
        w.openFile(main);
        QTRY_VERIFY(recent() && recent()->data(0, Qt::UserRole).toJsonObject().value("path") == "main.tex");
        auto partStart = w.editor->source().indexOf("See ");
        w.editor->selectRaw(partStart, partStart);
        w.editor->insertPlainText("\\label{thm:first}");
        QTRY_VERIFY(w.project.saved());
        QTRY_VERIFY(recent() &&
                    recent()->data(0, Qt::UserRole).toJsonObject().value("seq").toInt() > version);
        QTRY_COMPARE(w.writing->issueCount(), 0);
        w.editor->selectRaw(partStart + 9, partStart + 9);
        w.findChild<QAction *>("findAllReferences")->trigger();
        QCOMPARE(w.currentPanel(), "references");
        QCOMPARE(w.findChild<QLineEdit *>("referenceQuery")->text(), "thm:first");
        QTRY_COMPARE(w.findChild<QTreeWidget *>("references")->topLevelItemCount(), 1);
        QTRY_COMPARE(w.findChild<QTreeWidget *>("references")->topLevelItem(0)->childCount(), 2);
        w.showPanel("issues");
        QTRY_VERIFY(!unresolved());
        w.showPanel("outline");
        QVERIFY(!outline->topLevelItem(0)->isExpanded());
        QCOMPARE(outline->currentItem()->text(0), "Quotients");
        if (auto file = qEnvironmentVariable("COSET_NAVIGATOR_CAPTURE"); !file.isEmpty())
            QVERIFY(w.grab().save(file));
    }

    void desktopOpen() {
        TestDirectory d;
        const auto root = d.filePath("New & old");
        QVERIFY(QDir().mkpath(root + "/chapters"));
        QVERIFY(save(root + "/main.tex", "\\documentclass{article}\n\\begin{document}\n\\input{left}\n"
                                         "\\input{chapters/right.ltx}\n\\end{document}\n"));
        QVERIFY(save(root + "/left.tex", "Left.\n"));
        QVERIFY(save(root + "/chapters/right.ltx", "Right.\n"));
        const QString bibliography = "Été & notes.bib";
        QVERIFY(save(root + "/" + bibliography, "@book{example,title={A book},year={2026}}\n"));
        Launch launch;
        QCOMPARE(launch.start({}), Launch::Primary);
        Library library;
        connect(&launch, &Launch::requested, &library, &Library::launch);
        qRegisterMetaType<Window *>("Window*");
        QSignalSpy opened(&library, &Library::opened);
        QSignalSpy sent(&launch, &Launch::requested);
        auto client = [&](QStringList paths) {
            QProcess proc;
            proc.setWorkingDirectory(root);
            auto env = QProcessEnvironment::systemEnvironment();
            env.insert("QT_QPA_PLATFORM", "offscreen");
            proc.setProcessEnvironment(env);
#ifdef Q_OS_WIN
            proc.start(Desktop::executable("Coset"), paths);
#else
            proc.start(Desktop::executable("coset-linux"), paths);
#endif
            QTRY_COMPARE_WITH_TIMEOUT(proc.state(), QProcess::NotRunning, appLaunchTimeout);
            QVERIFY2(proc.exitCode() == 0, qPrintable(proc.readAllStandardError()));
        };
        client({"left.tex", "chapters/right.ltx"});
        QTRY_COMPARE(sent.count(), 1);
        QTRY_VERIFY(library.find(root));
        auto w = library.find(root);
        QTRY_VERIFY(w->project.saved() && w->openIds().size() >= 3);
        QCOMPARE(opened.count(), 1);
        const auto id = w->activeId();
        auto f = w->project.file(id);
        const auto path = f->path;
        w->editor->moveCursor(QTextCursor::End);
        w->editor->insertPlainText("New text.");
        const auto body = w->editor->source();
        client({"main.tex"});
        QTRY_COMPARE(sent.count(), 2);
        QTRY_COMPARE(w->activeId(), w->project.mainId());
        QCOMPARE(opened.count(), 1);
        QCOMPARE(w->project.file(id)->text, body);
        // Explorer can send an absolute path while the same paper is open.
        client({QDir(root).filePath(bibliography)});
        QTRY_VERIFY(w->project.file(w->activeId()) && w->project.file(w->activeId())->path == bibliography);
        QCOMPARE(w->project.file(id)->text, body);
        client({path});
        QTRY_COMPARE(w->activeId(), id);
        QCOMPARE(w->editor->source(), body);
        QCOMPARE(library.find(root), w);
        QCOMPARE(opened.count(), 1);
        QTRY_VERIFY(w->project.saved());
        QCOMPARE(read(root + "/" + path), body.toUtf8());
        auto recent = w->findChild<QMenu *>("openRecent");
        QVERIFY(recent);
        emit recent->aboutToShow();
        QVERIFY(!recent->actions().isEmpty());
        QCOMPARE(recent->actions().first()->data().toString(), root);
        QCOMPARE(recent->actions().first()->text(), "New && old");
        recent->actions().first()->trigger();
        QTest::qWait(160);
        QCOMPARE(opened.count(), 1);
        QCOMPARE(w->editor->source(), body);
        QVERIFY(w->findChild<QAction *>("showInvitations"));
        QVERIFY(w->findChild<QAction *>("newSharedProject"));
        w->close();
        QTRY_VERIFY(!library.find(root));
    }

    void replacedFolder() {
        TestDirectory d;
        auto paper = d.filePath("Paper");
        auto call = [](QString op, QString path, QJsonObject options = QJsonObject()) {
            options["feature"] = "catalog";
            options["op"] = op;
            options["path"] = path;
            return Features::call(options);
        };
        QVERIFY(QDir().mkdir(paper));
        QVERIFY(!call("open", paper).contains("error"));
#ifdef Q_OS_WIN
        const auto before = FileIO::stamp(paper + "/missing.pdf");
        QVERIFY(!before.isEmpty());
#else
        struct statx before{}, after{};
        if (statx(AT_FDCWD, QFile::encodeName(paper).constData(), AT_SYMLINK_NOFOLLOW,
                  STATX_BASIC_STATS | STATX_BTIME, &before) ||
            !(before.stx_mask & STATX_BTIME))
            QSKIP("Filesystem has no creation timestamp");
#endif
        // Altering the contents must not be interpreted as a replacement.
        QVERIFY(QDir().mkdir(paper + "/figures"));
        QVERIFY(!call("open", paper).contains("error"));
        QVERIFY(QDir().rmdir(paper + "/figures"));
        auto moved = d.filePath("Moved");
        QVERIFY(QDir().rename(paper, moved));
        QVERIFY(call("open", moved).contains("moved"));
        QTest::qWait(20);
        QVERIFY(QDir().rmdir(moved));
        QVERIFY(QDir().mkdir(paper));
#ifdef Q_OS_WIN
        const auto after = FileIO::stamp(paper + "/missing.pdf");
        QVERIFY(!after.isEmpty());
        if (before == after)
            QSKIP("Filesystem reused the folder ID");
#else
        QVERIFY(!statx(AT_FDCWD, QFile::encodeName(paper).constData(), AT_SYMLINK_NOFOLLOW,
                       STATX_BASIC_STATS | STATX_BTIME, &after));
        const auto old = before.stx_btime, now = after.stx_btime;
        if (before.stx_ino == after.stx_ino && old.tv_sec == now.tv_sec && old.tv_nsec == now.tv_nsec)
            QSKIP("Filesystem did not distinguish these directories");
#endif
        QVERIFY2(call("open", paper).contains("error"), "Refuse a different paper at the previous path");
        QVERIFY(QDir().rename(paper, moved));
        auto independent = call("open", moved);
        QVERIFY(!independent.contains("error"));
        QVERIFY(!independent.contains("moved"));
        QCOMPARE(independent.value("path").toString(), moved);
        QVERIFY(call("relink", paper, {{"to", moved}}).contains("error"));
        QVERIFY(!call("forget", paper).contains("error"));
        QVERIFY(!call("forget", moved).contains("error"));
    }

    void buildActivity() {
        TestDirectory d;
        const auto root = d.filePath("Activity");
        QVERIFY(QDir().mkdir(root));
        QVERIFY(
            save(root + "/main.tex", "\\documentclass{article}\n\\begin{document}Hello.\\end{document}\n"));
        Window w(root);
        w.show();
        auto progress = w.findChild<QProgressBar *>("buildProgress");
        auto issue = w.findChild<QToolButton *>("buildError");
        auto run = w.findChild<QPushButton *>("typeset");
        auto title = w.findChild<QWidget *>("projectTitle");
        QVERIFY(progress && issue && run && title);
        QCOMPARE(progress->accessibleName(), "Typesetting");
        auto delay = progress->findChild<QTimer *>();
        QVERIFY(delay && delay->isSingleShot());
        QCOMPARE(delay->interval(), 500);
        QTRY_VERIFY_WITH_TIMEOUT(w.preview->pageCount() == 1, previewTimeout);
        QVERIFY(!progress->isVisible());
        const auto titleAt = title->mapTo(&w, QPoint());
        const auto runAt = run->mapTo(&w, QPoint());

        // A superseded or cancelled pass must not show activity later.
        w.typeset(true);
        QVERIFY(w.typesetter.busy() && delay->isActive() && !progress->isVisible());
        w.typesetter.invalidate();
        QVERIFY(!delay->isActive() && !progress->isVisible());

        // Hold the view in each state without depending on the machine's TeX speed.
        emit w.typesetter.busyChanged(true);
        QTRY_VERIFY(progress->isVisible());
        QCOMPARE(w.preview->pageCount(), 1);
        QVERIFY(w.preview->blankMessage().isEmpty());
        QCOMPARE(title->mapTo(&w, QPoint()), titleAt);
        QCOMPARE(run->mapTo(&w, QPoint()), runAt);
        emit w.typesetter.busyChanged(false);
        QVERIFY(!progress->isVisible());
        w.typesetter.reset();
        w.preview->clear();
        emit w.typesetter.busyChanged(true);
        QTRY_COMPARE(w.preview->blankMessage(), "Typesetting…");
        emit w.typesetter.preparing("Preparing TeX Live…");
        QCOMPARE(w.preview->blankMessage(), "Preparing TeX Live…");
        emit w.typesetter.busyChanged(false);
        QVERIFY(w.preview->blankMessage().isEmpty());
        issue->show();
        w.preview->placeholder("Check line 2.");
        emit w.typesetter.busyChanged(true);
        QTRY_VERIFY(!delay->isActive());
        QVERIFY(issue->isVisible() && !progress->isVisible());
        QCOMPARE(w.preview->blankMessage(), "Typesetting…");
        QCOMPARE(title->mapTo(&w, QPoint()), titleAt);
        QCOMPARE(run->mapTo(&w, QPoint()), runAt);
        emit w.typesetter.busyChanged(false);
        QCOMPARE(w.preview->blankMessage(), "Check line 2.");
        w.typeset(true);
        QTRY_VERIFY_WITH_TIMEOUT(w.preview->pageCount() == 1, previewTimeout);
        QVERIFY(!issue->isVisible() && !progress->isVisible());
    }

    void firstRunTools() {
        TestDirectory d;
        const auto root = d.filePath("First paper");
        QVERIFY(QDir().mkdir(root));
        QVERIFY(
            save(root + "/main.tex", "\\documentclass{article}\n\\begin{document}Hello.\\end{document}\n"));
        Window w(root);
        w.resize(820, 500);
        w.preview->setFixedWidth(240);
        w.show();
        auto notice = w.findChild<Support::TeXNotice *>("texNotice");
        auto setup = w.findChild<QPushButton *>("missingTeX");
        auto check = w.findChild<QPushButton *>("retryTeX");
        QVERIFY(notice && setup && check);
        QVERIFY(!notice->isVisible());
        QVERIFY(notice->showFor({false, false}, {}));
        QVERIFY(notice->isVisible() && check->isVisible() && !setup->isVisible());
        for (int width : {480, 240}) {
            w.preview->setFixedWidth(width);
            QCoreApplication::sendPostedEvents(nullptr, QEvent::LayoutRequest);
            auto area = w.preview->viewport();
            area->layout()->activate();
            notice->layout()->activate();
            QVERIFY(area->rect().contains(notice->geometry()));
            QVERIFY(notice->rect().contains(check->geometry()));
            const auto lines = notice->findChildren<QLabel *>();
            QCOMPARE(lines.size(), 2);
            for (auto line : lines) {
                QVERIFY(!line->text().isEmpty());
                QVERIFY(line->width() >= qMin(300, area->width() - 32));
                QVERIFY(line->height() >= line->heightForWidth(line->width()));
            }
        }
#ifdef Q_OS_WIN
        SetupLinks links;
        QDesktopServices::setUrlHandler("https", &links, "capture");
        auto reset = qScopeGuard([] { QDesktopServices::unsetUrlHandler("https"); });
        auto tex = notice->findChild<QPushButton *>("getTeXLive");
        auto git = w.findChild<QPushButton *>("getGit");
        QVERIFY(tex && git && tex->isVisible());
        QVERIFY(notice->rect().contains(tex->geometry()));
        QVERIFY(!tex->geometry().intersects(check->geometry()));
        tex->click();
        git->click();
        QCOMPARE(links.opened, QList<QUrl>({QUrl("https://tug.org/texlive/windows.html"),
                                            QUrl("https://gitforwindows.org/")}));
#endif
        emit w.typesetter.preparing("Preparing TeX Live…");
        QVERIFY(!notice->isVisible() && !setup->isVisible());
        QVERIFY(!notice->showFor({true, false}, {}));
        QVERIFY(!notice->isVisible() && setup->isVisible());
        emit w.typesetter.preparing("Typesetting…");
        QVERIFY(!setup->isVisible());
        QTRY_VERIFY_WITH_TIMEOUT(w.preview->pageCount() == 1, previewTimeout);
        QVERIFY(!notice->showFor({false, false}, {}));
        QVERIFY(!notice->isVisible() && setup->isVisible());
        QVERIFY(!notice->showFor({true, true}, {}));
        QVERIFY(!notice->isVisible() && !setup->isVisible());
    }

    void helpAndReport() {
        TestDirectory d;
        const QString root = d.filePath("Anonymous Research Draft");
        QVERIFY(QDir().mkdir(root));
        QVERIFY(
            save(root + "/main.tex",
                 "\\documentclass{article}\n\\begin{document}\nConfidential wording.\n\\end{document}\n"));
        Window w(root);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.project.saved() && w.preview->pageCount() == 1, previewTimeout);
        auto action = [&](QString name) -> QAction * { return w.findChild<QAction *>(name); };
        QVERIFY(action("openGuide") && action("setupTeX") && action("showReport") &&
                action("checkForUpdates"));
        action("openGuide")->trigger();
        auto guide = w.findChild<QDialog *>("guide");
        QVERIFY(guide && guide->isVisible());
        auto topics = guide->findChild<QListWidget *>("guideTopics");
        auto text = guide->findChild<QTextEdit *>("guideArticle");
        auto query = guide->findChild<QLineEdit *>("guideQuery");
        QVERIFY(topics && text && query);
        QCOMPARE(topics->count(), 10);
        QVERIFY(text->toPlainText().contains("Duplicate Project"));
        query->setText("record macro");
        QTRY_VERIFY(text->toPlainText().contains("Use @a"));
        QCOMPARE(topics->currentItem()->text(), "Vim mode");
        query->setText("Shift+F12");
        QTRY_VERIFY(text->toPlainText().contains("Shift+F12"));
        query->setText("Review Incoming");
        QTRY_VERIFY(text->toPlainText().contains("Save Branch and Continue"));
        QCOMPARE(topics->currentItem()->text(), "Branches and Git");
        query->setText("Forgot password");
        QTRY_VERIFY(text->toPlainText().contains("recovery code"));
        QCOMPARE(topics->currentItem()->text(), "Account and devices");
        query->setText("unrelatedterm");
        QCOMPARE(text->toPlainText(), "No matching topics");
        query->clear();
        topics->setCurrentRow(topics->count() - 1);
        QVERIFY(text->toPlainText().contains("Find All References"));
        QVERIFY(text->toPlainText().contains("Shift+F12"));
        for (int i = 0; i < topics->count(); i++) {
            topics->setCurrentRow(i);
            QVERIFY(text->toPlainText().size() > 150);
            QVERIFY(!text->toPlainText().contains("Mac"));
#ifdef Q_OS_WIN
            QVERIFY(!text->toPlainText().contains("Ubuntu"));
            QVERIFY(!text->toPlainText().contains("Linux"));
#endif
            QVERIFY(!text->toPlainText().contains("⌘"));
        }
        topics->setCurrentRow(4);
        if (auto file = qEnvironmentVariable("COSET_GUIDE_CAPTURE"); !file.isEmpty())
            QVERIFY(guide->grab().save(file));
        guide->reject();
        action("showReport")->trigger();
        auto report = w.findChild<QDialog *>("reportProblem");
        QVERIFY(report);
        auto details = report->findChild<QPlainTextEdit *>("supportDetails");
        QVERIFY(details && details->isReadOnly());
        const auto summary = details->toPlainText();
        QVERIFY2(summary.contains(Desktop::platform) && summary.contains("Project local") &&
                     summary.contains("Preview available"),
                 qPrintable(summary));
        for (auto privateText : QStringList{"Anonymous Research", "Confidential", "main.tex", root,
                                            w.activeId(), w.project.storage()})
            if (!privateText.isEmpty())
                QVERIFY(!summary.contains(privateText));
        const auto response = Features::call({{"feature", "report"},
                                              {"version", "private title"},
                                              {"warning", "private address"},
                                              {"folder", QJsonObject{{"path", "private path"},
                                                                     {"outside", true},
                                                                     {"username", "private name"},
                                                                     {"shared", true},
                                                                     {"online", false}}}});
        QVERIFY(response.value("text").toString().contains("Sync offline"));
        QVERIFY(!response.value("text").toString().contains("private"));
        report->reject();
        action("setupTeX")->trigger();
        auto setup = w.findChild<QDialog *>("texSetup");
        QVERIFY(setup);
        QVERIFY(setup->findChild<QLabel *>("texStatus")->text().contains("are installed"));
        auto command = setup->findChild<QPlainTextEdit *>("texCommand");
        QVERIFY(command && command->toPlainText().contains("cm-super"));
        QSignalSpy built(&w.typesetter, &Typesetter::completed);
        setup->findChild<QPushButton *>("checkTeX")->click();
        QTRY_VERIFY_WITH_TIMEOUT(built.count() > 0, previewTimeout);
        auto install = w.findChild<QPushButton *>("missingTeX");
        QVERIFY(install && !install->isVisible());
        const auto reason = QStringLiteral(
            "!pdfTeX error: /usr/bin/pdflatex (file ectt1000): Font ectt1000 at 600 not found");
        QCOMPARE(Support::missingECFont(reason), "ectt1000");
        QVERIFY(Support::missingECFont("! Undefined control sequence.").isEmpty());
        QVERIFY(Support::missingECFont("(file ectt1000): Font custom at 600 not found").isEmpty());
        QTRY_VERIFY(!w.findChild<QDialog *>("texSetup"));
        emit w.typesetter.failed(reason);
        QVERIFY(install->isVisible());
        install->click();
        setup = w.findChild<QDialog *>("texSetup");
        QVERIFY(setup);
        command = setup->findChild<QPlainTextEdit *>("texCommand");
        QVERIFY(command);
#ifdef Q_OS_WIN
        QCOMPARE(command->toPlainText(), "cm-super");
#else
        QCOMPARE(command->toPlainText(), "sudo apt install cm-super-minimal");
#endif
        if (auto path = qEnvironmentVariable("COSET_SCREEN_DIR"); !path.isEmpty()) {
            QTest::qWait(60);
            QVERIFY(setup->grab().save(path + "/Fonts.png"));
        }
        setup->reject();
    }

    void sharedWorkspaceUI() {
        const auto &ui = Features::workspaceUI();
        QVERIFY2(!ui.contains("error"), qPrintable(ui.value("error").toString()));
        const auto controls = ui["toolbar"].toArray().toVariantList();
        QCOMPARE(controls.size(), 8);
        for (auto key :
             {"sidebar", "heading", "space", "people", "writingMode", "layout", "typeset", "share"})
            QCOMPARE(controls.count(key), 1);
        for (bool switching : {false, true})
            for (bool canChange : {false, true})
                for (bool reviewer : {false, true}) {
                    auto allowed = Features::toolbarAvailability(switching, canChange, reviewer);
                    QCOMPARE(allowed.layout, !switching);
                    QCOMPARE(allowed.writingMode, !switching && canChange && !reviewer);
                }
        TestDirectory d;
        const auto root = paper(d);
        const auto path = root + "/main.tex";
        const auto source = read(path);
        auto restore = qScopeGuard([] {
            for (auto key :
                 {"editor/size", "editor/numbers", "editor/wrap", "writing/automatic", "writing/pair",
                  "writing/mirror", "writing/lists", "editor/spelling", "editor/dictionary"})
                Settings().remove(key);
        });
        {
            Window w(root);
            QVERIFY(!w.writingMode->icon().isNull());
            QCOMPARE(w.findChild<QLabel *>("projectTitle")->text(), QFileInfo(root).fileName());
            w.resize(1360, 810);
            w.show();
            QTRY_VERIFY_WITH_TIMEOUT(w.project.ready() && w.editor->isVisible() && w.project.hasAssets(),
                                     6000);
            QVERIFY(w.writingMode->isEnabled());
            auto layouts = w.findChild<QWidget *>("layoutChoice");
            auto menu = w.findChild<QMenu *>("viewMenu");
            QVERIFY(layouts && menu);
            auto toggle = w.writingMode->defaultAction();
            QVERIFY(toggle && toggle->shortcut() == QKeySequence("Ctrl+Shift+K"));
            QVERIFY(!w.project.suggesting() && !toggle->isChecked());
            QTest::mouseClick(w.writingMode, Qt::LeftButton);
            QTRY_VERIFY(w.project.suggesting() && toggle->isChecked() && w.writingMode->isChecked());
            toggle->trigger();
            QTRY_VERIFY(!w.project.suggesting() && !toggle->isChecked() && !w.writingMode->isChecked());
            auto pencilFirst = w.writingMode->x() < layouts->x();
            QCOMPARE(pencilFirst, controls.indexOf("writingMode") < controls.indexOf("layout"));
            qInfo() << "Qt toolbar" << (pencilFirst ? "writingMode layout" : "layout writingMode");
            QCOMPARE(Features::shortcut("settings"), QKeySequence("Ctrl+,"));
            QCOMPARE(Features::shortcut("typeset"), QKeySequence("Ctrl+Return"));
            QCOMPARE(Features::shortcut("exportPDF"), QKeySequence("Ctrl+Shift+E"));
            if (const auto path = qEnvironmentVariable("COSET_SCREEN_DIR"); !path.isEmpty()) {
                auto toolbar = w.findChild<QWidget *>("tools");
                QVERIFY(toolbar);
                QVERIFY(toolbar->grab().save(path + "/SharedToolbar.png"));
            }
            auto buttons = layouts->findChildren<QToolButton *>();
            QCOMPARE(buttons.size(), 3);
            auto choices = ui["layouts"].toArray();
            QCOMPARE(choices.count(), buttons.size());
            for (int i = 0; i < buttons.size(); ++i) {
                const auto choice = choices.at(i).toObject();
                auto action = buttons[i]->defaultAction();
                QVERIFY(action && menu->actions().contains(action));
                QCOMPARE(action->text(), choice["title"].toString());
                QCOMPARE(action->shortcut(), QKeySequence(choice["shortcut"].toString()));
                QCOMPARE(action->data().toInt(), choice["id"].toInt());
                QTest::mouseClick(buttons[i], Qt::LeftButton);
                QTRY_VERIFY(buttons[i]->isChecked() && action->isChecked());
                QCOMPARE(w.editor->isVisible(), action->data().toInt() != 2);
                QCOMPARE(w.preview->isVisible(), action->data().toInt() != 0);
                for (auto other : buttons)
                    QCOMPARE(other->isChecked(), other == buttons[i]);
            }
            auto split = w.findChild<QAction *>("layout-split");
            QVERIFY(split);
            split->trigger();
            QTRY_VERIFY(split->isChecked() && w.editor->isVisible() && w.preview->isVisible());
            QCOMPARE(w.editor->font().pointSize(), 12);
            QVERIFY(w.writing->pairHighlight);

            // Saving changes every window's bindings. Cancel leaves both the
            // stored preference and the live renderer alone.
            auto edit = [&](bool save) {
                bool opened = false;
                QTimer::singleShot(40, &w, [&] {
                    auto panel = w.findChild<QDialog *>("editorSettings");
                    if (!panel)
                        return;
                    auto close =
                        qScopeGuard([&] { panel->done(save ? QDialog::Accepted : QDialog::Rejected); });
                    auto size = panel->findChild<QSpinBox *>("editorSize");
                    auto pairs = panel->findChild<QCheckBox *>("writing/pair");
                    auto spelling = panel->findChild<QCheckBox *>("editor/spelling");
                    auto dictionary = panel->findChild<QComboBox *>("dictionary");
                    QVERIFY(size && pairs && spelling && dictionary);
                    QCOMPARE(size->minimum(), 10);
                    QCOMPARE(size->maximum(), 26);
                    QCOMPARE(pairs->text(), "Highlight matching delimiters");
                    QVERIFY(pairs->isChecked());
                    auto updates = panel->findChild<QCheckBox *>("updates/automatic");
#ifdef Q_OS_WIN
                    QVERIFY(!updates);
                    QVERIFY(panel->findChild<QPushButton *>("checkForUpdates"));
                    if (!spelling->isEnabled())
                        QCOMPARE(dictionary->currentText(), "No Windows dictionaries available");
                    QCOMPARE(panel->findChildren<QCheckBox *>().size(), 7);
#else
                    QVERIFY(updates && updates->isVisible());
                    QCOMPARE(updates->isChecked(), Settings().value("updates/automatic", true).toBool());
                    QCOMPARE(panel->findChildren<QCheckBox *>().size(), 8);
#endif
                    QVERIFY(!spelling->isChecked() && !dictionary->isEnabled());
                    if (spelling->isEnabled()) {
                        spelling->click();
                        QVERIFY(dictionary->isEnabled());
                        spelling->click();
                    }
                    if (!save) {
                        auto target = qEnvironmentVariable("COSET_SCREEN_DIR");
                        if (!target.isEmpty())
                            QVERIFY(panel->grab().save(target + "/SharedSettings.png"));
                    }
                    size->setValue(17);
                    pairs->click();
                    opened = true;
                });
                Preferences::open(&w);
                QVERIFY(opened);
            };
            edit(false);
            QCOMPARE(w.editor->font().pointSize(), 12);
            QVERIFY(w.writing->pairHighlight);
            edit(true);
            QCOMPARE(w.editor->font().pointSize(), 17);
            QVERIFY(!w.writing->pairHighlight && w.writing->mirror);
            auto pairAction = w.findChild<QAction *>("writing/pair");
            QVERIFY(pairAction && !pairAction->isChecked());
            QVERIFY(w.close());
        }
        Window reopened(root);
        reopened.show();
        QTRY_VERIFY_WITH_TIMEOUT(reopened.project.ready(), 6000);
        QCOMPARE(reopened.editor->font().pointSize(), 17);
        QVERIFY(!reopened.writing->pairHighlight && reopened.writing->mirror);
        reopened.findChild<QAction *>("writing/pair")->trigger();
        QVERIFY(reopened.writing->pairHighlight && Preferences::enabled("writing/pair"));
        QVERIFY(reopened.close());
        QCOMPARE(read(path), source);
    }

    void desktopControls() {
        TestDirectory d;
        const auto root = paper(d);
        QVERIFY(!root.isEmpty());
        const auto palette = qApp->palette();
        const auto oldMenu = Settings().value("window/menuBar", false);
        auto restore = qScopeGuard([&] {
            qApp->setPalette(palette);
            Settings().setValue("window/menuBar", oldMenu);
        });
        Settings().setValue("window/menuBar", false);
        Appearance watch;
        Library library;
        Window w(root);
        w.resize(1440, 900);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.preview->drawn(), previewTimeout);
        auto live = w.findChild<QToolButton *>("liveBranch");
        QVERIFY(live && live->isVisible());
        QCOMPARE(live->text(), "main");
        // The text should fit beside both the branch symbol and its
        // drop-down arrow on a wide window, including at desktop scaling.
        const auto textWidth = live->width() - qMin(20, live->iconSize().width()) - 26;
        QCOMPARE(live->fontMetrics().elidedText(live->text(), Qt::ElideMiddle, textWidth), live->text());
        const auto path = qEnvironmentVariable("COSET_SCREEN_DIR");
        auto shot = [&](const QString &name) {
            if (!path.isEmpty()) {
                QTest::qWait(180);
                QVERIFY(w.grab().save(path + "/" + name + ".png"));
            }
        };
        auto menu = w.findChild<QToolButton *>("appMenu");
        auto toggle = w.findChild<QAction *>("showMenuBar");
        auto file = w.findChild<QMenu *>("fileMenu");
        QVERIFY(menu && menu->menu() && toggle && file);
        QVERIFY(menu->isVisible() && !w.menuBar()->isVisible());
        QCOMPARE(menu->menu()->actions(), w.menuBar()->actions());
        auto edit = w.editor;
        edit->setFocus();
        QTRY_VERIFY(edit->hasFocus());
        auto openMenu = [&](QMenu *target, Qt::Key key, Qt::KeyboardModifiers mods) {
            QSignalSpy opened(target, &QMenu::aboutToShow);
            QTimer::singleShot(100, target, &QMenu::close);
            QTest::keyClick(edit, key, mods);
            QTRY_COMPARE_WITH_TIMEOUT(opened.count(), 1, 500);
            QTRY_VERIFY(!target->isVisible());
        };
        openMenu(menu->menu(), Qt::Key_F10, Qt::NoModifier);
        openMenu(file, Qt::Key_F, Qt::AltModifier);
        toggle->trigger();
        QTRY_VERIFY(w.menuBar()->isVisible() && !menu->isVisible());
        QVERIFY(Settings().value("window/menuBar").toBool());
        openMenu(file, Qt::Key_F, Qt::AltModifier);
        toggle->trigger();
        QTRY_VERIFY(menu->isVisible() && !w.menuBar()->isVisible());
        edit->setFocus();
        QTest::keyClick(edit, Qt::Key_1, Qt::ControlModifier);
        QTRY_VERIFY(!w.preview->isVisible() && edit->isVisible());
        QTest::keyClick(edit, Qt::Key_3, Qt::ControlModifier);
        QTRY_VERIFY(w.preview->isVisible() && !edit->isVisible());
        QTest::keyClick(w.preview, Qt::Key_2, Qt::ControlModifier);
        QTRY_VERIFY(w.preview->isVisible() && edit->isVisible());
        edit->setFocus();
        QTest::keyClick(edit, Qt::Key_F, Qt::ControlModifier);
        QTRY_VERIFY(qobject_cast<QLineEdit *>(w.focusWidget()));
        QTest::keyClick(w.focusWidget(), Qt::Key_Escape);
        QTRY_VERIFY(edit->hasFocus());
        shot("Writing");

        // Test the actual hit target, not just wheel or keyboard scrolling.
        auto scroll = w.preview->verticalScrollBar();
        QVERIFY(scroll->isVisible() && scroll->maximum() > 0);
        QStyleOptionSlider opt;
        opt.initFrom(scroll);
        opt.orientation = scroll->orientation();
        opt.minimum = scroll->minimum();
        opt.maximum = scroll->maximum();
        opt.sliderPosition = scroll->sliderPosition();
        opt.pageStep = scroll->pageStep();
        auto thumb =
            scroll->style()->subControlRect(QStyle::CC_ScrollBar, &opt, QStyle::SC_ScrollBarSlider, scroll);
        QVERIFY(scroll->rect().contains(thumb));
        auto target = thumb.center() + QPoint(0, 40);
        QTest::mousePress(scroll, Qt::LeftButton, Qt::NoModifier, thumb.center());
        QTest::mouseMove(scroll, target);
        QTest::mouseRelease(scroll, Qt::LeftButton, Qt::NoModifier, target);
        QTRY_VERIFY(scroll->value() > 0);
        w.preview->goTo(0);
        for (const auto &f : w.project.files())
            if (f.path == "sections/counting.tex")
                w.openFile(f.id);
        const int theorem = edit->source().indexOf("\\begin{theorem}");
        QVERIFY(theorem > 0);
        edit->selectRaw(theorem, theorem);
        edit->centerCursor();
        w.showPanel("outline");
        w.preview->goTo(1);
        QTRY_COMPARE(w.preview->pageNumber(), 2);
        QTRY_VERIFY(w.preview->drawn());
        shot("Workspace");
        const QStringList people{"emmy", "david", "sophie", "artin", "cauchy", "galois"};
        for (const auto &name : people) {
            auto mark = w.project.mark(w.activeId(), theorem + 2, theorem + 2);
            mark["session"] = name;
            mark["name"] = name;
            mark["seq"] = 1;
            mark["file"] = w.activeId();
            w.project.peer(mark, w.project.draft());
        }
        auto more = w.findChild<QToolButton *>("morePeers");
        QVERIFY(more && more->menu());
        QTRY_COMPARE(more->menu()->actions().size(), 2);
        w.resize(820, 550);
        QTRY_COMPARE(more->menu()->actions().size(), 5);
        auto branch = w.findChild<QToolButton *>("liveBranch");
        auto title = w.findChild<QLabel *>("projectTitle");
        QVERIFY(title && branch);
        auto original = branch->text();
        branch->setText("alternative-proof-with-an-extended-title");
        QTest::qWait(50);
        QCOMPARE(w.width(), 820);
        QVERIFY(title->width() >= 48);
        QVERIFY(branch->width() >= 65);
        auto area = w.findChild<QWidget *>("tools");
        for (auto button : area->findChildren<QAbstractButton *>()) {
            if (!button->isVisible())
                continue;
            const auto rect = QRect(button->mapTo(area, QPoint()), button->size());
            QVERIFY2(area->rect().contains(rect), qPrintable(button->accessibleName()));
        }
        auto fileList = w.findChild<QToolButton *>("openFilesMenu");
        auto tabs = w.findChild<QTabBar *>("filesOpen");
        QVERIFY(tabs && fileList && fileList->isVisible() && !tabs->isVisible());
        QCOMPARE(fileList->text(), "counting.tex");
        shot("TeamCompact");
        more->menu()->actions().first()->trigger();
        QCOMPARE(edit->textCursor().position(), theorem + 2);
        branch->setText(original);
        auto fileMenu = fileList->menu();
        // Let the platform activate the popup before selecting an action.
        // Triggering and hiding a menu synchronously can strand focus on the
        // hidden popup in Qt's headless platform plugin.
        QTimer::singleShot(120, fileMenu, [fileMenu] {
            if (fileMenu->isVisible() && fileMenu->actions().size() >= 2 &&
                fileMenu->actions().at(1)->isChecked())
                QTest::mouseClick(fileMenu, Qt::LeftButton, Qt::NoModifier,
                                  fileMenu->actionGeometry(fileMenu->actions().first()).center());
            fileMenu->close();
        });
        fileList->showMenu();
        QTRY_COMPARE(fileList->text(), "main.tex");
        QTRY_VERIFY(edit->hasFocus());
        QTest::keyClick(edit, Qt::Key_PageDown, Qt::ControlModifier);
        QTRY_COMPARE(fileList->text(), "counting.tex");
        w.resize(1440, 900);
        QTRY_VERIFY(!fileList->isVisible() && tabs->isVisible());
        for (const auto &name : people)
            w.project.peer({{"session", name}, {"leave", true}}, w.project.draft());
        edit->selectRaw(theorem, theorem);
        edit->centerCursor();
        w.preview->goTo(1);
        qApp->setPalette(Appearance::darkPalette(palette));
        shot("WorkspaceDark");
        qApp->setPalette(palette);
        w.showPanel("review");
        const int pos = edit->source().indexOf("The two partitions");
        QVERIFY(pos > 0);
        edit->selectRaw(pos, pos + 18);
        QTest::keyClick(edit, Qt::Key_M, Qt::ControlModifier | Qt::AltModifier);
        QTRY_VERIFY(w.focusWidget() && w.focusWidget()->objectName() == "commentComposer");
        QTest::keyClicks(w.focusWidget(), "Could we show one of these cosets in the figure?");
        QTest::keyClick(w.focusWidget(), Qt::Key_Return);
        QTRY_VERIFY(w.findChild<QPlainTextEdit *>("replyComposer"));
        auto threads = w.findChild<QListWidget *>("threadList");
        QVERIFY(threads);
        QTRY_VERIFY(threads->item(0) && threads->item(0)->text().contains("in the figure"));
        QVERIFY(threads->item(0)->data(Qt::AccessibleDescriptionRole).toString().contains("counting.tex"));
        shot("Discussion");
    }

    void compactDesktop() {
        TestDirectory d;
        const auto root = paper(d);
        const auto palette = qApp->palette();
        Appearance watch;
        const auto dark = Appearance::darkPalette(palette);
        auto oldSize = Settings().value("editor/size", 12);
        auto restore = qScopeGuard([&] {
            qApp->setPalette(palette);
            Preferences::set("editor/size", oldSize);
        });
        Library library;
        Window w(root);
        w.resize(820, 550);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.project.saved() && w.preview->pageCount() > 0, previewTimeout);
        const auto path = qEnvironmentVariable("COSET_SCREEN_DIR");
        auto shot = [&](QString name) {
            QTest::qWait(150);
            if (!path.isEmpty())
                QVERIFY(w.grab().save(path + "/" + name + ".png"));
        };
        auto tools = [&](QWidget *widget, const QString &label) {
            int end = 0;
            auto layout = widget->layout();
            QVERIFY(layout);
            for (int i = 0; i < layout->count(); ++i) {
                auto child = layout->itemAt(i)->widget();
                if (!child || !child->isVisible())
                    continue;
                auto rect = child->geometry();
                QVERIFY2(rect.left() >= end && rect.right() < widget->width(),
                         qPrintable(label + ": " + child->accessibleName() + " overlaps or is clipped"));
                end = rect.right() + 1;
            }
        };
        shot("Compact");
        for (auto name : {"pageMenu", "zoomMenu"}) {
            auto button = w.findChild<QToolButton *>(name);
            QVERIFY(button && button->isVisible());
            QVERIFY(button->width() >= button->fontMetrics().horizontalAdvance(button->text()) + 12);
        }
        auto title = w.findChild<QLabel *>("projectTitle");
        QVERIFY(title);
        const auto initial = title->text();
        title->setText(QString(150, 'x'));
        QTest::qWait(10);
        QCOMPARE(w.width(), 820);
        tools(w.findChild<QWidget *>("tools"), "long title");
        title->setText(initial);
        qApp->setPalette(dark);
        w.showPanel("review");
        QTest::keyClick(w.editor, Qt::Key_M, Qt::ControlModifier | Qt::AltModifier);
        QTRY_VERIFY(w.findChild<QPlainTextEdit *>("commentComposer"));
        shot("Dark");
        QPointer<QPlainTextEdit> edit = w.findChild<QPlainTextEdit *>("commentComposer");
        QTest::keyClicks(edit, "A test in the margin");
        qApp->setPalette(palette);
        QTRY_VERIFY(edit && edit->palette().color(QPalette::Base).lightness() > 150);
        QTest::qWait(50);
        QVERIFY(edit);
        QCOMPARE(edit->toPlainText(), "A test in the margin");
        qApp->setPalette(dark);
        QTRY_VERIFY(edit && edit->palette().color(QPalette::Base).lightness() < 110);
        QTest::qWait(50);
        QVERIFY(edit);
        QCOMPARE(edit->toPlainText(), "A test in the margin");
        QTest::keyClick(edit, Qt::Key_Return);
        QTRY_VERIFY(w.findChild<QPlainTextEdit *>("replyComposer"));
        Preferences::set("editor/size", 26);
        shot("Large");
        auto authors = w.findChild<QAction *>("showAuthors");
        QVERIFY(authors);
        authors->setChecked(true);
        QTRY_VERIFY(!w.editor->contributors(0).isEmpty());
        auto reply = w.findChild<QPlainTextEdit *>("replyComposer");
        QVERIFY(reply);
        QTest::keyClicks(reply, "A long reply");
        shot("Narrow");
        auto card = reply->parentWidget();
        QVERIFY(card && card->objectName() == "discussion");
        QVERIFY(card->geometry().right() <= w.editor->viewport()->width());
        for (auto action : card->findChildren<QPushButton *>()) {
            if (action->isVisible()) {
                QVERIFY(card->rect().contains(action->geometry()));
                QVERIFY(action->width() >= action->fontMetrics().horizontalAdvance(action->text()));
            }
        }
        reply->clear();
        authors->setChecked(false);
        QCOMPARE(w.width(), 820);
        QVERIFY(w.editor->isVisible() && w.preview->isVisible());
        tools(w.findChild<QWidget *>("tools"), "toolbar");
        tools(w.sourceTools->parentWidget(), "source");
        tools(w.findChild<QToolButton *>("zoomMenu")->parentWidget(), "PDF");
        tools(w.findChild<QToolButton *>("reviewPanel")->parentWidget(), "navigator");
        w.resize(1240, 780);
        Preferences::set("editor/size", 12);
        w.showPanel("outline");
        shot("WideDark");
        auto contrast = [&](QWidget *widget) {
            auto p = widget->palette();
            QVERIFY2(p.color(QPalette::Base).lightness() < 110,
                     qPrintable(widget->objectName() + " background"));
            QVERIFY2(p.color(QPalette::Text).lightness() > 170, qPrintable(widget->objectName() + " text"));
        };
        contrast(w.editor);
        contrast(w.findChild<QTreeWidget *>("outline"));
        contrast(w.findChild<QPlainTextEdit *>("replyComposer"));
        auto icon = w.findChild<QToolButton *>("outlinePanel")->icon().pixmap(24, 24).toImage();
        int bright = 0;
        for (int x = 0; x < 24; x++)
            for (int y = 0; y < 24; y++)
                if (icon.pixelColor(x, y).alpha() > 180 && icon.pixelColor(x, y).lightness() > 200)
                    bright++;
        QVERIFY(bright > 16);
        qApp->setPalette(palette);
        w.showPanel("files");
        shot("Wide");
    }

    void inspectCompletions() {
        TestDirectory d;
        const auto root = paper(d);
        Window w(root);
        w.show();
        QTRY_VERIFY(w.writing->ready());
        auto e = w.editor;
        const auto here = w.activeId();
        auto old = Settings().value("writing/automatic", true);
        auto restore = qScopeGuard([&] { Preferences::set("writing/automatic", old); });
        Preferences::set("writing/automatic", false);
        QVERIFY(!w.writing->automatic);
        int start = e->source().indexOf("Let $m$");
        QVERIFY(start > 0);
        e->selectRaw(start, start);
        e->setFocus();
        QTRY_VERIFY(e->hasFocus());
        QTest::keyClicks(e, "\\fr");
        QTest::qWait(190);
        QVERIFY(!w.writing->suggestionsVisible());
        QTest::keyClick(e, Qt::Key_Space, Qt::ControlModifier);
        QTRY_VERIFY(w.writing->suggestionsVisible());
        QTest::keyClick(e, Qt::Key_Escape);
        e->selectRaw(start, start + 3);
        e->textCursor().removeSelectedText();
        auto probe = [&](const QString &input, const QString &key, const QString &file) {
            auto pos = e->rawPoint(e->textCursor().position());
            QTest::keyClicks(e, input);
            QTRY_VERIFY(w.writing->suggestionsVisible());
            auto choices = w.writing->rows();
            QVERIFY(!choices.isEmpty());
            QCOMPARE(choices.first().toObject()["key"].toString(), key);
            auto before = e->source();
            QTest::keyClick(e, Qt::Key_F12);
            QTRY_VERIFY(w.activeId() != here);
            QCOMPARE(w.project.file(w.activeId())->path, file);
            QCOMPARE(e->textCursor().selectedText(), key);
            QTest::keyClick(e, Qt::Key_Left, Qt::AltModifier);
            QTRY_COMPARE(w.activeId(), here);
            QCOMPARE(e->source(), before);
            QCOMPARE(e->rawPoint(e->textCursor().position()), pos + input.size());
            w.writing->complete(true);
            QTest::keyClick(e, Qt::Key_Return);
            QVERIFY(e->source().mid(pos).startsWith(input.left(input.indexOf('{') + 1) + key + "}"));
        };
        probe("\\ref{Lag", "thm:lagrange", "sections/counting.tex");
        probe("\\cite{Theory and App", "judson", "references.bib");
        auto keyAt = e->source().indexOf("thm:lagrange");
        QMenu navigation;
        auto populate = [&] {
            navigation.clear();
            w.writing->addNavigation(&navigation, keyAt);
            return navigation.actions().size() == 4;
        };
        QTRY_VERIFY(populate());
        QCOMPARE(navigation.actions().last()->text(), "Show Definition in PDF");
        w.project.setSuggesting(true);
        int labelAt = e->source().indexOf("\\begin{definition}") + QString("\\begin{definition}").size();
        e->selectRaw(labelAt, labelAt);
        e->insertPlainText("\\label{def:underreview}");
        QTRY_VERIFY(w.project.saved());
        QSignalSpy indexed(w.writing, &Writing::indexedPaper);
        w.project.setSuggesting(false);
        e->selectRaw(start, start);
        QTest::keyClicks(e, "\\ref{}");
        QTest::keyClick(e, Qt::Key_Left);
        QTest::keyClicks(e, "underrev");
        QVERIFY(e->source().contains("\\ref{underrev}"));
        QVERIFY(e->source().contains("\\label{def:underreview}"));
        QVERIFY(w.project.showSuggestions());
        QTRY_VERIFY(!indexed.isEmpty());
        w.writing->complete(true);
        auto choices = w.writing->rows();
        QVERIFY2(!choices.isEmpty(), qPrintable(QString("focus %1 at %2, prefix %3, threads %4")
                                                    .arg(e->hasFocus())
                                                    .arg(e->textCursor().position())
                                                    .arg(e->source().mid(start, 46))
                                                    .arg(w.project.file(here)->threads.size())));
        QCOMPARE(choices.first().toObject()["key"].toString(), "def:underreview");
        QVERIFY(choices.first().toObject()["proposed"].toBool());
        auto approved = w.project.file(here)->approved;
        QTest::keyClick(e, Qt::Key_Return);
        QCOMPARE(w.project.file(here)->approved, approved);
        w.project.setSuggesting(true);
        w.writing->complete(true);
        QTest::keyClick(e, Qt::Key_Return);
        QVERIFY(e->source().contains("\\ref{def:underreview}"));
        QCOMPARE(w.project.file(here)->approved, approved);
    }

    void externalDeletion() {
        TestDirectory d;
        const auto root = paper(d);
        const auto name = root + "/main-statements.tex";
        QVERIFY(save(name, "A proof."));
        Window w(root);
        w.show();
        QTRY_VERIFY(w.project.saved());
        auto open = [&](OutsideDialog &dialog) {
            QVERIFY(QFile::remove(name));
            w.project.flush();
            QTRY_COMPARE(w.project.outsideSaves().size(), 1);
            dialog.show();
            dialog.refresh();
            QTRY_VERIFY(dialog.findChild<QPushButton *>("adopt")->isEnabled());
            QCOMPARE(dialog.findChild<QPushButton *>("adopt")->text(), "Accept Deletion…");
            QCOMPARE(dialog.findChild<QPushButton *>("keep")->text(), "Restore in Folder…");
            QCOMPARE(dialog.comparison()["live"].toString(), "A proof.");
        };
        OutsideDialog first(&w);
        open(first);
        QTimer::singleShot(0, &first, [&] {
            auto box = first.findChild<QMessageBox *>();
            QVERIFY(box);
            QCOMPARE(box->defaultButton(), box->button(QMessageBox::Cancel));
            auto confirm = box->findChild<QPushButton *>("confirmKeep");
            QVERIFY(confirm);
            confirm->click();
        });
        first.findChild<QPushButton *>("keep")->click();
        QTRY_VERIFY(w.project.outsideSaves().isEmpty());
        QTRY_COMPARE(read(name), "A proof.");
        OutsideDialog second(&w);
        open(second);
        auto id = second.comparison()["file"].toObject()["id"].toString();
        QTimer::singleShot(0, &second, [&] {
            auto box = second.findChild<QMessageBox *>();
            QVERIFY(box);
            QCOMPARE(box->defaultButton(), box->button(QMessageBox::Cancel));
            QVERIFY(box->text().contains("main-statements.tex"));
            box->reject();
        });
        second.findChild<QPushButton *>("adopt")->click();
        QVERIFY(w.project.file(id));
        QCOMPARE(w.project.outsideSaves().size(), 1);
        QTimer::singleShot(0, &second, [&] {
            auto box = second.findChild<QMessageBox *>();
            QVERIFY(box);
            auto remove = box->findChild<QPushButton *>("confirmFile");
            QVERIFY(remove);
            QCOMPARE(box->buttonRole(remove), QMessageBox::DestructiveRole);
            remove->click();
        });
        second.findChild<QPushButton *>("adopt")->click();
        QTRY_VERIFY(w.project.outsideSaves().isEmpty());
        QTRY_VERIFY(!w.project.file(id));
        QVERIFY(!QFileInfo::exists(name));
        const auto notice =
            Features::call({{"feature", "history"},
                            {"op", "externalChoice"},
                            {"row", QJsonObject{{"path", "missing.tex"}, {"deleted", true}}}});
        QVERIFY(notice["alreadyDeleted"].toBool());
        QCOMPARE(notice["keep"].toString(), "Clear Notice");
    }

    void reviewReceipts() {
        QJsonObject note{{"author", "noether"}, {"text", "Hello"}, {"time", 20}, {"id", "note"}};
        QJsonObject thread{
            {"id", "a"}, {"version", "v"}, {"proposal", QJsonObject{{"note", note}}}, {"state", "open"}};
        QJsonObject seen;
        auto inspect = [&](bool mark) {
            const auto response = Features::call({{"feature", "reviewInbox"},
                                                  {"name", "hilbert"},
                                                  {"rows", QJsonArray{thread}},
                                                  {"seen", seen},
                                                  {"read", mark ? QJsonArray{"a"} : QJsonArray{}}});
            if (mark)
                seen = response["read"].toObject();
            return response["unread"].toArray().contains("a");
        };
        QVERIFY(inspect(false));
        QVERIFY(!inspect(true));
        QVERIFY(!inspect(false));
        // A late reply can predate our own answer. It must still be unread.
        auto own = note;
        own["author"] = "hilbert";
        own["id"] = "own";
        own["time"] = 40;
        thread["replies"] = QJsonArray{own};
        QVERIFY(!inspect(false));
        note["time"] = 25;
        note["id"] = "earlier";
        thread["replies"] = QJsonArray{note, own};
        QVERIFY(inspect(false));
        QVERIFY(!inspect(true));
        QVERIFY(!inspect(false));
        thread["state"] = "closed";
        note["id"] = "decision";
        thread["reviewers"] = QJsonArray{note};
        QVERIFY(inspect(false));
        QVERIFY(!inspect(true));
        QVERIFY(!inspect(false));
        thread["reviewers"] = QJsonArray{};
        thread["state"] = "open";
        thread["version"] = "v2";
        QVERIFY(inspect(false));
    }

    void competingSuggestions() {
        TestDirectory d;
        const auto root = paper(d);
        Window w(root);
        w.resize(1430, 960);
        w.show();
        auto &p = w.project;
        QTRY_VERIFY_WITH_TIMEOUT(p.ready() && !w.activeId().isEmpty(), 6000);
        const auto id = w.activeId();
        auto original = p.file(id)->approved;
        const int start = original.indexOf("Cosets and index"), later = original.indexOf("residue classes");
        QVERIFY(start > 0 && later > start);
        auto propose = [&](int pos, QString base, QString replacement, QString note) {
            auto mark = p.originalMark(id, pos, pos + base.size());
            return p.apply({{"op", "propose"},
                            {"id", id},
                            {"a", mark["a"]},
                            {"b", mark["b"]},
                            {"original", base},
                            {"replacement", replacement},
                            {"comment", note}});
        };
        auto last = propose(later, "residue", "residue", "Please check");
        auto narrow = propose(start, "Cosets", "Classes", "First option");
        auto wide = propose(start, "Cosets and index", "Quotients", "Second option");
        for (auto item : {last, narrow, wide})
            QVERIFY2(!item.value("id").toString().isEmpty(), qPrintable(item.value("error").toString()));
        auto first = narrow.value("id").toString(), second = wide.value("id").toString();
        QTRY_VERIFY(p.file(id)->threads.size() == 3 && p.saved());
        QCOMPARE(w.editor->source(), original);
        QCOMPARE(p.editions().held(), 2);
        w.showPanel("review");
        auto list = w.findChild<QListWidget *>("threadList");
        auto filter = w.findChild<QComboBox *>("discussionFilter");
        QTRY_COMPARE(list->count(), 3);
        QCOMPARE(list->item(2)->data(Qt::UserRole).toString(), last["id"].toString());
        QTextDocument tooltip;
        tooltip.setHtml(list->item(0)->toolTip());
        QVERIFY2(tooltip.toPlainText().contains("main.tex · line 3"), qPrintable(tooltip.toPlainText()));
        auto card = [&](QString key) -> QFrame * {
            for (auto box : w.editor->findChildren<QFrame *>("discussion"))
                if (!box->isHidden() && box->property("threadID") == key)
                    return box;
            return nullptr;
        };
        // Open threads in source order. Cycle through more than one open card.
        w.editor->setFocus();
        w.editor->selectRaw(0, 0);
        auto next = [&] { QTest::keyClick(w.editor, Qt::Key_BracketRight, Qt::AltModifier); };
        next();
        QTRY_COMPARE(w.editor->textCursor().position(),
                     start + (list->item(0)->data(Qt::UserRole).toString() == first ? 6 : 16));
        next();
        QTRY_VERIFY(card(first) && card(second));
        next();
        QTRY_COMPARE(w.editor->textCursor().position(), later + 7);
        next();
        QTRY_COMPARE(w.editor->textCursor().position(),
                     start + (list->item(0)->data(Qt::UserRole).toString() == first ? 6 : 16));
        next();
        QTRY_COMPARE(w.editor->textCursor().position(),
                     start + (list->item(1)->data(Qt::UserRole).toString() == first ? 6 : 16));
        auto collapse = w.findChild<QAction *>("collapseThreads");
        QVERIFY(collapse);
        collapse->trigger();
        filter->setCurrentIndex(6);
        QCOMPARE(list->count(), 2);
        w.discussions->reveal(second);
        auto view = card(second);
        QVERIFY(view && !view->findChild<QPushButton *>("acceptSuggestion"));
        auto notice = view->findChild<QLabel *>("reviewNotice");
        QVERIFY(notice && notice->text().contains("alternative"));
        auto details = view->findChild<QTextBrowser *>("discussionBody");
        QVERIFY(details);
        auto text = details->toPlainText();
        QVERIFY(text.contains("Classes and index") && text.contains("Quotients") &&
                text.contains("Cosets and index"));
        if (auto capture = qEnvironmentVariable("COSET_CONFLICT_CAPTURE"); !capture.isEmpty()) {
            QTRY_VERIFY_WITH_TIMEOUT(w.typesetter.current(), 15000);
            QTest::qWait(250);
            QVERIFY(w.grab().save(capture));
        }
        QVERIFY(!card(first));
        details->anchorClicked(QUrl(first < second ? "option:0" : "option:1"));
        QTRY_VERIFY(card(first));
        QVERIFY(!card(first)->findChild<QPushButton *>("acceptSuggestion"));
        auto reject = card(second)->findChild<QPushButton *>("closeSuggestion");
        QVERIFY(reject && reject->isEnabled());
        reject->click();
        QTRY_COMPARE(p.editions().held(), 0);
        QTRY_VERIFY(p.file(id)->text.contains("Classes and index"));
        QCOMPARE(p.file(id)->approved, original);
        QTRY_VERIFY(card(first) && card(first)->findChild<QPushButton *>("acceptSuggestion"));
        auto approve = card(first)->findChild<QPushButton *>("acceptSuggestion");
        QVERIFY(approve->isEnabled());
        approve->click();
        QTRY_VERIFY(p.saved() && p.file(id)->approved.contains("Classes and index"));
        QVERIFY(!p.file(id)->approved.contains("Quotients"));
        QCOMPARE(p.thread(last["id"].toString())["state"].toString(), "open");
    }

    void visibleDeletions() {
        TestDirectory d;
        const auto root = paper(d);
        Window w(root);
        w.resize(1530, 940);
        w.show();
        auto &p = w.project;
        auto e = w.editor;
        QTRY_VERIFY_WITH_TIMEOUT(p.ready() && !w.activeId().isEmpty(), 6000);
        const auto id = w.activeId();
        auto base = p.file(id)->approved;
        const int start = base.indexOf("Cosets and index");
        auto tracked = [&](QString original, QString replacement, QString comment = {}) {
            auto pos = base.indexOf(original);
            auto mark = p.originalMark(id, pos, pos + original.size());
            return p
                .apply({{"op", "propose"},
                        {"id", id},
                        {"a", mark["a"]},
                        {"b", mark["b"]},
                        {"original", original},
                        {"replacement", replacement},
                        {"comment", comment}})
                .value("id")
                .toString();
        };
        auto title = tracked("Cosets", "Classes");
        auto note = tracked("index", "index", "Should we add an example?");
        auto multi = tracked("Thus the residue classes modulo $m$ are translates of the\nsubgroup $m\\mathbb "
                             "Z$ of $\\mathbb Z$. ",
                             "");
        QVERIFY(!title.isEmpty() && !multi.isEmpty() && !note.isEmpty());
        auto revised = QString(base)
                           .replace("Cosets and index", "Classes and index")
                           .remove("Thus the residue classes modulo $m$ are translates of the\nsubgroup "
                                   "$m\\mathbb Z$ of $\\mathbb Z$. ");
        auto box = [&](const QString &key) -> QFrame * {
            for (auto item : e->findChildren<QFrame *>("discussion"))
                if (!item->isHidden() && item->property("threadID") == key)
                    return item;
            return nullptr;
        };
        QTRY_COMPARE(e->source(), revised);
        QTRY_VERIFY(p.saved());
        QTRY_VERIFY(e->markup.deletion(title).isValid() && e->markup.deletion(multi).isValid());
        QTRY_COMPARE(e->markup.onLine(2).size(), 2);
        auto at = [&](int pos) {
            QTextCursor c(e->document());
            c.setPosition(e->visiblePoint(pos));
            return e->cursorRect(c);
        };
        auto small = e->markup.deletion(title);
        auto tall = e->markup.deletion(multi);
        QVERIFY2(small.top() == at(start).top(),
                 qPrintable(QString("Deletion %1, line %2").arg(small.top()).arg(at(start).top())));
        QVERIFY(small.right() < at(start).left());
        QVERIFY(small.left() > at(start - 1).left());
        int paragraph = revised.indexOf("We shall examine");
        QVERIFY(paragraph > 0);
        QVERIFY(tall.top() > at(paragraph - 1).bottom());
        QVERIFY(tall.bottom() < at(paragraph).top());
        e->selectRaw(start, start + 7);
        e->copy();
        QCOMPARE(QApplication::clipboard()->text(), "Classes");
        QCOMPARE(e->toPlainText(), revised);
        QCOMPARE(p.file(id)->approved, base);
        QCOMPARE(QString::fromUtf8(read(root + "/main.tex")), base);
        auto capture = qEnvironmentVariable("COSET_DELETIONS_CAPTURE");
        if (!capture.isEmpty()) {
            QTRY_VERIFY_WITH_TIMEOUT(w.typesetter.current(), 15000);
            QTest::qWait(250);
            QVERIFY(w.grab().save(capture));
        }
        QMenu context;
        w.discussions->addContext(&context, small.center());
        QVERIFY(context.findChild<QAction *>("viewInline"));
        QVERIFY(context.findChild<QAction *>("acceptInline"));
        QVERIFY(context.findChild<QAction *>("closeInline"));
        QTest::mouseClick(e->viewport(), Qt::LeftButton, Qt::NoModifier, small.center());
        QTRY_VERIFY(box(title));
        auto margin = w.findChild<QWidget *>("lineNumbers");
        QVERIFY(margin);
        auto clickGutter = [&] {
            auto atTitle = QPoint(margin->width() - ReviewMarkup::margin / 2,
                                  at(start).center().y() + e->viewport()->y());
            QTest::mouseClick(margin, Qt::LeftButton, Qt::NoModifier, atTitle);
        };
        clickGutter();
        QTRY_VERIFY(box(title) && box(note));
        clickGutter();
        QTRY_VERIFY(box(title) && !box(note));
        clickGutter();
        QTRY_VERIFY(box(title) && box(note));
        w.findChild<QAction *>("collapseThreads")->trigger();
        QTRY_VERIFY(!box(title) && !box(note));
        QTest::mouseClick(e->viewport(), Qt::LeftButton, Qt::NoModifier, e->markup.deletion(multi).center());
        QTRY_VERIFY(box(multi));
        QVERIFY(!box(multi)->geometry().intersects(e->markup.deletion(multi)));
        w.findChild<QAction *>("collapseThreads")->trigger();
        QSignalSpy mutations(e, &Editor::replace);
        w.resize(875, 735);
        QTRY_VERIFY(e->markup.deletion(title).top() > at(start).top());
        w.resize(1530, 940);
        QTRY_VERIFY(e->markup.deletion(title).top() == at(start).top());
        p.setSuggestionsVisible(false);
        QTRY_VERIFY(e->markup.deletion(title).isEmpty() && e->markup.deletion(multi).isEmpty());
        QCOMPARE(e->markup.onLine(2), QStringList{note});
        QCOMPARE(e->toPlainText(), base);
        p.setSuggestionsVisible(true);
        QTRY_COMPARE(e->toPlainText(), revised);
        QTRY_VERIFY(e->markup.deletion(title).isValid());
        QCOMPARE(mutations.size(), 0);
        e->selectRaw(0, 0);
        e->insertPlainText("% earlier\n");
        QTRY_COMPARE(e->markup.onLine(3).size(), 2);
        QTRY_VERIFY(e->markup.onLine(2).isEmpty());
        auto where = e->markup.deletion(title).center();
        QMenu decision;
        w.discussions->addContext(&decision, where);
        QVERIFY(decision.findChild<QAction *>("closeInline"));
        decision.findChild<QAction *>("closeInline")->trigger();
        QTRY_COMPARE(p.thread(title).value("state").toString(), "closed");
        context.findChild<QAction *>("acceptInline")->trigger();
        QTRY_VERIFY(p.saved());
        QVERIFY(p.file(id)->approved.contains("Cosets and index"));
        QVERIFY(!p.file(id)->approved.contains("Classes and index"));
    }

    void outsideGitSwitch_data() {
        QTest::addColumn<bool>("convert");
        QTest::newRow("LF") << false;
        QTest::newRow("CRLF") << true;
    }

    void outsideGitSwitch() {
        QFETCH(bool, convert);
        TestDirectory d;
        const auto root = paper(d);
        QVERIFY(!root.isEmpty());
        const auto path = root + "/main.tex";
        // A checkout made outside Coset follows the user's own Git policy.
        // Verify the exact bytes on both branches, including the line endings.
        const auto seed = read(path).replace("\r\n", "\n");
        QVERIFY(save(path, seed));
        auto checkout = [convert](QByteArray bytes) {
            if (convert)
                bytes.replace("\n", "\r\n");
            return bytes;
        };
        const auto original = checkout(seed);
        auto git = [&root](const QStringList &args) {
            QStringList options{"-C", root,
                                "-c", "user.name=Coset test",
                                "-c", "user.email=coset@example.invalid",
                                "-c", "commit.gpgSign=false",
                                "-c", "core.hooksPath=/dev/null"};
            return QProcess::execute(gitExecutable(), options + args) == 0;
        };
        QVERIFY(git({"init", "-q", "-b", "main"}));
        QVERIFY(git({"config", "core.autocrlf", convert ? "true" : "false"}));
        QVERIFY(git({"add", "main.tex"}));
        QVERIFY(git({"commit", "-q", "-m", "Original"}));
        QVERIFY(git({"switch", "-q", "-c", "alternative"}));
        const auto changed = "% Only on the other branch\n" + seed;
        const auto other = checkout(changed);
        QVERIFY(save(path, changed));
        QVERIFY(git({"commit", "-q", "-a", "-m", "Alternative"}));
        QVERIFY(git({"switch", "-q", "main"}));

        QCOMPARE(read(path), original);
        Window w(root);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.project.canEdit() && w.project.saved(), 5000);
        const auto id = w.activeId();
        QCOMPARE(w.editor->source().toUtf8(), original);
        QVERIFY(git({"switch", "-q", "alternative"}));
        QTRY_VERIFY_WITH_TIMEOUT(w.editor->isReadOnly(), 5000);
        QVERIFY(!w.project.canEdit());
        QTest::keyClicks(w.editor, "ignore");
        QCOMPARE(w.project.file(id)->text.toUtf8(), original);
        QCOMPARE(w.editor->source().toUtf8(), original);
        QCOMPARE(read(path), other);
        QVERIFY(w.project.outsideSaves().isEmpty());

        QVERIFY(git({"switch", "-q", "main"}));
        QTRY_VERIFY_WITH_TIMEOUT(w.project.canEdit() && w.project.saved(), 6000);
        QVERIFY(!w.editor->isReadOnly());
        QCOMPARE(w.activeId(), id);
        QCOMPARE(read(path), original);
        QVERIFY(w.project.outsideSaves().isEmpty());
        w.close();
    }

    void heldExternalSave() {
        TestDirectory d;
        auto root = paper(d);
        auto path = root + "/main.tex";
        auto initial = read(path);
        Project p;
        p.open(root);
        QTRY_VERIFY(p.ready());
        QVERIFY(save(path, "private A\n"));
        p.flush();
        QTRY_COMPARE(p.outsideSaves().size(), 1);
        QSignalSpy compared(&p, &Project::comparison), issues(&p, &Project::problem);
        p.compare(p.outsideSaves().first().toObject());
        QTRY_COMPARE(compared.size(), 1);
        auto old = compared[0][0].toJsonObject();
        QCOMPARE(old["live"].toString().toUtf8(), initial);
        QCOMPARE(old["externalText"].toString(), QString("private A\n"));
        QVERIFY(save(path, "private B\n"));
        p.decide(old, true);
        QTRY_VERIFY(!issues.isEmpty());
        QCOMPARE(p.file(p.mainId())->text.toUtf8(), initial);
        QCOMPARE(read(path), QByteArray("private B\n"));
        p.shutdown();
        Window w(root);
        w.show();
        QTRY_VERIFY(w.project.ready());
        auto *review = w.findChild<QPushButton *>("review");
        QTRY_VERIFY(review->isVisible() && review->isEnabled());
        review->click();
        QTRY_VERIFY(w.findChild<QDialog *>("comparison"));
        auto *keep = w.findChild<QPushButton *>("keep");
        QVERIFY(keep);
        QTRY_VERIFY(keep->isEnabled());
        QCOMPARE(keep->text(), "Ignore Changes");
        keep->click();
        QTRY_VERIFY(w.project.outsideSaves().isEmpty());
        QTRY_COMPARE(read(path), initial);
        const auto whole = "% from external editor\n" + initial + "% last line\n";
        QVERIFY(save(path, whole));
        w.project.flush();
        QTRY_VERIFY(review->isVisible() && review->isEnabled());
        review->click();
        QTRY_VERIFY(w.findChild<QPushButton *>("adopt"));
        QTRY_VERIFY(w.findChild<QPushButton *>("adopt")->isEnabled());
        QVERIFY(!w.findChild<QPushButton *>("checkAll")->isVisible());
        QCOMPARE(w.findChild<QPushButton *>("adopt")->text(), "Apply Changes");
        w.findChild<QPushButton *>("adopt")->click();
        QTRY_COMPARE(w.editor->source().toUtf8(), whole);
        QTRY_VERIFY(w.project.outsideSaves().isEmpty());
        w.close();
    }

    void closingAfterLastKey() {
        // Closing immediately after typing must read the change receipt,
        // even if the helper sees EOF before it processes the edit.
        QVERIFY2(pending().isEmpty(), qPrintable(pending()));
        for (int i = 0; i < 8; i++) {
            TestDirectory d;
            auto root = paper(d);
            auto original = read(root + "/main.tex");
            Project p;
            p.open(root);
            QTRY_VERIFY(p.ready());
            QVERIFY(p.edit(p.mainId(), 0, "", "% closing\n", 1));
            p.shutdown();
            QCOMPARE(read(root + "/main.tex"), "% closing\n" + original);
            QVERIFY2(pending().isEmpty(), qPrintable(pending()));
        }
    }

    void crashBeforeDelivery() {
        TestDirectory d;
        auto root = paper(d);
        auto path = root + "/main.tex";
        auto original = read(path);
        QProcess child;
        child.start(QCoreApplication::applicationFilePath(), {"--crash-test", root});
        QVERIFY(child.waitForFinished(appLaunchTimeout));
        QCOMPARE(child.exitCode(), 82);
        QVERIFY(!pending().isEmpty());
        Project p;
        p.open(root);
        QTRY_VERIFY_WITH_TIMEOUT(p.ready(), 7000);
        QTRY_COMPARE_WITH_TIMEOUT(read(path), "% recovered\n" + original, 5000);
        QTRY_VERIFY(pending().isEmpty());
        QCOMPARE(p.file(p.mainId())->text.toUtf8(), "% recovered\n" + original);
    }

    void exportIncludesChosenFiles() {
        TestDirectory d;
        const auto root = paper(d);
        QVERIFY(save(root + "/prepare.sh", "echo paper\n"));
        QVERIFY(save(root + "/unrelated.raw", "unrelated"));
        Project p;
        p.open(root);
        QTRY_VERIFY(p.saved());
        QSignalSpy offered(&p, &Project::extraFiles), saved(&p, &Project::exported);
        p.listExtras();
        QTRY_COMPARE(offered.size(), 1);
        auto options = offered.takeFirst().at(0).toStringList();
        QVERIFY(options.contains("prepare.sh"));
        const auto zip = d.filePath("Paper.zip");
        p.exportPaper(zip, {"prepare.sh"});
        QTRY_COMPARE_WITH_TIMEOUT(saved.size(), 1, 5000);
        const auto copy = d.filePath("Unpacked");
        QCOMPARE(QProcess::execute(Desktop::service(), {"import-paper", zip, copy}), 0);
        for (auto file : {"main.tex", "preamble.tex", "references.bib", "sections/counting.tex",
                          "figures/cosets.pdf", "prepare.sh"})
            QCOMPARE(read(copy + "/" + file), read(root + "/" + file));
        QVERIFY(!QFileInfo::exists(copy + "/unrelated.raw"));
        const auto plan = Features::call(
            {{"feature", "archive"}, {"extras", QJsonArray::fromStringList(options)}, {"open", 1}});
        QVERIFY(plan["selected"].toArray().contains("prepare.sh"));
        QVERIFY(!plan["selected"].toArray().contains("unrelated.raw"));
        QVERIFY(plan["notice"].toString().contains("suggestion"));
        auto target = d.filePath("Duplicate");
        QSignalSpy duplicated(&p, &Project::duplicated);
        p.exportPaper(target, {"prepare.sh"}, {}, true);
        QTRY_COMPARE_WITH_TIMEOUT(duplicated.size(), 1, 5000);
        QCOMPARE(read(target + "/main.tex"), read(root + "/main.tex"));
        QCOMPARE(read(target + "/prepare.sh"), read(root + "/prepare.sh"));
        QVERIFY(!QFileInfo::exists(target + "/unrelated.raw"));
        const auto archive = read(zip);
        QSignalSpy refused(&p, &Project::problem);
        p.exportPaper(zip, {});
        p.exportPaper(root + "/paper.zip", {});
        QCOMPARE(refused.size(), 2);
        QCOMPARE(read(zip), archive);
        QVERIFY(!QFileInfo::exists(root + "/paper.zip"));
    }

    void performance() {
        if (qEnvironmentVariableIsEmpty("COSET_BENCHMARK"))
            QSKIP("Use linux/tests/measure.py");
        TestDirectory d;
        auto root = paper(d);
        QElapsedTimer clock;
        clock.start();
        Window w(root);
        QSignalSpy failures(&w.typesetter, &Typesetter::failed);
        w.show();
        QTRY_VERIFY_WITH_TIMEOUT(w.preview->drawn() || !failures.isEmpty(), externalWait(20000));
        auto diagnostic = [&] {
            return (failures.isEmpty() ? QString() : failures.last().first().toString() + "\n") +
                   w.typesetter.lastLog().right(1000);
        };
        QVERIFY2(failures.isEmpty() && w.preview->drawn(), qPrintable(diagnostic()));
        const auto first = clock.elapsed();
        const int copies = qEnvironmentVariableIntValue("COSET_BENCHMARK_SECTIONS");
        QVERIFY(copies >= 3);
        const int middle = (copies + 1) / 2;
        const bool single = qEnvironmentVariableIntValue("COSET_BENCHMARK_SINGLE");
        const bool illustrated = qEnvironmentVariableIntValue("COSET_BENCHMARK_ILLUSTRATED");
        const bool tour = qEnvironmentVariableIntValue("COSET_BENCHMARK_TOUR");
        const bool idle = qEnvironmentVariableIntValue("COSET_BENCHMARK_IDLE");
        QCOMPARE(w.preview->pageCount(), illustrated ? 15 : copies + 1);
        QList<qint64> input, verified, shown, live;
        int target = -1, position = -1;
        PublicationPtr frame;
        connect(&w.typesetter, &Typesetter::pageReady, &w, [&](PublicationPtr page, int from, int to) {
            if (from <= target && target <= to)
                frame = page;
        });
        qint64 built = -1, ready = -1, early = -1;
        int accelerated = 0, resumed = 0, checkpoint = 0, framesShown = 0, preparedInputs = 0;
        connect(w.preview, &Preview::renderedPreview, &w, [&](int page) {
            if (page == target && early < 0)
                early = clock.elapsed();
        });
        connect(&w.typesetter, &Typesetter::completed, &w, [&] { built = clock.elapsed(); });
        connect(w.preview, &Preview::rendered, &w, [&](int page) {
            if (built >= 0 && page == target && ready < 0)
                ready = clock.elapsed();
        });
        QElapsedTimer frames;
        qint64 gap = 0;
        QTimer ticker;
        ticker.setTimerType(Qt::PreciseTimer);
        connect(&ticker, &QTimer::timeout, &w, [&] { gap = qMax(gap, frames.restart()); });
        frames.start();
        ticker.start(8);
        for (int n = 0; n < 20; ++n) {
            // Visit two pages in the same appendix as well as different input files.
            const bool returning = idle && n == 18;
            if (returning) {
                QTest::qWait(62000);
                QVERIFY(!(w.typesetter.readiness() & 2));
            }
            if (!n || (tour && n % 4 == 0) || returning) {
                QString path = single ? "main.tex" : QString("sections/part-%1.tex").arg(middle);
                QString marker = QString("\\label{ex:permutations-%1}").arg(middle);
                int page = 0;
                if (illustrated) {
                    const QPair<int, QString> passages[] = {{3, "sections/part-2.tex"},
                                                            {5, "sections/part-5.tex"},
                                                            {8, "sections/part-7.tex"},
                                                            {12, "appendices/details.tex"},
                                                            {14, "appendices/details.tex"}};
                    const auto &passage = passages[tour && !returning ? n / 4 : 0];
                    page = passage.first;
                    path = passage.second;
                    marker = QString("\\label{bench:%1}").arg(page);
                }
                for (auto f : w.project.files())
                    if (f.path == path && f.id != w.activeId())
                        w.openFile(f.id);
                const auto source = w.editor->source();
                const int label = source.indexOf(marker);
                QVERIFY(label >= 0);
                position = source.indexOf("Let $G=", label);
                QVERIFY(position >= 0);
                auto location =
                    w.typesetter.current()->forward(path, source.left(position).count('\n') + 1, 0);
                target = location.page;
                if (illustrated)
                    QCOMPARE(target, page - 1);
                QVERIFY(w.preview->jump(location, .40));
                QTRY_VERIFY_WITH_TIMEOUT(w.preview->drawn(), 3000);
                w.editor->selectRaw(position, position);
                QElapsedTimer prepare;
                prepare.start();
                int start, last;
                auto prepared = [&] {
                    const int capability = hasForkedWorker() ? 4 : 2;
                    return (w.typesetter.readiness(&start, &last) & capability) && start <= target && target <= last;
                };
                QTest::qWait(50); // Allow the focus change to reach the worker.
                while (!prepared() && prepare.elapsed() < externalWait(illustrated ? 20000 : 8500))
                    QTest::qWait(50);
                qInfo() << path << "page" << target + 1 << "prepared in" << prepare.elapsed()
                        << "ms, worker state" << w.typesetter.readiness() << "pages" << start + 1 << last + 1;
                if (illustrated)
                    QVERIFY(prepared());
            }
            frame.reset();
            const QString replacement = n % 2 ? "Let" : "Say";
            auto c = w.editor->textCursor();
            c.setPosition(position);
            c.setPosition(position + 3, QTextCursor::KeepAnchor);
            w.editor->setTextCursor(c);
            built = -1;
            ready = early = -1;
            frames.restart();
            clock.restart();
            w.editor->insertPlainText(replacement);
            input.append(clock.elapsed());
            QTRY_VERIFY_WITH_TIMEOUT(ready >= 0 || !failures.isEmpty(), externalWait(10000));
            QVERIFY2(failures.isEmpty() && ready >= 0, qPrintable(diagnostic()));
            if (qEnvironmentVariableIsSet("COSET_BENCHMARK_DETAIL"))
                qInfo() << "Edit" << n + 1 << "input" << input.last() << "first" << early << "built" << built
                        << "rendered" << ready << "max gap" << gap
                        << "prepared input" << (frame && frame->usedPreparedInput);
            verified.append(built);
            shown.append(ready);
            live.append(early >= 0 ? qMin(early, ready) : ready);
            framesShown += (early >= 0);
            preparedInputs += (early >= 0 && frame && frame->usedPreparedInput);
            const auto stats = w.typesetter.report();
            accelerated += stats["accelerated"].toBool();
            resumed += stats["resumed"].toBool();
            checkpoint += stats["checkpoint"].toBool();
            QVERIFY(pdfText(w.typesetter.current(), target).contains(replacement));
            if (illustrated) {
                QVERIFY(early >= 0 && early < ready);
                QVERIFY(frame && pdfText(frame, target).contains(replacement));
            }
            QVERIFY(w.project.outsideSaves().isEmpty());
        }
        ticker.stop();
        if (illustrated) {
            // The final ordinary verification compares all pages and preserves SyncTeX.
            QTRY_VERIFY_WITH_TIMEOUT(w.typesetter.report()["matched"].toBool(), externalWait(20000));
            QVERIFY(w.typesetter.current()->indexed());
        }
        auto summary = [](QList<qint64> values) {
            std::sort(values.begin(), values.end());
            return QString("median %1, p95 %2 ms")
                .arg((values.at(9) + values.at(10)) * .5)
                .arg(values.at(18));
        };
        qInfo().noquote() << w.preview->pageCount() << "pages." << w.editor->source().size()
                          << "characters in active file. First render" << first << "ms. Input"
                          << summary(input) << "Complete PDF" << summary(verified) << "Paintable"
                          << summary(shown) << "First visible" << summary(live) << "Checks" << accelerated
                          << resumed << checkpoint << framesShown << "Prepared inputs" << preparedInputs
                          << "Longest gap in 8 ms event timer" << gap
                          << "ms";
        w.close();
    }

    void sandbox() {
        TestDirectory home;
        QVERIFY(home.isValid());
        QVERIFY(QDir().mkpath(home.filePath("job")));
        QVERIFY(save(home.filePath("outside.tex"), "\\typeout{EXTERNAL-SENTINEL}\n"));
        QVERIFY(
            save(home.filePath("job/main.tex"), QByteArray("\\documentclass{article}\n\\begin{document}\n") +
                                                    "\\immediate\\write18{touch unwanted}\n"
                                                    "\\IfFileExists{" +
                                                    home.filePath("outside.tex").toUtf8() +
                                                    "}{\\typeout{EXTERNAL-SENTINEL}}{}\n"
                                                    "hello\\end{document}\n"));
#ifdef Q_OS_WIN
        // The Windows launcher is embedded in the feature library.
        Typesetter job;
        job.compile(Snapshot{"main.tex", {{ "main.tex", read(home.filePath("job/main.tex")) }}, false}, true);
        QTRY_VERIFY_WITH_TIMEOUT(!job.busy(), 120000);
        QVERIFY2(job.current(), qPrintable(job.lastLog().left(480)));
        QVERIFY(!job.lastLog().contains("EXTERNAL-SENTINEL"));
        QVERIFY(!QFileInfo::exists(QDir(job.buildFolder()).filePath("unwanted")));
        QVERIFY(QFileInfo::exists(job.current()->pdf));
#else
        QProcess latex;
        latex.setWorkingDirectory(home.filePath("job"));
        latex.start(Desktop::executable("coset-tex-run"), {"latex", "main.tex"});
        QVERIFY(latex.waitForFinished(7000));
        QCOMPARE(latex.exitCode(), 0);
        QVERIFY(!QFileInfo::exists(home.filePath("job/unwanted")));
        QVERIFY(!latex.readAllStandardOutput().contains("EXTERNAL-SENTINEL"));
        QVERIFY(QFileInfo::exists(home.filePath("job/main.pdf")));
#endif
    }

private:
    TestDirectory home;
};

int main(int argc, char **argv) {
    QApplication app(argc, argv);
#ifdef Q_OS_WIN
    WindowsTest::prepareCapture();
#endif
    Appearance::install();
    if (argc == 3 && !strcmp(argv[1], "--crash-test")) {
        Project child;
        QObject::connect(&child, &Project::refreshed, &child, [&] {
            if (child.edit(child.mainId(), 0, "", "% recovered\n", 1))
                std::_Exit(82); // bypass destructors and transport acknowledgments
            std::_Exit(81);
        });
        child.open(app.arguments().at(2));
        QTimer::singleShot(5000, &app, &QApplication::quit);
        return app.exec();
    }
    Typesetter::Drain drain;
    Workspace tests;
    return QTest::qExec(&tests, argc, argv);
}
#include "workspace.moc"
