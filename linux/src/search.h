#pragma once
#include <QJsonObject>
#include <QTimer>
class Window;
class QLineEdit;
class QTreeWidget;
class QCheckBox;
class QLabel;
class QComboBox;
class QPushButton;
class QToolButton;

class Search final : public QObject {
    Q_OBJECT
public:
    explicit Search(Window *);
    void open(bool replace = false, bool current = false, QString key = {});
    void renameLabel();
    void refresh();
    void apply();
    void visit(QJsonObject match);
    void advance(bool backwards);
    QJsonObject result() const { return data; }
signals:
    void found();
    void applied(int count);

private:
    Window *w;
    QTimer delay;
    QComboBox *scope;
    QToolButton *replaceToggle, *more;
    QLineEdit *query, *replacement;
    QCheckBox *exact;
    QTreeWidget *matches;
    QLabel *summary;
    QPushButton *applyButton, *select;
    QJsonObject snapshot, data;
    int serial = 0;
    bool running = false, labelMode = false;
    void schedule();
    void invalidate();
    void render();
    void controls();
    QJsonArray sources() const;
    QJsonArray chosen() const;
    void toggleAll();
    bool replacing() const;
};
