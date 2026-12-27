#include "typesetter.h"
#include "pdfcheck.h"
#include <QDir>
#include <QFile>
#include <QJsonDocument>
#include <QMutex>
#include <QPdfDocument>
#include <QTimer>
extern "C" void coset_reading_free(void *);
extern "C" char *coset_reading_hit(void *, const char *);
extern "C" void coset_features_free(char *);
extern "C" double coset_reading_scroll(void *, const char *, int32_t, int32_t, double, double, double, double,
                                       double, double, double, double, double, void *, Publication::Locate);

struct Publication::Mapping {
    void *index = nullptr;
    ~Mapping() {
        if (index)
            coset_reading_free(index);
    }
};
Publication::Publication() : directory(QDir::temp().filePath("coset-XXXXXX")) {}
Publication::~Publication() = default;

void Publication::adopt(void *index) {
    map = std::make_unique<Mapping>();
    map->index = index;
}
bool Publication::indexed() const {
    return map && map->index;
}
QJsonObject Publication::hit(const QJsonObject &query) const {
    if (!indexed())
        return {};
    auto bytes = QJsonDocument(query).toJson(QJsonDocument::Compact);
    std::unique_ptr<char, decltype(&coset_features_free)> reply(
        coset_reading_hit(map->index, bytes.constData()), coset_features_free);
    return reply ? QJsonDocument::fromJson(QByteArray::fromRawData(reply.get(), strlen(reply.get()))).object()
                 : QJsonObject();
}
double Publication::follow(const QString &path, bool source, int row, double offset, double sourceY,
                           double sourceHeight, double paperY, double paperHeight, double scale,
                           double fraction, double initial, double correction, void *context,
                           Locate position) const {
    if (!indexed())
        return qQNaN();
    return coset_reading_scroll(map->index, path.toUtf8().constData(), source, row, offset, sourceY,
                                sourceHeight, paperY, paperHeight, scale, fraction, initial, correction,
                                context, position);
}
PagePosition Publication::forward(const QString &source, int line, int column) const {
    const auto h = hit({{"op", "jump"}, {"path", source}, {"line", line}, {"column", column}});
    return {h["page"].toInt(-1), QPointF(h["x"].toDouble(), h["y"].toDouble())};
}
SourcePosition Publication::inverse(int page, QPointF position) const {
    const auto h = hit({{"op", "reverse"}, {"page", page}, {"x", position.x()}, {"y", position.y()}});
    return {h["path"].toString(), h["line"].toInt(-1), h["offset"].toInt(-1)};
}

namespace {
using Delivery = void (*)(int64_t, int64_t, const char *, const void *, intptr_t, void *);
extern "C" {
void *coset_typeset_create(int64_t, int32_t, Delivery, void *(*)(const void *, intptr_t, int32_t *),
                           int32_t (*)(void *, void *, int32_t), void (*)(void *));
void coset_typeset_file(void *, const char *, const void *, intptr_t);
int32_t coset_typeset_call(void *, int64_t, const char *);
void coset_typeset_focus(void *, const char *, int32_t);
int32_t coset_typeset_delay(void *, int32_t, int32_t, int32_t, int32_t, int32_t);
int32_t coset_typeset_state(void *, int32_t *, int32_t *);
void coset_typeset_close(void *);
void coset_typeset_drain();
#ifdef Q_OS_WIN
int32_t coset_typeset_preparing();
#endif
}

// A host can disappear while its last result is being prepared. Only post
// to a registered receiver, then let Qt drop queued calls on destruction.
QMutex registry;
QHash<int64_t, Typesetter *> sessions;
int64_t nextID = 0;
} // namespace

void Typesetter::deliver(int64_t id, int64_t revision, const char *json, const void *bytes, intptr_t size,
                         void *index) {
    auto result = std::make_shared<Publication>();
    result->adopt(index);
    auto info = QJsonDocument::fromJson(QByteArray::fromRawData(json, strlen(json))).object();
    result->master = info.value("master").toString();
    if (!info.contains("error") && !info.value("matched").toBool()) {
        result->pdf = result->directory.filePath("paper.pdf");
        QFile output(result->pdf);
        if (!result->directory.isValid() || !bytes || size <= 0 ||
            !output.open(QIODevice::NewOnly | QIODevice::WriteOnly) ||
            output.write(static_cast<const char *>(bytes), size) != size || !output.flush())
            info["error"] = "Could not save a private preview.";
        output.close();
        // Keep a broken output from replacing the last working PDF.
        QPdfDocument check;
        if (!info.contains("error") &&
            (check.load(result->pdf) != QPdfDocument::Error::None || check.pageCount() <= 0))
            info["error"] = "Could not read the generated PDF.";
        if (info.contains("pages") && info.value("pages").toInt() != check.pageCount())
            result->adopt(nullptr);
    }
    QMutexLocker lock(&registry);
    if (auto *host = sessions.value(id))
        QMetaObject::invokeMethod(
            host, [host, revision, info, result] { host->received(revision, info, result); },
            Qt::QueuedConnection);
}

