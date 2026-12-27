#include "appearance.h"
#include "coset_features.h"
#include "desktop.h"
#include "launch.h"
#include "library.h"
#include "typesetter.h"
#include "updates.h"
#include <QApplication>
#include <QCommandLineParser>
#include <QFileInfo>
#include <QMessageBox>
#ifndef Q_OS_WIN
#include <sys/stat.h>
#endif

int main(int argc, char **argv) {
#ifndef Q_OS_WIN
    umask(0077);
#endif
    QApplication app(argc, argv);
#if defined(Q_OS_WIN) && defined(COSET_QA)
    // A manually opened test kit must never share state with an installed
    // app. Set the same directory for Qt, Swift and every child process.
    if (qEnvironmentVariableIsEmpty("COSET_HOME")) {
        const auto path = (Desktop::defaultHome() + "-QA").toStdWString();
        if (_wputenv_s(L"COSET_HOME", path.c_str()) != 0)
            return 1;
    }
#endif
    Appearance::install();
    app.setApplicationName("Coset");
    app.setApplicationVersion(COSET_VERSION);
    app.setOrganizationDomain("coset.studio");
#ifndef Q_OS_WIN
    app.setDesktopFileName("studio.coset.linux");
#endif
    app.setWindowIcon(QIcon(":/icon.png"));
    QCommandLineParser cli;
    cli.addHelpOption();
    cli.addVersionOption();
    cli.addPositionalArgument("path", "Project folder, TeX source or ZIP", "[path…]");
    cli.process(app);
    QStringList paths;
    for (const auto &path : cli.positionalArguments())
        paths.append(QFileInfo(path).absoluteFilePath());
    Launch launch;
    switch (launch.start(paths)) {
    case Launch::Delivered:
        return 0;
    case Launch::Failed:
#ifdef COSET_QA
        if (app.platformName() == "offscreen") {
            qWarning("Coset could not deliver the open request to the other instance.");
            return 1;
        }
#endif
        QMessageBox::warning(
            nullptr, "Coset",
            "Couldn’t open Coset in this session. Check any open Coset windows and try again.");
        return 1;
    case Launch::Primary:
        break;
    }
    // An older private feature library cannot supply the workspace controls.
    // Stop before opening a paper if the app and its library do not match.
    const auto &ui = Features::workspaceUI();
    if (!ui["toolbar"].isArray() || !ui["projects"].toObject()["sections"].isArray() ||
        !ui["sidebar"].toObject()["panes"].isArray() || !ui["discussion"].toObject()["tabs"].isArray()) {
        QMessageBox::critical(nullptr, "Coset",
                              "Coset couldn’t load its interface. Reinstall the app and try again.");
        return 1;
    }
    Appearance appearance;
    appearance.followDesktop();
    Typesetter::Drain drain;
    Library library;
    QObject::connect(&launch, &Launch::requested, &library, &Library::launch);
    library.launch(paths);
    CosetUpdate::start();
    return app.exec();
}
