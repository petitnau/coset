#include "updates.h"
#include "settings.h"
#include <QApplication>
#include <QCryptographicHash>
#include <QDateTime>
#include <QDesktopServices>
#include <QDialogButtonBox>
#include <QDir>
#include <QFileInfo>
#include <QLabel>
#include <QMessageBox>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QPlainTextEdit>
#include <QPointer>
#include <QProgressBar>
#include <QPushButton>
#include <QSaveFile>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTimer>
#include <QVBoxLayout>
#include <memory>
#ifdef Q_OS_WIN
#include "download.h"
#include <QFutureWatcher>
#include <QtConcurrentRun>
#endif

namespace CosetUpdate {
bool hasFeed() {
#ifdef Q_OS_WIN
    // A private build cannot learn its update identity from a server.
#ifdef COSET_QA
    return false;
#else
    return publicKey().size() == 32;
#endif
#else
    return true;
#endif
}

bool automaticByDefault() {
#ifdef Q_OS_WIN
    return hasFeed() && !platform().version.contains('-');
#else
    return true;
#endif
}

namespace {
#ifdef Q_OS_WIN
constexpr auto downloadAction = "Download ZIP";
constexpr auto downloadDetail = "After verification, Coset will show the download in File Explorer.";
void showReleases(QWidget *parent) {
    auto dialog = new QMessageBox(QMessageBox::Information, "Check for Updates",
                                  QString("Coset for Windows %1").arg(QStringLiteral(COSET_VERSION)),
                                  QMessageBox::Close, parent);
    dialog->setObjectName("windowsUpdates");
    dialog->setAttribute(Qt::WA_DeleteOnClose);
    dialog->setInformativeText("Check the Coset releases page for Windows builds. "
                               "Coset won’t download or install updates automatically.");
    auto releases = dialog->addButton("View Releases on GitHub", QMessageBox::ActionRole);
    releases->setObjectName("openReleases");
    dialog->setDefaultButton(QMessageBox::Close);
    QObject::connect(releases, &QPushButton::clicked, dialog, [parent] {
        if (!QDesktopServices::openUrl(QUrl("https://github.com/petitnau/coset/releases")))
            QMessageBox::warning(parent, "Check for Updates", "Couldn’t open the web browser.");
    });
    dialog->open();
}
#else
constexpr auto downloadAction = "Download && Install";
constexpr auto downloadDetail = "Ubuntu will ask you to confirm installation.";
#endif

QPointer<Dialog> current;

void begin(QWidget *parent, bool quiet) {
#ifdef COSET_QA
    // The test build may only talk to its local relay.
    Q_UNUSED(quiet);
    Q_UNUSED(parent);
    return;
#else
    if (current) {
        if (!quiet)
            current->present();
        return;
    }
    Settings settings;
    auto now = QDateTime::currentSecsSinceEpoch();
    if (quiet && (!parent || !settings.value("updates/automatic", automaticByDefault()).toBool() ||
                  !due(settings.value("updates/lastCheck").toLongLong(), now)))
        return;
    settings.setValue("updates/lastCheck", now);
    current = new Dialog(parent, quiet, platform(), publicKey(),
                         QStandardPaths::writableLocation(QStandardPaths::DownloadLocation),
                         [](const QUrl &url) { return QDesktopServices::openUrl(url); });
    current->setAttribute(Qt::WA_DeleteOnClose);
    QObject::connect(current, &QDialog::finished, current, [] { current.clear(); });
#endif
}
} // namespace

void check(QWidget *parent) {
#ifdef Q_OS_WIN
    if (!hasFeed())
        return showReleases(parent);
#endif
    begin(parent, false);
}

void start() {
    // One timer for the entire application, including long writing sessions.
    if (!hasFeed() || qEnvironmentVariableIsSet("COSET_DISABLE_UPDATE_CHECKS"))
        return;
    auto tick = [] {
        if (!QApplication::activeModalWidget() && !QApplication::activePopupWidget())
            begin(QApplication::activeWindow(), true);
    };
    auto timer = new QTimer(qApp);
    QObject::connect(timer, &QTimer::timeout, qApp, tick);
    timer->start(30 * 60 * 1000);
    QTimer::singleShot(8000, qApp, tick);
}

// Only the metadata fits in memory. An installer goes into a new private
// folder and becomes visible under its final name only after verification.
class Transfer final : public QObject {
    Q_OBJECT
    QNetworkAccessManager *manager;
    QPointer<QNetworkReply> reply;
    Release expected;
    QByteArray metadata;
#ifdef Q_OS_WIN
    QByteArray prefix;
#endif
    QCryptographicHash hash{QCryptographicHash::Sha256};
    std::shared_ptr<QTemporaryDir> directory;
    std::unique_ptr<QSaveFile> file;
    int redirects = 0;
    qint64 received = 0;
    bool complete = false;

