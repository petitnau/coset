#include "workspace.h"
#include "editor.h"
#include "paper.h"
#include "ui.h"
#include <QApplication>
#include <QDir>
#include <QLineEdit>
#include <QMessageBox>
#include <QPainter>
#include <QPdfPageNavigator>
#include <QPdfView>
#include <QPdfWriter>
#include <QScrollBar>
#include <QStandardPaths>
#include <QStatusBar>
#include <QTemporaryDir>
#include <QTest>
#include <QTimer>

namespace {
bool writeFile(const QString &path, const QByteArray &bytes) {
    QFile f(path);
    return f.open(QIODevice::WriteOnly) && f.write(bytes) == bytes.size();
}
QByteArray readFile(const QString &path) {
    QFile f(path);
    return f.open(QIODevice::ReadOnly) ? f.readAll() : QByteArray();
}

QByteArray makePDF(int count) {
    QByteArray bytes;
    QBuffer data(&bytes);
    if (!data.open(QIODevice::WriteOnly))
        return {};
    {
        QPdfWriter pdf(&data);
        pdf.setResolution(72);
        QPainter painter(&pdf);
        for (int page = 1; page <= count; ++page) {
            if (page > 1 && !pdf.newPage())
                return {};
            painter.drawText(50, 50, QString("Page %1 of %2").arg(page).arg(count));
        }
    }
    return bytes;
}

struct Project {
    QTemporaryDir tmp;
    QString root = tmp.filePath("Étude 1");
    QString state = tmp.filePath("Private state");
    QString main = root + "/main.tex";
    QString chapter = root + "/parts/chapter.tex";
    QByteArray original = "\\documentclass{article}\r\n% π 🌙\r\n";
    bool create() {
        return tmp.isValid() && QDir().mkpath(root + "/parts") && writeFile(main, original) &&
               writeFile(chapter, "A chapter.\n") && writeFile(root + "/.cosetignore", "excluded.tex\n") &&
               writeFile(root + "/excluded.tex", "Keep this private.");
    }
};

bool closeWith(Workspace &window, QMessageBox::StandardButton answer) {
    QTimer::singleShot(0, &window, [&window, answer] {
        auto box = window.findChild<QMessageBox *>();
        QVERIFY(box);
        if (auto button = box->button(answer))
            button->click();
        else {
            box->reject();
            QFAIL("Expected this choice in the confirmation dialog.");
        }
    });
    return window.close();
}
} // namespace

class WorkspaceTest final : public QObject {
    Q_OBJECT
private slots:
    void editAndNavigate() {
        Project p;
        QVERIFY(p.create());
        Workspace w;
        QCOMPARE(w.openProject(p.root, p.state), QString());
        w.show();
        auto editor = w.findChild<Editor *>();
        auto files = w.findChild<QTreeWidget *>("files");
        auto save = w.findChild<QAction *>("save");
        QVERIFY(editor && files && save);
        QCOMPARE(editor->source().toUtf8(), p.original);
        QVERIFY(!save->isEnabled());
        QVERIFY(files->findItems("excluded.tex", Qt::MatchRecursive).isEmpty());
        auto other = files->findItems("chapter.tex", Qt::MatchRecursive);
        QCOMPARE(other.size(), 1);
        auto first = files->currentItem();
        editor->moveCursor(QTextCursor::End);
        QTest::keyClicks(editor, "abc");
        QVERIFY(w.isWindowModified());
        QVERIFY(save->isEnabled());
        QTest::keyClick(editor, Qt::Key_Z, Qt::ControlModifier);
        QCOMPARE(editor->source().toUtf8(), p.original);
        QVERIFY(!w.isWindowModified());
        w.findChild<QAction *>("redo")->trigger();
        QCOMPARE(editor->source().toUtf8(), p.original + "abc");
        QTest::keyClick(editor, Qt::Key_Return);
        QCOMPARE(editor->source().toUtf8(), p.original + "abc\r\n");
        const auto cursor = editor->textCursor().position();
        files->setCurrentItem(other.first());
        QCOMPARE(editor->source(), QString("A chapter.\n"));
        editor->insertPlainText("序 ");
        files->setCurrentItem(first);
        QCOMPARE(editor->textCursor().position(), cursor);
        QCOMPARE(readFile(p.main), p.original);
        save->trigger();
        QVERIFY(!w.isWindowModified());
        QCOMPARE(readFile(p.main), p.original + "abc\r\n");
        QCOMPARE(readFile(p.chapter), QByteArray("序 A chapter.\n"));
        QVERIFY(!QFileInfo::exists(p.root + "/LocalSessions"));
        QCOMPARE(w.statusBar()->currentMessage(), QString("Saved locally"));
        editor->insertPlainText("x");
        QVERIFY(w.statusBar()->currentMessage().isEmpty());
        QVERIFY(w.isWindowModified());
        QTest::keyClick(editor, Qt::Key_Z, Qt::ControlModifier);
        QCOMPARE(editor->source().toUtf8(), readFile(p.main));
        QVERIFY(!w.isWindowModified());
        QVERIFY(w.close());
    }

