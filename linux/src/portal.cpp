#include "output.h"
#include <QUuid>
#include <QtDBus/QtDBus>

namespace {
constexpr auto desktop = "org.freedesktop.portal.Desktop";
constexpr auto location = "/org/freedesktop/portal/desktop";
constexpr auto request = "org.freedesktop.portal.Request";
constexpr auto unavailable = "The desktop couldn’t open the dialog. Export the PDF to a file instead.";
} // namespace
bool PdfPortal::subscribe(const QString &key) {
    auto bus = QDBusConnection::sessionBus();
    if (!path.isEmpty())
        bus.disconnect(desktop, path, request, "Response", this, SLOT(response(uint, QVariantMap)));
    path = key;
    return bus.connect(desktop, path, request, "Response", this, SLOT(response(uint, QVariantMap)));
}
void PdfPortal::start(PdfOutput::Action op, PublicationPtr pdf, QString name) {
    auto bus = QDBusConnection::sessionBus();
    if (!bus.isConnected() ||
        !bus.connectionCapabilities().testFlag(QDBusConnection::UnixFileDescriptorPassing)) {
        finish(unavailable);
        return;
    }
    const auto token = "coset" + QUuid::createUuid().toString(QUuid::Id128);
    auto sender = bus.baseService().mid(1).replace('.', '_');
    if (!subscribe(QString(location) + "/request/" + sender + "/" + token)) {
        finish(unavailable);
        return;
    }
    const auto copy = prepare(pdf, name);
    if (copy.isEmpty()) {
        finish("Couldn’t prepare this PDF for sharing.");
        return;
    }
    const auto nameOnly = QFileInfo(copy).fileName();
    QFile file(copy);
    if (!file.open(QIODevice::ReadOnly)) {
        finish(file.errorString());
        return;
    }
    QDBusUnixFileDescriptor fd(file.handle());
    if (!fd.isValid()) {
        finish(unavailable);
        return;
    }
    QString interface, method;
    QVariantList args{QString()};
    QVariantMap options{{"handle_token", token}};
    if (op == PdfOutput::Print) {
        // With no print token the desktop must ask for printer and settings.
        interface = "Print";
        method = "Print";
        args << nameOnly << QVariant::fromValue(fd);
    } else if (op == PdfOutput::Email) {
        interface = "Email";
        method = "ComposeEmail";
        qDBusRegisterMetaType<QList<QDBusUnixFileDescriptor>>();
        options["attachment_fds"] = QVariant::fromValue(QList<QDBusUnixFileDescriptor>{fd});
    } else if (op == PdfOutput::Open) {
        interface = "OpenURI";
        method = "OpenFile";
        options["ask"] = true;
        args << QVariant::fromValue(fd);
    } else {
        finish(unavailable);
        return;
    }
    args << options;
    auto msg =
        QDBusMessage::createMethodCall(desktop, location, "org.freedesktop.portal." + interface, method);
    msg.setArguments(args);
    auto watcher = new QDBusPendingCallWatcher(bus.asyncCall(msg), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this, [this, watcher] {
        QDBusPendingReply<QDBusObjectPath> reply = *watcher;
        watcher->deleteLater();
        if (done)
            return;
        if (reply.isError()) {
            finish(unavailable);
            return;
        }
        const auto key = reply.value().path();
        if (key != path && (key.isEmpty() || !subscribe(key)))
            finish(unavailable);
    });
}
void PdfPortal::response(uint code, const QVariantMap &) {
    finish(code > 1 ? QString(unavailable) : QString());
}
