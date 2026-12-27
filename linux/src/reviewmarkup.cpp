#include "reviewmarkup.h"
#include "editor.h"
#include <QPainter>
#include <QScopedValueRollback>
#include <QSyntaxHighlighter>
#include <QTextBlock>

namespace {
constexpr int wrapping = int(Qt::TextWrapAnywhere) | int(Qt::AlignLeft) | int(Qt::AlignTop);
}

void ReviewMarkup::set(QList<Mark> incoming) {
    if (marks == incoming && (marks.isEmpty() || lastSource == editor->source()))
        return;
    marks = std::move(incoming);
    reflow();
}

void ReviewMarkup::applySpacing(const QHash<int, QPair<int, int>> &next) {
    if (spaces == next)
        return;
    QSet<int> affected;
    for (auto it = spaces.cbegin(); it != spaces.cend(); ++it)
        if (it.value() != next.value(it.key()))
            affected.insert(it.key());
    for (auto it = next.cbegin(); it != next.cend(); ++it)
        if (it.value() != spaces.value(it.key()))
            affected.insert(it.key());
    spaces = next;
    for (auto highlighter : editor->document()->findChildren<QSyntaxHighlighter *>())
        for (auto line : affected) {
            const auto block = editor->document()->findBlockByNumber(line);
            if (block.isValid())
                highlighter->rehighlightBlock(block);
        }
}

void ReviewMarkup::reflow() {
    if (layingOut || (marks.isEmpty() && strikes.isEmpty() && markers.isEmpty()))
        return;
    QScopedValueRollback<bool> lock(layingOut, true);
    const auto text = editor->source();
    lastSource = marks.isEmpty() ? QString() : text;
    auto metrics = editor->fontMetrics();
    const int columnWidth =
        qMax(20, editor->viewport()->width() - 2 * qCeil(editor->document()->documentMargin()));
    markers.clear();
    active.clear();
    strikes.clear();
    QHash<int, int> counts;
    QHash<int, QPair<int, int>> reservations;
    for (const auto &mark : std::as_const(marks)) {
        if (mark.position < 0 || mark.position > text.size())
            continue;
        const int offset = editor->visiblePoint(mark.position);
        const auto block = editor->document()->findBlock(offset);
        if (!block.isValid())
            continue;
        const int line = block.blockNumber();
        markers[line] << mark.id;
        if (mark.open)
            active.insert(line);
        if (mark.deleted.isEmpty())
            continue;
        auto old = mark.deleted;
        old.replace("\r\n", "\n").replace('\r', '\n').replace("\n", "↵\n").replace("\t", "⇥");
        int width = 0;
        const auto pos = offset - block.position();
        // One short word or phrase can be painted in a measured gap. Leave
        // ligatures, multi-code-unit characters, bidi, tabs and wrapping alone.
        if (pos > 0 && block.length() < 1024 && old.size() < 180 && !old.contains('\n') &&
            !old.isRightToLeft() && !block.text().isRightToLeft() && !block.text().contains('\t') &&
            block.text().at(pos - 1).unicode() < 128) {
            const auto need = metrics.horizontalAdvance(old) + 8;
            if (metrics.horizontalAdvance(block.text()) + need + 12 < columnWidth)
                width = need;
        }
        counts[line]++;
        strikes.append({offset, line, mark.id, old, width, 0, 0, {}});
    }
    for (auto &item : strikes) {
        if (counts[item.line] > 1)
            item.width = 0;
        if (item.width > 0) {
            const auto start = editor->document()->findBlockByNumber(item.line).position();
            reservations[item.line] = {item.offset - start - 1, item.width};
        }
    }
    applySpacing(reservations);
    for (auto &item : strikes) {
        if (item.width && inlineRect(item).isEmpty()) {
            reservations.remove(item.line);
            item.width = 0;
        }
        if (!item.width) {
            const auto used = metrics.boundingRect(QRect(0, 0, columnWidth, 1000000), wrapping, item.text);
            item.height = qBound(metrics.height(), used.height(), metrics.lineSpacing() * 5);
            item.elided = item.height < used.height();
        }
    }
    applySpacing(reservations);
    editor->viewport()->update();
}

