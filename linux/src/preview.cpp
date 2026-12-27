#include "preview.h"
#include "coset_features.h"
#include "papertext.h"
#include "ui.h"
#include <QApplication>
#include <QClipboard>
#include <QDesktopServices>
#include <QFutureWatcher>
#include <QMenu>
#include <QMessageBox>
#include <QMouseEvent>
#include <QPainter>
#include <QPdfDocument>
#include <QPdfPageRenderer>
#include <QPdfSelection>
#include <QScrollBar>
#include <QWheelEvent>
#include <QtConcurrent/QtConcurrentRun>
#include <cmath>

struct Preview::Renderer {
    PublicationPtr publication;
    QPdfDocument document;
    QPdfPageRenderer raster;
    std::unique_ptr<PaperText> text;
};

Preview::Preview(QWidget *parent) : QAbstractScrollArea(parent) {
    setObjectName("preview");
    setAccessibleName("PDF preview");
    setFrameShape(NoFrame);
    setFocusPolicy(Qt::StrongFocus);
    viewport()->setMouseTracking(true);
    viewport()->setAutoFillBackground(false);
    verticalScrollBar()->setSingleStep(40);
    horizontalScrollBar()->setSingleStep(40);
}

Preview::~Preview() = default;

namespace {
QSize rasterSize(const QRectF &rect, double ratio) {
    auto dimensions = (rect.size() * ratio).toSize().boundedTo(QSize(16384, 16384));
    if (dimensions.width() > 4096 || dimensions.height() > 4096)
        dimensions.scale(4096, 4096, Qt::KeepAspectRatio);
    return dimensions;
}
} // namespace
QPair<int, int> Preview::visiblePages() const {
    int first = -1, last = -1;
    auto bounds =
        QRectF(QPointF(horizontalScrollBar()->value(), verticalScrollBar()->value()), viewport()->size());
    for (int i = 0; i < pages.size(); ++i) {
        if (pages[i].top() > bounds.bottom())
            break;
        if (!pages[i].intersects(bounds))
            continue;
        if (first < 0)
            first = i;
        last = i;
    }
    return {first, last};
}

// Render the checkpoint off the UI thread, as a group. The permanent
// document, selection, reading anchor and export always use a complete PDF.
void Preview::showPages(const PublicationPtr &pdf, int first, int last) {
    if (!backend || !pdf || first < 0 || last < first || last >= pages.size())
        return;
    const auto visible = visiblePages();
    if (visible.second != last || visible.first > first)
        return;
    QList<QPair<QSizeF, QSize>> sizes;
    qint64 pixels = 0;
    for (int i = first; i <= last; ++i) {
        auto size = rasterSize(pages[i], devicePixelRatioF());
        pixels += qint64(size.width()) * size.height();
        if (size.isEmpty() || pixels > 16'000'000)
            return;
        sizes.append({backend->document.pagePointSize(i), size});
    }
    auto job = ++rendering;
    using Tiles = QHash<int, QImage>;
    auto done = new QFutureWatcher<Tiles>(this);
    connect(done, &QFutureWatcher<Tiles>::finished, this, [this, done, job, visible] {
        done->deleteLater();
        if (job != rendering || visiblePages() != visible)
            return;
        auto images = done->result();
        if (images.isEmpty())
            return;
        overlays = std::move(images);
        viewport()->update();
        for (int i : overlays.keys())
            emit renderedPreview(i);
    });
    done->setFuture(QtConcurrent::run([pdf, first, sizes] {
        QPdfDocument source;
        Tiles tiles;
        if (source.load(pdf->pdf) != QPdfDocument::Error::None || source.pageCount() < first + sizes.size())
            return Tiles{};
        int i = first;
        for (const auto &[points, size] : sizes) {
            if (source.pagePointSize(i) != points)
                return Tiles{};
            auto image = source.render(i, size);
            if (image.isNull())
                return Tiles{};
            tiles.insert(i++, std::move(image));
        }
        return tiles;
    }));
}
void Preview::discardPages() {
    ++rendering;
    if (overlays.isEmpty())
        return;
    overlays.clear();
    viewport()->update();
}

