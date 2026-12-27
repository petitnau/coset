#include "output.h"
#include "coset_features.h"
#include "desktop.h"
#include "fileio.h"
#include "window.h"
#ifdef Q_OS_WIN
#include "print.h"
#endif
#include <QApplication>
#include <QClipboard>
#include <QFileDialog>
#include <QMenu>
#include <QMessageBox>
#include <QMimeData>
#include <QPushButton>
#include <QTemporaryFile>
#include <QToolButton>

PdfOutput::PdfOutput(Window *owner, QMenu *menu) : QObject(owner), w(owner) {
    auto add = [this, menu](Action a, QString text, QKeySequence shortcut = {}) {
        Q_ASSERT(int(a) == actions.size());
        actions << menu->addAction(text, shortcut, this, [this, a] { request(a); });
    };
    add(Export, Features::workspaceUI()["exportPDF"].toString().replace("PDF", "&PDF"),
        Features::shortcut("exportPDF"));
    add(Copy, "Copy PDF");
    action(Copy)->setObjectName("copyPDF");
    add(Print, "Print…", QKeySequence::Print);
    add(Email, "Email PDF…");
    add(Open, "Open PDF With…");
    connect(&w->project, &Project::stateChanged, this, &PdfOutput::update);
    connect(&w->project, &Project::changed, this, &PdfOutput::update);
    connect(&clean, &Typesetter::completed, this, [this] {
        auto result = clean.current();
        clean.reset();
        deliver(std::move(result));
    });
    connect(&clean, &Typesetter::failed, this, [this](QString reason) { finish(reason); });
    update();
}
void PdfOutput::update() {
    auto &project = w->project;
    bool enabled = !preparing && project.ready() && project.hasAssets() && !project.mainId().isEmpty();
    for (auto *item : actions)
        item->setEnabled(enabled);
}
void PdfOutput::attach(QToolButton *button) {
    auto menu = new QMenu(button);
    menu->addAction(action(Export));
    menu->addAction(action(Copy));
    menu->addSeparator();
    menu->addAction(action(Email));
    menu->addAction(action(Open));
    menu->addAction(action(Print));
    button->setMenu(menu);
    button->setPopupMode(QToolButton::MenuButtonPopup);
    button->setObjectName("pdfOutput");
    connect(button, &QToolButton::clicked, action(Export), &QAction::trigger);
    connect(action(Export), &QAction::enabledChanged, button, &QToolButton::setEnabled);
    button->setEnabled(action(Export)->isEnabled());
}

