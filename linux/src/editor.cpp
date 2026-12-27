#include "editor.h"
#include "ui.h"
#include <QHelpEvent>
#include <QKeyEvent>
#include <QPainter>
#include <QPlainTextDocumentLayout>
#include <QRegularExpression>
#include <QScopedValueRollback>
#include <QScrollBar>
#include <QSyntaxHighlighter>
#include <QTextBlock>
#include <QToolTip>
#include <algorithm>

namespace {
// Qt treats CRLF and paragraph separators as a single display character.
// Never round-trip the whole file through Qt on a one-character edit.
QString projected(QString s) {
    return s.replace("\r\n", "\n").replace('\r', '\n').replace(QChar::ParagraphSeparator, '\n');
}
int rawIndex(const QString &raw, int visible) {
    int pos = 0;
    for (; visible > 0 && pos < raw.size(); --visible) {
        if (raw[pos] == '\r' && pos + 1 < raw.size() && raw[pos + 1] == '\n')
            ++pos;
        ++pos;
    }
    return pos;
}
QString plain(const QTextDocument *doc) {
    return doc->toRawText().replace(QChar::ParagraphSeparator, '\n');
}
int commonStart(const QString &a, const QString &b) {
    int n = 0;
    while (n < a.size() && n < b.size() && a[n] == b[n])
        ++n;
    if (n > 0 && a[n - 1].isHighSurrogate())
        --n;
    return n;
}
int commonEnd(const QString &a, const QString &b, int start) {
    int n = 0;
    while (n < a.size() - start && n < b.size() - start && a[a.size() - 1 - n] == b[b.size() - 1 - n])
        ++n;
    if (n > 0 && a[a.size() - n].isLowSurrogate())
        --n;
    return n;
}

// Only the view grows. Copy, undo, search and SyncTeX still see the exact TeX.
class InlineLayout final : public QPlainTextDocumentLayout {
public:
    using QPlainTextDocumentLayout::QPlainTextDocumentLayout;
    QHash<int, int> gaps;
    QRectF blockBoundingRect(const QTextBlock &block) const override {
        auto rect = QPlainTextDocumentLayout::blockBoundingRect(block);
        rect.setHeight(rect.height() + gaps.value(block.blockNumber()));
        return rect;
    }
};

class LaTeX final : public QSyntaxHighlighter {
public:
    explicit LaTeX(Editor *editor) : QSyntaxHighlighter(editor->document()), editor(editor) {}

protected:
    void highlightBlock(const QString &s) override {
        const bool dark = editor->palette().color(QPalette::Base).lightness() < 128;
        static const QRegularExpression tokens(
            R"((%.*)|(\\(?:chapter|section|subsection|subsubsection|paragraph|title)\*?\{[^{}]*\})|(\\(?:[a-zA-Z@]+|.))|(\$+|[{}&^_]))");
        static const QRegularExpression keys(
            R"(\\(?:label|ref|eqref|cite|input|include|begin|end)\{([^{}]*)\})");
        auto k = keys.globalMatch(s);
        while (k.hasNext()) {
            auto m = k.next();
            auto tag = s.mid(m.capturedStart(), m.capturedStart(1) - m.capturedStart());
            const bool environment = tag == "\\begin{" || tag == "\\end{";
            setFormat(m.capturedStart(1), m.capturedLength(1),
                      environment ? QColor(dark ? "#8cc9ff" : "#136991")
                                  : QColor(dark ? "#77d5cc" : "#017470"));
        }
        auto it = tokens.globalMatch(s);
        while (it.hasNext()) {
            auto m = it.next();
            QTextCharFormat style;
            if (m.capturedStart(1) >= 0) {
                style.setForeground(QColor(dark ? "#8bcba4" : "#4f785d"));
                style.setFontItalic(true);
            } else if (m.capturedStart(2) >= 0) {
                style.setFontWeight(QFont::DemiBold);
                style.setForeground(QColor(dark ? "#e2d3ff" : "#54308a"));
            } else if (m.capturedStart(3) >= 0) {
                style.setForeground(QColor(dark ? "#c8aeff" : "#7242b3"));
            } else {
                const bool math = s.at(m.capturedStart()) == '$';
                style.setForeground(math ? QColor(dark ? "#ffc096" : "#b44d19")
                                         : QColor(dark ? "#afbacb" : "#69798e"));
            }
            setFormat(m.capturedStart(), m.capturedLength(), style);
        }
        const auto [at, width] = editor->markup.spacing(currentBlock().blockNumber());
        if (width > 0 && at >= 0 && at < s.size() && s.at(at).unicode() < 128) {
            auto style = format(at);
            style.setFontLetterSpacingType(QFont::AbsoluteSpacing);
            style.setFontLetterSpacing(width);
            setFormat(at, 1, style);
        }
    }

private:
    Editor *editor;
};
} // namespace

