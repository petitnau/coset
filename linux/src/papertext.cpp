#include "papertext.h"
#include <QPainter>
#include <QPdfDocument>

void PaperText::clear() {
    selected.clear();
    needle.clear();
    matchPage = -1;
    matchIndex = -1;
}
QString PaperText::selection() const {
    QStringList pieces;
    for (const auto &part : selected)
        if (part.isValid() && !part.text().isEmpty())
            pieces << part.text();
    return pieces.join("\n");
}
void PaperText::all() {
    clear();
    for (int i = 0; i < pdf.pageCount(); ++i) {
        auto page = pdf.getAllText(i);
        if (page.isValid())
            selected.insert(i, page);
    }
}
int PaperText::index(int page, QPointF point) {
    if (page < 0 || page >= pdf.pageCount())
        return -1;
    auto hit = pdf.getSelection(page, point - QPointF(1, 0), point + QPointF(2, 0));
    if (hit.isValid() && hit.startIndex() >= 0)
        return hit.startIndex();
    auto text = pdf.getAllText(page);
    if (!text.isValid() || text.text().isEmpty())
        return -1;
    auto rect = text.boundingRectangle();
    if (point.y() < rect.top())
        return 0;
    if (point.y() > rect.bottom())
        return text.text().size() - 1;
    // A drag often ends in the empty space just beyond a line.
    auto best = std::numeric_limits<double>::max();
    QPointF nearest;
    for (const auto &shape : text.bounds()) {
        const auto bounds = shape.boundingRect();
        if (bounds.isEmpty())
            continue;
        const double x = qBound(bounds.left(), point.x(), bounds.right());
        const double y = qBound(bounds.top(), point.y(), bounds.bottom());
        const double distance = qAbs(x - point.x()) + 100 * qAbs(y - point.y());
        if (distance < best) {
            nearest = {qBound(bounds.left() + .1, x, qMax(bounds.left() + .1, bounds.right() - .1)),
                       bounds.center().y()};
            best = distance;
        }
    }
    if (best == std::numeric_limits<double>::max())
        return -1;
    hit = pdf.getSelection(page, nearest - QPointF(.25, 0), nearest + QPointF(.5, 0));
    return hit.isValid() ? hit.startIndex() : -1;
}
QString PaperText::word(int page, QPointF point, bool highlight) {
    const auto at = index(page, point);
    if (at < 0)
        return {};
    int left = qMax(0, at - 128);
    auto text = pdf.getSelectionAtIndex(page, left, 260).text();
    auto isWord = [](QChar ch) { return ch.isLetterOrNumber() || ch.isMark(); };
    int a = at - left;
    if (a < 0 || a >= text.size() || !isWord(text[a]))
        return {};
    int b = a + 1;
    while (a > 0 && isWord(text[a - 1]))
        --a;
    while (b < text.size() && isWord(text[b]))
        ++b;
    if (highlight) {
        clear();
        selected.insert(page, pdf.getSelectionAtIndex(page, left + a, b - a));
    }
    return text.mid(a, b - a);
}
void PaperText::select(PagePosition a, PagePosition b) {
    if (a.page < 0 || b.page < 0)
        return;
    if (a.page == b.page) {
        auto part = pdf.getSelection(a.page, a.point, b.point);
        if (part.isValid() && !part.text().isEmpty()) {
            clear();
            selected.insert(a.page, part);
            return;
        }
    }
    auto first = index(a.page, a.point), last = index(b.page, b.point);
    if (first < 0 || last < 0)
        return;
    if (std::tie(a.page, first) > std::tie(b.page, last)) {
        std::swap(a, b);
        std::swap(first, last);
    }
    clear();
    for (int i = a.page; i <= b.page; ++i) {
        const int start = i == a.page ? first : 0;
        const int end = i == b.page ? last + 1 : pdf.getAllText(i).text().size();
        if (end <= start)
            continue;
        auto part = pdf.getSelectionAtIndex(i, start, end - start);
        if (part.isValid())
            selected.insert(i, part);
    }
}
void PaperText::paint(QPainter &p, int page, QRectF rect, double scale, QColor color) const {
    auto part = selected.constFind(page);
    if (part == selected.cend())
        return;
    if (!needle.isEmpty())
        color = QColor(238, 169, 32);
    color.setAlpha(96);
    p.save();
    p.translate(rect.topLeft());
    p.scale(scale, scale);
    p.setBrush(color);
    p.setPen(Qt::NoPen);
    for (const auto &shape : part->bounds())
        p.drawPolygon(shape);
    p.restore();
}
using ReadPDFText = const uint16_t *(*)(void *, int32_t, int32_t *);
extern "C" int32_t coset_find_pdf(const char *, int32_t, int32_t, int32_t, int32_t, int32_t, void *,
                                  ReadPDFText, int32_t *);
PagePosition PaperText::find(QString query, int near, int direction) {
    struct Reader {
        QPdfDocument &pdf;
        QString page;
    } reader{pdf, {}};
    auto read = [](void *context, int32_t index, int32_t *length) -> const uint16_t * {
        auto &reader = *static_cast<Reader *>(context);
        reader.page = reader.pdf.getAllText(index).text();
        *length = int32_t(reader.page.size());
        return reader.page.utf16();
    };
    int32_t range[2] = {};
    auto page = coset_find_pdf(query.toUtf8().constData(), pdf.pageCount(), near, matchPage,
                               query == needle ? matchIndex : -1, direction < 0, &reader, read, range);
    clear();
    if (page < 0 || range[1] < 1)
        return {};
    auto result = pdf.getSelectionAtIndex(page, range[0], range[1]);
    if (!result.isValid())
        return {};
    selected.insert(page, result);
    needle = query;
    matchPage = page;
    matchIndex = range[0];
    return {page, result.boundingRectangle().center()};
}