void Typesetter::received(int64_t revision, const QJsonObject &meta, PublicationPtr page) {
    if (meta["preview"].toBool()) {
        // A fast typist can stay ahead of the renderer. As on the Mac,
        // allow a newer intermediate edit at most once per 75 ms. Never
        // cross a session, a failed pass or an already published edition.
        if (previewAt != serial || revision > previewAt || revision <= presentedAt || revision <= settledAt ||
            meta.contains("error") ||
            (revision != previewAt && sinceFrame.isValid() && sinceFrame.elapsed() < 75))
            return;
        presentedAt = revision;
        sinceFrame.start();
        page->usedPreparedInput = meta["preparedInput"].toBool();
        emit pageReady(page, meta["first"].toInt(), meta["last"].toInt());
        return;
    }
    if (revision != serial)
        return;
    settledAt = revision;
    setBusy(false);
    details = meta;
    if (meta.contains("packages"))
        installed = meta["packages"];
    if (meta.contains("error")) {
        emit failed(meta["error"].toString());
        return;
    }
    // A verified fast frame already has its own matching SyncTeX map and
    // interactive selections. Keep both when only the log has changed.
    if (meta["matched"].toBool()) {
        emit verified();
        return;
    }
    published = std::move(page);
    emit completed();
    if (!meta["accelerated"].toBool())
        emit verified();
}

bool Typesetter::submit(const Snapshot &snapshot, QJsonObject options) {
    if (!session) {
        {
            QMutexLocker lock(&registry);
            identity = ++nextID;
            sessions.insert(identity, this);
        }
        session = coset_typeset_create(identity, interactive, deliver, PdfCheck::open, PdfCheck::samePage,
                                       PdfCheck::close);
    }
    options["master"] = snapshot.master;
    options["focus"] = path;
    options["line"] = line;
    options["bibliography"] = snapshot.bibliography;
    for (auto it = snapshot.files.cbegin(); it != snapshot.files.cend(); ++it)
        coset_typeset_file(session, it.key().toUtf8().constData(), it.value().constData(), it.value().size());
    return coset_typeset_call(session, serial,
                              QJsonDocument(options).toJson(QJsonDocument::Compact).constData());
}

void Typesetter::setBusy(bool building) {
    if (pending == building)
        return;
    pending = building;
    emit busyChanged(pending);
}

void Typesetter::compile(const Snapshot &snapshot, bool clean) {
    if (previewAt != serial || clean || pending || settledAt == serial)
        ++serial;
    setBusy(true);
    if (!submit(snapshot, {{"clean", clean}})) {
        setBusy(false);
        emit failed("Could not submit the document.");
    }
#ifdef Q_OS_WIN
    if (pending && !published)
        watchPreparation(serial);
#endif
}

#ifdef Q_OS_WIN
// Only the first run after installing or updating TeX Live needs a copy.
// Never cover a good PDF or a more recent request.
void Typesetter::watchPreparation(int64_t revision, bool visible) {
    QTimer::singleShot(600, this, [this, revision, visible] {
        if (revision != serial || !pending || published)
            return;
        const auto count = coset_typeset_preparing();
        if (count < 0 && visible) {
            emit preparing(tr("Typesetting…"));
            return;
        }
        if (count >= 0)
            emit preparing(tr("Preparing TeX Live…\n%L1 files").arg(count));
        watchPreparation(revision, count >= 0);
    });
}
#endif
int Typesetter::readiness(int *from, int *to) const {
    int32_t first = -1, last = -1;
    auto state = session ? coset_typeset_state(session, &first, &last) : 0;
    if (from)
        *from = first;
    if (to)
        *to = last;
    return state;
}
bool Typesetter::preview(const Snapshot &snapshot, int first, int last) {
    if (!session || first < 0 || last < first)
        return false;
    if (!submit(snapshot, {{"preview", true}, {"first", first}, {"last", last}}))
        return false;
    previewAt = serial;
    return true;
}
void Typesetter::anticipate(const QString &source, int row) {
    path = source;
    line = path.isEmpty() ? 0 : row;
    if (session)
        coset_typeset_focus(session, path.toUtf8().constData(), line);
}
int Typesetter::delay(bool remote, bool removal, bool wasBusy, bool requested, bool isolated) {
    return session ? coset_typeset_delay(session, remote, removal, wasBusy, requested, isolated) : 15;
}
void Typesetter::invalidate() {
    previewAt = -1;
    ++serial;
    setBusy(false);
}
void Typesetter::reset() {
    invalidate();
    settledAt = serial;
    published.reset();
    details = {};
    path.clear();
    line = 0;
    installed = QJsonValue::Undefined;
    if (session) {
        {
            QMutexLocker lock(&registry);
            sessions.remove(identity);
        }
        coset_typeset_close(session);
        session = nullptr;
    }
}
Typesetter::~Typesetter() {
    blockSignals(true);
    reset();
}
Typesetter::Drain::~Drain() {
    coset_typeset_drain();
}
