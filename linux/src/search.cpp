#include "search.h"
#include "coset_features.h"
#include "editor.h"
#include "ui.h"
#include "window.h"
#include "writing.h"
#include <QCheckBox>
#include <QComboBox>
#include <QLineEdit>
#include <QMenu>
#include <QMessageBox>
#include <QPushButton>
#include <QScopedValueRollback>
#include <QScrollBar>
using namespace CosetUi;

Search::Search(Window *window) : QObject(window), w(window) {
    auto pane = new QWidget;
    auto body = stack(pane);
    QHBoxLayout *row;
    bar(body, row);
    scope = new QComboBox;
    scope->setAccessibleName("Search in");
    scope->setObjectName("searchScope");
    scope->addItems({"Project", "Current File", "Label"});
    scope->setSizeAdjustPolicy(QComboBox::AdjustToMinimumContentsLengthWithIcon);
    scope->setMinimumContentsLength(8);
    row->addWidget(scope, 1);
    replaceToggle = tool(themed("edit-find-replace", QStyle::SP_ArrowRight), "Show replacement");
    replaceToggle->setCheckable(true);
    replaceToggle->setObjectName("toggleReplace");
    row->addWidget(replaceToggle);
    more = tool(themed("view-refresh", QStyle::SP_BrowserReload), "Refresh matches");
    row->addWidget(more);
    bar(body, row);
    query = new QLineEdit;
    query->setObjectName("projectQuery");
    query->setPlaceholderText("Find");
    query->setClearButtonEnabled(true);
    row->addWidget(query, 1);
    bar(body, row);
    replacement = new QLineEdit;
    replacement->setPlaceholderText("Replace with");
    replacement->setObjectName("replacement");
    row->addWidget(replacement, 1);
    replacement->parentWidget()->hide();
    bar(body, row);
    exact = new QCheckBox("Match case");
    exact->setObjectName("matchCase");
    row->addWidget(exact);
    row->addStretch();
    auto prev = tool(symbol("up"), "Previous match (Shift+F3)");
    auto next = tool(symbol("down"), "Next match (F3)");
    row->addWidget(prev);
    row->addWidget(next);
    matches = tree("Search results");
    matches->setObjectName("searchResults");
    matches->setUniformRowHeights(false);
    matches->setTextElideMode(Qt::ElideRight);
    body->addWidget(matches, 1);
    bar(body, row);
    summary = label({});
    summary->setWordWrap(true);
    summary->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    row->addWidget(summary, 1);
    bar(body, row);
    select = new QPushButton("All");
    select->setObjectName("selectMatches");
    row->addWidget(select);
    applyButton = new QPushButton("Replace…");
    applyButton->setObjectName("replaceMatches");
    row->addWidget(applyButton, 1);
    w->addPanel("search", pane);
    auto menu = w->findChild<QMenu *>("editMenu");
    menu->addAction("Find in Project…", QKeySequence("Ctrl+Shift+F"), this, [this] { open(); });
    const auto reading = Features::workspaceUI()["reading"].toObject();
    menu->addAction(reading["replaceFile"].toString(), QKeySequence("Ctrl+H"), this,
                    [this] { open(true, true); })
        ->setObjectName("replaceFile");
    menu->addAction(reading["replaceProject"].toString(), QKeySequence("Ctrl+Alt+F"), this,
                    [this] { open(true); });
    auto move = [this](bool backward) {
        if (w->focusInPdf())
            w->stepPdfMatch(backward ? -1 : 1);
        else if (w->findBar->isVisible())
            w->findBar->search(backward);
        else
            advance(backward);
    };
    menu->addAction(reading["findNext"].toString(), QKeySequence("F3"), this, [move] { move(false); })
        ->setObjectName("nextMatch");
    menu->addAction(reading["findPrevious"].toString(), QKeySequence("Shift+F3"), this,
                    [move] { move(true); })
        ->setObjectName("previousMatch");
    auto source = w->findChild<QMenu *>("sourceMenu");
    source->addAction("Rename Label…", QKeySequence("F2"), this, &Search::renameLabel);
    connect(replaceToggle, &QToolButton::toggled, this, [this](bool on) {
        replacement->parentWidget()->setVisible(on || labelMode);
        schedule();
    });
    connect(scope, &QComboBox::currentIndexChanged, this, [this](int i) {
        labelMode = i == 2;
        replaceToggle->setEnabled(!labelMode);
        if (labelMode)
            replaceToggle->setChecked(true);
        query->setPlaceholderText(labelMode ? "Label key" : "Find");
        replacement->setPlaceholderText(labelMode ? "New label" : "Replace with");
        exact->setEnabled(!labelMode);
        schedule();
    });
    connect(query, &QLineEdit::textChanged, this, &Search::schedule);
    connect(replacement, &QLineEdit::textChanged, this, &Search::schedule);
    connect(exact, &QCheckBox::toggled, this, &Search::schedule);
    connect(query, &QLineEdit::returnPressed, this, [this] {
        if (replacing())
            replacement->setFocus();
        else
            advance(false);
    });
    connect(replacement, &QLineEdit::returnPressed, this, &Search::refresh);
    connect(more, &QToolButton::clicked, this, &Search::refresh);
    connect(prev, &QToolButton::clicked, this, [this] { advance(true); });
    connect(next, &QToolButton::clicked, this, [this] { advance(false); });
    connect(select, &QPushButton::clicked, this, &Search::toggleAll);
    connect(applyButton, &QPushButton::clicked, this, &Search::apply);
    connect(matches, &QTreeWidget::itemChanged, this, [this] { controls(); });
    connect(matches, &QTreeWidget::itemClicked, this, [this](QTreeWidgetItem *item) {
        if (!item->parent()) {
            item->setExpanded(!item->isExpanded());
            return;
        }
        if (!replacing())
            visit(item->data(0, Qt::UserRole).toJsonObject());
    });
    connect(matches, &QTreeWidget::itemActivated, this, [this](QTreeWidgetItem *item) {
        if (item->parent())
            visit(item->data(0, Qt::UserRole).toJsonObject());
    });
    delay.setSingleShot(true);
    connect(&delay, &QTimer::timeout, this, &Search::refresh);
    connect(w, &Window::panelChanged, this, [this](QString key) {
        if (key == "search") {
            w->findBar->hide();
            query->setFocus();
            if (snapshot.isEmpty())
                schedule();
        }
    });
    connect(w, &Window::fileOpened, this, [this] {
        if (scope->currentIndex() == 1)
            invalidate();
    });
    connect(&w->project, &Project::changed, this, &Search::invalidate);
    connect(&w->project, &Project::branchChanging, this, [this] {
        query->clear();
        replacement->clear();
        matches->clear();
        snapshot = {};
        data = {};
        ++serial;
    });
    connect(&w->project, &Project::stateChanged, this, &Search::controls);
    controls();
}
bool Search::replacing() const {
    return labelMode || replaceToggle->isChecked();
}

