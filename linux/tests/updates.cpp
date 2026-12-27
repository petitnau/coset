// Real signature verification, UI, download and disk writes. No release
// signing identity, external connection or desktop installer is used.
#include "updates.h"
#include <QCryptographicHash>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLabel>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QPlainTextEdit>
#include <QPushButton>
#include <QQueue>
#include <QSignalSpy>
#include <QTemporaryDir>
#include <QTest>
#include <QTimer>
#include <cstring>
#include <memory>
#include <openssl/evp.h>

using namespace CosetUpdate;
namespace {
#ifdef Q_OS_WIN
const Platform local{"1.0.0-rc1", "windows", "10", "x64"};
constexpr auto domain = "Coset Windows updates v1\n";
constexpr auto packageField = "system";
const auto packageTarget = local.system;
// A stored ZIP with a single inert 180,000-byte text file.
const QByteArray installer =
    QByteArray::fromHex(
        "504b03041400000000000000215a4292e05e20bf020020bf02000b00000052656164206d652e747874") +
    QByteArray(180000, 'C') +
    QByteArray::fromHex("504b010214031400000000000000215a4292e05e20bf020020bf02000b00000000000000000000008001"
                        "0000000052656164206d652e747874504b050600000000010001003900000049bf02000000");
#else
const Platform local{"1.0.0-rc1", "ubuntu", "26.04", "amd64"};
constexpr auto domain = "Coset Linux updates v1\n";
constexpr auto packageField = "ubuntu";
const auto packageTarget = local.systemVersion;
const QByteArray installer("!<arch>\n" + QByteArray(180000, 'C'));
#endif
QByteArray sha(const QByteArray &v) {
    return QCryptographicHash::hash(v, QCryptographicHash::Sha256);
}
QJsonObject package(QString target = packageTarget, QString arch = local.architecture) {
    return {{packageField, target},
#ifdef Q_OS_WIN
            {"format", "zip"},
#endif
            {"architecture", arch},
            {"bytes", installer.size()},
            {"sha256", QString::fromLatin1(sha(installer).toHex())}};
}
QJsonObject release(QString version = "1.0.0") {
#ifdef Q_OS_WIN
    QJsonArray packages{package("windows", "arm64"), package()};
#else
    QJsonArray packages{package("24.04"), package("26.04", "arm64"), package()};
#endif
    return {{"version", version},
            {"notes", "Better references.\n\nConsistent PDF zoom."},
            {"packages", packages}};
}
QByteArray json(const QJsonObject &obj) {
    return QJsonDocument(obj).toJson(QJsonDocument::Compact);
}

struct Response {
    int code;
    QByteArray data;
    QUrl redirect = {};
    bool hold = false;
};
class Reply : public QNetworkReply {
    Response response;
    qsizetype offset = 0;
    bool stopped = false;

public:
    Reply(const QNetworkRequest &request, Response r, QObject *parent)
        : QNetworkReply(parent), response(std::move(r)) {
        setUrl(request.url());
        setRequest(request);
        setOperation(QNetworkAccessManager::GetOperation);
        setAttribute(QNetworkRequest::HttpStatusCodeAttribute, response.code);
        if (!response.redirect.isEmpty())
            setAttribute(QNetworkRequest::RedirectionTargetAttribute, response.redirect);
        open(QIODevice::ReadOnly | QIODevice::Unbuffered);
        QTimer::singleShot(0, this, [this] {
            if (stopped)
                return;
            emit readyRead();
            if (response.hold || stopped)
                return;
            setFinished(true);
            emit finished();
        });
    }
    void abort() override {
        stopped = true;
        setFinished(true);
    }
    qint64 bytesAvailable() const override {
        return response.data.size() - offset + QNetworkReply::bytesAvailable();
    }

protected:
    qint64 readData(char *data, qint64 max) override {
        auto n = qMin<qint64>(response.data.size() - offset, max);
        if (!n)
            return -1;
        std::memcpy(data, response.data.constData() + offset, n);
        offset += n;
        return n;
    }
};
class Network : public QNetworkAccessManager {
public:
    QQueue<Response> queue;
    QList<QUrl> urls;
    bool safe = true;
    QNetworkReply *createRequest(Operation op, const QNetworkRequest &req, QIODevice *body) override {
        urls.append(req.url());
        safe &= op == GetOperation && !body && allowed(req.url()) &&
                req.attribute(QNetworkRequest::RedirectPolicyAttribute) ==
                    QNetworkRequest::ManualRedirectPolicy &&
                req.attribute(QNetworkRequest::CookieLoadControlAttribute) == QNetworkRequest::Manual &&
                req.attribute(QNetworkRequest::CookieSaveControlAttribute) == QNetworkRequest::Manual &&
                !req.hasRawHeader("Authorization") && !req.hasRawHeader("Cookie");
        return new Reply(req, queue.isEmpty() ? Response{500, {}} : queue.dequeue(), this);
    }
};
} // namespace