bool Preview::publish(const PublicationPtr &pdf) {
    auto next = std::make_unique<Renderer>();
    next->publication = pdf;
    if (next->document.load(pdf->pdf) != QPdfDocument::Error::None || !next->document.pageCount())
        return false;
    const auto anchor = saveAnchor();
    const auto version = ++generation;
    next->raster.setRenderMode(QPdfPageRenderer::RenderMode::MultiThreaded);
    next->raster.setDocument(&next->document);
    connect(&next->raster, &QPdfPageRenderer::pageRendered, this,
            [this, version](int page, QSize size, const QImage &image, QPdfDocumentRenderOptions, quint64) {
                if (version != generation || queued.value(page) != size)
                    return;
                queued.remove(page);
                if (!image.isNull()) {
                    cache.insert(page, new Tile{version, image}, qMax(1, int(image.sizeInBytes() / 1024)));
                    viewport()->update();
                    emit rendered(page);
                }
            });
    // Retain a visible speculative page until its replacement is rasterized.
    for (auto it = overlays.cbegin(); it != overlays.cend(); ++it)
        cache.insert(it.key(), new Tile{generation - 1, it.value()},
                     qMax(1, int(it.value().sizeInBytes() / 1024)));
    discardPages();
    next->text = std::make_unique<PaperText>(next->document, pdf->pdf);
    backend = std::move(next);
    pressed = {};
    back.clear();
    // Keep old tiles until the replacement for that page is ready.
    queued.clear();
    layoutPages(anchor);
    return true;
}

Preview::Anchor Preview::saveAnchor() const {
    if (pages.isEmpty())
        return {0, .5, 0};
    const int top = verticalScrollBar()->value();
    int page = 0;
    while (page + 1 < pages.size() && pages[page].bottom() < top)
        ++page;
    auto r = pages[page];
    return {page, (horizontalScrollBar()->value() + viewport()->width() * .5 - r.left()) / r.width(),
            (top - r.top()) / r.height()};
}

void Preview::layoutPages(Anchor anchor) {
    if (!backend)
        return;
    discardPages();
    auto &doc = backend->document;
    constexpr int gap = 14;
    const int w = viewport()->width(), h = viewport()->height();
    double width = 1;
    for (int i = 0; i < doc.pageCount(); ++i)
        width = qMax(width, doc.pagePointSize(i).width());
    scale = customScale > 0 ? customScale : qBound(.025, (w - 2 * gap) / width, 5.);
    const int full = qMax(w, qRound(scale * width) + 2 * gap);
    QList<QRectF> positions;
    double y = gap;
    for (int i = 0; i < doc.pageCount(); ++i) {
        QSizeF size = doc.pagePointSize(i) * scale;
        positions.append(QRectF(QPointF((full - size.width()) * .5, y), size));
        y += size.height() + gap;
    }
    const bool reset = pages.isEmpty();
    pages = positions;
    flash = {};
    auto r = pages[qBound(0, anchor.page, int(pages.size() - 1))];
    horizontalScrollBar()->setPageStep(w);
    verticalScrollBar()->setPageStep(h);
    horizontalScrollBar()->setRange(0, qMax(0, full - w));
    verticalScrollBar()->setRange(0, qRound(qBound(0., y - h, 2.0e9)));
    horizontalScrollBar()->setValue(qRound(r.x() + anchor.left * r.width() - w * .5));
    verticalScrollBar()->setValue(reset ? 0 : qRound(qBound(0., r.y() + anchor.top * r.height(), 2.0e9)));
    viewport()->update();
    emit viewChanged();
}

int Preview::percent() const {
    return qRound(scale * 75);
} // 72 PDF points per 96 logical pixels
int Preview::pageNumber() const {
    if (pages.isEmpty())
        return 0;
    const double center = verticalScrollBar()->value() + viewport()->height() * .5;
    int i = 0;
    while (i + 1 < pages.size() && center > pages[i].bottom())
        ++i;
    return i + 1;
}

bool Preview::drawn() const {
    auto *tile = cache.object(pageNumber() - 1);
    return tile && tile->version == generation;
}

void Preview::goTo(int page) {
    if (page >= 0 && page < pages.size())
        verticalScrollBar()->setValue(qRound(pages[page].y()) - 14);
}

void Preview::settleZoom(Anchor anchor) {
    layoutPages(anchor);
    // Qt can otherwise defer the horizontal scrollbar until after a jump
    // or an edit captured the passage at the old viewport height.
    QEvent event(QEvent::LayoutRequest);
    QApplication::sendEvent(this, &event);
}

