#pragma once
#include <QJsonArray>
#include <QSet>
#include <QStringList>
#include <QTimer>
class Editor;
class Window;
class QMenu;
class QAction;
class QWidget;

class Preferences final : public QObject {
    Q_OBJECT
public:
    explicit Preferences(Window *);
    static void open(QWidget *parent);
    static void set(QString key, QVariant value);
    static bool enabled(const QString &key);
    static QString selectDictionary(const QStringList &installed, QString preferred, QString system);
    static void reload();
    void apply();
    void format(const QString &command);
    void replace(int start, int end, const QString &with);
    void suggestions(QPoint point);
    int count() const { return words; }
    QJsonArray spelling() const { return flags; }

private:
    Window *w;
    Editor *editor;
    int words = 0, version = 0;
    QJsonArray flags;
    QSet<QString> skipped;
    QString language, reported;
    bool check = false, checking = false, needsScan = false;
    QAction *spell;
    QTimer scan;
    void schedule(bool edit);
    void inspect();
};
