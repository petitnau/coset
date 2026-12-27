#pragma once
#include <QJsonObject>
#include <QPlainTextEdit>

namespace CosetUi {
QPlainTextEdit *sourceView(QString text = {});
void difference(QPlainTextEdit *, const QJsonObject &change);
void difference(QPlainTextEdit *, const QString &before, const QString &after);
void appendHunk(QTextCursor &, const QJsonObject &change, bool heading = true);
} // namespace CosetUi
