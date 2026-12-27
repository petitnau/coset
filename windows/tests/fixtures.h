#pragma once
#include "coset_features.h"
#include "desktop.h"
#include <QApplication>
#include <QDir>
#include <QElapsedTimer>
#include <QFileInfo>
#include <QJsonArray>
#include <QProcess>
#include <QScopeGuard>
#include <QTemporaryDir>
#include <QThread>
#include <aclapi.h>
#include <qt_windows.h>

namespace WindowsTest {
// Loading Qt, Swift and the test transport on a cold desktop can take
// appreciably longer than handling subsequent requests.
constexpr int launchTimeout = 30000;

// The last client can close while the folder service is still finishing
// its final scan. Windows keeps directories in use until those handles close.
// Limit cleanup to this fixture's own QTemporaryDir.
class Directory final : public QTemporaryDir {
public:
    ~Directory() {
        if (!isValid() || !autoRemove())
            return;
        QDir folder(path());
        QElapsedTimer wait;
        wait.start();
        while (!folder.removeRecursively() && wait.elapsed() < 5000)
            QThread::msleep(80);
    }
};

// Under Wine the modern Windows style faults in QToolButton painting when
// the toolbar renders into a screenshot. Limit the portable style to this
// opt-in capture path. Interactive runs keep their normal platform theme.
inline void prepareCapture() {
    if (QApplication::platformName() == "windows" && !qEnvironmentVariableIsEmpty("COSET_SCREEN_DIR") &&
        qEnvironmentVariableIsEmpty("QT_STYLE_OVERRIDE"))
        QApplication::setStyle("Fusion");
}

inline bool useHome(const QString &path) {
    return _wputenv_s(L"COSET_HOME", path.toStdWString().c_str()) == 0 && Desktop::home() == path;
}

// Prebuilt binaries can be supplied separately. Stop before opening a
// folder or an account if either dependency is a production build.
inline bool loopbackOnly() {
    QProcess probe;
    probe.start(Desktop::service(), {"relay", "--help"});
    return probe.waitForFinished(15000) && probe.exitStatus() == QProcess::NormalExit &&
           probe.exitCode() == 0 && probe.readAllStandardOutput().contains("--store") &&
           !Features::call({{"feature", "desktopParity"}})["passed"].toArray().isEmpty();
}

inline bool savingPower() {
    SYSTEM_POWER_STATUS power{};
    return GetSystemPowerStatus(&power) && power.SystemStatusFlag == 1;
}

inline QString git() {
    QStringList candidates;
#ifdef COSET_QA
    candidates << qEnvironmentVariable("COSET_TEST_GIT");
#endif
    candidates << QCoreApplication::applicationDirPath() + "/Git/cmd/git.exe"
               << qEnvironmentVariable("ProgramFiles") + "/Git/cmd/git.exe"
               << qEnvironmentVariable("LOCALAPPDATA") + "/Programs/Git/cmd/git.exe";
    for (const auto &path : candidates)
        if (QDir::isAbsolutePath(path) && QFileInfo(path).isFile())
            return QDir::fromNativeSeparators(path);
    return {};
}

// Windows QFile::link creates a shortcut. Exercise a real additional file
// name without requiring developer mode or administrator privileges.
inline bool linkFile(const QString &source, const QString &alias) {
    auto from = QDir::toNativeSeparators(source).toStdWString();
    auto to = QDir::toNativeSeparators(alias).toStdWString();
    return CreateHardLinkW(to.c_str(), from.c_str(), nullptr);
}

// Qt's Unix group/other mode bits don't represent a Windows ACL.
inline bool privateFile(const QString &path) {
    auto name = QDir::toNativeSeparators(path).toStdWString();
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    PSID owner = nullptr;
    PACL acl = nullptr;
    if (GetNamedSecurityInfoW(name.data(), SE_FILE_OBJECT,
                              OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION, &owner, nullptr, &acl,
                              nullptr, &descriptor) != ERROR_SUCCESS)
        return false;
    auto release = qScopeGuard([&] { LocalFree(descriptor); });
    if (!owner || !acl || !acl->AceCount)
        return false;
    for (DWORD i = 0; i < acl->AceCount; ++i) {
        void *raw = nullptr;
        if (!GetAce(acl, i, &raw))
            return false;
        auto ace = static_cast<ACCESS_ALLOWED_ACE *>(raw);
        if (ace->Header.AceType != ACCESS_ALLOWED_ACE_TYPE || !EqualSid(&ace->SidStart, owner))
            return false;
    }
    return true;
}
} // namespace WindowsTest
