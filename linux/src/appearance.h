#pragma once
#include <QObject>
#include <QPalette>
#ifndef Q_OS_WIN
#include <QDBusMessage>
#endif

class Appearance final : public QObject {
    Q_OBJECT
public:
    Appearance();
    static void install();
    void followDesktop();
    static QPalette darkPalette(const QPalette &base);

private:
    bool eventFilter(QObject *, QEvent *) override;
#ifndef Q_OS_WIN
private slots:
    void setting(const QDBusMessage &message);

private:
    void read(bool legacy);
    void apply(QVariant);
    QPalette base, applied;
    bool received = false, overridden = false;
#endif
};
