#include "appearance.h"
#include "ui.h"
#include <QApplication>
#ifndef Q_OS_WIN
#include <QDBusConnection>
#include <QDBusPendingCallWatcher>
#include <QDBusPendingReply>
#include <QDBusVariant>
#endif
#include <QEvent>
#include <QPointer>
#include <QStyle>
#include <QTimer>
#include <QWidget>

void Appearance::install() {
    CosetUi::installStyle();
}

#ifdef Q_OS_WIN
// Qt's Windows platform plugin tracks the system palette and high contrast.
Appearance::Appearance() {
    qApp->installEventFilter(this);
}
void Appearance::followDesktop() {}
#else
namespace {
constexpr auto service = "org.freedesktop.portal.Desktop";
constexpr auto path = "/org/freedesktop/portal/desktop";
constexpr auto interface = "org.freedesktop.portal.Settings";
constexpr auto appearance = "org.freedesktop.appearance";
constexpr auto scheme = "color-scheme";
} // namespace

Appearance::Appearance() : base(qApp->palette()) {
    qApp->installEventFilter(this);
}

void Appearance::followDesktop() {
    // Defer to the user's platform theme if one is active. Ubuntu's stock
    // Qt 6.4 Fusion style can start with a light palette on a dark desktop.
    if (!qEnvironmentVariableIsEmpty("QT_STYLE_OVERRIDE") ||
        qApp->style()->objectName().compare("fusion", Qt::CaseInsensitive) ||
        base.color(QPalette::Base).lightness() < 128)
        return;
    auto bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return;
    bus.connect(service, path, interface, "SettingChanged", this, SLOT(setting(QDBusMessage)));
    read(false);
}

void Appearance::read(bool legacy) {
    auto message = QDBusMessage::createMethodCall(service, path, interface, legacy ? "Read" : "ReadOne");
    message << QString(appearance) << QString(scheme);
    auto call = new QDBusPendingCallWatcher(QDBusConnection::sessionBus().asyncCall(message, 1300), this);
    connect(call, &QDBusPendingCallWatcher::finished, this, [this, legacy, call] {
        QDBusPendingReply<QDBusVariant> reply = *call;
        call->deleteLater();
        if (received)
            return;
        if (!reply.isError())
            apply(reply.value().variant());
        else if (!legacy && reply.error().type() == QDBusError::UnknownMethod)
            read(true);
    });
}
void Appearance::setting(const QDBusMessage &message) {
    auto values = message.arguments();
    if (message.signature() != "ssv" || values.size() != 3 || values[0].toString() != appearance ||
        values[1].toString() != scheme)
        return;
    received = true;
    apply(values[2]);
}
void Appearance::apply(QVariant value) {
    if (value.userType() == qMetaTypeId<QDBusVariant>())
        value = value.value<QDBusVariant>().variant();
    if (value.userType() != QMetaType::UInt)
        return;
    if (overridden && qApp->palette() != applied)
        overridden = false;
    if (value.toUInt() == 1 && !overridden && qApp->palette().color(QPalette::Base).lightness() >= 128) {
        base = qApp->palette();
        applied = darkPalette(base);
        qApp->setPalette(applied);
        applied = qApp->palette();
        overridden = true;
    } else if (value.toUInt() != 1 && overridden) {
        qApp->setPalette(base);
        overridden = false;
    }
}

#endif

QPalette Appearance::darkPalette(const QPalette &base) {
    auto p = base;
    for (auto role : {QPalette::Window, QPalette::Button, QPalette::AlternateBase})
        p.setColor(role, QColor(51, 53, 56));
    for (auto role : {QPalette::WindowText, QPalette::Text, QPalette::ButtonText, QPalette::HighlightedText,
                      QPalette::ToolTipText})
        p.setColor(role, QColor(241, 243, 245));
    p.setColor(QPalette::Base, QColor(34, 36, 39));
    p.setColor(QPalette::ToolTipBase, QColor(35, 37, 40));
    p.setColor(QPalette::PlaceholderText, QColor(168, 173, 184));
    p.setColor(QPalette::Light, QColor(97, 100, 108));
    p.setColor(QPalette::Midlight, QColor(83, 86, 92));
    p.setColor(QPalette::Mid, QColor(70, 74, 81));
    p.setColor(QPalette::Dark, QColor(28, 30, 34));
    p.setColor(QPalette::Shadow, QColor(21, 23, 26));
    p.setColor(QPalette::Highlight, QColor(42, 103, 170));
    p.setColor(QPalette::Link, QColor(132, 194, 249));
    p.setColor(QPalette::LinkVisited, QColor(200, 158, 231));
    for (auto role : {QPalette::WindowText, QPalette::Text, QPalette::ButtonText})
        p.setColor(QPalette::Disabled, role, QColor(145, 150, 159));
    return p;
}

bool Appearance::eventFilter(QObject *object, QEvent *event) {
    if (event->type() != QEvent::ApplicationPaletteChange || !object->isWidgetType())
        return false;
    auto root = static_cast<QWidget *>(object);
    if (!root->isWindow())
        return false;
    // QStyleSheetStyle holds on to palettes inherited from the old style.
    // Re-evaluate the affected sheets after Qt has propagated the new colors.
    QTimer::singleShot(0, root, [root] {
        QList<QPointer<QWidget>> styled;
        if (!root->styleSheet().isEmpty())
            styled.append(root);
        for (auto widget : root->findChildren<QWidget *>())
            if (widget->window() == root && !widget->styleSheet().isEmpty())
                styled.append(widget);
        for (auto widget : styled) {
            if (!widget)
                continue;
            auto sheet = widget->styleSheet();
            widget->setStyleSheet({});
            widget->setStyleSheet(sheet);
        }
    });
    return false;
}
