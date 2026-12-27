#pragma once
#include "project.h"
#include <QElapsedTimer>
#include <QPointF>
#include <QTemporaryDir>
#include <memory>

struct PagePosition {
    int page = -1;
    QPointF point;
};

struct SourcePosition {
    QString file;
    int line = -1;
    int offset = -1;
};

struct Publication {
    Publication();
    ~Publication();
    QTemporaryDir directory;
    QString master, pdf;
    bool usedPreparedInput = false;
    void adopt(void *index);
    QJsonObject hit(const QJsonObject &query) const;
    bool indexed() const;
    using Locate = int32_t (*)(void *, int32_t, double, int32_t, double, double *, double *);
    double follow(const QString &path, bool source, int row, double offset, double sourceY,
                  double sourceHeight, double paperY, double paperHeight, double scale, double fraction,
                  double initial, double correction, void *context, Locate position) const;
    PagePosition forward(const QString &source, int line, int column) const;
    SourcePosition inverse(int page, QPointF point) const;

private:
    struct Mapping;
    std::unique_ptr<Mapping> map;
};

using PublicationPtr = std::shared_ptr<Publication>;

class Typesetter final : public QObject {
    Q_OBJECT
public:
    using QObject::QObject;
    ~Typesetter() override;
    struct Drain {
        ~Drain();
    };
    void useLivePreview() { interactive = true; }
    void anticipate(const QString &path, int line);
    void compile(const Snapshot &snapshot, bool clean = false);
    bool preview(const Snapshot &snapshot, int first, int last);
    int readiness(int *from = nullptr, int *to = nullptr) const;
    void invalidate();
    int delay(bool remote, bool removal, bool wasBusy, bool requested, bool isolated);
    void reset();
    bool busy() const { return pending; }
    PublicationPtr current() const { return published; }
    QString lastLog() const { return details.value("log").toString(); }
    QString buildFolder() const { return details.value("build").toString(); }
    QJsonObject report() const { return details; }
    QJsonValue packages() const { return installed; }
signals:
    void busyChanged(bool building);
    void preparing(const QString &message);
    void completed();
    void verified();
    void pageReady(PublicationPtr page, int first, int last);
    void failed(const QString &reason);

private:
    void setBusy(bool building);
#ifdef Q_OS_WIN
    void watchPreparation(int64_t revision, bool visible = false);
#endif
    static void deliver(int64_t id, int64_t revision, const char *json, const void *bytes, intptr_t size,
                        void *index);
    void received(int64_t revision, const QJsonObject &meta, PublicationPtr page);
    bool submit(const Snapshot &snapshot, QJsonObject options);
    bool interactive = false, pending = false;
    int64_t identity = 0, serial = 0, previewAt = -1, settledAt = -1, presentedAt = -1;
    QElapsedTimer sinceFrame;
    void *session = nullptr;
    PublicationPtr published;
    QString path;
    int line = 0;
    QJsonObject details;
    QJsonValue installed = QJsonValue::Undefined;
};
