#pragma once
#include <QHash>
#include <QList>
#include <QRect>
#include <QSet>
#include <QStringList>

class Editor;
class QPainter;
class QSyntaxHighlighter;

// The projected text is authoritative for editor, clipboard, cursors and
// SyncTeX. Crossed-out words are ink on the viewport, never characters.
class ReviewMarkup {
public:
    explicit ReviewMarkup(Editor *source) : editor(source) {}
    struct Mark {
        int position;
        QString id, deleted;
        bool open;
        bool operator==(const Mark &) const = default;
    };
    void set(QList<Mark>);
    void reflow();
    void reserve(QHash<int, int> &heights, QHash<int, int> &beforeCards);
    void place();
    void paint(QPainter &) const;
    void paintMarker(QPainter &, int line, int x, int center) const;
    QStringList onLine(int line) const;
    QString hit(QPoint point) const;
    QRect deletion(const QString &id) const;
    QPair<int, int> spacing(int block) const { return spaces.value(block); }
    static constexpr int margin = 17;

private:
    struct Strike {
        int offset, line;
        QString id, text;
        int width, height, top;
        QRect rect;
        bool elided = false;
    };
    Editor *editor;
    QList<Mark> marks;
    QList<Strike> strikes;
    QHash<int, QStringList> markers;
    QSet<int> active;
    QHash<int, QPair<int, int>> spaces;
    QString lastSource;
    bool layingOut = false;
    void applySpacing(const QHash<int, QPair<int, int>> &);
    QRect inlineRect(const Strike &) const;
};