QRect ReviewMarkup::inlineRect(const Strike &item) const {
    QTextCursor c(editor->document());
    if (item.offset <= 0 || item.offset >= editor->document()->characterCount())
        return {};
    c.setPosition(item.offset - 1);
    auto before = editor->cursorRect(c);
    c.setPosition(item.offset);
    auto after = editor->cursorRect(c);
    // Inspect actual positions after shaping. Never cover the adjacent glyph.
    auto glyph = editor->fontMetrics().horizontalAdvance(editor->document()->characterAt(item.offset - 1));
    if (before.top() != after.top() || after.left() - before.left() < item.width + glyph - 2)
        return {};
    return QRect(after.left() - item.width + 4, after.top(), item.width - 6, after.height());
}

void ReviewMarkup::reserve(QHash<int, int> &heights, QHash<int, int> &beforeCards) {
    for (auto &item : strikes) {
        if (item.width)
            continue;
        // A deletion before the first surviving word belongs above that
        // line, after any open discussions attached to the preceding line.
        const auto block = editor->document()->findBlockByNumber(item.line);
        if (item.line > 0 && block.isValid() && block.position() == item.offset) {
            item.top = -item.height - 2;
            heights[item.line - 1] += item.height + 5;
        } else {
            item.top = beforeCards.value(item.line) + 2;
            beforeCards[item.line] += item.height + 5;
            heights[item.line] += item.height + 5;
        }
    }
}

void ReviewMarkup::place() {
    for (auto &item : strikes) {
        if (item.width) {
            item.rect = inlineRect(item);
            continue;
        }
        item.rect = {};
        auto block = editor->document()->findBlockByNumber(item.line);
        if (!block.isValid())
            continue;
        QTextCursor end(block);
        if (item.top >= 0)
            end.movePosition(QTextCursor::EndOfBlock);
        const auto x = qCeil(editor->document()->documentMargin());
        const auto rect = editor->cursorRect(end);
        const auto y = (item.top < 0 ? rect.top() : rect.bottom()) + item.top;
        item.rect = QRect(x, y, qMax(1, editor->viewport()->width() - 2 * x), item.height);
    }
}

void ReviewMarkup::paint(QPainter &p) const {
    if (strikes.isEmpty())
        return;
    p.save();
    const auto ink =
        editor->palette().color(QPalette::Base).lightness() < 128 ? QColor("#ffaaa2") : QColor("#ae392e");
    p.setPen(ink);
    auto font = editor->font();
    font.setStrikeOut(true);
    p.setFont(font);
    for (const auto &item : strikes) {
        if (!item.rect.intersects(editor->viewport()->rect()))
            continue;
        auto wash = ink;
        wash.setAlphaF(.075);
        p.fillRect(item.rect.adjusted(-2, 0, 2, 0), wash);
        p.drawText(item.rect, item.width ? (int(Qt::TextSingleLine) | int(Qt::AlignVCenter)) : wrapping,
                   item.text);
        if (item.elided) {
            // Reserve the last row for the ellipsis. Clicking the passage
            // opens the unabridged text in the review card.
            auto tip = item.rect;
            tip.setTop(qMax(tip.top(), tip.bottom() + 1 - p.fontMetrics().lineSpacing()));
            p.fillRect(tip, editor->palette().base());
            p.fillRect(tip, wash);
            p.save();
            auto plain = font;
            plain.setStrikeOut(false);
            p.setFont(plain);
            p.drawText(tip, Qt::AlignLeft | Qt::AlignVCenter, "…");
            p.restore();
        }
    }
    p.restore();
}

QString ReviewMarkup::hit(QPoint point) const {
    for (const auto &item : strikes)
        if (item.rect.contains(point))
            return item.id;
    return {};
}

QRect ReviewMarkup::deletion(const QString &id) const {
    for (const auto &item : strikes)
        if (item.id == id)
            return item.rect;
    return {};
}

QStringList ReviewMarkup::onLine(int line) const {
    return markers.value(line);
}

void ReviewMarkup::paintMarker(QPainter &p, int line, int x, int center) const {
    const auto count = markers.value(line).size();
    if (!count)
        return;
    p.save();
    p.setRenderHint(QPainter::Antialiasing);
    p.translate(x, center - 7);
    const auto ink = editor->palette().color(QPalette::Link);
    p.setPen(QPen(ink, 1.25, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
    if (count > 1)
        p.drawPolyline(QPolygonF{{6, 2}, {13, 2}, {14, 3}, {14, 9}});
    auto fill = active.contains(line) ? ink : editor->palette().color(QPalette::Base);
    p.setBrush(fill);
    p.drawPolygon(QPolygonF{
        {3, 4}, {11, 4}, {12, 5}, {12, 10}, {11, 11}, {7, 11}, {4, 14}, {4, 11}, {3, 11}, {2, 10}, {2, 5}});
    p.restore();
}