Editor::Editor(QWidget *parent) : QPlainTextEdit(parent), numbers(new QWidget(this)) {
    document()->setDocumentLayout(new InlineLayout(document()));
    setObjectName("source");
    setAccessibleName("LaTeX source");
    setFrameShape(NoFrame);
    setUndoRedoEnabled(false);
    auto f = CosetUi::sourceFont();
    f.setPointSizeF(11.5);
    setFont(f);
    setTabStopDistance(4 * fontMetrics().horizontalAdvance(' '));
    document()->setDocumentMargin(12);
    setWordWrapMode(QTextOption::WrapAtWordBoundaryOrAnywhere);
    numbers->setObjectName("lineNumbers");
    numbers->installEventFilter(this);
    numbers->setMouseTracking(true);
    connect(this, &QPlainTextEdit::blockCountChanged, this, &Editor::updateMargin);
    connect(this, &QPlainTextEdit::updateRequest, this, &Editor::placeCards);
    connect(this, &QPlainTextEdit::updateRequest, numbers, qOverload<>(&QWidget::update));
    connect(this, &QPlainTextEdit::cursorPositionChanged, this, &Editor::highlight);
    connect(document(), &QTextDocument::contentsChange, this, [this](int at, int removed, int added) {
        if (displaying || (removed == 0 && added == 0))
            return;
        startHint = at;
        removedHint = removed;
        addedHint = added;
    });
    connect(this, &QPlainTextEdit::textChanged, this, &Editor::edited);
    new LaTeX(this);
    updateMargin();
    highlight();
}

void Editor::displayNumbers(bool enabled, bool relative) {
    if (enabled == showNumbers && relativeNumbers == relative)
        return;
    showNumbers = enabled;
    relativeNumbers = relative;
    numbers->setVisible(enabled || relative || creditWidth > 0);
    updateMargin();
    numbers->update();
}
void Editor::applyAppearance() {
    displayNumbers(defaultNumbers, false);
    setTabStopDistance(4 * fontMetrics().horizontalAdvance(' '));
    auto wrap = defaultWrap ? QPlainTextEdit::WidgetWidth : QPlainTextEdit::NoWrap;
    if (wrap != lineWrapMode())
        setLineWrapMode(wrap);
    updateMargin();
    markup.reflow();
    placeCards();
}
void Editor::updateMargin() {
    auto f = font();
    f.setPointSizeF(qBound(7., f.pointSizeF() - 1.5, 13.));
    numbers->setFont(f);
    int width = (showNumbers || relativeNumbers)
                    ? numbers->fontMetrics().horizontalAdvance('9') *
                              qMax(2, int(QString::number(blockCount()).size())) +
                          15
                    : 0;
    // Keep room for the source and review actions at high zoom. In a narrow
    // pane the byline becomes an initial. Its tooltip and menu still work.
    int available = contentsRect().width() - width - 210;
    int fullWidth = qBound(100, numbers->fontMetrics().horizontalAdvance('M') * 13, 165);
    creditWidth = showCredits ? qBound(29, available, fullWidth) : 0;
    width += creditWidth + (showNumbers || relativeNumbers ? ReviewMarkup::margin - 4 : 0);
    setViewportMargins(width, 0, 0, 0);
    numbers->setGeometry(0, 0, width, height());
}

void Editor::resizeEvent(QResizeEvent *event) {
    QPlainTextEdit::resizeEvent(event);
    updateMargin();
    markup.reflow();
    placeCards();
}

void Editor::changeEvent(QEvent *event) {
    QPlainTextEdit::changeEvent(event);
    if (event->type() == QEvent::FontChange) {
        markup.reflow();
        placeCards();
    }
    if (event->type() == QEvent::PaletteChange) {
        for (auto *h : document()->findChildren<QSyntaxHighlighter *>())
            h->rehighlight();
        highlight();
    }
}

