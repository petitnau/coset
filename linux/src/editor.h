#pragma once
#include "reviewmarkup.h"
#include <QElapsedTimer>
#include <QJsonArray>
#include <QJsonObject>
#include <QMap>
#include <QPlainTextEdit>
#include <QPointer>

class Editor final : public QPlainTextEdit {
    Q_OBJECT
public:
    explicit Editor(QWidget *parent = nullptr);
    ReviewMarkup markup{this};
    struct Decoration {
        int start, end;
        QColor color;
        QString id;
        bool caret = false, spelling = false;
    };
    struct Card {
        int offset;
        int height;
        QPointer<QWidget> box;
    };
    int visiblePoint(int raw) const;
    void decorate(const QString &layer, QList<Decoration> items);
    void setCards(QList<Card> cards);
    void display(const QString &source, bool reset);
    int rawPoint(int visible) const;
    void selectRaw(int anchor, int position);
    void jump(int line, double height);
    void jumpToRaw(int offset, double height);
    double sourceY() const;
    double lineY(int line, double fraction) const;
    int lineAtHeight(double height, double *fraction) const;
    void follow(double y);
    void keepRaw(int offset, double height);
    double fractionOf(int raw) const;
    double cursorHeight() const;
    QString source() const { return original; }
    void newGroup();
    bool defaultNumbers = true, defaultWrap = true;
    void applyAppearance();
    void displayNumbers(bool enabled, bool relative);
    void displayAuthors(bool show, QJsonArray rows = {}, QJsonArray authors = {});
    QJsonArray contributors(int line) const;
    bool autoIndent = true, showNumbers = true, relativeNumbers = false;

signals:
    void replace(int rawOffset, const QString &before, const QString &after, qint64 group);
    void inspectLine(int line, QPoint screen);
    void discussionClicked(const QString &id);
    void markerClicked(const QStringList &ids);
    void navigate(int line, int column, double height);
    void undoStep(bool redo);

protected:
    void paintEvent(QPaintEvent *) override;
    void resizeEvent(QResizeEvent *) override;
    bool eventFilter(QObject *, QEvent *) override;
    void keyPressEvent(QKeyEvent *) override;
    void mousePressEvent(QMouseEvent *) override;
    void changeEvent(QEvent *) override;

private:
    QMap<QString, QList<Decoration>> decorations;
    QList<Card> inlineCards;
    bool placing = false;
    void placeCards();
    void paintNumbers();
    void updateMargin();
    void highlight();
    void edited();
    QWidget *numbers;
    bool showCredits = false;
    int creditWidth = 0;
    QJsonArray credits;
    QHash<int, QJsonObject> authors;
    int hitAuthor(QPoint pos) const;
    QString original, visible;
    qint64 group = 0;
    int startHint = -1, removedHint = 0, addedHint = 0;
    QElapsedTimer clock;
    bool displaying = false;
};