void Search::open(bool replace, bool current, QString key) {
    auto selected = w->editor->textCursor().selectedText();
    if (!selected.isEmpty() && !selected.contains(QChar::ParagraphSeparator) && selected.size() < 1024)
        query->setText(selected);
    scope->setCurrentIndex(!key.isEmpty() ? 2 : current ? 1 : 0);
    replaceToggle->setChecked(replace || labelMode);
    if (!key.isEmpty()) {
        query->setText(key);
        replacement->setText(key);
    }
    w->showPanel("search");
    auto field = key.isEmpty() ? query : replacement;
    field->setFocus();
    field->selectAll();
    refresh();
}
void Search::renameLabel() {
    const auto at = w->writing->command("definition");
    if (at["key"].toString().isEmpty() || at["citation"].toBool()) {
        w->feedback("Place the cursor on a label or reference.");
        return;
    }
    open(true, false, at["key"].toString());
}

QJsonArray Search::sources() const {
    QJsonArray rows;
    for (const auto &file : w->project.files()) {
        if (!file.source() || (scope->currentIndex() == 1 && w->activeId() != file.id))
            continue;
        rows.append(QJsonObject{{"id", file.id}, {"path", file.path}, {"text", file.text}});
    }
    return rows;
}
void Search::invalidate() {
    if (query->text().isEmpty())
        return;
    // Search follows typing. A checked replacement stays frozen until a
    // deliberate refresh, even if a new match appears in another file.
    if (replacing() && !snapshot.isEmpty()) {
        if (snapshot.value("files").toArray() != sources() ||
            snapshot.value("branch") != w->project.draft()) {
            summary->setText("The files changed. Refresh to review new matches.");
            controls();
        }
    } else if (w->currentPanel() == "search")
        schedule();
    else {
        ++serial;
        snapshot = {};
        data = {};
    }
}
void Search::schedule() {
    ++serial;
    snapshot = {};
    data = {};
    delay.stop();
    controls();
    if (query->text().isEmpty()) {
        matches->clear();
        summary->clear();
        return;
    }
    summary->setText("Searching…");
    delay.start(125);
}
void Search::refresh() {
    delay.stop();
    int epoch = ++serial;
    if (query->text().isEmpty()) {
        schedule();
        return;
    }
    snapshot = {{"feature", "replacement"},
                {"find", query->text()},
                {"label", labelMode},
                {"files", sources()},
                {"replacement", replacing() ? replacement->text() : QString()},
                {"exact", labelMode || exact->isChecked()},
                {"branch", w->project.draft()},
                {"tracking", w->project.suggesting()},
                {"show", w->project.showSuggestions()}};
    if (scope->currentIndex() == 1)
        snapshot["fileID"] = w->activeId();
    data = {};
    controls();
    Features::run(this, snapshot, [this, epoch](const QJsonObject &answer) {
        if (epoch != serial)
            return;
        data = answer;
        render();
        emit found();
    });
}
void Search::render() {
    QSignalBlocker block(matches);
    matches->clear();
    QTreeWidgetItem *parent = nullptr;
    QString last;
    const auto rows = data.value("rows").toArray();
    for (auto raw : rows) {
        const auto m = raw.toObject();
        auto path = m["path"].toString();
        if (!parent || last != path) {
            parent = new QTreeWidgetItem(matches, {path});
            auto font = parent->font(0);
            font.setWeight(QFont::DemiBold);
            parent->setFont(0, font);
            parent->setExpanded(true);
            last = path;
        }
        auto prefix = m["left"].toString().trimmed();
        auto context = m["left"].toString() + m["original"].toString() + m["right"].toString();
        auto title = QString("%1   ").arg(m["line"].toInt());
        if (prefix.size() > 8)
            title += "…";
        title += m["left"].toString().right(8) + m["original"].toString() + m["right"].toString();
        if (replacing())
            title += "\n    →  " + (replacement->text().isEmpty() ? QString("Delete") : replacement->text());
        auto child = new QTreeWidgetItem(parent, {title});
        child->setToolTip(0, Qt::convertFromPlainText(path + "\n" + context));
        child->setData(0, Qt::UserRole, m);
        if (replacing()) {
            child->setSizeHint(0, QSize(100, 45));
            if (!labelMode)
                child->setCheckState(0, Qt::Checked);
        }
    }
    summary->setText(data.contains("error") ? data.value("error").toString()
                     : rows.isEmpty()       ? "No matches"
                                            : QString("%1 %2 in %3 %4")
                                            .arg(rows.size())
                                            .arg(rows.size() == 1 ? "match" : "matches")
                                            .arg(data.value("count").toInt())
                                            .arg(data.value("count").toInt() == 1 ? "file" : "files"));
    controls();
}
QJsonArray Search::chosen() const {
    QJsonArray chosen;
    if (!replacing() || data.isEmpty())
        return chosen;
    QTreeWidgetItemIterator it(matches);
    for (; *it; ++it) {
        if (!(*it)->parent())
            continue;
        if (labelMode || (*it)->checkState(0) == Qt::Checked)
            chosen.append((*it)->data(0, Qt::UserRole).toJsonObject().value("id"));
    }
    return chosen;
}
void Search::toggleAll() {
    bool all = chosen().size() == data.value("rows").toArray().size();
    QSignalBlocker guard(matches);
    for (QTreeWidgetItemIterator it(matches); *it; ++it)
        if ((*it)->parent())
            (*it)->setCheckState(0, all ? Qt::Unchecked : Qt::Checked);
    controls();
}
void Search::controls() {
    const auto total = data.value("rows").toArray().size();
    matches->setEnabled(!running && total > 0);
    select->setVisible(replacing() && !labelMode && total > 0);
    applyButton->setVisible(replacing());
    if (!replacing())
        return;
    const auto count = chosen().size();
    select->setText(count == total ? "None" : "All");
    applyButton->setText(w->project.suggesting() ? "Suggest…" : labelMode ? "Rename…" : "Replace…");
    bool same = snapshot.value("branch") == w->project.draft() &&
                snapshot.value("tracking").toBool() == w->project.suggesting() &&
                snapshot.value("show").toBool() == w->project.showSuggestions();
    applyButton->setEnabled(!running && same && w->project.canEdit() && count > 0);
}
void Search::visit(QJsonObject match) {
    if (match.isEmpty() || snapshot.value("branch") != w->project.draft())
        return;
    const auto id = match.value("file").toString();
    const auto file = w->project.file(id);
    bool same = false;
    for (auto raw : snapshot.value("files").toArray()) {
        const auto old = raw.toObject();
        if (file && file->id == old["id"].toString() && file->text == old["text"].toString() &&
            file->path == old["path"].toString()) {
            same = true;
            break;
        }
    }
    if (!same) {
        summary->setText("This match changed. Refresh the results.");
        return;
    }
    w->remember();
    w->openFile(id);
    w->showSource();
    if (id == w->activeId()) {
        w->editor->selectRaw(match.value("start").toInt(), match.value("end").toInt());
        w->editor->centerCursor();
        w->editor->setFocus();
    }
}
void Search::advance(bool backwards) {
    if (w->currentPanel() != "search") {
        open();
        return;
    }
    QList<QTreeWidgetItem *> hits;
    for (QTreeWidgetItemIterator it(matches); *it; ++it)
        if ((*it)->parent())
            hits.append(*it);
    if (hits.isEmpty())
        return;
    auto i = hits.indexOf(matches->currentItem());
    auto next =
        i < 0 ? (backwards ? hits.size() - 1 : 0) : (i + (backwards ? -1 : 1) + hits.size()) % hits.size();
    matches->setCurrentItem(hits[next]);
    visit(hits[next]->data(0, Qt::UserRole).toJsonObject());
}