void Editor::displayAuthors(bool show, QJsonArray rows, QJsonArray values) {
    credits = rows;
    authors.clear();
    for (auto raw : values) {
        const auto who = raw.toObject();
        authors.insert(who["seq"].toInt(), who);
    }
    if (showCredits != show) {
        showCredits = show;
        numbers->setVisible(show || showNumbers || relativeNumbers);
        updateMargin();
        placeCards();
    }
    numbers->update();
}
QJsonArray Editor::contributors(int line) const {
    QJsonArray result;
    if (line < 0 || line >= credits.size())
        return result;
    for (auto seq : credits.at(line).toArray()) {
        if (authors.contains(seq.toInt()))
            result.append(authors.value(seq.toInt()));
    }
    return result;
}
int Editor::hitAuthor(QPoint pos) const {
    if (pos.x() >= creditWidth)
        return -1;
    auto block = cursorForPosition(QPoint(2, pos.y() - viewport()->y())).block();
    auto top = blockBoundingGeometry(block).translated(contentOffset()).top() + viewport()->y();
    if (pos.y() < top || pos.y() > top + fontMetrics().height())
        return -1;
    return block.blockNumber();
}
bool Editor::eventFilter(QObject *object, QEvent *event) {
    if (object == numbers && (showNumbers || relativeNumbers) &&
        (event->type() == QEvent::MouseMove || event->type() == QEvent::MouseButtonPress ||
         event->type() == QEvent::ToolTip)) {
        const auto point = event->type() == QEvent::ToolTip ? static_cast<QHelpEvent *>(event)->pos()
                                                            : static_cast<QMouseEvent *>(event)->pos();
        if (point.x() >= numbers->width() - ReviewMarkup::margin) {
            auto block = cursorForPosition(QPoint(2, point.y() - viewport()->y())).block();
            auto top = blockBoundingGeometry(block).translated(contentOffset()).top() + viewport()->y();
            auto ids = markup.onLine(block.blockNumber());
            if (!ids.isEmpty() && point.y() >= top && point.y() < top + fontMetrics().height()) {
                numbers->setCursor(Qt::PointingHandCursor);
                if (event->type() == QEvent::ToolTip)
                    QToolTip::showText(
                        numbers->mapToGlobal(point),
                        ids.size() == 1 ? "Discussion" : QString("%1 discussions").arg(ids.size()), numbers);
                if (event->type() == QEvent::MouseButtonPress &&
                    static_cast<QMouseEvent *>(event)->button() == Qt::LeftButton)
                    emit markerClicked(ids);
                return true;
            }
        }
        if (!creditWidth)
            numbers->unsetCursor();
    }
    if (object == numbers && creditWidth > 0) {
        if (event->type() == QEvent::ToolTip) {
            auto help = static_cast<QHelpEvent *>(event);
            QStringList titles;
            for (auto who : contributors(hitAuthor(help->pos())))
                titles.append(who.toObject().value("title").toString());
            if (!titles.isEmpty())
                QToolTip::showText(help->globalPos(), titles.join("\n"), numbers);
            else
                QToolTip::hideText();
            return true;
        }
        if (event->type() == QEvent::MouseMove || event->type() == QEvent::MouseButtonPress) {
            auto e = static_cast<QMouseEvent *>(event);
            const int line = hitAuthor(e->pos());
            const bool available = !contributors(line).isEmpty();
            numbers->setCursor(available ? Qt::PointingHandCursor : Qt::ArrowCursor);
            if (available && event->type() == QEvent::MouseButtonPress && e->button() == Qt::LeftButton) {
                emit inspectLine(line, e->globalPosition().toPoint());
                return true;
            }
        }
    }

    if (object == numbers && event->type() == QEvent::Paint) {
        paintNumbers();
        return true;
    }
    return QPlainTextEdit::eventFilter(object, event);
}

