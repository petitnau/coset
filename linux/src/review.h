#pragma once
#include "notebook.h"
#include <QJsonArray>
#include <QJsonObject>
#include <QMap>
#include <QSet>
#include <QTimer>
#include <QWidget>
#include <optional>
class Window;
class QMenu;
class QTabBar;
class QListWidget;
class QToolButton;
class QLineEdit;
class QComboBox;
class QAction;
class Editor;
class Discussion;

class ReviewPane final : public QWidget {
    Q_OBJECT
public:
    explicit ReviewPane(Window *);
    bool save();
    QJsonArray followUps() const;
    void compose();
    void addContext(QMenu *, QPoint);
    void reveal(const QString &key, bool focus = false, bool navigate = true);
    void refresh();
    void updateCards();

private:
    friend class Discussion;
    void read();
    void toggleMode();
    void step(int direction);
    QString tab() const;
    void resetFilter(bool clearQuery);
    QJsonObject order(int direction = 0) const;
    void chooseFilter();
    bool changed(const QJsonObject &row) const;
    void confirmReview(const QString &key, const QJsonObject &row);
    QJsonObject selection() const;
    QJsonObject range(const QString &key) const;
    void submit(const QString &key, const QJsonObject &row, QString action, bool checked = false);
    void checkReferences(const QString &key, const QJsonObject &row);
    quint64 referenceCheck = 0;
    void closeCard(const QString &key, bool discard = false);
    void updateDraft(const QString &key, const QString &text);
    void refreshList();
    bool unread(const QJsonObject &row) const;
    void markRead(const QString &key);
    void updateInbox(const QJsonArray &read = {});
    void clearCards();
    void reattach(const QString &key);
    void openDetached(const QString &key);
    Window *w;
    QTabBar *tabs;
    QListWidget *list;
    QToolButton *mode, *showView, *byAuthor;
    std::optional<QString> authorFilter, fileFilter;
    QHash<QString, QString> reviewing;
    QComboBox *filter;
    QLineEdit *query;
    QAction *add, *toggle;
    QMap<QString, Discussion *> cards;
    ReviewNotebook notebook;
    QJsonObject drafts, seen;
    QSet<QString> unreadKeys;
    QTimer saveTimer, refreshTimer;
    QString file, activeKey, branch;
    QStringList opened;
    bool dirty = false, refreshing = false;
};
