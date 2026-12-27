#include "updatefeed.h"
#ifdef Q_OS_WIN
#include <QCoreApplication>
#include <QDir>
#include <QFileInfo>
#endif
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QRegularExpression>
#include <QSet>
#include <QSysInfo>
#include <QVersionNumber>
#include <memory>
#include <openssl/evp.h>

namespace CosetUpdate {
namespace {
constexpr auto releases = "https://github.com/petitnau/coset/releases/";
#ifdef Q_OS_WIN
constexpr auto domain = "Coset Windows updates v1\n";
constexpr auto manifest = "Coset-Windows.json";
#else
constexpr auto domain = "Coset Linux updates v1\n";
constexpr auto manifest = "Coset-Linux.json";
#endif

QByteArray decode(const QJsonValue &value) {
    auto text = value.toString().toLatin1();
    auto bytes = QByteArray::fromBase64(text, QByteArray::AbortOnBase64DecodingErrors);
    return bytes.toBase64() == text ? bytes : QByteArray();
}

bool verified(const QByteArray &message, const QByteArray &signature, const QByteArray &key) {
    if (signature.size() != 64 || key.size() != 32 || !message.startsWith(domain))
        return false;
    auto bytes = [](const QByteArray &s) { return reinterpret_cast<const unsigned char *>(s.constData()); };
    std::unique_ptr<EVP_PKEY, decltype(&EVP_PKEY_free)> pub(
        EVP_PKEY_new_raw_public_key(EVP_PKEY_ED25519, nullptr, bytes(key), key.size()), EVP_PKEY_free);
    std::unique_ptr<EVP_MD_CTX, decltype(&EVP_MD_CTX_free)> context(EVP_MD_CTX_new(), EVP_MD_CTX_free);
    return pub && context && EVP_DigestVerifyInit(context.get(), nullptr, nullptr, nullptr, pub.get()) == 1 &&
           EVP_DigestVerify(context.get(), bytes(signature), signature.size(), bytes(message),
                            message.size()) == 1;
}

// Only the app can be a prerelease. A final version sorts above the RC
// of the same version, just as 1.0.0 sorts above 1.0.0~rc1 in dpkg.
QVersionNumber versionOf(const QString &text, bool installed) {
    static const QRegularExpression version(
        R"(\A((?:0|[1-9][0-9]{0,5})(?:\.(?:0|[1-9][0-9]{0,5})){2})(-(?:dev|rc)[0-9]+)?\z)");
    const auto match = version.match(text);
    if (!match.hasMatch() || (!installed && !match.captured(2).isEmpty()))
        return {};
    return QVersionNumber::fromString(match.captured(1));
}
} // namespace

Platform platform() {
    auto cpu = QSysInfo::buildCpuArchitecture();
#ifdef Q_OS_WIN
    auto arch = cpu == "x86_64" ? "x64" : cpu == "arm64" || cpu == "aarch64" ? "arm64" : "";
    // A portable copy and an installed one can coexist in the same profile.
    // Match the running executable, independent of the last install location.
    const QDir folder(QCoreApplication::applicationDirPath());
    const bool installed = QFileInfo(folder.filePath("Uninstall.exe")).isFile() &&
                           QFileInfo(folder.filePath("Licenses/Installer.txt")).isFile();
    return {QStringLiteral(COSET_VERSION), "windows", QSysInfo::productVersion(), arch, installed};
#else
    auto arch = cpu == "x86_64" ? "amd64" : cpu == "arm64" || cpu == "aarch64" ? "arm64" : "";
    return {QStringLiteral(COSET_VERSION), QSysInfo::productType(), QSysInfo::productVersion(), arch};
#endif
}

QByteArray publicKey() {
    const QByteArray text(COSET_RELEASE_KEY);
    const auto key = QByteArray::fromBase64(text, QByteArray::AbortOnBase64DecodingErrors);
    return key.size() == 32 && key.toBase64() == text ? key : QByteArray{};
}

QUrl feed() {
    return QUrl(QString(releases) + "latest/download/" + manifest);
}

QUrl Release::url() const {
    if (status != Newer)
        return {};
    return QUrl(QString(releases) + "download/v" + version + "/" + fileName);
}

bool allowed(const QUrl &url) {
    if (!url.isValid() || url.scheme() != "https" || url.port(443) != 443 || !url.userInfo().isEmpty() ||
        url.hasFragment())
        return false;
    const auto host = url.host();
    return (host == "github.com" && url.path().startsWith("/petitnau/coset/releases/")) ||
           host == "release-assets.githubusercontent.com" || host == "objects.githubusercontent.com" ||
           host == "github-releases.githubusercontent.com";
}

bool due(qint64 lastCheck, qint64 now) {
    return lastCheck <= 0 || lastCheck > now || now - lastCheck >= 24 * 60 * 60;
}

Release read(const QByteArray &envelope, const Platform &local, const QByteArray &key) {
    if (envelope.isEmpty() || envelope.size() > FeedLimit)
        return {};
    const auto outer = QJsonDocument::fromJson(envelope).object();
    const auto payload = decode(outer["payload"]);
    if (outer.size() != 2 || !verified(payload, decode(outer["edSignature"]), key))
        return {};
    // Never use a URL, command, HTML fragment or local path supplied by a feed.
    const auto body = QJsonDocument::fromJson(payload.mid(qstrlen(domain))).object();
    Release result;
    result.version = body["version"].toString();
    result.notes = body["notes"].toString().trimmed();
    const auto next = versionOf(result.version, false), current = versionOf(local.version, true);
    const auto packages = body["packages"].toArray();
    if (body.size() != 3 || next.isNull() || current.isNull() || result.notes.isEmpty() ||
        result.notes.size() > 8192 || packages.isEmpty() || packages.size() > 32)
        return {};
    static const QRegularExpression digest(R"(\A[0-9a-f]{64}\z)");
    QSet<QString> seen;
    for (const auto &entry : packages) {
        const auto pkg = entry.toObject();
        const auto arch = pkg["architecture"].toString();
        const auto hash = pkg["sha256"].toString();
        const auto size = pkg["bytes"].toInteger(-1);
        if (!digest.match(hash).hasMatch() || size < 1 || size > InstallerLimit)
            return {};
#ifdef Q_OS_WIN
        const auto format = pkg["format"].toString();
        if (pkg.size() != 5 || pkg["system"] != "windows" || (arch != "x64" && arch != "arm64") ||
            (format != "zip" && format != "setup"))
            return {};
        const auto id = arch + "/" + format;
        const bool setup = format == "setup";
        const bool compatible = local.system == "windows" && local.architecture == arch &&
                                local.installedWithSetup == setup;
        const auto name = "Coset-Windows-" + arch + (setup ? "-Setup.exe" : ".zip");
#else
        static const QRegularExpression system(R"(\A[0-9]{2}\.(?:04|10)\z)");
        const auto ubuntu = pkg["ubuntu"].toString();
        if (pkg.size() != 4 || !system.match(ubuntu).hasMatch() || (arch != "amd64" && arch != "arm64"))
            return {};
        const auto id = ubuntu + "/" + arch;
        const bool compatible =
            local.system == "ubuntu" && local.systemVersion == ubuntu && local.architecture == arch;
        const auto name = QString("coset-linux_%1_ubuntu%2_%3.deb").arg(result.version, ubuntu, arch);
#endif
        if (seen.contains(id))
            return {};
        seen.insert(id);
        if (compatible) {
            result.fileName = name;
            result.size = size;
            result.digest = QByteArray::fromHex(hash.toLatin1());
        }
    }
    const bool newer = next > current || (next == current && local.version.contains('-'));
    result.status = !newer                      ? Release::Current
                    : result.fileName.isEmpty() ? Release::Unavailable
                                                : Release::Newer;
    return result;
}
} // namespace CosetUpdate
