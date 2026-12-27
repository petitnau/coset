#pragma once
#include "coset_session.h"
#include <QJsonDocument>
#include <QJsonObject>
#include <QRegularExpression>
#include <memory>

// Both Qt hosts own one Rust session per project window. The folder service
// and the local-only host differ in which commands they submit.
class DesktopSession final {
public:
    QJsonObject request(const QJsonObject &command) const {
        const auto input = QJsonDocument(command).toJson(QJsonDocument::Compact);
        std::unique_ptr<char, decltype(&coset_session_release)> result(
            coset_session_call(handle.get(), input.constData()), coset_session_release);
        const auto reply = QJsonDocument::fromJson(result.get());
        if (!reply.isObject())
            return {{"error", "Couldn’t read the reply from the desktop session."}, {"fatal", true}};
        return reply.object();
    }

    // Only read candidate TeX sources. The service already caches text,
    // while the offline host loads it from its session as needed.
    template <class File, class Read> static const File *mainDocument(const QList<File> &files, Read text) {
        for (const auto &file : files)
            if (file.path == "main.tex")
                return &file;
        static const QRegularExpression document(R"((?:^|\n)[ \t]*\\documentclass\b)");
        for (const auto &file : files)
            if ((file.path.endsWith(".tex") || file.path.endsWith(".ltx")) && text(file).contains(document))
                return &file;
        return nullptr;
    }

private:
    std::unique_ptr<CosetSession, decltype(&coset_session_destroy)> handle{coset_session_create(),
                                                                           coset_session_destroy};
};
