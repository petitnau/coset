#pragma once
#include <QJsonArray>
#include <QJsonObject>
#include <QWidget>
class QLabel;
class QImage;

namespace VersionPictures {
QByteArray verified(const QString &encoded, const QString &digest);
QImage thumbnail(const QByteArray &bytes);
} // namespace VersionPictures

class QTabBar;
class QListWidget;
class QStackedWidget;
class QPushButton;
class QPlainTextEdit;

// A single view for an individual edit, a restore, and a private outside save.
// Project writes always go through the service using the original version guard.
class Changes final : public QWidget {
    Q_OBJECT
public:
    explicit Changes(QWidget *parent = nullptr);
    void clear(QString message = {});
    void compare(QString before, QString after, QJsonObject file, bool selectable,
                 QString oldLabel = "Previous", QString newLabel = "Version");
    void assets(const QByteArray &before, const QByteArray &after, const QString &oldName,
                const QString &newName, QString oldLabel, QString newLabel);
    bool ready() const { return loaded; }
    bool selectable() const { return allowSelection; }
    bool planning() const { return choosing; }
    QJsonArray edits() const { return proposal.value("packet").toArray(); }
    QJsonObject patch() const { return proposal; }
    QJsonObject selected() const;
    QJsonObject result() const { return diff; }
    void setOutsideReview(bool selecting);
    void selectAll(bool checked);
    QString initial() const { return oldText; }
    QString replacement() const { return newText; }
signals:
    void updated();
    void failed(QString error);
    void activate(QJsonObject change);

private:
    QTabBar *tabs;
    QLabel *totals, *hint;
    QListWidget *list;
    QPlainTextEdit *full;
    QPushButton *all;
    QStackedWidget *view;
    QWidget *figures;
    QString oldText, newText;
    QJsonObject diff, proposal;
    bool allowSelection = false, loaded = false, choosing = false;
    bool outside = false, overview = false;
    int number = 0, selection = 0;
    void choose();
    void render();
};
