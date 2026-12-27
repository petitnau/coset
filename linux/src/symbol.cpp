#include "ui.h"
#include <QApplication>
#include <QIconEngine>
#include <QPainter>
#include <QPainterPath>

namespace {
// Draw at the requested size and with the current desktop palette. Storing
// two raster sizes at window creation leaves dark glyphs after a theme switch.
class Symbol final : public QIconEngine {
    QString name;

public:
    explicit Symbol(QString n) : name(std::move(n)) {}
    QIconEngine *clone() const override { return new Symbol(name); }
    QPixmap pixmap(const QSize &size, QIcon::Mode mode, QIcon::State state) override {
        QPixmap result(size);
        result.fill(Qt::transparent);
        QPainter painter(&result);
        paint(&painter, QRect(QPoint(), size), mode, state);
        return result;
    }
    void paint(QPainter *painter, const QRect &rect, QIcon::Mode mode, QIcon::State state) override {
        auto &p = *painter;
        p.save();
        p.setRenderHint(QPainter::Antialiasing);
        const auto palette = qApp->palette();
        const bool dark = palette.base().color().lightness() < 128;
        auto color = state == QIcon::On
                         ? CosetUi::accent(palette)
                         : CosetUi::blend(palette.base().color(), palette.windowText().color(), .86);
        if (mode == QIcon::Selected)
            color = palette.highlightedText().color();
        if (name == "sourceFile" || name == "projects")
            color = CosetUi::accent(palette);
        if (name == "pdfFile" || name == "error")
            color = QColor(dark ? "#ff9693" : "#c33936");
        if (name == "warning")
            color = QColor(dark ? "#ffd382" : "#a05d09");
        if (name == "bibliography")
            color = QColor(dark ? "#c9abff" : "#8756b6");
        if (name == "directory" || name == "asset")
            color = CosetUi::secondary(palette);
        if (mode == QIcon::Disabled)
            p.setOpacity(p.opacity() * .38);
        const qreal size = qMin(rect.width(), rect.height());
        p.translate(rect.x() + (rect.width() - size) * .5, rect.y() + (rect.height() - size) * .5);
        p.scale(size / 20., size / 20.);
        p.setBrush(Qt::NoBrush);
        p.setPen(QPen(color, 1.55, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
        if (name == "menu") {
            for (int y : {5, 10, 15})
                p.drawLine(3, y, 17, y);
        } else if (name == "play") {
            p.setBrush(color);
            p.drawPolygon(QPolygonF{{6, 3.8}, {16, 10}, {6, 16.2}});
        } else if (name == "back" || name == "forward") {
            if (name == "forward") {
                p.translate(20, 0);
                p.scale(-1, 1);
            }
            p.drawPolyline(QPolygonF{{12, 4}, {6, 10}, {12, 16}});
        } else if (name == "projects") {
            for (int y : {3, 11})
                for (int x : {3, 11})
                    p.drawRoundedRect(QRectF(x, y, 6, 6), 1.3, 1.3);
        } else if (name == "inbox") {
            p.drawPolygon(QPolygonF{{2, 9}, {5, 4}, {15, 4}, {18, 9}, {18, 16}, {2, 16}});
            p.drawPolyline(QPolygonF{{2, 10}, {7, 10}, {8, 12}, {12, 12}, {13, 10}, {18, 10}});
        } else if (name == "import") {
            p.drawPolyline(QPolygonF{{2, 12}, {2, 17}, {18, 17}, {18, 12}});
            p.drawLine(10, 2, 10, 12);
            p.drawPolyline(QPolygonF{{6, 8}, {10, 12}, {14, 8}});
        } else if (name == "archive") {
            p.drawRoundedRect(QRectF(2, 3, 16, 4), 1, 1);
            p.drawPolyline(QPolygonF{{4, 7}, {4, 17}, {16, 17}, {16, 7}});
            p.drawLine(8, 10, 12, 10);
        } else if (name == "settings") {
            for (int y : {5, 10, 15}) {
                int x = y == 10 ? 13 : 7;
                p.drawLine(2, y, x - 2, y);
                p.drawEllipse(QPointF(x, y), 2, 2);
                p.drawLine(x + 2, y, 18, y);
            }
        } else if (name == "help") {
            p.drawEllipse(QPointF(10, 10), 8, 8);
            QPainterPath q;
            q.moveTo(7.7, 7.8);
            q.cubicTo(7.7, 4.6, 12.7, 4.6, 12.7, 7.6);
            q.cubicTo(12.7, 9.7, 10, 9.2, 10, 11.6);
            p.drawPath(q);
            p.drawPoint(10, 14);
        } else if (name == "account") {
            p.drawEllipse(QPointF(10, 6), 3.3, 3.3);
            p.drawArc(QRectF(3, 12, 14, 10), 0, 180 * 16);
        } else if (name == "book" || name == "bibliography") {
            p.drawRoundedRect(QRectF(4, 2.5, 12.5, 15), 1.7, 1.7);
            p.drawLine(8, 3, 8, 14);
            p.drawLine(5, 14, 16, 14);
        } else if (name == "sourceFile" || name == "pdfFile" || name == "asset") {
            p.setPen(QPen(color, 1.4, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
            p.drawPolygon(QPolygonF{{4, 2}, {11.5, 2}, {16, 6.5}, {16, 18}, {4, 18}});
            p.drawPolyline(QPolygonF{{11, 2}, {11, 7}, {16, 7}});
            if (name == "sourceFile") {
                p.drawLine(7, 10, 13, 10);
                p.drawLine(7, 13, 11, 13);
            } else if (name == "pdfFile") {
                p.drawPolyline(QPolygonF{{6.5, 14}, {9.5, 9}, {10.5, 13}, {13.5, 12}});
            } else {
                p.drawPolyline(QPolygonF{{5, 15}, {9, 11}, {12, 14}, {14, 12}, {16, 15}});
            }
        } else if (name == "error" || name == "warning") {
            p.setBrush(color);
            p.setPen(Qt::NoPen);
            p.drawEllipse(QPointF(10, 10), 8.6, 8.6);
            p.setPen(QPen(palette.base().color(), 2, Qt::SolidLine, Qt::RoundCap));
            p.drawLine(10, 5, 10, 10);
            p.drawPoint(10, 14);
        } else if (name == "sidebar" || name == "source" || name == "pdf" || name == "split") {
            if (name == "pdf")
                p.setBrush(color);
            if (name == "split") {
                p.drawRoundedRect(QRectF(1, 4, 7, 12), 1.2, 1.2);
                p.setBrush(color);
                p.drawRoundedRect(QRectF(12, 4, 7, 12), 1.2, 1.2);
            } else {
                p.drawRoundedRect(QRectF(2, 4, 16, 12), 2, 2);
                if (name == "sidebar")
                    p.drawLine(7, 4, 7, 16);
            }
        } else if (name == "discussions" || name == "comment") {
            p.drawPolyline(QPolygonF{{4, 3},
                                     {16, 3},
                                     {18, 5},
                                     {18, 12},
                                     {16, 14},
                                     {9, 14},
                                     {5, 17},
                                     {5, 14},
                                     {4, 14},
                                     {2, 12},
                                     {2, 5},
                                     {4, 3}});
            if (name == "comment") {
                p.drawLine(7, 8, 13, 8);
                p.drawLine(10, 5, 10, 11);
            } else {
                p.drawLine(6, 7, 14, 7);
                p.drawLine(6, 10, 11, 10);
            }
        } else if (name == "edit" || name == "suggest") {
            p.drawPolygon(QPolygonF{{3, 16}, {4, 12}, {14, 2}, {17, 5}, {7, 15}});
            p.drawLine(12, 4, 15, 7);
            if (name == "suggest")
                p.drawLine(11, 16, 17, 16);
        } else if (name == "filter") {
            p.drawLine(2, 5, 18, 5);
            p.drawLine(5, 10, 15, 10);
            p.drawLine(8, 15, 12, 15);
        } else if (name == "outline") {
            for (int y : {5, 10, 15}) {
                int x = y == 5 ? 3 : 6;
                p.drawPoint(x, y);
                p.drawLine(x + 4, y, 17, y);
            }
        } else if (name == "issues") {
            p.drawPolygon(QPolygonF{{10, 2}, {19, 17}, {1, 17}});
            p.drawLine(10, 8, 10, 11);
            p.drawPoint(10, 14);
        } else if (name == "folder" || name == "directory") {
            QPainterPath path;
            path.moveTo(2, 6);
            path.quadTo(2, 4, 4, 4);
            path.lineTo(8, 4);
            path.lineTo(10, 6);
            path.lineTo(16, 6);
            path.quadTo(18, 6, 18, 8);
            path.lineTo(18, 14.5);
            path.quadTo(18, 16.5, 16, 16.5);
            path.lineTo(4, 16.5);
            path.quadTo(2, 16.5, 2, 14.5);
            path.closeSubpath();
            if (name == "directory") {
                auto tint = color;
                tint.setAlpha(25);
                p.fillPath(path, tint);
            }
            p.drawPath(path);
        } else if (name == "users") {
            p.drawEllipse(QPointF(8, 7), 3, 3);
            p.drawArc(QRectF(2, 12, 12, 8), 0, 180 * 16);
            p.drawArc(QRectF(12, 4, 5, 6), -90 * 16, 180 * 16);
            p.drawLine(15, 12, 18, 15);
        } else if (name == "branch") {
            p.drawEllipse(QPointF(5, 4), 2, 2);
            p.drawEllipse(QPointF(15, 5), 2, 2);
            p.drawEllipse(QPointF(5, 16), 2, 2);
            p.drawLine(5, 6, 5, 14);
            p.drawPolyline(QPolygonF{{15, 7}, {15, 9}, {12, 12}, {5, 12}});
        } else if (name == "history") {
            p.drawArc(QRectF(3, 3, 14, 14), 42 * 16, -328 * 16);
            p.drawPolyline(QPolygonF{{2, 4}, {3, 8}, {7, 7}});
            p.drawPolyline(QPolygonF{{10, 6}, {10, 10}, {13, 12}});
        } else if (name == "links") {
            p.translate(10, 10);
            p.rotate(-45);
            p.drawRoundedRect(QRectF(-9, -3, 8, 6), 3, 3);
            p.drawRoundedRect(QRectF(1, -3, 8, 6), 3, 3);
            p.drawLine(-4, 0, 4, 0);
        } else if (name == "jump") {
            p.drawEllipse(QPointF(10, 10), 6, 6);
            p.drawEllipse(QPointF(10, 10), 1.2, 1.2);
            for (int i = 0; i < 4; i++) {
                p.drawLine(10, 1, 10, 5);
                p.translate(10, 10);
                p.rotate(90);
                p.translate(-10, -10);
            }
        } else if (name == "find") {
            p.drawEllipse(QPointF(8.5, 8.5), 5.6, 5.6);
            p.drawLine(13, 13, 17, 17);
        } else if (name == "more") {
            p.setBrush(color);
            p.setPen(Qt::NoPen);
            for (int x : {4, 10, 16})
                p.drawEllipse(QPointF(x, 10), 1.6, 1.6);
        } else if (name == "sort") {
            p.drawLine(4, 5, 16, 5);
            p.drawLine(4, 10, 12, 10);
            p.drawLine(4, 15, 8, 15);
        } else if (name == "star") {
            p.setBrush(color);
            p.drawPolygon(QPolygonF{{10, 2},
                                    {12.4, 7},
                                    {18, 7.8},
                                    {14, 11.7},
                                    {15, 17.5},
                                    {10, 14.8},
                                    {5, 17.5},
                                    {6, 11.7},
                                    {2, 7.8},
                                    {7.6, 7}});
        } else if (name == "refresh") {
            p.drawArc(QRectF(3, 3, 14, 14), 46 * 16, 270 * 16);
            p.drawPolyline(QPolygonF{{14.5, 1.8}, {15, 6}, {10.5, 5.8}});
        } else if (name == "minus" || name == "plus") {
            p.drawLine(5, 10, 15, 10);
            if (name == "plus")
                p.drawLine(10, 5, 10, 15);
        } else if (name == "fit") {
            p.drawLine(2, 4, 2, 16);
            p.drawLine(18, 4, 18, 16);
            p.drawLine(5, 10, 15, 10);
            p.drawPolyline(QPolygonF{{8, 7}, {5, 10}, {8, 13}});
            p.drawPolyline(QPolygonF{{12, 7}, {15, 10}, {12, 13}});
        } else if (name == "close") {
            p.drawLine(5, 5, 15, 15);
            p.drawLine(15, 5, 5, 15);
        } else if (name == "save") {
            p.drawLine(10, 2, 10, 12);
            p.drawLine(6, 8, 10, 12);
            p.drawLine(14, 8, 10, 12);
            p.drawPolyline(QPolygonF{{3, 12}, {3, 17}, {17, 17}, {17, 12}});
        } else if (name == "up" || name == "down") {
            if (name == "down") {
                p.translate(20, 20);
                p.rotate(180);
            }
            p.drawLine(5, 12, 10, 7);
            p.drawLine(10, 7, 15, 12);
        }
        p.restore();
    }
};
} // namespace
QIcon CosetUi::symbol(const QString &name) {
    return QIcon(new Symbol(name));
}
