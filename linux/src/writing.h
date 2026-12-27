#pragma once
#include <QJsonArray>
#include <QJsonObject>
#include <QTimer>
class Window;
class QKeyEvent;
class QTreeWidget;
class QLineEdit;
class QMenu;
class QComboBox;
class QListWidget;
class QToolButton;

class Writing final : public QObject {
    Q_OBJECT
public:
    explicit Writing(Window *);
    ~Writing() override;
    bool replace(int start, const QString &oldText, const QString &newText, qint64 group);
    bool ready() const { return indexed > 0; }
    void complete(bool manual);
    void showReferences();
    void inspectKey(const QString &key);
    void showIssues();
    QJsonObject issueRequest() const;
    void definition();
    void addNavigation(QMenu *, int at);
    QJsonObject target();
    bool jumpPair();
    bool key(QKeyEvent *);
    void clear();
    void dismiss();
    bool suggestionsVisible() const;
    void setInserting(bool value);
    bool apply(const QJsonObject &plan);
    void reset();
    void configure();
    QJsonObject command(const QString &op, QJsonObject options = {}, bool text = true);
    QJsonArray rows() const { return choices; }
    int issueCount() const { return issues; }
    bool wantsCompletion() const;
    QString indentation() const;
    bool lists = true, automatic = true, mirror = true;
    int indent = 4;
    bool spaces = true;
    bool pairHighlight = true;
signals:
    void indexedPaper();
    void completed(const QJsonObject &item);
    void replaced(int start, int removed, int added);

protected:
    bool eventFilter(QObject *, QEvent *) override;

private:
    void index();
    void rebuildReport();
    void showOptions(const QJsonArray &items);
    void accept();
    void match(int pos);
    int position() const;
    void schedule(bool direct = false, bool content = true);
    void goTo(const QJsonObject &query);
    QJsonObject pendingJump;
    void visit(const QJsonObject &at);
    QJsonObject input(const QString &op) const;
    Window *w;
    QString session, sent;
    bool textKnown = false, inserting = true, busy = false, applying = false, editing = false, dirty = false,
         awaiting = false, manualRequested = false;
    int version = 0, indexed = 0, issues = 0, optionAt = -1, optionVersion = 0, mouse = -1, reportVersion = 0;
    QTimer rebuild, popupTimer, pairTimer;
    QListWidget *popup;
    QTreeWidget *references;
    QLineEdit *query;
    QComboBox *scope;
    QToolButton *refs;
    QJsonArray choices;
};
