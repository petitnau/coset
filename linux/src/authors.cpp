#include "coset_features.h"
#include "history.h"
#include "ui.h"
#include "window.h"
#include <QAction>
#include <QDesktopServices>
#include <QMenuBar>
#include <QUrl>

using namespace CosetUi;

History::History(Window *window) : QObject(window), w(window) {
    auto menu = w->menuBar()->addMenu("Histor&y");
    catchUp = menu->addAction("Since Last Review…", QKeySequence("Ctrl+Alt+R"), this,
                              [this] { open(HistoryDialog::CatchUp); });
    projectHistory = menu->addAction(symbol("history"), "Project History…", QKeySequence("Ctrl+Shift+H"),
                                     this, [this] { open(HistoryDialog::Timeline); });
    fileHistory = menu->addAction("File History…", QKeySequence("Ctrl+Alt+H"), this,
                                  [this] { open(HistoryDialog::FileVersions, w->activeId()); });
    menu->addSeparator();
    authors = menu->addAction("Show Line Authors");
    authors->setShortcut(QKeySequence("Ctrl+Alt+A"));
    authors->setCheckable(true);
    authors->setObjectName("showAuthors");
    connect(authors, &QAction::toggled, this, &History::update);
    inspect = menu->addAction("Inspect Current Line…", this, [this] {
        credit(w->editor->textCursor().blockNumber(),
               w->editor->viewport()->mapToGlobal(w->editor->cursorRect().bottomLeft()));
    });
    inspect->setShortcut(QKeySequence("Ctrl+Alt+I"));
    connect(w->editor, &Editor::inspectLine, this, &History::credit);
    menu->addSeparator();
    reviewOutside = menu->addAction("Review External Changes…", w, &Window::reviewExternal);
    menu->addAction("Show Recovered Files", this, &History::recovered);
    auto button = tool(symbol("history"), "File history (Ctrl+Alt+H)");
    button->setObjectName("fileHistory");
    connect(button, &QToolButton::clicked, fileHistory, &QAction::trigger);
    connect(fileHistory, &QAction::enabledChanged, button, &QToolButton::setEnabled);
    w->sourceTools->insertWidget(qMax(0, w->sourceTools->count() - 2), button);
    connect(&w->project, &Project::changed, this, &History::update);
    for (auto signal : {&Project::stateChanged, &Project::discussionsChanged, &Project::refreshed})
        connect(&w->project, signal, this, &History::update);
    connect(w, &Window::fileOpened, this, &History::update);
    connect(w->editor, &QPlainTextEdit::cursorPositionChanged, this, [this] {
        inspect->setEnabled(!w->editor->contributors(w->editor->textCursor().blockNumber()).isEmpty());
    });
    wait.setSingleShot(true);
    connect(&wait, &QTimer::timeout, this, &History::load);
    update();
}
void History::open(HistoryDialog::Mode mode, QString id, int seq, bool grouped) {
    if (!w->project.ready())
        return;
    if (mode == HistoryDialog::FileVersions && id.isEmpty())
        return;
    auto d = new HistoryDialog(w, mode, id, seq, grouped);
    d->setAttribute(Qt::WA_DeleteOnClose);
    d->open();
    d->refresh();
}
void History::recovered() {
    auto home = w->project.storage();
    Features::run(this, {{"feature", "history"}, {"op", "recovered"}, {"home", home}},
                  [this](const QJsonObject &result) {
                      if (result.contains("error"))
                          w->feedback(result["error"].toString());
                      else if (!QDesktopServices::openUrl(QUrl::fromLocalFile(result["path"].toString())))
                          w->feedback(result["path"].toString());
                  });
}
void History::update() {
    auto &project = w->project;
    const auto item = project.file(w->activeId());
    bool source = project.ready() && item && item->source();
    inspect->setEnabled(source && !w->editor->contributors(w->editor->textCursor().blockNumber()).isEmpty());
    authors->setEnabled(source);
    fileHistory->setEnabled(source);
    projectHistory->setEnabled(project.ready());
    catchUp->setEnabled(project.ready());
    reviewOutside->setEnabled(!project.outsideSaves().isEmpty() && project.saved() && project.canAct() &&
                              !project.exporting());
    if (!source || !authors->isChecked()) {
        if (!lastId.isEmpty()) {
            wait.stop();
            ++generation;
            lastId.clear();
            lastText.clear();
            lastThreads = {};
            queued = false;
            w->editor->displayAuthors(false);
        }
        return;
    }
    const auto rules = project.serviceStatus().value("rules").toString();
    if (lastId != item->id || lastRevision != item->revision || lastRules != rules ||
        lastThreads != item->threads || lastVisible != project.showSuggestions() || lastText != item->text) {
        ++generation;
        queued = true;
        retries = 0;
        lastId = item->id;
        lastRevision = item->revision;
        lastText = item->text;
        lastRules = rules;
        lastThreads = item->threads;
        lastVisible = project.showSuggestions();
        w->editor->displayAuthors(true);
        wait.stop();
    }
    if (queued && !reading && !wait.isActive() && project.saved())
        wait.start(170);
}
void History::load() {
    auto &project = w->project;
    const auto item = project.file(lastId);
    if (!item || !queued || reading || !project.saved() || !authors->isChecked())
        return;
    const int number = generation;
    reading = true;
    queued = false;
    project.request({{"op", "blame"}, {"id", item->id}}, this, [this, number](const QJsonObject &r) {
        const auto file = w->project.file(lastId);
        if (number != generation || !file) {
            reading = false;
            update();
            return;
        }
        if (r.contains("error") || r["stamp"].toString() != w->project.currentRevision(lastId)) {
            reading = false;
            if (++retries <= 3) {
                queued = true;
                wait.start(300);
            } else
                w->feedback(r["error"].toString("The text changed while reading its authors."));
            return;
        }
        lastRevision = file->revision;
        Features::run(
            this,
            {{"feature", "history"},
             {"op", "authors"},
             {"data", r},
             {"source", file->approved},
             {"threads", file->threads},
             {"show", lastVisible}},
            [this, number](const QJsonObject &value) {
                reading = false;
                if (number != generation) {
                    update();
                    return;
                }
                if (value.contains("error") || value["source"] != w->editor->source() ||
                    value["lines"].toArray().size() != w->editor->blockCount()) {
                    w->feedback(value["error"].toString("Line authors are unavailable for this text."));
                    return;
                }
                w->editor->displayAuthors(true, value["lines"].toArray(), value["authors"].toArray());
                update();
            });
    });
}
void History::credit(int line, QPoint screen) {
    const auto who = w->editor->contributors(line);
    if (who.isEmpty())
        return;
    const auto file = w->activeId();
    auto show = [this, file, number = generation](const QJsonObject &person) {
        if (number == generation && file == w->activeId())
            open(HistoryDialog::FileVersions, file, person["seq"].toInt());
    };
    if (who.size() == 1) {
        show(who.first().toObject());
        return;
    }
    auto menu = new QMenu(w);
    menu->setAttribute(Qt::WA_DeleteOnClose);
    for (auto raw : who) {
        const auto person = raw.toObject();
        menu->addAction(person["title"].toString().replace("&", "&&"), this,
                        [show, person] { show(person); });
    }
    menu->popup(screen);
}