void Preview::zoomBy(double factor) {
    auto anchor = saveAnchor();
    customScale = qBound(.25, scale * factor, 5.);
    settleZoom(anchor);
}

void Preview::fitWidth() {
    auto anchor = saveAnchor();
    customScale = 0;
    settleZoom(anchor);
}

void Preview::resizeEvent(QResizeEvent *event) {
    auto anchor = saveAnchor();
    QAbstractScrollArea::resizeEvent(event);
    layoutPages(anchor);
}
void Preview::scrollContentsBy(int, int) {
    discardPages();
    viewport()->update();
    emit viewChanged();
}

void Preview::request(int page, QSize size) {
    if (queued.value(page) == size || size.isEmpty())
        return;
    queued.insert(page, size);
    backend->raster.requestPage(page, size);
}

void Preview::paintEvent(QPaintEvent *) {
    QPainter p(viewport());
    const auto paper = palette().base().color();
    p.fillRect(viewport()->rect(), paper.lightness() < 128
                                       ? paper.darker(123)
                                       : CosetUi::blend(paper, palette().text().color(), .105));
    if (pages.isEmpty()) {
        const auto text = blankMessage();
        if (!text.isEmpty()) {
            p.setPen(palette().color(QPalette::WindowText));
            p.drawText(viewport()->rect().adjusted(30, 18, -30, -18), Qt::AlignCenter | Qt::TextWordWrap,
                       text);
        }
        return;
    }
    p.setRenderHint(QPainter::SmoothPixmapTransform);
    QPointF offset(horizontalScrollBar()->value(), verticalScrollBar()->value());
    const QRectF visible(offset, viewport()->size());
    p.translate(-offset);
    for (int i = 0; i < pages.size(); ++i) {
        auto r = pages[i];
        if (r.top() > visible.bottom())
            break;
        if (!r.intersects(visible))
            continue;
        for (int edge = 5; edge >= 1; --edge)
            p.fillRect(r.adjusted(-edge, 1 - edge, edge, 2 + edge), QColor(0, 0, 0, edge == 1 ? 19 : 3));
        p.fillRect(r, Qt::white);
        auto *tile = cache.object(i);
        if (overlays.contains(i))
            p.drawImage(r, overlays.value(i));
        else if (tile)
            p.drawImage(r, tile->pixels);
        backend->text->paint(p, i, r, scale, palette().color(QPalette::Highlight));
        auto dimensions = rasterSize(r, devicePixelRatioF());
        if (!tile || tile->version != generation || tile->pixels.size() != dimensions)
            request(i, dimensions);
    }
    if (!flash.isEmpty())
        p.fillRect(flash, QColor(245, 174, 42, 90));
}

bool Preview::jump(const PagePosition &where, double height) {
    if (where.page < 0 || where.page >= pages.size() || !std::isfinite(where.point.y()))
        return false;
    auto r = pages[where.page];
    auto point = r.topLeft() + where.point * scale;
    verticalScrollBar()->setValue(qRound(point.y() - qBound(0., height, 1.) * viewport()->height()));
    const auto left = horizontalScrollBar()->value();
    if (point.x() < left || point.x() > left + viewport()->width())
        horizontalScrollBar()->setValue(qRound(point.x() - viewport()->width() * .5));
    flash = {r.left(), point.y() - 10 * scale, r.width(), 14 * scale};
    auto id = ++flashID;
    QTimer::singleShot(650, this, [this, id] {
        if (id == flashID) {
            flash = {};
            viewport()->update();
        }
    });
    viewport()->update();
    return true;
}

void Preview::mousePressEvent(QMouseEvent *e) {
    discardPages();
    if (e->button() == Qt::LeftButton && e->modifiers().testFlag(Qt::ControlModifier)) {
        auto p = e->position() + QPointF(horizontalScrollBar()->value(), verticalScrollBar()->value());
        for (int i = 0; i < pages.size(); ++i) {
            if (!pages[i].contains(p))
                continue;
            emit locate(i, (p - pages[i].topLeft()) / scale,
                        e->position().y() / qMax(1, viewport()->height()));
            break;
        }
        e->accept();
        return;
    }
    if (e->button() == Qt::BackButton && hasBack()) {
        goBack();
        e->accept();
        return;
    }
    if (e->button() == Qt::LeftButton && backend) {
        pressedAt = e->position();
        pressed = position(pressedAt);
        dragging = false;
        clearSelection();
        setFocus(Qt::MouseFocusReason);
        e->accept();
        return;
    }
    QAbstractScrollArea::mousePressEvent(e);
}