    void chooseMainSource() {
        Project p;
        QVERIFY(p.create());
        QVERIFY(QFile::rename(p.main, p.root + "/z-paper.ltx"));
        Workspace w;
        QCOMPARE(w.openProject(p.root, p.state), QString());
        QCOMPARE(w.findChild<Editor *>()->source().toUtf8(), p.original);
        QVERIFY(!w.isWindowModified());
    }

    void conflictPreservesBothVersions() {
        Project p;
        QVERIFY(p.create());
        Workspace w;
        QCOMPARE(w.openProject(p.root, p.state), QString());
        w.show();
        auto editor = w.findChild<Editor *>();
        editor->insertPlainText("Mine. ");
        QVERIFY(writeFile(p.main, "From another editor.\n"));
        w.findChild<QAction *>("save")->trigger();
        QCOMPARE(readFile(p.main), QByteArray("From another editor.\n"));
        QVERIFY(editor->source().startsWith("Mine. "));
        QVERIFY(w.isWindowModified());
        QVERIFY(w.findChild<QLabel *>("notice")->isVisible());
        QVERIFY(!closeWith(w, QMessageBox::Save));
        QVERIFY(!closeWith(w, QMessageBox::Cancel));
        QVERIFY(w.isWindowModified());
        QVERIFY(closeWith(w, QMessageBox::Discard));
        QCOMPARE(readFile(p.main), QByteArray("From another editor.\n"));
    }

    void recoverAndSaveOnClose() {
        Project p;
        QVERIFY(p.create());
        {
            Workspace w;
            QCOMPARE(w.openProject(p.root, p.state), QString());
            Workspace second;
            QVERIFY(!second.openProject(p.root, p.state).isEmpty());
            w.findChild<Editor *>()->insertPlainText("Restored. ");
            QVERIFY(w.isWindowModified());
            // Simulate process exit without a normal closeEvent.
        }
        QCOMPARE(readFile(p.main), p.original);
        Workspace restored;
        QCOMPARE(restored.openProject(p.root, p.state), QString());
        restored.show();
        QVERIFY(restored.isWindowModified());
        QVERIFY(restored.findChild<Editor *>()->source().startsWith("Restored. "));
        QVERIFY(closeWith(restored, QMessageBox::Save));
        QCOMPARE(readFile(p.main), "Restored. " + p.original);
    }

    void findInSource() {
        Project p;
        QVERIFY(p.create());
        Workspace w;
        QCOMPARE(w.openProject(p.chapter, p.state), QString());
        w.show();
        // Widget-scoped shortcuts need an active top-level window, even
        // when QtTest injects the keystroke directly into the line edit.
        w.activateWindow();
        QTRY_VERIFY(w.isActiveWindow());
        auto editor = w.findChild<Editor *>();
        QCOMPARE(editor->source(), QString("A chapter.\n"));
        w.findChild<QAction *>("find")->trigger();
        auto find = w.findChild<CosetUi::SourceFind *>();
        auto field = find->findChild<QLineEdit *>();
        QVERIFY(field && field->isVisible());
        QTRY_VERIFY(field->hasFocus());
        QTest::keyClicks(field, "chapter");
        QCOMPARE(editor->textCursor().selectedText(), QString("chapter"));
        QTest::keyClick(field, Qt::Key_Escape);
        QTRY_VERIFY(!find->isVisible());
        QTRY_VERIFY(editor->hasFocus());
        QVERIFY(!w.isWindowModified());
    }