class UpdateCheck : public QObject {
    Q_OBJECT
    std::unique_ptr<EVP_PKEY, decltype(&EVP_PKEY_free)> pair{nullptr, EVP_PKEY_free};
    QByteArray key;
    QByteArray sign(QJsonObject body, QByteArray tag = domain) {
        auto data = tag + json(body);
        std::unique_ptr<EVP_MD_CTX, decltype(&EVP_MD_CTX_free)> md(EVP_MD_CTX_new(), EVP_MD_CTX_free);
        unsigned char signature[64];
        size_t size = 64;
        if (!md || EVP_DigestSignInit(md.get(), nullptr, nullptr, nullptr, pair.get()) != 1 ||
            EVP_DigestSign(md.get(), signature, &size,
                           reinterpret_cast<const unsigned char *>(data.constData()), data.size()) != 1)
            qFatal("Could not sign an isolated test fixture");
        return json(
            {{"payload", QString::fromLatin1(data.toBase64())},
             {"edSignature",
              QString::fromLatin1(QByteArray(reinterpret_cast<const char *>(signature), size).toBase64())}});
    }
private slots:
    void initTestCase() {
        pair.reset(EVP_PKEY_Q_keygen(nullptr, nullptr, "ED25519"));
        QVERIFY(pair);
        key.resize(32);
        size_t size = key.size();
        QCOMPARE(
            EVP_PKEY_get_raw_public_key(pair.get(), reinterpret_cast<unsigned char *>(key.data()), &size), 1);
        QCOMPARE(publicKey().size(), 32);
#ifdef Q_OS_WIN
        QCOMPARE(platform().system, "windows");
        QVERIFY(platform().architecture == "x64" || platform().architecture == "arm64");
#endif
        QVERIFY(publicKey() != key);
        QVERIFY(!platform().version.isEmpty());
        if (const auto path = qEnvironmentVariable("COSET_SIGNER_FIXTURE"); !path.isEmpty()) {
            auto fixture = [path](const QString &name) {
                QFile f(QDir(path).filePath("fixture." + name));
                if (!f.open(QIODevice::ReadOnly))
                    qFatal("Missing cross-platform signing fixture");
                return f.readAll();
            };
            auto testKey = QByteArray::fromBase64(fixture("pub"));
            QVERIFY(testKey != publicKey());
#ifdef Q_OS_WIN
            const auto metadata = fixture("windows.json");
            const auto archive = fixture("zip");
            QCOMPARE(CosetUpdate::read(fixture("json"), local, testKey).status, Release::Invalid);
            auto installed = local;
            installed.installedWithSetup = true;
            const auto update = CosetUpdate::read(metadata, installed, testKey);
            QCOMPARE(update.status, Release::Newer);
            QCOMPARE(update.url(), QUrl("https://github.com/petitnau/coset/releases/download/v1.0.0/"
                                        "Coset-Windows-x64-Setup.exe"));
            QCOMPARE(update.digest, sha(fixture("setup")));
            QCOMPARE(update.size, fixture("setup").size());
#else
            const auto metadata = fixture("json");
            const auto archive = fixture("ar");
#endif
            const auto response = CosetUpdate::read(metadata, local, testKey);
            QCOMPARE(response.status, Release::Newer);
            QCOMPARE(response.digest, sha(archive));
            QCOMPARE(response.size, archive.size());
            QCOMPARE(response.notes, "Cross-platform signing test.");
            QCOMPARE(CosetUpdate::read(metadata, local, publicKey()).status, Release::Invalid);
            qInfo("Verified a Sparkle test signature");
        }
    }
    void selection() {
        auto envelope = sign(release());
        auto r = CosetUpdate::read(envelope, local, key);
        QCOMPARE(r.status, Release::Newer);
        QCOMPARE(r.digest, sha(installer));
        QCOMPARE(r.size, installer.size());
#ifdef Q_OS_WIN
        QCOMPARE(feed(),
                 QUrl("https://github.com/petitnau/coset/releases/latest/download/Coset-Windows.json"));
        QCOMPARE(r.url(), QUrl("https://github.com/petitnau/coset/releases/download/v1.0.0/"
                               "Coset-Windows-x64.zip"));
#else
        QCOMPARE(r.url(), QUrl("https://github.com/petitnau/coset/releases/download/v1.0.0/"
                               "coset-linux_1.0.0_ubuntu26.04_amd64.deb"));
#endif
        QVERIFY(allowed(r.url()) && allowed(feed()));
        auto system = local;
        system.version = "1.0.0-dev6";
        QCOMPARE(CosetUpdate::read(envelope, system, key).status, Release::Newer);
        system.version = "1.0.0";
        QCOMPARE(CosetUpdate::read(envelope, system, key).status, Release::Current);
        system.version = "1.10.0";
        auto older = CosetUpdate::read(sign(release("1.9.9")), system, key);
        QCOMPARE(older.status, Release::Current);
        QVERIFY(older.url().isEmpty());
        system.version = "1.0.0-rc1";
        system.architecture = "arm64";
#ifdef Q_OS_WIN
        QCOMPARE(CosetUpdate::read(envelope, system, key).fileName, "Coset-Windows-arm64.zip");
        system.architecture = "x86";
        QCOMPARE(CosetUpdate::read(envelope, system, key).status, Release::Unavailable);
        system.system = "ubuntu";
        system.architecture = "x64";
#else
        QVERIFY(CosetUpdate::read(envelope, system, key).fileName.endsWith("_arm64.deb"));
        system.systemVersion = "24.04";
        QCOMPARE(CosetUpdate::read(envelope, system, key).status, Release::Unavailable);
        system.system = "debian";
        system.architecture = "amd64";
#endif
        QCOMPARE(CosetUpdate::read(envelope, system, key).status, Release::Unavailable);
    }
    void verification() {
        const auto valid = sign(release());
        auto altered = QJsonDocument::fromJson(valid).object();
        altered["payload"] = QString::fromLatin1((QByteArray(domain) + json(release("1.1.0"))).toBase64());
        auto rejects = [&](QByteArray value) {
            return CosetUpdate::read(value, local, key).status == Release::Invalid;
        };
        QVERIFY(rejects(json(altered)));
        QCOMPARE(CosetUpdate::read(valid, local, publicKey()).status, Release::Invalid);
        QVERIFY(rejects(sign(release(), "Other channel\n")));
#ifdef Q_OS_WIN
        QVERIFY(rejects(sign(release(), "Coset Linux updates v1\n")));
        auto linuxBody = release();
        auto deb = package();
        deb.remove("system");
        deb["ubuntu"] = "26.04";
        deb["architecture"] = "amd64";
        linuxBody["packages"] = QJsonArray{deb};
        QVERIFY(rejects(sign(linuxBody)));
        QVERIFY(rejects(sign(linuxBody, "Coset Linux updates v1\n")));
        auto unsupported = release();
        unsupported["packages"] = QJsonArray{package("ubuntu")};
        QVERIFY(rejects(sign(unsupported)));
        unsupported["packages"] = QJsonArray{package("windows", "x64/../arm64")};
        QVERIFY(rejects(sign(unsupported)));
        auto different = package();
        different["format"] = "run";
        unsupported["packages"] = QJsonArray{different};
        QVERIFY(rejects(sign(unsupported)));
#else
        QVERIFY(rejects(sign(release(), "Coset Windows updates v1\n")));
#endif
        QVERIFY(rejects(valid.left(30)) && rejects(QByteArray(FeedLimit + 1, ' ')));
        for (auto name : {"1.0.0-rc2", "1.0", "1.0.0/path", "01.0.0", "2.0.0\n"})
            QVERIFY(rejects(sign(release(name))));
        auto body = release();
        for (auto value : {0LL, -1LL, InstallerLimit + 1}) {
            auto bad = package();
            bad["bytes"] = value;
            body["packages"] = QJsonArray{bad};
            QVERIFY(rejects(sign(body)));
        }
        body["packages"] = QJsonArray{package(), package()};
        QVERIFY(rejects(sign(body)));
        auto bad = package();
        bad["url"] = "https://example.org";
        body["packages"] = QJsonArray{bad};
        QVERIFY(rejects(sign(body)));
    }
    void scheduleAndDestination() {
        QVERIFY(due(0, 1000) && due(100, 86500) && !due(100, 86499) && due(9000, 5));
        for (auto url :
             {"http://github.com/petitnau/coset/releases/foo", "file:///tmp/x",
              "https://github.com/elsewhere/asset", "https://user@github.com/petitnau/coset/releases/foo",
              "https://example.org/", "https://objects.githubusercontent.com:444/asset"})
            QVERIFY(!allowed(QUrl(url)));
    }
    void handoff() {
        QTemporaryDir downloads;
        Network network;
        auto envelope = sign(release());
        network.queue.enqueue(
            {302, {}, QUrl("/petitnau/coset/releases/download/v1.0.0/" + feed().fileName())});
        network.queue.enqueue({200, envelope});
        network.queue.enqueue(
            {302, {}, QUrl("https://release-assets.githubusercontent.com/download?ticket=temporary")});
        network.queue.enqueue({200, installer});
        QList<QUrl> opened;
        Dialog dialog(
            nullptr, true, local, key, downloads.path(),
            [&](const QUrl &url) {
                opened << url;
                return true;
            },
            &network);
        QVERIFY(!dialog.isVisible());
        QTRY_VERIFY(dialog.isVisible());
        auto notes = dialog.findChild<QPlainTextEdit *>("releaseNotes");
        auto action = dialog.findChild<QPushButton *>("updateAction");
        QVERIFY(notes && notes->isVisible() && notes->toPlainText() == release()["notes"].toString());
        QVERIFY(action && action->isVisible());
        QVERIFY(opened.isEmpty());
        QCOMPARE(network.urls.size(), 2);
        if (auto path = qEnvironmentVariable("COSET_UPDATE_CAPTURE"); !path.isEmpty())
            dialog.grab().save(path);
        action->click();
        QTRY_COMPARE(opened.size(), 1);
        QVERIFY(network.safe && network.queue.isEmpty());
        QCOMPARE(network.urls.size(), 4);
        QVERIFY(opened.first().isLocalFile());
#ifdef Q_OS_WIN
        QVERIFY(QFileInfo(opened.first().toLocalFile()).isDir());
        QFile file(QDir(opened.first().toLocalFile()).filePath("Coset-Windows-x64.zip"));
        QCOMPARE(action->text(), "Show in File Explorer");
#else
        QFile file(opened.first().toLocalFile());
#endif
        QVERIFY(file.open(QIODevice::ReadOnly));
        QCOMPARE(file.readAll(), installer);
        QVERIFY(QFileInfo(file).absolutePath().startsWith(downloads.path() + "/"));
#ifndef Q_OS_WIN
        QVERIFY(!(QFileInfo(file).permissions() & (QFile::WriteGroup | QFile::WriteOther)));
#endif
        action->click();
        QCOMPARE(opened.last().toLocalFile(), QFileInfo(file).absolutePath());
    }
    void silentFailure() {
        QTemporaryDir downloads;
        for (auto response :
             {Response{404, {}}, Response{200, "{}"}, Response{200, sign(release("0.9.0"))}}) {
            Network network;
            network.queue.enqueue(response);
            Dialog dialog(nullptr, true, local, key, downloads.path(), {}, &network);
            QSignalSpy finished(&dialog, &QDialog::finished);
            QTRY_COMPARE(finished.size(), 1);
            QVERIFY(!dialog.isVisible());
        }
    }
    void manualCheck() {
        QTemporaryDir downloads;
        Network network;
        network.queue.enqueue({404, {}});
        Dialog dialog(nullptr, false, local, key, downloads.path(), {}, &network);
        auto detail = dialog.findChild<QLabel *>("updateDetail");
        QVERIFY(detail);
#ifdef Q_OS_WIN
        QTRY_VERIFY(detail->text().contains("no published Windows"));
#else
        QTRY_VERIFY(detail->text().contains("no published Linux"));
#endif
        QVERIFY(!dialog.findChild<QPushButton *>("updateAction")->isVisible());
        network.queue.enqueue({200, sign(release("0.9.0"))});
        Dialog ok(nullptr, false, local, key, downloads.path(), {}, &network);
        auto title = ok.findChild<QLabel *>("updateTitle");
        QTRY_VERIFY(title->text().contains("up to date"));
    }
    void retryAndFallback() {
        QTemporaryDir downloads;
        Network network;
        network.queue.enqueue({503, {}});
        network.queue.enqueue({200, sign(release())});
        network.queue.enqueue({200, installer});
        QList<QUrl> attempted;
        Dialog dialog(
            nullptr, false, local, key, downloads.path(),
            [&](const QUrl &path) {
                attempted.append(path);
                return false;
            },
            &network);
        auto action = dialog.findChild<QPushButton *>("updateAction");
        auto detail = dialog.findChild<QLabel *>("updateDetail");
        QTRY_COMPARE(action->text(), "Try Again");
        action->click();
        QTRY_VERIFY(dialog.findChild<QPlainTextEdit *>("releaseNotes")->isVisible());
        QVERIFY(attempted.isEmpty());
        action->click();
#ifdef Q_OS_WIN
        QTRY_VERIFY(detail->text().contains("Extract the ZIP"));
        QCOMPARE(attempted.size(), 1);
        QVERIFY(QFileInfo(attempted.first().toLocalFile()).isDir());
        QCOMPARE(action->text(), "Show in File Explorer");
#else
        QTRY_VERIFY(detail->text().contains("Ubuntu App Center"));
        QCOMPARE(attempted.size(), 1);
        QVERIFY(QFileInfo::exists(attempted.first().toLocalFile()));
        QCOMPARE(action->text(), "Show in Files");
#endif
    }

#ifdef Q_OS_WIN
    void installedUpdate() {
        auto installed = local;
        installed.installedWithSetup = true;
        auto body = release();
        QCOMPARE(CosetUpdate::read(sign(body), installed, key).status, Release::Unavailable);
        const QByteArray stub("MZ inert test for Windows Setup selection");
        auto setup = package();
        setup["format"] = "setup";
        setup["bytes"] = stub.size();
        setup["sha256"] = QString::fromLatin1(sha(stub).toHex());
        body["packages"] = QJsonArray{setup, package()};
        const auto response = sign(body);
        QCOMPARE(CosetUpdate::read(response, local, key).digest, sha(installer));
        QCOMPARE(CosetUpdate::read(response, installed, key).digest, sha(stub));
        body["packages"] = QJsonArray{setup, setup};
        QCOMPARE(CosetUpdate::read(sign(body), installed, key).status, Release::Invalid);

        Network network;
        QTemporaryDir downloads;
        network.queue.enqueue({200, response});
        network.queue.enqueue({200, stub});
        QList<QUrl> opened;
        Dialog dialog(
            nullptr, false, installed, key, downloads.path(),
            [&](const QUrl &url) {
                opened << url;
                return true;
            },
            &network);
        auto action = dialog.findChild<QPushButton *>("updateAction");
        QTRY_VERIFY(action->isVisible());
        QCOMPARE(action->text(), "Download Installer");
        action->click();
        auto title = dialog.findChild<QLabel *>("updateTitle");
        QTRY_VERIFY_WITH_TIMEOUT(opened.size() == 1 || title->text().contains("failed"), 20000);
        QCOMPARE(title->text(), "Installer verified");
        QVERIFY(network.safe && network.queue.isEmpty());
        QCOMPARE(network.urls.last().fileName(), "Coset-Windows-x64-Setup.exe");
        QCOMPARE(opened.size(), 1);
        QVERIFY(opened.first().isLocalFile() && QFileInfo(opened.first().toLocalFile()).isDir());
        QFile file(QDir(opened.first().toLocalFile()).filePath("Coset-Windows-x64-Setup.exe"));
        QVERIFY(file.open(QIODevice::ReadOnly));
        QCOMPARE(file.readAll(), stub);
        QCOMPARE(action->text(), "Show in File Explorer");
    }

