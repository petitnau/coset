#pragma once
#include <QLocalServer>
#include <QLockFile>
#include <memory>

// Opening a document from a file manager should use the existing editor,
// including pending changes and the account already open on this desktop.
class Launch final : public QObject {
    Q_OBJECT
public:
    enum Result { Primary, Delivered, Failed };
    Result start(const QStringList &paths);
signals:
    void requested(QStringList paths);

private:
    std::unique_ptr<QLockFile> lock;
    QLocalServer server;
    void receive(QLocalSocket *);
};
