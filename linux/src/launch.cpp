#include "launch.h"
#include "desktop.h"
#include <QCryptographicHash>
#include <QDir>
#include <QElapsedTimer>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QLocalSocket>
#include <QStandardPaths>
#include <QThread>
#include <QTimer>
#ifdef Q_OS_WIN
#include <qt_windows.h>
#else
#include <sys/stat.h>
#include <unistd.h>
#endif

namespace {
constexpr int maxPacket = 1024 * 1024;
constexpr int maxPaths = 512;
constexpr int limit = 5000;
} // namespace

Launch::Result Launch::start(const QStringList &paths) {
#ifdef Q_OS_WIN
    // Windows local sockets are named pipes. Put the lock in the profile,
    // where it can distinguish both simultaneous launches and QA homes.
    const auto runtime = Desktop::home();
    if (!QDir::isAbsolutePath(runtime) || !QDir().mkpath(runtime))
        return Failed;
    auto home = QDir(runtime).canonicalPath().toCaseFolded();
    if (home.isEmpty())
        return Failed;
#else
    const auto runtime = QStandardPaths::writableLocation(QStandardPaths::RuntimeLocation);
    struct stat s{};
    if (runtime.isEmpty() || lstat(QFile::encodeName(runtime).constData(), &s) || !S_ISDIR(s.st_mode) ||
        s.st_uid != geteuid() || (s.st_mode & 0077))
        return Failed;
    auto home = qEnvironmentVariable("COSET_HOME", QDir::homePath());
#endif
    auto key = QCryptographicHash::hash(QDir(home).absolutePath().toUtf8(), QCryptographicHash::Sha256)
                   .toHex()
                   .left(16);
    const auto base = "coset-" + QString::fromLatin1(key);
    const auto local = runtime + "/" + base;
#ifdef Q_OS_WIN
    const auto &name = base;
#else
    const auto &name = local;
#endif
    lock = std::make_unique<QLockFile>(local + ".lock");
    lock->setStaleLockTime(0);
    if (paths.size() > maxPaths)
        return Failed;
    auto packet = QJsonDocument(QJsonArray::fromStringList(paths)).toJson(QJsonDocument::Compact) + '\n';
    if (packet.size() > maxPacket)
        return Failed;
    QElapsedTimer elapsed;
    elapsed.start();
    while (!lock->tryLock()) {
        if (lock->error() != QLockFile::LockFailedError || elapsed.elapsed() > limit)
            return Failed;
        QLocalSocket client;
        client.setReadBufferSize(4);
        client.connectToServer(name);
        if (!client.waitForConnected(500)) {
            // A simultaneous launch can still be between locking and listening.
            QThread::msleep(25);
            continue;
        }
#ifdef Q_OS_WIN
        // A pipe name lives in a machine-wide namespace. Verify its owner
        // against the per-user lock before handing over any document paths.
        ULONG owner = 0;
        qint64 pid = 0;
        if (!lock->getLockInfo(&pid, nullptr, nullptr) ||
            !GetNamedPipeServerProcessId(reinterpret_cast<HANDLE>(client.socketDescriptor()), &owner) ||
            pid != owner)
            return Failed;
#endif
        if (client.write(packet) != packet.size())
            return Failed;
        while (client.bytesToWrite())
            if (!client.waitForBytesWritten(limit))
                return Failed;
        // A stream may deliver an acknowledgement in several pieces.
        // Keep one deadline and include bytes buffered at disconnect.
        QElapsedTimer reply;
        reply.start();
        while (!client.canReadLine()) {
            const auto left = limit - reply.elapsed();
            if (left <= 0 || client.bytesAvailable() >= 3 ||
                (!client.waitForReadyRead(int(left)) && !client.canReadLine()))
                return Failed;
        }
        return client.readLine() == "ok\n" ? Delivered : Failed;
    }
#ifndef Q_OS_WIN
    // Only the lock holder may remove the socket left by an interrupted launch.
    if (QFileInfo::exists(name) && !QLocalServer::removeServer(name))
        return Failed;
#endif
    server.setSocketOptions(QLocalServer::UserAccessOption);
    connect(&server, &QLocalServer::newConnection, this, [this] {
        while (auto client = server.nextPendingConnection())
            receive(client);
    });
    return server.listen(name) ? Primary : Failed;
}

void Launch::receive(QLocalSocket *client) {
    client->setReadBufferSize(maxPacket + 1);
    connect(client, &QLocalSocket::disconnected, client, &QObject::deleteLater);
    QTimer::singleShot(limit, client, &QLocalSocket::abort);
    auto read = [this, client] {
        if (client->state() != QLocalSocket::ConnectedState)
            return;
        if (client->bytesAvailable() > maxPacket) {
            client->abort();
            return;
        }
        if (!client->canReadLine())
            return;
        const auto packet = QJsonDocument::fromJson(client->readLine());
        if (!packet.isArray() || packet.array().size() > maxPaths) {
            client->abort();
            return;
        }
        QStringList paths;
        for (auto raw : packet.array()) {
            auto path = raw.toString();
            if (!QDir::isAbsolutePath(path) || path.contains(QChar::Null)) {
                client->abort();
                return;
            }
            paths << path;
        }
        // One request per connection. Let the opener read the reply and
        // close its end first. A named pipe can discard an unread reply
        // when the server disconnects immediately after writing it.
        disconnect(client, &QLocalSocket::readyRead, this, nullptr);
        client->write("ok\n");
        client->flush();
        emit requested(paths);
    };
    connect(client, &QLocalSocket::readyRead, this, read);
    read();
}
