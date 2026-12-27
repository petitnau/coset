#pragma once
#include "updatefeed.h"
#include <QDialog>
#include <functional>
class QLabel;
class QNetworkAccessManager;
class QPlainTextEdit;
class QProgressBar;
class QPushButton;
class QWidget;

namespace CosetUpdate {
bool hasFeed();
bool automaticByDefault();
void start();
void check(QWidget *parent);

class Dialog final : public QDialog {
    Q_OBJECT
public:
    using Open = std::function<bool(const QUrl &)>;
    Dialog(QWidget *parent, bool quiet, Platform platform, QByteArray key, QString downloads, Open open,
           QNetworkAccessManager *network = nullptr);
    void present();

private:
    void fetch();
    void showResult(const QString &title, const QString &detail);
    void failed(const QString &reason, bool retry);
    void offered(const QByteArray &envelope);
    void install(const QString &path);

    bool quiet;
    Platform local;
    QByteArray key;
    QString downloads;
    Open open;
    QNetworkAccessManager *network;
    class Transfer *pending = nullptr;
    Release release;
    QLabel *headline;
    QLabel *detail;
    QPlainTextEdit *notes;
    QProgressBar *progress;
    QPushButton *action;
    QPushButton *dismiss;
};
} // namespace CosetUpdate
