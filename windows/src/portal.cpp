#include "output.h"
#include "print.h"
#include <QApplication>
#include <QPdfDocument>
#include <QPrintDialog>
#include <QPrinter>
#include <QScopeGuard>
#include <QTimer>
#include <qt_windows.h>

#include <mapi.h>
#include <shlobj.h>

namespace {
QString print(QWidget *owner, const QString &path) {
    QPdfDocument pdf;
    if (pdf.load(path) != QPdfDocument::Error::None || !pdf.pageCount())
        return "Couldn’t read this PDF for printing.";
    QPrinter printer(QPrinter::HighResolution);
    printer.setDocName(QFileInfo(path).fileName());
    QPrintDialog choose(&printer, owner);
    choose.setMinMax(1, pdf.pageCount());
    choose.setOption(QAbstractPrintDialog::PrintPageRange);
    if (choose.exec() != QDialog::Accepted)
        return {};
    return printPages(pdf, printer) ? QString() : QString("Couldn’t finish printing the PDF.");
}

QString compose(HWND owner, const QString &path) {
    const auto unavailable =
        QString("Couldn’t open a mail draft. Export the PDF and attach it in your mail app.");
    auto library = LoadLibraryExW(L"mapi32.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!library)
        return unavailable;
    auto close = qScopeGuard([library] { FreeLibrary(library); });
    const auto draft = reinterpret_cast<LPMAPISENDMAILW>(GetProcAddress(library, "MAPISendMailW"));
    if (!draft)
        return unavailable;
    auto native = QDir::toNativeSeparators(path).toStdWString();
    auto name = QFileInfo(path).fileName().toStdWString();
    MapiFileDescW attachment{};
    attachment.nPosition = ULONG(-1);
    attachment.lpszPathName = native.data();
    attachment.lpszFileName = name.data();
    MapiMessageW message{};
    message.nFileCount = 1;
    message.lpFiles = &attachment;
    // Compose only. Never provide recipients or request silent delivery.
    const auto result =
        draft(0, reinterpret_cast<ULONG_PTR>(owner), &message, MAPI_DIALOG | MAPI_LOGON_UI, 0);
    return result == SUCCESS_SUCCESS || result == MAPI_E_USER_ABORT ? QString() : unavailable;
}
} // namespace

void PdfPortal::start(PdfOutput::Action op, PublicationPtr pdf, QString name) {
    const auto path = prepare(pdf, name);
    if (path.isEmpty()) {
        finish("Couldn’t prepare this PDF for sharing.");
        return;
    }
    const QPointer<QWidget> owner = QApplication::activeWindow();
    QTimer::singleShot(0, this, [this, op, path, owner] {
        if (op == PdfOutput::Print) {
            finish(print(owner, path));
            return;
        }
        auto parent = owner ? reinterpret_cast<HWND>(owner->winId()) : nullptr;
        if (op == PdfOutput::Email) {
            finish(compose(parent, path));
            return;
        }
        if (op != PdfOutput::Open) {
            finish("Choose a PDF action.");
            return;
        }
        const auto native = QDir::toNativeSeparators(path).toStdWString();
        OPENASINFO info{native.c_str(), nullptr, OAIF_EXEC | OAIF_HIDE_REGISTRATION};
        const auto result = SHOpenWithDialog(parent, &info);
        if (result == HRESULT_FROM_WIN32(ERROR_CANCELLED))
            finish({});
        else if (FAILED(result))
            finish("Couldn’t open the app chooser. Export the PDF to a file instead.");
        else {
            // The chooser returns before the viewer opens the file. Keep this
            // copy available while it starts, and retry if the viewer locks it.
            auto cleanup = new QTimer(this);
            connect(cleanup, &QTimer::timeout, this, [this] {
                if (directory.remove())
                    deleteLater();
            });
            cleanup->start(60'000);
            done = true;
            emit finished({});
        }
    });
}
