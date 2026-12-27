#pragma once
#include "typesetter.h"
#include <QPdfSelection>
#include <QUrl>

class QPainter;
class QPdfDocument;
class Preview;

// Lifetime matches one immutable PDF. Old text, search hits and destinations
// cannot survive a publication change, even if a cached tile is still visible.
class PaperText final {
public:
    struct Link {
        QRectF area;
        int target = -1;
        double height = 0;
        QUrl url;
        bool active() const { return target >= 0 || !url.isEmpty(); }
    };
    explicit PaperText(QPdfDocument &pdf, QString file);
    ~PaperText();
    Link linkAt(const PagePosition &where);
    void select(PagePosition start, PagePosition end);
    QString word(int page, QPointF point, bool highlight = false);
    void all();
    void clear();
    QString selection() const;
    void paint(QPainter &painter, int page, QRectF rect, double scale, QColor color) const;
    PagePosition find(QString query, int near, int direction);

private:
    struct Links;
    QPdfDocument &pdf;
    QString file;
    std::unique_ptr<Links> links;
    QMap<int, QPdfSelection> selected;
    QString needle;
    int matchPage = -1, matchIndex = -1;
    int index(int page, QPointF point);
};
