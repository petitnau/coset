#pragma once
#include "typesetter.h"
#include <QAbstractScrollArea>
#include <QCache>
#include <QImage>
#include <QSet>

class Preview final : public QAbstractScrollArea {
    Q_OBJECT
public:
    explicit Preview(QWidget *parent = nullptr);
    ~Preview() override;
    bool publish(const PublicationPtr &pdf);
    void showPages(const PublicationPtr &pdf, int first, int last);
    void discardPages();
    QPair<int, int> visiblePages() const;
    void clear();
    double pageY(int page, double y) const;
    double factor() const { return scale; }
    PagePosition spot(double height = .5) const;
    QRectF pageRect(int page) const;
    void align(int page, double y, double fraction);
    void setPercent(int n);
    QString word(int page, QPointF point) const;
    QString selection() const;
    void copy();
    void selectAll();
    bool find(const QString &query, int direction);
    void clearSelection();
    void goBack();
    bool hasBack() const;
    PublicationPtr publication() const;
    void zoomBy(double factor);
    void fitWidth();
    bool fitted() const { return customScale == 0; }
    int percent() const;
    void placeholder(QString message) {
        emptyText = std::move(message);
        viewport()->update();
    }
    // Keep progress separate so cancelling an attempt never erases a diagnostic.
    void buildActivity(QString message) {
        activityText = std::move(message);
        if (pages.isEmpty())
            viewport()->update();
    }
    QString blankMessage() const {
        return pages.isEmpty() ? (activityText.isEmpty() ? emptyText : activityText) : QString();
    }
    int pageCount() const { return pages.size(); }
    int pageNumber() const;
    void goTo(int page);
    bool jump(const PagePosition &where, double height);
    bool drawn() const;

signals:
    void locate(int page, QPointF point, double height);
    void linkActivated();
    void viewChanged();
    void rendered(int page);
    void renderedPreview(int page);

protected:
    void paintEvent(QPaintEvent *) override;
    void resizeEvent(QResizeEvent *) override;
    void mousePressEvent(QMouseEvent *) override;
    void wheelEvent(QWheelEvent *) override;
    void mouseMoveEvent(QMouseEvent *) override;
    void mouseReleaseEvent(QMouseEvent *) override;
    void mouseDoubleClickEvent(QMouseEvent *) override;
    void contextMenuEvent(QContextMenuEvent *) override;
    void keyPressEvent(QKeyEvent *) override;
    void scrollContentsBy(int, int) override;

private:
    struct Renderer;
    struct Tile {
        quint64 version;
        QImage pixels;
    };
    struct Anchor {
        int page;
        double left, top;
    };
    PagePosition position(QPointF p, bool clamp = false) const;
    Anchor saveAnchor() const;
    PagePosition pressed;
    QPointF pressedAt;
    bool dragging = false;
    QList<Anchor> back;
    void layoutPages(Anchor anchor);
    void settleZoom(Anchor anchor);
    void request(int page, QSize size);
    std::unique_ptr<Renderer> backend;
    QList<QRectF> pages;
    QCache<int, Tile> cache{96 * 1024};
    QHash<int, QSize> queued;
    QHash<int, QImage> overlays;
    quint64 rendering = 0;
    double scale = 1, customScale = 0;
    quint64 generation = 0, flashID = 0;
    QRectF flash;
    QString emptyText, activityText;
};