    void fail(const QString &reason, bool retry = true) {
        if (complete)
            return;
        stop();
        emit failed(reason, retry);
    }

    void request(const QUrl &url) {
        if (!allowed(url) || redirects > 5)
            return fail("GitHub redirected the request to an unexpected address.", false);
        QNetworkRequest req(url);
        req.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::ManualRedirectPolicy);
        req.setAttribute(QNetworkRequest::CookieLoadControlAttribute, QNetworkRequest::Manual);
        req.setAttribute(QNetworkRequest::CookieSaveControlAttribute, QNetworkRequest::Manual);
        req.setAttribute(QNetworkRequest::AuthenticationReuseAttribute, QNetworkRequest::Manual);
        req.setRawHeader("Accept-Encoding", "identity");
        req.setRawHeader("User-Agent", QByteArray("Coset-") + Desktop::platform + "-Updater");
        req.setTransferTimeout(20000);
        reply = manager->get(req);
        reply->setReadBufferSize(64 * 1024);
        connect(reply, &QNetworkReply::readyRead, this, &Transfer::read);
        connect(reply, &QNetworkReply::finished, this, &Transfer::finished);
    }

    void read() {
        if (complete || !reply)
            return;
        const auto limit = file ? expected.size : FeedLimit;
        if (reply->header(QNetworkRequest::ContentLengthHeader).toLongLong() > limit)
            return fail("The download is larger than expected.", false);
        while (reply->bytesAvailable()) {
            auto bytes = reply->read(64 * 1024);
            if (bytes.isEmpty())
                break;
            received += bytes.size();
            if (received > limit)
                return fail("The download is larger than expected.", false);
            if (reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt() != 200)
                continue;
            if (file) {
#ifdef Q_OS_WIN
                if (prefix.size() < 4)
                    prefix += bytes.left(4 - prefix.size());
#endif
                if (file->write(bytes) != bytes.size())
                    return fail("Coset couldn’t save the download. Check the free space in Downloads.");
                hash.addData(bytes);
                emit progress(int(100 * received / expected.size));
            } else {
                metadata.append(bytes);
            }
        }
    }

    void finished() {
        read();
        if (complete || !reply)
            return;
        auto r = reply.data();
        reply.clear();
        r->deleteLater();
        const auto status = r->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        if (status >= 300 && status < 400 && r->error() == QNetworkReply::NoError) {
            const auto next = r->attribute(QNetworkRequest::RedirectionTargetAttribute).toUrl();
            if (!next.isValid() || next.isEmpty())
                return fail("GitHub didn’t provide a download address.");
            ++redirects;
            received = 0;
            return request(r->url().resolved(next));
        }
        if (!file && status == 404)
            return fail(
                QString("There’s no published %1 update list yet. Check again after the first %1 release.")
                    .arg(Desktop::platform),
                false);
        if (r->error() != QNetworkReply::NoError || status != 200)
            return fail("Coset couldn’t reach the release on GitHub. Check your connection and try again.");
        if (!file) {
            complete = true;
            emit feedReady(metadata);
            return;
        }
        if (received != expected.size || hash.result() != expected.digest)
            return fail("The downloaded file doesn’t match the signed release. It was discarded.", false);
#ifdef Q_OS_WIN
        if (expected.isSetup() ? !prefix.startsWith("MZ") : prefix != QByteArrayLiteral("PK\003\004"))
            return fail("The download isn’t the expected Windows package. It was discarded.", false);
#endif
        if (!file->commit())
            return fail("Coset couldn’t finish saving the download in Downloads.");
#ifdef Q_OS_WIN
        auto check = new QFutureWatcher<bool>(this);
        connect(check, &QFutureWatcher<bool>::finished, this, [this, check] {
            if (complete)
                return;
            if (!check->result())
                return fail("Windows couldn’t verify the saved download. It was discarded.", false);
            publish();
        });
        // Keep the private download folder alive until Windows finishes
        // even if the user dismisses the dialog in the meantime.
        check->setFuture(QtConcurrent::run([keep = directory, name = file->fileName(), data = expected] {
            return checkWindowsDownload(name, data);
        }));
#else
        publish();
#endif
    }

