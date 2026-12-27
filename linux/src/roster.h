#pragma once
#include <QJsonObject>
#include <QMap>
#include <QTimer>
class Window;
class QHBoxLayout;
class QToolButton;

class Roster final : public QObject {
    Q_OBJECT
public:
    explicit Roster(Window *);
    QStringList names(const QString &branch) const;
    void leave();
    void render();
    void setReplacing(bool);
    void setVisibleLimit(int);

private:
    struct Peer {
        QJsonObject cursor;
        QString branch;
        qint64 seen = 0;
    };
    void announce();
    void receive(const QJsonObject &, const QString &);
    void visit(const QString &session);
    Window *w;
    QTimer heartbeat, pending;
    QHBoxLayout *avatars;
    QMap<QString, Peer> peers;
    QMap<QString, QToolButton *> buttons;
    QString session;
    qint64 sequence = 0;
    int visibleLimit = 4;
    bool replacing = false, announced = false;
};