    void reloadPDF() {
        Paper paper;
        paper.resize(500, 530);
        paper.show();
        auto view = paper.findChild<QPdfView *>();
        auto next = paper.findChild<QToolButton *>("nextPage");
        auto previous = paper.findChild<QToolButton *>("previousPage");
        auto fit = paper.findChild<QToolButton *>("fitPDF");
        auto reload = paper.findChild<QToolButton *>("reloadPDF");
        QVERIFY(view && next && previous && fit && reload);
        auto navigator = view->pageNavigator();
        QByteArray contents = makePDF(4);
        connect(&paper, &Paper::reload, &paper, [&] { paper.display("main.pdf", contents, {}); });
        paper.display("main.pdf", contents, {});
        QTRY_COMPARE(view->document()->pageCount(), 4);
        QTRY_VERIFY(view->isVisible());
        fit->click();
        QCOMPARE(view->zoomMode(), QPdfView::ZoomMode::FitInView);
        next->click();
        QTRY_COMPARE(navigator->currentPage(), 1);
        next->click();
        QTRY_COMPARE(navigator->currentPage(), 2);
        QTRY_VERIFY(view->verticalScrollBar()->value() > 0);

        contents = makePDF(5);
        reload->click();
        QTRY_COMPARE(view->document()->pageCount(), 5);
        QTRY_COMPARE(navigator->currentPage(), 2);
        QCOMPARE(view->zoomMode(), QPdfView::ZoomMode::FitInView);
        QTRY_VERIFY(view->verticalScrollBar()->value() > 0);
        contents = makePDF(2);
        reload->click();
        QTRY_COMPARE(view->document()->pageCount(), 2);
        QTRY_COMPARE(navigator->currentPage(), 1);
        QVERIFY(!next->isEnabled());
        QVERIFY(previous->isEnabled());

        paper.display("appendix.pdf", makePDF(3), {});
        QTRY_COMPARE(view->document()->pageCount(), 3);
        QTRY_COMPARE(navigator->currentPage(), 0);
        QVERIFY(!previous->isEnabled());
        QVERIFY(!view->document()->render(0, {128, 180}).isNull());
        QVERIFY(paper.close());
    }

    void viewExistingPDF() {
        Project p;
        QVERIFY(p.create());
        auto path = p.root + "/main.pdf";
        const auto valid = makePDF(2);
        QVERIFY(writeFile(path, valid));
        Workspace w;
        QCOMPARE(w.openProject(p.root, p.state), QString());
        w.show();
        auto view = w.findChild<QPdfView *>();
        auto paper = w.findChild<Paper *>();
        QVERIFY(view && paper);
        QTRY_COMPARE(view->document()->pageCount(), 2);
        QVERIFY(view->isVisible());
        QVERIFY(!view->document()->render(0, {128, 180}).isNull());
        const auto capture = qEnvironmentVariable("COSET_WINDOWS_CAPTURE");
        if (!capture.isEmpty()) {
            QTest::qWait(450);
            QVERIFY(w.grab().save(capture));
        }
        w.findChild<QAction *>("layout-source")->trigger();
        QVERIFY(!view->isVisible());
        w.findChild<QAction *>("layout-split")->trigger();
        QVERIFY(view->isVisible());
        // A failed refresh must never show stale pages as the new document.
        QVERIFY(writeFile(path, "Invalid PDF"));
        paper->reload();
        QTRY_VERIFY(!view->isVisible());
        auto message = w.findChild<QLabel *>("pdfMessage");
        QVERIFY(message->isVisible());
        QVERIFY(message->text().contains("Couldn’t open"));
        QVERIFY(writeFile(path, valid));
        paper->reload();
        QTRY_VERIFY(view->isVisible());
        QTRY_COMPARE(view->document()->pageCount(), 2);
        QVERIFY(!message->isVisible());
        QVERIFY(!w.isWindowModified());
        QCOMPARE(readFile(p.main), p.original);
        // Exercise teardown with a loaded document and a live viewport.
        QVERIFY(w.close());
    }
};

int main(int argc, char **argv) {
    QApplication::setAttribute(Qt::AA_DontUseNativeDialogs);
    QStandardPaths::setTestModeEnabled(true);
    QApplication app(argc, argv);
    CosetUi::installStyle();
    WorkspaceTest suite;
    return QTest::qExec(&suite, argc, argv);
}

#include "workspace.moc"