    void publish() {
        directory->setAutoRemove(false);
        complete = true;
        emit saved(file->fileName());
    }

public:
    Transfer(QObject *parent, QNetworkAccessManager *network) : QObject(parent), manager(network) {}
    ~Transfer() override { stop(); }
    void stop() {
        complete = true;
        if (reply) {
            disconnect(reply, nullptr, this, nullptr);
            reply->abort();
            reply->deleteLater();
            reply.clear();
        }
        file.reset();
        directory.reset();
    }
    void run(const Release &release, const QString &downloads) {
        expected = release;
        if (expected.status == Release::Newer) {
            if (downloads.isEmpty() || !QDir().mkpath(downloads))
                return fail("Coset couldn’t open the Downloads folder.");
            directory = std::make_shared<QTemporaryDir>(
                QDir(downloads).filePath("Coset-" + expected.version + "-XXXXXX"));
            if (!directory->isValid())
                return fail("Coset couldn’t create a folder in Downloads.");
            file = std::make_unique<QSaveFile>(directory->filePath(expected.fileName));
            file->setDirectWriteFallback(false);
            if (!file->open(QIODevice::WriteOnly) ||
                !file->setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner))
                return fail("Coset couldn’t write to Downloads.");
        }
        QTimer::singleShot(file ? 10 * 60 * 1000 : 45000, this, [this] {
            fail("The download took too long. Check your connection and try again.");
        });
        request(file ? expected.url() : feed());
    }

signals:
    void progress(int percent);
    void failed(const QString &reason, bool retry);
    void feedReady(const QByteArray &envelope);
    void saved(const QString &path);
};

Dialog::Dialog(QWidget *parent, bool quiet, Platform platform, QByteArray key, QString downloads, Open open,
               QNetworkAccessManager *network)
    : QDialog(parent), quiet(quiet), local(std::move(platform)), key(std::move(key)),
      downloads(std::move(downloads)), open(std::move(open)),
      network(network ? network : new QNetworkAccessManager(this)) {
    setObjectName("cosetUpdates");
    setWindowTitle("Software Update");
    setMinimumWidth(448);
    auto layout = new QVBoxLayout(this);
    layout->setContentsMargins(22, 20, 22, 16);
    layout->setSpacing(10);
    headline = new QLabel;
    headline->setObjectName("updateTitle");
    headline->setTextFormat(Qt::PlainText);
    auto titleFont = font();
    titleFont.setBold(true);
    titleFont.setPointSizeF(titleFont.pointSizeF() + 2);
    headline->setFont(titleFont);
    layout->addWidget(headline);
    detail = new QLabel;
    detail->setObjectName("updateDetail");
    detail->setTextFormat(Qt::PlainText);
    detail->setWordWrap(true);
    detail->setTextInteractionFlags(Qt::TextSelectableByMouse);
    layout->addWidget(detail);
    notes = new QPlainTextEdit;
    notes->setObjectName("releaseNotes");
    notes->setAccessibleName("Release notes");
    notes->setReadOnly(true);
    notes->setTabChangesFocus(true);
    notes->setFrameShape(QFrame::NoFrame);
    notes->viewport()->setAutoFillBackground(false);
    notes->document()->setDocumentMargin(0);
    notes->hide();
    layout->addWidget(notes);
    progress = new QProgressBar;
    progress->setAccessibleName("Download progress");
    layout->addWidget(progress);
    auto buttons = new QDialogButtonBox;
    dismiss = buttons->addButton("Cancel", QDialogButtonBox::RejectRole);
    dismiss->setDefault(true);
    action = buttons->addButton(downloadAction, QDialogButtonBox::AcceptRole);
    action->setObjectName("updateAction");
    action->setAutoDefault(false);
    action->hide();
    connect(dismiss, &QPushButton::clicked, this, &QDialog::reject);
    connect(this, &QDialog::finished, this, [this] {
        if (pending)
            pending->stop();
    });
    layout->addSpacing(4);
    layout->addWidget(buttons);
    fetch();
}

void Dialog::present() {
    quiet = false;
    showNormal();
    raise();
    activateWindow();
}

void Dialog::fetch() {
    if (pending) {
        pending->stop();
        pending->deleteLater();
    }
    action->hide();
    action->disconnect(this);
    notes->hide();
    dismiss->setText("Cancel");
    auto installing = release.status == Release::Newer;
    headline->setText(installing ? "Downloading Coset " + release.version : "Checking for updates…");
    detail->setText(installing ? downloadDetail : "Coset " + local.version);
    progress->setRange(0, installing ? 100 : 0);
    progress->setValue(0);
    progress->show();
    if (!quiet) {
        adjustSize();
        show();
    }
    pending = new Transfer(this, network);
    connect(pending, &Transfer::progress, progress, &QProgressBar::setValue);
    connect(pending, &Transfer::failed, this, &Dialog::failed);
    connect(pending, &Transfer::feedReady, this, &Dialog::offered);
    connect(pending, &Transfer::saved, this, &Dialog::install);
    pending->run(release, downloads);
}