// Keep the identity of the folder and any existing file from the moment
// the user chooses the destination until rendering finishes.
QByteArray PdfOutput::stamp(const QString &path) {
    return FileIO::stamp(path);
}
bool PdfOutput::save(QString source, QString dest, QString root, QByteArray before, QString &problem) {
    auto parent = QFileInfo(dest).dir().canonicalPath();
    root = QDir(root).canonicalPath();
    if (!dest.endsWith(".pdf", Qt::CaseInsensitive) || before.isEmpty() || before != stamp(dest)) {
        problem = "The destination changed. Choose a PDF filename and try again.";
        return false;
    }
    if (parent.isEmpty() || root.isEmpty() || Desktop::insideProject(parent, root)) {
        problem = "Choose a folder outside the project.";
        return false;
    }
    QFile input(source);
    if (!input.open(QIODevice::ReadOnly)) {
        problem = input.errorString();
        return false;
    }
    QTemporaryFile output(parent + "/.coset-pdf-XXXXXX");
    if (!output.open()) {
        problem = output.errorString();
        return false;
    }
    while (!input.atEnd()) {
        auto chunk = input.read(128 * 1024);
        if (chunk.isEmpty() || output.write(chunk) != chunk.size()) {
            problem = "Couldn’t write the PDF.";
            return false;
        }
    }
    if (!output.flush() || output.size() != input.size() || output.size() <= 0 || before != stamp(dest)) {
        problem = "The export could not finish. Check the destination and try again.";
        return false;
    }
    if (!FileIO::publish(output, dest, FileIO::replacing(before))) {
        problem = "Couldn’t save the PDF. Choose another filename.";
        return false;
    }
    output.setAutoRemove(false);
    return true;
}
void PdfOutput::request(Action a) {
    if (preparing || !action(a)->isEnabled())
        return;
    // The exported edition is independent of the visible markup and the
    // current PDF. Freeze both choices before showing any modal dialog.
    const auto plan = w->project.editions();
    const auto prior = w->typesetter.current();
    if (plan.original.master.isEmpty())
        return;
#ifdef Q_OS_WIN
    if (a == Print) {
        const auto choice = printDestination(w);
        if (choice == PrintDestination::Cancel)
            return;
        if (choice == PrintDestination::Export)
            a = Export;
    }
#endif
    name = QFileInfo(w->project.folder()).fileName() + ".pdf";
    destination.clear();
    previous.clear();
    operation = a;
    const auto verb = QStringList{"Export", "Copy", "Print", "Email", "Open"}.at(int(a));
    bool proposed = false;
    bool fallback = false;
    if (plan.pending) {
        QMessageBox choose(QMessageBox::Question, verb + " PDF", "Which version?", QMessageBox::NoButton, w);
        choose.setObjectName("pdfEdition");
        QString detail =
            plan.included
                ? (plan.included == 1 ? QString("Proposed includes one pending edit.")
                                      : QString("Proposed includes %1 pending edits.").arg(plan.included))
                : QString();
        if (plan.held())
            detail += QString(" %1 held for review will be left out.").arg(plan.held());
        choose.setInformativeText(detail.trimmed());
        auto original = choose.addButton(verb + " Original", QMessageBox::AcceptRole);
        original->setObjectName("originalPDF");
        QPushButton *other = nullptr;
        if (plan.included) {
            other = choose.addButton(verb + " Proposed", QMessageBox::AcceptRole);
            other->setObjectName("proposedPDF");
        }
        choose.addButton(QMessageBox::Cancel);
        choose.setDefaultButton(other && w->project.showSuggestions() ? other : original);
        choose.exec();
        proposed = other && choose.clickedButton() == other;
        if (!proposed && choose.clickedButton() != original)
            return;
    } else if (a == Export && prior && w->stale && w->typesetter.report().contains("error")) {
        QMessageBox choose(QMessageBox::Question, "Export PDF", "The last build failed.", QMessageBox::Cancel,
                           w);
        auto retry = choose.addButton("Typeset Again", QMessageBox::AcceptRole);
        auto old = choose.addButton("Export Previous PDF", QMessageBox::ActionRole);
        choose.exec();
        if (choose.clickedButton() != retry && choose.clickedButton() != old)
            return;
        fallback = choose.clickedButton() == old;
    }
    if (a == Export) {
        QFileDialog dialog(w, "Export PDF", QDir::home().filePath(name), "PDF files (*.pdf)");
        dialog.setAcceptMode(QFileDialog::AcceptSave);
        dialog.setDefaultSuffix("pdf");
        if (dialog.exec() != QDialog::Accepted)
            return;
        destination = dialog.selectedFiles().value(0);
        previous = stamp(destination);
        if (previous.isEmpty() || !destination.endsWith(".pdf", Qt::CaseInsensitive)) {
            finish("Choose a regular PDF file.");
            return;
        }
    }
    preparing = true;
    update();
    if (fallback) {
        deliver(prior);
        return;
    }
    w->feedback("Preparing PDF…");
    clean.compile(proposed ? plan.proposed : plan.original, true);
}
void PdfOutput::deliver(PublicationPtr file) {
    if (!file) {
        finish("Couldn’t prepare this PDF.");
        return;
    }
    if (operation == Export) {
        QString problem;
        if (!save(file->pdf, destination, w->project.folder(), previous, problem)) {
            finish(problem);
            return;
        }
        finish({}, "PDF exported");
    } else if (operation == Copy) {
        QFile input(file->pdf);
        if (!input.open(QIODevice::ReadOnly)) {
            finish(input.errorString());
            return;
        }
        auto data = input.readAll();
        if (data.size() != input.size() || data.isEmpty()) {
            finish("Couldn’t copy this PDF.");
            return;
        }
        auto mime = new QMimeData;
        mime->setData("application/pdf", data);
        QApplication::clipboard()->setMimeData(mime);
        finish({}, "PDF copied");
    } else {
        auto portal = new PdfPortal(qApp);
        connect(portal, &PdfPortal::finished, this, [this](const QString &error) {
            if (!error.isEmpty())
                w->feedback(error);
        });
        portal->start(operation, std::move(file), name);
        finish();
    }
}
void PdfOutput::finish(QString error, QString message) {
    preparing = false;
    update();
    if (!error.isEmpty())
        w->feedback(error);
    else if (!message.isEmpty())
        w->feedback(message);
    emit finished(error.isEmpty());
}

PdfPortal::PdfPortal(QObject *parent)
    : QObject(parent), directory(QDir::temp().filePath("coset-share-XXXXXX")) {}

QString PdfPortal::prepare(const PublicationPtr &pdf, const QString &name) {
    // Hand off a standalone PDF. The paper's sources, state and working path stay private.
    auto nameOnly = QFileInfo(name).fileName();
    if (nameOnly.isEmpty() || !nameOnly.endsWith(".pdf", Qt::CaseInsensitive) ||
        nameOnly.contains(QChar::Null) || nameOnly.contains(':'))
        nameOnly = "Paper.pdf";
    const auto copy = directory.filePath(nameOnly);
    if (!directory.isValid() || !pdf || !QFile::copy(pdf->pdf, copy))
        return {};
    return copy;
}

void PdfPortal::finish(QString error) {
    if (done)
        return;
    done = true;
    deleteLater();
    emit finished(error);
}