void Editor::paintNumbers() {
    QPainter p(numbers);
    p.fillRect(numbers->rect(), palette().base());
    p.setFont(numbers->font());
    for (auto block = firstVisibleBlock(); block.isValid(); block = block.next()) {
        auto y = qRound(blockBoundingGeometry(block).translated(contentOffset()).top());
        if (y > height())
            break;
        if (!block.isVisible())
            continue;
        auto color =
            block == textCursor().block()
                ? palette().color(QPalette::Text)
                : (palette().base().color().lightness() < 128 ? QColor("#98a1b0") : QColor("#7a8799"));
        p.setPen(color);
        if (creditWidth > 0) {
            auto who = contributors(block.blockNumber());
            if (!who.isEmpty()) {
                QString name = who.first().toObject().value("name").toString();
                if (creditWidth < 55)
                    name = name.mid(name.startsWith('@') ? 1 : 0, 1).toUpper();
                else if (who.size() > 1)
                    name += QString(" +%1").arg(who.size() - 1);
                auto pen = palette().color(QPalette::Link);
                p.setPen(pen);
                p.drawText(6, y, creditWidth - 10, fontMetrics().height(), Qt::AlignVCenter | Qt::AlignLeft,
                           p.fontMetrics().elidedText(name, Qt::ElideRight, creditWidth - 10));
                p.setPen(color);
            }
        }
        if (!showNumbers && !relativeNumbers)
            continue;
        markup.paintMarker(p, block.blockNumber(), numbers->width() - ReviewMarkup::margin,
                           y + fontMetrics().height() / 2);
        p.drawText(creditWidth, y, numbers->width() - creditWidth - ReviewMarkup::margin - 2,
                   fontMetrics().height(), Qt::AlignVCenter | Qt::AlignRight,
                   QString::number(relativeNumbers && !(showNumbers && block == textCursor().block())
                                       ? qAbs(block.blockNumber() - textCursor().blockNumber())
                                       : block.blockNumber() + 1));
    }
}

void Editor::highlight() {
    QTextEdit::ExtraSelection row;
    QColor hue = palette().color(QPalette::Highlight);
    hue.setAlphaF(0.065);
    row.format.setBackground(hue);
    row.format.setProperty(QTextFormat::FullWidthSelection, true);
    row.cursor = textCursor();
    row.cursor.clearSelection();
    QList<QTextEdit::ExtraSelection> all{row};
    for (const auto &layer : std::as_const(decorations))
        for (const auto &mark : layer) {
            if (mark.start == mark.end)
                continue;
            QTextEdit::ExtraSelection s;
            s.cursor = QTextCursor(document());
            s.cursor.setPosition(visiblePoint(mark.start));
            s.cursor.setPosition(visiblePoint(mark.end), QTextCursor::KeepAnchor);
            QColor color = mark.color;
            color.setAlphaF(mark.caret ? 0.19 : 0.20);
            if (mark.spelling) {
                s.format.setUnderlineStyle(QTextCharFormat::SpellCheckUnderline);
                s.format.setUnderlineColor(mark.color);
            } else
                s.format.setBackground(color);
            if (!mark.id.isEmpty()) {
                s.format.setUnderlineStyle(QTextCharFormat::SingleUnderline);
                s.format.setUnderlineColor(mark.color);
            }
            all.append(s);
        }
    setExtraSelections(all);
    numbers->update();
}

void Editor::display(const QString &source, bool reset) {
    displaying = true;
    original = source;
    const auto next = projected(source);
    if (reset) {
        setPlainText(next);
        verticalScrollBar()->setValue(0);
    } else if (next != visible) {
        const int from = commonStart(visible, next);
        const int tail = commonEnd(visible, next, from);
        auto scroll = verticalScrollBar()->value();
        QTextCursor edit(document());
        edit.setPosition(from);
        edit.setPosition(visible.size() - tail, QTextCursor::KeepAnchor);
        edit.insertText(next.mid(from, next.size() - from - tail));
        verticalScrollBar()->setValue(scroll);
    }
    visible = next;
    displaying = false;
    placeCards();
    newGroup();
}

void Editor::newGroup() {
    ++group;
    clock.invalidate();
}

void Editor::edited() {
    if (displaying || isReadOnly())
        return;
    auto now = plain(document());
    const int at = startHint;
    startHint = -1;
    if (now == visible)
        return;
    int start = commonStart(visible, now);
    int tail = commonEnd(visible, now, start);
    // A long run of the same letter has many equivalent diffs. The exact
    // Qt change is important for other writers' anchors, including deletion.
    if (at >= 0 && at < start && (addedHint == 0 || removedHint == 0) &&
        now.size() - visible.size() == addedHint - removedHint && at + removedHint <= visible.size() &&
        at + addedHint <= now.size() && (at == 0 || !visible[at - 1].isHighSurrogate()) &&
        QStringView(visible).sliced(at + removedHint) == QStringView(now).sliced(at + addedHint)) {
        start = at;
        tail = visible.size() - at - removedHint;
    }
    const int from = rawPoint(start), to = rawPoint(visible.size() - tail);
    auto before = original.mid(from, to - from);
    auto after = now.mid(start, now.size() - start - tail);
    if (original.contains("\r\n"))
        after.replace("\n", "\r\n");
    const bool burst = before.isEmpty() && after.size() <= 2 && !after.contains('\n');
    if (!burst || !clock.isValid() || clock.elapsed() > 650)
        ++group;
    if (burst)
        clock.start();
    else
        clock.invalidate();
    visible = now;
    original.replace(from, to - from, after);
    emit replace(from, before, after, group);
}

