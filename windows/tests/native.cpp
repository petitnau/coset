#include "desktop.h"
#include "fileio.h"
#include "fixtures.h"
#include "launch.h"
#include "papertext.h"
#include "pdfcheck.h"
#include "print.h"
#include "samplepdf.h"
#include "updates.h"
#include <QApplication>
#include <QDesktopServices>
#include <QMessageBox>
#include <QPdfDocument>
#include <QPrinter>
#include <QProcess>
#include <QPushButton>
#include <QSignalSpy>
#include <QTest>
#include <QTimer>

namespace {
bool writeFile(const QString &path, const QByteArray &data) {
    QFile file(path);
    return file.open(QIODevice::WriteOnly | QIODevice::NewOnly) && file.write(data) == data.size() &&
           file.flush();
}
} // namespace

class Native final : public QObject {
    Q_OBJECT
    QUrl opened;
    QTemporaryDir home;

public slots:
    void capture(const QUrl &url) { opened = url; }

private slots:
    void initTestCase() {
        QVERIFY(home.isValid());
        const auto local = qEnvironmentVariable("LOCALAPPDATA");
        QVERIFY(!local.isEmpty());
        QVERIFY2(Desktop::samePath(Desktop::defaultHome(), local + "/Coset"),
                 "The Qt state directory must match the service and feature library");
        const auto state = home.filePath("État privé");
        QVERIFY(WindowsTest::useHome(state));
    }

    void nativePaths() {
        QCOMPARE(Desktop::path("/C:/Public/École"), QString("C:/Public/École"));
        QVERIFY(Desktop::samePath("C:/Papers/École", "c:\\papers\\École"));
        QVERIFY(!Desktop::samePath("C:/Papers/École", "C:/Papers/École 1"));
        QVERIFY(Desktop::insideProject("C:/Papers/child", "C:/Papers"));
        QVERIFY(Desktop::insideProject("C:/Papers", "C:/"));
        QVERIFY(Desktop::insideProject("C:/Papers", "C:\\"));
        QVERIFY(!Desktop::insideProject("D:/Papers", "C:/"));
    }

    void launch() {
        Launch first;
        QCOMPARE(first.start({}), Launch::Primary);
        QSignalSpy paths(&first, &Launch::requested);
        QProcess child;
        const QString file = home.filePath("Algèbre & géométrie/main.tex");
        child.start(QCoreApplication::applicationFilePath(), {"--forward", file});
        QTRY_COMPARE_WITH_TIMEOUT(child.state(), QProcess::NotRunning, 30000);
        QVERIFY2(child.exitCode() == 0, qPrintable(child.readAllStandardError()));
        QCOMPARE(paths.size(), 1);
        QCOMPARE(paths.first().first().toStringList(), QStringList{file});
    }

    void imports() {
        auto source = home.filePath("Étude 1.tex");
        const auto text = QByteArray("TeX\r\n");
        QVERIFY(writeFile(source, text));
        auto bytes = FileIO::selected(source);
        QVERIFY(bytes);
        QCOMPARE(*bytes, text);
        QVERIFY(!FileIO::selected(source + ":stream"));
        QVERIFY(!FileIO::selected(home.path()));
        auto alias = home.filePath("alias.tex");
        QVERIFY(WindowsTest::linkFile(source, alias));
        QVERIFY(!FileIO::selected(alias));
        QVERIFY(!FileIO::selected(source));
        QVERIFY(FileIO::stamp(alias).isEmpty());
        QFile large(home.filePath("large.png"));
        QVERIFY(large.open(QIODevice::WriteOnly));
        QVERIFY(large.resize(FileIO::limit + 1));
        large.close();
        QVERIFY(!FileIO::selected(large.fileName()));
    }

    void exports() {
        auto project = home.filePath("Paper");
        QVERIFY(Desktop::insideProject(project.toUpper() + "/chapter", project));
        QVERIFY(!Desktop::insideProject(project + " 1", project));
        auto path = home.filePath("Résultat.pdf");
        auto missing = FileIO::stamp(path);
        QVERIFY(!missing.isEmpty() && !FileIO::replacing(missing));
        QVERIFY(writeFile(path, "other"));
        auto initial = FileIO::stamp(path);
        QVERIFY(initial != missing && FileIO::replacing(initial));
        auto publish = [&](bool replace) {
            QTemporaryFile output(home.filePath(".coset-pdf-XXXXXX"));
            if (!output.open() || output.write("saved") != 5 || !output.flush() ||
                !FileIO::publish(output, path, replace))
                return false;
            output.setAutoRemove(false);
            return true;
        };
        QVERIFY(!publish(false));
        QCOMPARE(FileIO::stamp(path), initial);
        QVERIFY(publish(true));
        QVERIFY(FileIO::stamp(path) != initial);
        QCOMPARE(FileIO::selected(path).value_or(""), QByteArray("saved"));
        QVERIFY(QFile::remove(path));
        QVERIFY(publish(false));
        QCOMPARE(FileIO::selected(path).value_or(""), QByteArray("saved"));
    }

