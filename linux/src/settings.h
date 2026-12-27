#pragma once
#include "desktop.h"
#include <QCryptographicHash>
#include <QSettings>

// Preferences and the cached project list never contain project keys or login material.
class Settings final : public QSettings {
public:
    static QString project(const QString &storage) {
        return "projects/" + QCryptographicHash::hash(storage.toUtf8(), QCryptographicHash::Sha256).toHex();
    }
    Settings() : QSettings(Desktop::home() + "/desktop.ini", QSettings::IniFormat) {}
};
