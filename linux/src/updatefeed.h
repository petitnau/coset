#pragma once
#include <QByteArray>
#include <QString>
#include <QUrl>

namespace CosetUpdate {
constexpr qint64 FeedLimit = 96 * 1024;
constexpr qint64 InstallerLimit = 512 * 1024 * 1024;

struct Platform {
    QString version;
    QString system;
    QString systemVersion;
    QString architecture;
    bool installedWithSetup = false;
};
struct Release {
    enum Status { Invalid, Current, Unavailable, Newer } status = Invalid;
    QString version;
    QString notes;
    QString fileName;
    qint64 size = 0;
    QByteArray digest;
    QUrl url() const;
    bool isSetup() const { return fileName.endsWith("-Setup.exe"); }
};

Platform platform();
QUrl feed();
bool allowed(const QUrl &url);
QByteArray publicKey();
Release read(const QByteArray &envelope, const Platform &local, const QByteArray &publicKey);
bool due(qint64 lastCheck, qint64 now);
} // namespace CosetUpdate
