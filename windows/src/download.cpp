#include "download.h"
#include <QCryptographicHash>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QScopeGuard>
#include <qt_windows.h>
#include <shobjidl.h>

namespace CosetUpdate {
// Run in a worker. Attachment Services can block while it checks local
// download policy, records the source or waits for the user's virus scanner.
// Save may remove or alter the file, so check the final bytes before reveal.
bool checkWindowsDownload(const QString &path, const Release &release) {
    if (FAILED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE)))
        return false;
    auto apartment = qScopeGuard([] { CoUninitialize(); });
    IAttachmentExecute *check = nullptr;
    if (FAILED(CoCreateInstance(CLSID_AttachmentServices, nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&check))))
        return false;
    auto cleanup = qScopeGuard([&] { check->Release(); });
    const auto source = release.url().toString(QUrl::FullyEncoded).toStdWString();
    const auto destination = QDir::toNativeSeparators(path).toStdWString();
    if (FAILED(check->SetLocalPath(destination.c_str())) || FAILED(check->SetSource(source.c_str())) ||
        check->Save() != S_OK)
        return false;

    QFileInfo info(path);
    QFile file(path);
    QCryptographicHash hash(QCryptographicHash::Sha256);
    return info.isFile() && !info.isSymLink() && info.size() == release.size &&
           file.open(QIODevice::ReadOnly) && hash.addData(&file) && hash.result() == release.digest;
}
} // namespace CosetUpdate
