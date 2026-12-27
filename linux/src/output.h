#pragma once
#include "typesetter.h"
#include <QPointer>

class Window;
class QMenu;
class QAction;
class QToolButton;

class PdfOutput final : public QObject {
    Q_OBJECT
public:
    enum Action { Export, Copy, Print, Email, Open };
    PdfOutput(Window *owner, QMenu *menu);
    void attach(QToolButton *);
    void request(Action action);
    void update();
    bool busy() const { return preparing; }
    static bool save(QString source, QString destination, QString root, QByteArray before, QString &problem);
    static QByteArray stamp(const QString &path);

signals:
    void finished(bool success);

private:
    Window *w;
    Typesetter clean;
    bool preparing = false;
    Action operation = Export;
    QString name, destination;
    QByteArray previous;
    QList<QAction *> actions;
    QAction *action(Action a) const { return actions.at(int(a)); }
    void deliver(PublicationPtr file);
    void finish(QString error = {}, QString message = {});
};

// One desktop dialog per request. The source PDF stays alive for the
// handoff, even if a different publication replaces the preview.
class PdfPortal final : public QObject {
    Q_OBJECT
public:
    explicit PdfPortal(QObject *parent);
    void start(PdfOutput::Action operation, PublicationPtr pdf, QString name);
signals:
    void finished(QString error);
#ifndef Q_OS_WIN
private slots:
    void response(uint code, const QVariantMap &result);

private:
    QString path;
    bool subscribe(const QString &request);
#endif
private:
    QTemporaryDir directory;
    bool done = false;
    QString prepare(const PublicationPtr &pdf, const QString &name);
    void finish(QString error);
};
