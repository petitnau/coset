#pragma once
#include <QJsonObject>
#include <QTimer>
#include <QVariantAnimation>

class Window;
class QWidget;
class Editor;
class Writing;
class QAction;
class QLabel;
class QKeyEvent;

class VimInput final : public QObject {
    Q_OBJECT
public:
    explicit VimInput(Window *);
    ~VimInput() override;
    static QJsonObject configure(QJsonObject changes = {});
    bool active() const { return enabled; }
    QString mode() const { return current; }
    void stopScrolling() { scroll.stop(); }
    static void settings(QWidget *parent);
    void marks();

protected:
    bool eventFilter(QObject *, QEvent *) override;

private:
    friend class Preferences;
    QJsonObject state();
    QJsonObject invoke(const QString &op, QJsonObject request = {});
    QJsonObject callback(const QJsonObject &request);
    void update(const QJsonObject &reply);
    void refresh();
    void showMarks(const QJsonArray &items);
    void help();
    bool handle(QKeyEvent *);
    void pageTo(int value, bool animate);
    void redraw();
    Window *w;
    Editor *e;
    Writing *writing;
    QAction *toggle;
    QLabel *status;
    void *session;
    QString current, last, lastId, lastProject, groupId;
    QByteArray buffer;
    QTimer timer;
    QVariantAnimation scroll;
    QJsonObject completion;
    bool enabled = false, inside = false, preedit = false, literal = false, insert = true;
    int startScroll = 0, targetY = 0;
};
