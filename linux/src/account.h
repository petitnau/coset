#pragma once
#include "library.h"
#include <QDialog>
#include <functional>
class QVBoxLayout;
class QDialogButtonBox;

class AccountSheet final : public QDialog {
    Q_OBJECT
public:
    AccountSheet(Library *, QWidget *);
    void reject() override;

private:
    Library *library;
    QWidget *panel;
    QVBoxLayout *body;
    QLabel *issue;
    QDialogButtonBox *buttons;
    int version = 0;
    bool busy = false;
    void page(QString heading, QString next, std::function<void()> action = {}, bool back = true);
    void detail(QString text);
    QLineEdit *field(QString name, QString id, bool secret = false);
    QPushButton *button(QString name, QString id, std::function<void()> action);
    void problem(QString message);
    void send(QString op, QJsonObject fields, Library::Reply reply);
    void dashboard();
    void checkPapers();
    void activate();
    void password(const QString &action);
    void keepCode(QJsonObject plan);
    void signOut(QString target = {}, QString name = {});
    void create(bool protect);
    void challenge(QString op, QString path = {}, QString hash = {}, QJsonObject target = {});
    void confirm(QJsonObject plan, QString op, QString path, QString code);
    void devices(const QJsonObject &result);
    void finish(QJsonObject identity, bool verify);
};