    void rejectWrongArchive() {
        QTemporaryDir downloads;
        Network network;
        auto body = release();
        auto deb = installer;
        deb.replace(0, 8, "!<arch>\n");
        auto pkg = package();
        pkg["sha256"] = QString::fromLatin1(sha(deb).toHex());
        body["packages"] = QJsonArray{pkg};
        network.queue.enqueue({200, sign(body)});
        network.queue.enqueue({200, deb});
        bool revealed = false;
        Dialog dialog(
            nullptr, false, local, key, downloads.path(),
            [&](const QUrl &) {
                revealed = true;
                return false;
            },
            &network);
        auto action = dialog.findChild<QPushButton *>("updateAction");
        QTRY_VERIFY(action->isVisible());
        QCOMPARE(action->text(), "Download ZIP");
        action->click();
        QTRY_VERIFY(dialog.findChild<QLabel *>("updateTitle")->text().contains("failed"));
        QVERIFY(!revealed && network.safe);
        QVERIFY(QDir(downloads.path()).isEmpty());
    }
#endif

    void discarded() {
        auto damaged = installer;
        damaged[500] = '?';
        QTemporaryDir downloads;
        for (auto response :
             {Response{200, damaged}, Response{200, installer + "extra"}, Response{200, installer.left(60)},
              Response{302, {}, QUrl("https://example.org/")}, Response{200, installer.left(70), {}, true}}) {
            Network network;
            network.queue.enqueue({200, sign(release())});
            network.queue.enqueue(response);
            bool handedOff = false;
            Dialog dialog(
                nullptr, false, local, key, downloads.path(),
                [&](const QUrl &) {
                    handedOff = true;
                    return true;
                },
                &network);
            auto action = dialog.findChild<QPushButton *>("updateAction");
            QTRY_VERIFY(action->isVisible());
            action->click();
            if (response.hold) {
                QCoreApplication::processEvents();
                dialog.reject();
            } else {
                auto title = dialog.findChild<QLabel *>("updateTitle");
                QTRY_VERIFY(title->text().contains("failed"));
            }
            QVERIFY(!handedOff && network.safe);
            QCOMPARE(network.urls.size(), 2);
            QVERIFY(QDir(downloads.path()).isEmpty());
        }
    }
};
QTEST_MAIN(UpdateCheck)
#include "updates.moc"
