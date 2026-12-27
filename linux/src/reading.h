#pragma once
#include "typesetter.h"
#include <QPointer>
#include <QTimer>
#include <optional>
class Window;
class QToolButton;
class Editor;
class Preview;
class QAction;

class Reading final : public QObject {
    Q_OBJECT
public:
    explicit Reading(Window *);
    enum Side { None, Source, Paper };
    void setLinked(bool value);
    bool linked() const { return linkScrolling; }
    void turn(int page);
    void toPdf(int line, int column, double height, bool writing = false, QString definition = {});
    void toSource(int page, QPointF point, double height);
    void layoutChanging(int next);
    void layoutReady();
    void cancel();
    void input(Side side);
    int follows() const { return frames; }
    void line();
    void page();
    void pinVisible();
    void captureBeforeEdit();
    bool eventFilter(QObject *, QEvent *) override;
signals:
    void followed();
    void jumped();

private:
    struct Pin {
        QString file;
        QJsonObject mark;
        double fraction = 0, progress = 0;
    };
    Window *w;
    Editor *editor;
    Preview *pdf;
    QTimer frame, settle;
    QAction *scroll;
    QToolButton *linkButton;
    Side leader = None;
    bool linkScrolling = false, moving = false, engaged = false;
    int frames = 0;
    double initial = qQNaN(), correction = 0;
    double followFraction = .5;
    QString edition, hiddenFile;
    QJsonObject savedSource, pending;
    double savedHeight = .5;
    std::optional<Pin> pin;
    bool prepared() const;
    bool followsInput() const;
    void showLink(bool linked);
    void bind();
    void changed();
    void moved(Side side);
    void follow();
    void present();
    void go(QJsonObject request);
    void bookmark(const QJsonObject &hit);
    QString context() const;
    QString id(const QString &path) const;
    double origin(Side side, bool adjust) const;
    static int32_t location(void *, int32_t, double, int32_t, double, double *, double *);
};
