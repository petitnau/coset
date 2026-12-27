#include "coset_features.h"
#include <QFutureWatcher>
#include <QJsonDocument>
#include <QtConcurrentRun>
#include <map>
#include <memory>
#include <tuple>

extern "C" char *coset_features(const char *);
extern "C" void coset_features_free(char *);

const QJsonObject &Features::workspaceUI() {
    static const auto ui = call({{"feature", "workspaceUI"}});
    return ui;
}

QKeySequence Features::shortcut(const QString &command) {
    return QKeySequence(workspaceUI()["shortcuts"].toObject()[command].toString());
}

QString Features::hint(const QString &label, const QString &command) {
    auto keys = shortcut(command).toString(QKeySequence::NativeText);
    return label + " (" + keys.replace("Return", "Enter") + ")";
}

Features::ToolbarAvailability Features::toolbarAvailability(bool switching, bool canChange, bool reviewer) {
    // At most eight possible permission states. Keep text edits off the bridge.
    using Key = std::tuple<bool, bool, bool>;
    static thread_local std::map<Key, ToolbarAvailability> cache;
    Key key{switching, canChange, reviewer};
    auto it = cache.find(key);
    if (it != cache.end())
        return it->second;
    const auto state = call({{"feature", "toolbarAvailability"},
                             {"switching", switching},
                             {"canChange", canChange},
                             {"reviewer", reviewer}});
    return cache[key] = {state["writingMode"].toBool(), state["layout"].toBool()};
}

QJsonObject Features::call(const QJsonObject &request) {
    auto packet = QJsonDocument(request).toJson(QJsonDocument::Compact);
    std::unique_ptr<char, decltype(&coset_features_free)> reply(coset_features(packet.constData()),
                                                                coset_features_free);
    if (reply) {
        const auto result =
            QJsonDocument::fromJson(QByteArray::fromRawData(reply.get(), strlen(reply.get())));
        if (result.isObject())
            return result.object();
    }
    return {{"error", "Couldn’t read the result. Try again."}};
}

void Features::run(QObject *owner, QJsonObject request, Reply reply) {
    auto watcher = new QFutureWatcher<QJsonObject>(owner);
    QObject::connect(watcher, &QFutureWatcher<QJsonObject>::finished, owner,
                     [watcher, reply = std::move(reply)] {
                         watcher->deleteLater();
                         reply(watcher->result());
                     });
    watcher->setFuture(QtConcurrent::run([request = std::move(request)] { return call(request); }));
}
