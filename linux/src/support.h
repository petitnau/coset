#pragma once
#include <QWidget>
class Window;
class QLabel;
class QPushButton;
class QToolButton;
namespace Support {
struct TeXTools {
    bool latex, bibtex;
};
TeXTools texTools();

class TeXNotice final : public QWidget {
    Q_OBJECT
public:
    explicit TeXNotice(Window *);
    bool showFor(TeXTools tools, const QString &font);

private:
    Window *w;
    QLabel *detail;
    QPushButton *setupButton;
};

#ifdef Q_OS_WIN
QPushButton *getGit(QWidget *parent);
#endif
QString missingECFont(const QString &reason);
void install(Window *);
QToolButton *projects(QWidget *);
} // namespace Support
