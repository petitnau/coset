#pragma once
#include <QBoxLayout>
#include <QLabel>
#include <QStyle>
#include <QStyleOptionViewItem>
#include <QToolButton>
#include <QTreeWidget>

class QActionGroup;
class QLineEdit;
class QPlainTextEdit;

namespace CosetUi {
void installStyle();
// The usable screen in logical pixels, allowing for the native window frame.
QSize fittedSize(const QWidget *window, QSize preferred);
// These roles describe the window structure, independently of the desktop palette.
enum class Surface { Header, Rail, PaneHeader, Segments, Footer, Notice };
QWidget *surface(Surface kind);
QFrame *settingsGroup();
QColor blend(QColor background, QColor ink, qreal weight);
QColor divider(const QPalette &);
QColor secondary(const QPalette &);
QColor accent(const QPalette &);
QFont sourceFont();
void textPanel(QWidget *panel);
QColor authorColor(const QString &);
void paintSelection(QPainter *, const QRect &, const QStyleOptionViewItem &);
QIcon themed(const QString &, QStyle::StandardPixmap);
QToolButton *tool(const QIcon &, const QString &label);
QIcon symbol(const QString &name);
QWidget *bar(QVBoxLayout *, QHBoxLayout *&);
QVBoxLayout *stack(QWidget *);
QLabel *label(const QString &, bool strong = false);
QLabel *pathLabel(bool file = false);
QIcon fileSymbol(const QString &path);
QHBoxLayout *paneHeader(QVBoxLayout *layout);
QWidget *layoutSelector(QActionGroup *actions, const QString &title);

class SourceFind final : public QWidget {
    Q_OBJECT
public:
    SourceFind(QPlainTextEdit *source, const QString &title);
    void open();
    void search(bool backwards, bool incremental = false);

signals:
    void noMatches();

private:
    QPlainTextEdit *editor;
    QLineEdit *query;
};

QTreeWidget *tree(const QString &);
void newWindow(const QString &folder);
} // namespace CosetUi
