#pragma once
#include <QJsonObject>
#include <QKeySequence>
#include <functional>
class QObject;

namespace Features {
// The immutable desktop description is shared by every paper and Projects.
const QJsonObject &workspaceUI();
QKeySequence shortcut(const QString &command);
QString hint(const QString &label, const QString &command);
struct ToolbarAvailability {
    bool writingMode;
    bool layout;
};
ToolbarAvailability toolbarAvailability(bool switching, bool canChange, bool reviewer);

using Reply = std::function<void(const QJsonObject &)>;
QJsonObject call(const QJsonObject &request);
void run(QObject *owner, QJsonObject request, Reply reply);
} // namespace Features
