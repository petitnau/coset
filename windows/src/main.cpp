#include "ui.h"
#include "workspace.h"
#include <QApplication>
#include <QCommandLineParser>
#include <QDir>
#include <QFileDialog>
#include <QMessageBox>
#include <QStandardPaths>
#include <memory>

namespace {
bool launch(QString path = {}, QWidget *owner = nullptr) {
    if (path.isEmpty()) {
        const QDir bundle(QCoreApplication::applicationDirPath());
        const auto initial = !owner && bundle.exists("Example/main.tex") ? bundle.absolutePath() : QString();
        path = QFileDialog::getExistingDirectory(owner, "Open a Local LaTeX Project", initial);
    }
    if (path.isEmpty())
        return false;
    auto window = std::make_unique<Workspace>();
    const auto state = QStandardPaths::writableLocation(QStandardPaths::AppLocalDataLocation);
    auto error = window->openProject(path, state);
    if (!error.isEmpty()) {
        QMessageBox warning(QMessageBox::Warning, "Couldn’t open this project", error, QMessageBox::Close,
                            owner);
        warning.setTextFormat(Qt::PlainText);
        warning.exec();
        return false;
    }
    auto workspace = window.release();
    workspace->setAttribute(Qt::WA_DeleteOnClose);
    QObject::connect(workspace, &Workspace::openFolder, workspace, [workspace] { launch({}, workspace); });
    workspace->show();
    return true;
}
} // namespace

int main(int argc, char **argv) {
    QApplication app(argc, argv);
    app.setApplicationName("Coset");
    app.setApplicationVersion(COSET_VERSION);
    app.setOrganizationDomain("coset.studio");
    app.setWindowIcon(QIcon(":/icon.png"));
    CosetUi::installStyle();
    QCommandLineParser cli;
    cli.addHelpOption();
    cli.addVersionOption();
    cli.addPositionalArgument("path", "Local project folder or source file", "[path]");
    cli.process(app);
    const auto paths = cli.positionalArguments();
    if (paths.size() > 1)
        cli.showHelp(1);
    if (!launch(paths.value(0)))
        return paths.isEmpty() ? 0 : 1;
    return app.exec();
}