void Search::apply() {
    controls();
    if (!replacing() || !applyButton->isEnabled() || running)
        return;
    const auto choices = chosen();
    const int epoch = serial;
    auto question = w->project.suggesting() ? "Propose these changes?"
                    : labelMode             ? "Rename this label and its references?"
                                            : "Replace the selected text?";
    QMessageBox confirm(QMessageBox::Question, labelMode ? "Rename Label" : "Replace Text", question,
                        QMessageBox::Cancel, w);
    confirm.setTextFormat(Qt::PlainText);
    auto note = QString::number(choices.size()) + (choices.size() == 1 ? " match" : " matches");
    if (replacement->text().isEmpty())
        note += " will be deleted";
    confirm.setInformativeText(note);
    auto action = confirm.addButton(w->project.suggesting() ? "Suggest"
                                    : labelMode             ? "Rename"
                                                            : "Replace",
                                    QMessageBox::AcceptRole);
    action->setObjectName("confirmReplacement");
    confirm.setDefaultButton(QMessageBox::Cancel);
    confirm.exec();
    if (confirm.clickedButton() != action || epoch != serial)
        return;
    controls();
    if (!applyButton->isEnabled())
        return;
    running = true;
    controls();
    auto request = snapshot;
    request["chosen"] = choices;
    const auto current = sources();
    request["current"] = current;
    Features::run(this, request,
                  [this, epoch, current, count = int(choices.size())](const QJsonObject &value) {
                      running = false;
                      controls();
                      if (epoch != serial)
                          return;
                      if (value.contains("error")) {
                          summary->setText(value["error"].toString());
                          return;
                      }
                      if (!applyButton->isEnabled() || sources() != current || !w->project.canEdit()) {
                          summary->setText("The files changed. Refresh the preview.");
                          return;
                      }
                      auto groups = value["groups"].toArray();
                      if (groups.isEmpty())
                          return;
                      auto focus = w->activeId();
                      auto changedFile = groups.first().toObject();
                      for (auto raw : groups)
                          if (raw.toObject().value("id") == focus)
                              changedFile = raw.toObject();
                      focus = changedFile.value("id").toString();
                      if (focus != w->activeId()) {
                          w->remember();
                          w->openFile(focus);
                      }
                      if (w->activeId() != focus)
                          return;
                      auto first = changedFile.value("edits").toArray().first().toObject();
                      int after = first.value("start").toInt() + first.value("text").toString().size();
                      if (w->writing->apply({{"files", groups}, {"caret", after}})) {
                          emit applied(count);
                          refresh();
                          w->editor->setFocus();
                      }
                  });
}
