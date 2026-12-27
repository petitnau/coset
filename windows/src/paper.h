#pragma once
#include <QBuffer>
#include <QPdfDocument>
#include <QPdfView>
#include <QWidget>

class QLabel;
class QToolButton;

class Paper final : public QWidget {
    Q_OBJECT
public:
    Paper();
    ~Paper() override;
    void display(const QString &path, const QByteArray &bytes, const QString &error);
    QString path() const { return current; }

signals:
    void reload();

private:
    // Keep an immutable copy. The viewer must never lock a paper's PDF on Windows.
    QPdfView *view;
    QPdfDocument *pdf;
    QBuffer *data;
    QLabel *title, *message, *position;
    QToolButton *previous, *next, *refresh;
    QString current;
    int resumePage = 0;
    QPdfView::ZoomMode zoomMode = QPdfView::ZoomMode::FitToWidth;
    qreal zoomFactor = 1;
    void updatePages();
};
