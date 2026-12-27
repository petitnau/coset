#include "compare.h"
#include "coset_features.h"
#include "ui.h"
#include <QJsonArray>

namespace CosetUi {
QPlainTextEdit *sourceView(QString text) {
    auto *view = new QPlainTextEdit;
    view->setReadOnly(true);
    textPanel(view);
    view->setFont(sourceFont());
    view->setPlainText(text);
    return view;
}
void appendHunk(QTextCursor &cursor, const QJsonObject &change, bool heading) {
    auto insert = [&](QString prefix, QString key, QColor color) {
        auto value = change.value(key).toString();
        if (value.isEmpty())
            return;
        QTextCharFormat style;
        if (color.isValid())
            style.setBackground(color);
        if (value.endsWith('\n'))
            value.chop(1);
        // HistoryDiff measures against the original UTF-16 source. Count
        // CRLF before removing the CR and adding the visual +/- prefixes.
        const auto mark = change.value("mark").toObject();
        const int start = mark["start"].toInt(), length = mark[key].toInt();
        int offset = 0;
        for (auto line : value.split('\n')) {
            const int next = offset + line.size() + 1;
            if (line.endsWith('\r'))
                line.chop(1);
            const int lo = qMax(0, start - offset);
            const int hi = qMin(int(line.size()), start + length - offset);
            if (hi > lo && length < value.size()) {
                auto highlight = style;
                highlight.setFontWeight(QFont::Bold);
                color.setAlpha(96);
                highlight.setBackground(color);
                cursor.insertText(prefix + line.left(lo), style);
                cursor.insertText(line.mid(lo, hi - lo), highlight);
                cursor.insertText(line.mid(hi) + "\n", style);
            } else {
                cursor.insertText(prefix + line + "\n", style);
            }
            offset = next;
        }
    };
    if (heading) {
        QTextCharFormat style;
        style.setFontWeight(QFont::DemiBold);
        if (cursor.position() > 0)
            cursor.insertText("\n", style);
        cursor.insertText(
            QString("Line %1   %2\n").arg(change["line"].toInt()).arg(change["summary"].toString()), style);
    }
    insert("  ", "before", {});
    insert("− ", "removed", QColor(223, 62, 60, 44));
    insert("+ ", "inserted", QColor(42, 158, 92, 46));
    insert("  ", "after", {});
}
void difference(QPlainTextEdit *view, const QJsonObject &diff) {
    view->clear();
    if (diff.contains("error")) {
        view->setPlainText(diff["error"].toString());
        return;
    }
    if (diff["tooLarge"].toBool()) {
        view->setPlainText("Open the full text to compare this revision.");
        return;
    }
    if (diff["changes"].toArray().isEmpty()) {
        view->setPlainText("No text changes");
        return;
    }
    QTextCursor c(view->document());
    c.beginEditBlock();
    for (auto item : diff["changes"].toArray())
        appendHunk(c, item.toObject());
    c.endEditBlock();
    view->moveCursor(QTextCursor::Start);
}
void difference(QPlainTextEdit *view, const QString &before, const QString &after) {
    difference(view, Features::call({{"feature", "diff"}, {"before", before}, {"after", after}}));
}
} // namespace CosetUi