int Editor::rawPoint(int visible) const {
    return rawIndex(original, visible);
}

int Editor::visiblePoint(int raw) const {
    raw = qBound(0, raw, int(original.size()));
    if (original.size() == visible.size())
        return raw;
    return int(projected(original.left(raw)).size());
}

void Editor::decorate(const QString &layer, QList<Decoration> items) {
    if (items.isEmpty())
        decorations.remove(layer);
    else
        decorations.insert(layer, std::move(items));
    highlight();
    viewport()->update();
}

void Editor::setCards(QList<Card> cards) {
    inlineCards = std::move(cards);
    placeCards();
}

void Editor::placeCards() {
    auto layout = dynamic_cast<InlineLayout *>(document()->documentLayout());
    if (!layout || placing)
        return;
    QScopedValueRollback<bool> lock(placing, true);
    QHash<int, int> heights, top;
    markup.reserve(heights, top);
    for (auto &card : inlineCards)
        if (card.box) {
            const auto block = document()->findBlock(visiblePoint(card.offset));
            heights[block.blockNumber()] += card.height + 8;
        }
    if (heights != layout->gaps) {
        layout->gaps = heights;
        layout->requestUpdate();
        emit layout->documentSizeChanged(layout->documentSize());
        numbers->update();
        viewport()->update();
    }
    markup.place();
    for (auto &card : inlineCards)
        if (card.box) {
            auto block = document()->findBlock(visiblePoint(card.offset));
            if (!block.isValid()) {
                card.box->hide();
                continue;
            }
            QTextCursor end(block);
            end.movePosition(QTextCursor::EndOfBlock);
            int y = cursorRect(end).bottom() + 5 + top[block.blockNumber()];
            top[block.blockNumber()] += card.height + 8;
            card.box->setGeometry(10, y, qMax(50, viewport()->width() - 20), card.height);
            card.box->setVisible(y < viewport()->height() && y + card.height >= 0);
        }
}

void Editor::paintEvent(QPaintEvent *event) {
    QPlainTextEdit::paintEvent(event);
    QPainter painter(viewport());
    markup.paint(painter);
    for (const auto &layer : std::as_const(decorations))
        for (const auto &mark : layer) {
            if (!mark.caret && mark.start != mark.end)
                continue;
            QTextCursor c(document());
            c.setPosition(visiblePoint(mark.end));
            auto r = cursorRect(c);
            if (!viewport()->rect().intersects(r))
                continue;
            auto ink = mark.color;
            painter.fillRect(QRect(r.left() - 1, r.top(), 2, r.height()), ink);
            if (mark.caret)
                painter.fillRect(QRect(r.left() - 1, r.top(), 6, 3), ink);
            else
                painter.fillRect(QRect(r.left() - 3, r.center().y(), 7, 2), ink);
        }
}

void Editor::selectRaw(int anchor, int position) {
    QTextCursor c(document());
    auto project = [this](int raw) { return int(projected(original.left(qMax(0, raw))).size()); };
    c.setPosition(project(anchor));
    c.setPosition(project(position), QTextCursor::KeepAnchor);
    setTextCursor(c);
}

double Editor::cursorHeight() const {
    return qBound(0., double(cursorRect().center().y()) / qMax(1, viewport()->height()), 1.);
}

// QPlainTextEdit scrolls in visual rows. Use actual viewport geometry for
// nearby wrapped paragraphs (and any discussion cards between them).
// A distant block can be located by row number without moving the caret.
double Editor::sourceY() const {
    return verticalScrollBar()->value() * double(qMax(1, fontMetrics().lineSpacing()));
}