    void pdfComparison() {
        const auto first = samplePDF(), second = samplePDF(true);
        using PDF = std::unique_ptr<void, decltype(&PdfCheck::close)>;
        int32_t count = 0;
        PDF a(PdfCheck::open(first.constData(), first.size(), &count), PdfCheck::close);
        QVERIFY(a);
        QCOMPARE(count, 2);
        PDF b(PdfCheck::open(second.constData(), second.size(), &count), PdfCheck::close);
        QVERIFY(b);
        QCOMPARE(count, 2);
        QVERIFY(PdfCheck::samePage(a.get(), b.get(), 0));
        QVERIFY(!PdfCheck::samePage(a.get(), b.get(), 1));
        QVERIFY(!PdfCheck::samePage(a.get(), b.get(), 2));
        const auto hidden = samplePDF(false, true);
        PDF c(PdfCheck::open(hidden.constData(), hidden.size(), &count), PdfCheck::close);
        QVERIFY(c);
        QVERIFY(!PdfCheck::samePage(a.get(), c.get(), 1));
        QVERIFY(!PdfCheck::open("invalid", 7, &count));
    }

    void pdfLinks() {
        auto source = home.filePath("liens.pdf");
        QVERIFY(writeFile(source, samplePDF()));
        QPdfDocument pdf;
        QCOMPARE(pdf.load(source), QPdfDocument::Error::None);
        PaperText reader(pdf, source);
        auto internal = reader.linkAt({0, {30, 80}});
        QCOMPARE(internal.target, 1);
        QCOMPARE(internal.height, 100.);
        QCOMPARE(reader.linkAt({0, {30, 180}}).url, QUrl("https://example.invalid/"));
        QVERIFY(!reader.linkAt({0, {30, 280}}).active());
        QVERIFY(!reader.linkAt({1, {30, 80}}).active());
        QCOMPARE(reader.linkAt({0, {30, 80}}).target, 1);
    }

    void printDestinationWithNoPrinters() {
        QWidget owner;
        QCOMPARE(printDestination(&owner, {"Local printer"}), PrintDestination::Printer);
        for (const bool save : {false, true}) {
            bool shown = false;
            QTimer::singleShot(0, &owner, [&] {
                if (auto dialog = owner.findChild<QMessageBox *>()) {
                    shown = dialog->isVisible() && dialog->defaultButton()
                        && dialog->defaultButton()->text() == "Export PDF…";
                    if (save && shown)
                        dialog->defaultButton()->click();
                    else
                        dialog->reject();
                }
            });
            const auto result = printDestination(&owner, {});
            QVERIFY(shown);
            QCOMPARE(result, save ? PrintDestination::Export : PrintDestination::Cancel);
        }
    }

    void printRange() {
        auto source = home.filePath("source.pdf");
        auto printed = home.filePath("printed.pdf");
        QVERIFY(writeFile(source, samplePDF()));
        QPdfDocument pdf;
        QCOMPARE(pdf.load(source), QPdfDocument::Error::None);
        QPrinter printer;
        printer.setOutputFormat(QPrinter::PdfFormat);
        printer.setOutputFileName(printed);
        printer.setPrintRange(QPrinter::PageRange);
        printer.setFromTo(2, 2);
        QVERIFY(printPages(pdf, printer));
        QPdfDocument result;
        QCOMPARE(result.load(printed), QPdfDocument::Error::None);
        QCOMPARE(result.pageCount(), 1);
        const auto image = result.render(0, {200, 200});
        QVERIFY(!image.isNull());
        const auto sample = image.pixelColor(100, 100);
        QVERIFY(sample.blue() > 200 && sample.red() < 40);
    }

    void updatePolicy() {
        if (CosetUpdate::hasFeed()) {
            // A prerelease must opt in even when packaged with a trusted
            // key. Leave all network traffic to the offline mock suite.
            QCOMPARE(CosetUpdate::publicKey().size(), 32);
            QCOMPARE(CosetUpdate::automaticByDefault(), !CosetUpdate::platform().version.contains('-'));
            return;
        }
        QVERIFY(!CosetUpdate::automaticByDefault());
        QWidget owner;
        QDesktopServices::setUrlHandler("https", this, "capture");
        auto restore = qScopeGuard([] { QDesktopServices::unsetUrlHandler("https"); });
        CosetUpdate::start();
        QVERIFY(opened.isEmpty());
        CosetUpdate::check(&owner);
        auto dialog = owner.findChild<QMessageBox *>("windowsUpdates");
        QVERIFY(dialog && dialog->isVisible());
        QVERIFY(dialog->text().contains("Windows"));
        QCOMPARE(dialog->defaultButton(), dialog->button(QMessageBox::Close));
        auto action = dialog->findChild<QPushButton *>("openReleases");
        QVERIFY(action && opened.isEmpty());
        action->click();
        QCOMPARE(opened, QUrl("https://github.com/petitnau/coset/releases"));
    }
};

int main(int argc, char **argv) {
    QApplication app(argc, argv);
    if (app.arguments().value(1) == "--forward") {
        Launch second;
        return second.start(app.arguments().mid(2)) == Launch::Delivered ? 0 : 1;
    }
    Native checks;
    return QTest::qExec(&checks, argc, argv);
}
#include "native.moc"