void Preview::wheelEvent(QWheelEvent *e) {
    if (e->modifiers().testFlag(Qt::ControlModifier)) {
        zoomBy(e->angleDelta().y() > 0 ? 1.1 : 1. / 1.1);
        e->accept();
    } else
        QAbstractScrollArea::wheelEvent(e);
}

void Preview::clear() {
    discardPages();
    activityText.clear();
    emptyText.clear();
    ++generation;
    ++flashID;
    pressed = {};
    back.clear();
    backend.reset();
    queued.clear();
    cache.clear();
    pages.clear();
    flash = {};
    verticalScrollBar()->setRange(0, 0);
    horizontalScrollBar()->setRange(0, 0);
    viewport()->update();
    emit viewChanged();
}
PublicationPtr Preview::publication() const {
    return backend ? backend->publication : PublicationPtr{};
}
double Preview::pageY(int page, double y) const {
    if (page < 0 || page >= pages.size())
        return qQNaN();
    return pages[page].top() + scale * y;
}
QRectF Preview::pageRect(int page) const {
    return page >= 0 && page < pages.size()
               ? pages[page].translated(-horizontalScrollBar()->value(), -verticalScrollBar()->value())
               : QRectF();
}
PagePosition Preview::spot(double height) const {
    if (pages.isEmpty())
        return {};
    const double y = verticalScrollBar()->value() + height * viewport()->height();
    auto row = std::lower_bound(pages.cbegin(), pages.cend(), y,
                                [](const QRectF &page, double y) { return page.bottom() < y; });
    if (row == pages.cend())
        --row;
    if (row != pages.cbegin() && row->top() - y > y - (row - 1)->bottom())
        --row;
    return {int(row - pages.cbegin()),
            {(horizontalScrollBar()->value() + viewport()->width() * .5 - row->left()) / scale,
             (y - row->top()) / scale}};
}
void Preview::align(int page, double y, double fraction) {
    const auto at = pageY(page, y);
    if (!qIsFinite(at) || !qIsFinite(fraction))
        return;
    verticalScrollBar()->setValue(qRound(at - qBound(0., fraction, 1.) * viewport()->height()));
}
void Preview::setPercent(int n) {
    if (n == 0) {
        fitWidth();
        return;
    }
    if (n < 0) {
        if (!backend)
            return;
        auto at = saveAnchor();
        const auto size = backend->document.pagePointSize(qMax(0, pageNumber() - 1));
        if (!size.isValid() || size.isEmpty())
            return;
        customScale = qBound(
            .025,
            qMin((viewport()->width() - 28.) / size.width(), (viewport()->height() - 28.) / size.height()),
            5.);
        settleZoom(at);
        goTo(at.page);
        return;
    }
    auto at = saveAnchor();
    customScale = qBound(.10, n / 75., 5.);
    settleZoom(at);
}
QString Preview::word(int page, QPointF point) const {
    return backend ? backend->text->word(page, point) : QString{};
}
QString Preview::selection() const {
    return backend ? backend->text->selection() : QString{};
}
void Preview::copy() {
    auto text = selection();
    if (!text.isEmpty())
        QApplication::clipboard()->setText(text);
}
void Preview::selectAll() {
    if (!backend)
        return;
    backend->text->all();
    viewport()->update();
}
void Preview::clearSelection() {
    if (backend)
        backend->text->clear();
    viewport()->update();
}
bool Preview::find(const QString &query, int direction) {
    if (!backend)
        return false;
    auto match = backend->text->find(query, pageNumber() - 1, direction);
    viewport()->update();
    if (match.page < 0)
        return false;
    align(match.page, match.point.y(),
          Features::workspaceUI()["reading"].toObject()["matchFraction"].toDouble());
    const auto left = horizontalScrollBar()->value();
    auto x = pages[match.page].x() + match.point.x() * scale;
    if (x < left + 12 || x > left + viewport()->width() - 12)
        horizontalScrollBar()->setValue(qRound(x - viewport()->width() * .5));
    return true;
}
PagePosition Preview::position(QPointF p, bool clamp) const {
    auto spot = this->spot(p.y() / qMax(1, viewport()->height()));
    const auto rect = pageRect(spot.page);
    if (spot.page < 0 || (!clamp && !rect.contains(p)))
        return {};
    spot.point = (p - rect.topLeft()) / scale;
    return spot;
}
void Preview::mouseMoveEvent(QMouseEvent *e) {
    if (!backend)
        return;
    if (pressed.page >= 0 && (e->buttons() & Qt::LeftButton)) {
        auto p = e->position();
        if ((p - pressedAt).manhattanLength() >= QApplication::startDragDistance())
            dragging = true;
        if (!dragging)
            return;
        if (p.y() < 0 || p.y() > viewport()->height()) {
            auto bar = verticalScrollBar();
            bar->setValue(bar->value() +
                          qBound(-36, int(p.y() - qBound(0., p.y(), double(viewport()->height()))), 36));
        }
        backend->text->select(pressed, position(p, true));
        viewport()->update();
        return;
    }
    auto at = position(e->position());
    auto link = backend->text->linkAt(at);
    viewport()->setCursor(link.active()  ? Qt::PointingHandCursor
                          : at.page >= 0 ? Qt::IBeamCursor
                                         : Qt::ArrowCursor);
    QString hint =
        link.target >= 0 ? tr("Go to page %1").arg(link.target + 1) : link.url.toString(QUrl::FullyEncoded);
    if (viewport()->toolTip() != hint)
        viewport()->setToolTip(hint);
}
void Preview::mouseReleaseEvent(QMouseEvent *e) {
    if (!backend || e->button() != Qt::LeftButton || pressed.page < 0) {
        QAbstractScrollArea::mouseReleaseEvent(e);
        return;
    }
    auto start = std::exchange(pressed, {});
    if (dragging || (pressedAt - e->position()).manhattanLength() >= QApplication::startDragDistance()) {
        backend->text->select(start, position(e->position(), true));
        dragging = false;
        viewport()->update();
        return;
    }
    auto link = backend->text->linkAt(start);
    if (link.target >= 0) {
        if (back.size() >= 64)
            back.removeFirst();
        back.append(saveAnchor());
        emit linkActivated();
        align(link.target, link.height, .12);
    } else if (!link.url.isEmpty()) {
        QMessageBox ask(QMessageBox::Question, "Open Web Link", QString(),
                        QMessageBox::Open | QMessageBox::Cancel, this);
        ask.setTextFormat(Qt::PlainText);
        ask.setText("Open this link in your web browser?");
        ask.setInformativeText(link.url.toString(QUrl::FullyEncoded));
        ask.setDefaultButton(QMessageBox::Cancel);
        if (ask.exec() == QMessageBox::Open)
            QDesktopServices::openUrl(link.url);
    }
}
void Preview::mouseDoubleClickEvent(QMouseEvent *e) {
    if (backend && e->button() == Qt::LeftButton) {
        auto at = position(e->position());
        pressed = {};
        if (at.page >= 0)
            backend->text->word(at.page, at.point, true);
        viewport()->update();
        return;
    }
    QAbstractScrollArea::mouseDoubleClickEvent(e);
}
bool Preview::hasBack() const {
    return !back.isEmpty();
}
void Preview::goBack() {
    if (!hasBack())
        return;
    emit linkActivated();
    layoutPages(back.takeLast());
}
void Preview::keyPressEvent(QKeyEvent *e) {
    if (e->matches(QKeySequence::Copy))
        copy();
    else if (e->matches(QKeySequence::SelectAll))
        selectAll();
    else if (e->matches(QKeySequence::Back) && hasBack())
        goBack();
    else if (e->key() == Qt::Key_Escape)
        clearSelection();
    else
        QAbstractScrollArea::keyPressEvent(e);
}
void Preview::contextMenuEvent(QContextMenuEvent *e) {
    if (!backend)
        return;
    QMenu menu(this);
    auto at = position(e->pos());
    if (hasBack())
        menu.addAction("Back", this, &Preview::goBack);
    menu.addAction("Copy", this, &Preview::copy)->setEnabled(!selection().isEmpty());
    menu.addAction("Select All", this, &Preview::selectAll);
    if (at.page >= 0) {
        auto height = double(e->pos().y()) / qMax(1, viewport()->height());
        menu.addSeparator();
        auto version = generation;
        menu.addAction("Jump to Source", this, [this, at, height, version] {
            if (version == generation)
                emit locate(at.page, at.point, height);
        });
    }
    menu.exec(e->globalPos());
}