void Dialog::showResult(const QString &title, const QString &message) {
    headline->setText(title);
    detail->setText(message);
    dismiss->setText("Close");
    progress->hide();
    adjustSize();
    if (quiet)
        setAttribute(Qt::WA_ShowWithoutActivating);
    show();
}

void Dialog::failed(const QString &reason, bool retry) {
    if (quiet)
        return reject();
    if (retry) {
        action->setText("Try Again");
        connect(action, &QPushButton::clicked, this, &Dialog::fetch);
        action->show();
    }
    showResult(release.status == Release::Newer ? "Download failed" : "Couldn’t check for updates", reason);
}

void Dialog::offered(const QByteArray &envelope) {
    release = read(envelope, local, key);
    if (quiet && release.status != Release::Newer)
        return reject();
    switch (release.status) {
    case Release::Invalid:
        return failed("Coset couldn’t verify the signed update list. No files were downloaded.", false);
    case Release::Current:
        return showResult("You’re up to date", "Coset " + local.version + " is installed.");
    case Release::Unavailable:
#ifdef Q_OS_WIN
        return showResult("No compatible download",
                          "Coset " + release.version + " isn’t available for this Windows processor.");
#else
        return showResult("No compatible installer",
                          "Coset " + release.version +
                              " isn’t available for this Ubuntu version and processor.");
#endif
    case Release::Newer:
        break;
    }
    notes->setPlainText(release.notes);
    const auto metrics = notes->fontMetrics();
    const int height = metrics
                           .boundingRect(QRect(0, 0, minimumWidth() - 70, 100000),
                                         Qt::TextWordWrap | Qt::TextWrapAnywhere, release.notes)
                           .height();
    notes->setMaximumHeight(qBound(3 * metrics.lineSpacing(), height + 10, 14 * metrics.lineSpacing()));
    notes->show();
    action->setText(release.isSetup() ? "Download Installer" : downloadAction);
    connect(action, &QPushButton::clicked, this, &Dialog::fetch);
    action->show();
#ifdef Q_OS_WIN
    const auto target = "Windows " + local.architecture;
#else
    const auto target = "Ubuntu " + local.systemVersion;
#endif
    showResult("Coset " + release.version + " is available",
               QString("Installed %1  ·  %2  ·  %3")
                   .arg(local.version, target,
                        QLocale().formattedDataSize(release.size, 1, QLocale::DataSizeSIFormat)));
    dismiss->setText("Later");
    dismiss->setFocus();
    quiet = false;
}

void Dialog::install(const QString &path) {
#ifdef Q_OS_WIN
    // Reveal the containing folder. Opening an installer is a user action.
    const auto folder = QFileInfo(path).absolutePath();
    auto reveal = [this, folder] {
        const QFileInfo dir(folder);
        return dir.isDir() && !dir.isSymLink() && !dir.isJunction() && open(QUrl::fromLocalFile(folder));
    };
    const bool shown = reveal();
    action->setText("Show in File Explorer");
    connect(action, &QPushButton::clicked, this, reveal);
    action->show();
    if (release.isSetup())
        showResult("Installer verified",
                   shown ? "Quit Coset, then open " + release.fileName + " to update this installation."
                         : "Quit Coset, then open the installer in " + QDir::toNativeSeparators(folder));
    else
        showResult("ZIP verified",
                   shown ? "Quit Coset, extract the ZIP into a new folder, then open Coset from that folder."
                         : "Extract the ZIP into a new folder. It was saved in " +
                               QDir::toNativeSeparators(folder));
#else
    const bool opened = open(QUrl::fromLocalFile(path));
    action->setText("Show in Files");
    connect(action, &QPushButton::clicked, this,
            [this, path] { open(QUrl::fromLocalFile(QFileInfo(path).absolutePath())); });
    action->show();
    showResult("Installer verified",
               opened ? "Finish installing in Ubuntu, then quit and reopen Coset."
                      : "Open the saved .deb in Ubuntu App Center, then quit and reopen Coset.");
#endif
}
} // namespace CosetUpdate

#include "updates.moc"