double Editor::lineY(int line, double fraction) const {
    auto block = document()->findBlockByNumber(line - 1);
    if (!block.isValid())
        return qQNaN();
    const double step = qMax(1, fontMetrics().lineSpacing());
    const auto box = blockBoundingRect(block);
    const auto text = block.layout()->boundingRect();
    const double height = text.height() > 0 ? text.height() : qMin(box.height(), step);
    // Outside the visible rows Qt can clip several distant paragraphs to
    // the same geometry. Count wrapped rows, including a partially visible
    // first block, instead of guessing the distance in paragraphs.
    const double row = block.firstLineNumber() * step;
    const double offset = row - sourceY();
    if (offset + height < 0 || offset > viewport()->height())
        return row + height * fraction;
    auto top = blockBoundingGeometry(block).translated(contentOffset()).top();
    return sourceY() + top + height * fraction;
}
int Editor::lineAtHeight(double height, double *fraction) const {
    const auto y = height * viewport()->height();
    auto block = cursorForPosition({viewport()->rect().center().x(), qRound(y)}).block();
    if (!block.isValid())
        return 0;
    int line = block.blockNumber() + 1;
    const auto top = lineY(line, 0), bottom = lineY(line, 1);
    *fraction = qBound(0., (sourceY() + y - top) / qMax(1., bottom - top), 1.);
    return line;
}
void Editor::follow(double y) {
    if (!qIsFinite(y))
        return;
    int value = qRound(y / qMax(1, fontMetrics().lineSpacing()));
    verticalScrollBar()->setValue(value);
}
double Editor::fractionOf(int raw) const {
    auto cursor = textCursor();
    cursor.setPosition(visiblePoint(raw));
    return cursorRect(cursor).center().y() / double(qMax(1, viewport()->height()));
}
void Editor::keepRaw(int offset, double height) {
    auto cursor = textCursor();
    cursor.setPosition(visiblePoint(offset));
    // QPlainTextEdit stops measuring distant blocks outside the viewport.
    // Start from the visual row for an offscreen cursor, then refine locally.
    const auto y = cursorRect(cursor).center().y();
    if (y < 0 || y >= viewport()->height()) {
        blockBoundingRect(cursor.block());
        const int row = cursor.block().layout()->lineForTextPosition(cursor.positionInBlock()).lineNumber();
        verticalScrollBar()->setValue(
            cursor.block().firstLineNumber() + qMax(0, row) -
            qRound(height * viewport()->height() / qMax(1, fontMetrics().lineSpacing())));
    }
    for (int pass = 0; pass < 2; ++pass) {
        auto dy = cursorRect(cursor).center().y() - height * viewport()->height();
        int diff = qRound(dy / qMax(1, fontMetrics().lineSpacing()));
        if (!diff)
            break;
        verticalScrollBar()->setValue(verticalScrollBar()->value() + diff);
    }
}
void Editor::jumpToRaw(int offset, double height) {
    selectRaw(offset, offset);
    centerCursor();
    keepRaw(offset, height);
    setFocus();
}
void Editor::jump(int line, double height) {
    auto block = document()->findBlockByNumber(line - 1);
    if (!block.isValid())
        return;
    jumpToRaw(rawPoint(block.position()), height);
}

void Editor::mousePressEvent(QMouseEvent *e) {
    if (e->button() == Qt::LeftButton && e->modifiers() == Qt::NoModifier) {
        const auto key = markup.hit(e->pos());
        if (!key.isEmpty()) {
            e->accept();
            emit discussionClicked(key);
            return;
        }
    }
    if (e->button() == Qt::LeftButton && e->modifiers().testFlag(Qt::ControlModifier)) {
        auto cursor = cursorForPosition(e->pos());
        emit navigate(cursor.blockNumber() + 1, cursor.positionInBlock(),
                      double(e->pos().y()) / qMax(1, viewport()->height()));
        e->accept();
        return;
    }
    newGroup();
    QPlainTextEdit::mousePressEvent(e);
    if (e->button() == Qt::LeftButton && e->modifiers() == Qt::NoModifier) {
        const auto pos = rawPoint(textCursor().position());
        for (auto &mark : decorations.value("threads"))
            if (mark.start <= pos && pos <= mark.end) {
                if (!mark.id.isEmpty())
                    emit discussionClicked(mark.id);
                break;
            }
    }
}

void Editor::keyPressEvent(QKeyEvent *event) {
    if (event->matches(QKeySequence::Undo) || event->matches(QKeySequence::Redo)) {
        newGroup();
        emit undoStep(event->matches(QKeySequence::Redo));
        event->accept();
        return;
    }
    if (autoIndent && !isReadOnly() && event->key() == Qt::Key_Return &&
        event->modifiers() == Qt::NoModifier) {
        auto c = textCursor();
        auto line = c.block().text().left(c.positionInBlock());
        static const QRegularExpression indent(R"(^[ \t]*)");
        auto prefix = indent.match(line).captured(0);
        if (line.trimmed().startsWith("\\begin{"))
            prefix += "    ";
        c.insertText("\n" + prefix);
        setTextCursor(c);
        event->accept();
        return;
    }
    if (event->text().isEmpty())
        newGroup();
    QPlainTextEdit::keyPressEvent(event);
}
