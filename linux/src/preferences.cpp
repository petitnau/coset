#include "preferences.h"
#include "coset_features.h"
#include "library.h"
#include "review.h"
#include "settings.h"
#include "ui.h"
#include "updates.h"
#include "vim.h"
#include "window.h"
#include "writing.h"
#include <QApplication>
#include <QCheckBox>
#include <QComboBox>
#include <QDialog>
#include <QDialogButtonBox>
#include <QFormLayout>
#include <QFrame>
#include <QLocale>
#include <QMenu>
#include <QPushButton>
#include <QScrollArea>
#include <QScrollBar>
#include <QSpinBox>
#include <QTextBlock>

using namespace CosetUi;
namespace {
class SettingsFields final : public QScrollArea {
public:
    SettingsFields() {
        setObjectName("settingsFields");
        setFrameShape(QFrame::NoFrame);
        setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
        setWidgetResizable(true);
        setFocusPolicy(Qt::NoFocus);
        setWidget(new QWidget);
        widget()->setAutoFillBackground(false);
        viewport()->setAutoFillBackground(false);
    }

    // Let the whole form fit by default. A stand-alone scroll area would
    // otherwise cap the hint before we account for the available screen.
    QSize sizeHint() const override {
        return widget()->sizeHint();
    }
};

QStringList languages() {
    static const QStringList installed = [] {
        QStringList result;
        for (auto tag :
             Features::call({{"feature", "prose"}, {"op", "languages"}}).value("languages").toArray())
            result << tag.toString();
        return result;
    }();
    return installed;
}
QString dictionary() {
    return Preferences::selectDictionary(languages(), Settings().value("editor/dictionary").toString(),
                                         QLocale::system().name());
}
int boundedSize(int value) {
    const auto &ui = Features::workspaceUI();
    return qBound(ui["sizeMin"].toInt(), value, ui["sizeMax"].toInt());
}
int editorSize() {
    return boundedSize(
        Settings().value("editor/size", Features::workspaceUI()["sizeDefault"].toInt()).toInt());
}
} // namespace
QString Preferences::selectDictionary(const QStringList &installed, QString preferred, QString system) {
    // Windows spelling returns BCP 47 tags such as en-US. Qt and Enchant
    // use en_US. Always pass the backend its exact installed identifier.
    auto tag = [](QString value) { return value.replace('_', '-').toLower(); };
    QStringList tags;
    for (const auto &id : installed)
        tags << tag(id);
    for (const auto &choice : {preferred, system}) {
        if (installed.contains(choice))
            return choice;
        if (const auto index = tags.indexOf(tag(choice)); index >= 0)
            return installed.at(index);
    }
    const auto language = tag(system).section('-', 0, 0);
    for (int i = 0; i < tags.size(); ++i)
        if (tags.at(i).section('-', 0, 0) == language)
            return installed.at(i);
    const auto english = tags.indexOf("en-us");
    return installed.value(english < 0 ? 0 : english);
}

Preferences::Preferences(Window *window) : QObject(window), w(window), editor(w->editor) {
    auto edit = w->findChild<QMenu *>("editMenu");
    edit->addSeparator();
    auto add = [this, edit](QString name, QString shortcut, QString command, QString id) {
        auto item = edit->addAction(name, QKeySequence(shortcut), this, [this, command] { format(command); });
        item->setObjectName(id);
        item->setShortcutContext(Qt::WidgetShortcut);
        editor->addAction(item);
    };
    add("Comment Out Lines", "Ctrl+/", "comment", "commentLines");
    add("Bold", "Ctrl+B", "textbf", "formatBold");
    add("Emphasis", "Ctrl+I", "emph", "formatEmphasis");
    add("Inline Math", "Ctrl+M", "$", "formatMath");
    spell = edit->addAction("Check Spelling in Prose");
    spell->setCheckable(true);
    connect(spell, &QAction::triggered, this, [](bool on) { set("editor/spelling", on); });
    edit->addSeparator();
    edit->addAction(Features::workspaceUI()["settingsTitle"].toString() + "…", Features::shortcut("settings"),
                    this, [this] { open(w); })
        ->setObjectName("preferences");
    auto view = w->findChild<QMenu *>("viewMenu");
    view->addSeparator();
    auto size = [this](int step) {
        set("editor/size", boundedSize(qRound(editor->font().pointSizeF()) + step));
    };
    view->addAction("Larger Text", QKeySequence("Ctrl+Alt+="), this, [size] { size(1); });
    view->addAction("Smaller Text", QKeySequence("Ctrl+Alt+-"), this, [size] { size(-1); });
    editor->setContextMenuPolicy(Qt::CustomContextMenu);
    connect(editor, &QWidget::customContextMenuRequested, this, &Preferences::suggestions);
    scan.setSingleShot(true);
    connect(&scan, &QTimer::timeout, this, &Preferences::inspect);
    connect(editor, &QPlainTextEdit::textChanged, this, [this] { schedule(true); });
    connect(w, &Window::fileOpened, this, [this] { schedule(true); });
    connect(editor->verticalScrollBar(), &QScrollBar::valueChanged, this, [this] {
        if (check)
            schedule(false);
    });
    apply();
}
void Preferences::reload() {
    for (auto window : QApplication::topLevelWidgets()) {
        auto paper = qobject_cast<Window *>(window);
        if (paper && paper->preferences)
            paper->preferences->apply();
    }
}
void Preferences::set(QString key, QVariant value) {
    Settings().setValue(key, value);
    reload();
}
bool Preferences::enabled(const QString &key) {
    static const auto defaults = [] {
        QMap<QString, bool> result;
        for (auto section : Features::workspaceUI()["settings"].toArray())
            for (auto row : section.toObject()["rows"].toArray()) {
                auto field = row.toObject();
                if (field["kind"] == "toggle")
                    result.insert(field["key"].toString(), field["initial"].toBool());
            }
        return result;
    }();
    Q_ASSERT(defaults.contains(key));
    return Settings().value(key, defaults.value(key)).toBool();
}
void Preferences::apply() {
    int size = editorSize();
    auto font = editor->font();
    if (font.pointSizeF() != size) {
        auto at = editor->cursorForPosition(editor->viewport()->rect().center());
        int offset = editor->rawPoint(at.position());
        font.setPointSize(size);
        editor->setFont(font);
        editor->keepRaw(offset, .5);
    }
    editor->defaultNumbers = enabled("editor/numbers");
    editor->defaultWrap = enabled("editor/wrap");
    if (w->vim->active())
        w->vim->refresh();
    else
        editor->applyAppearance();
    w->writing->configure();
    check = enabled("editor/spelling");
    spell->setChecked(check);
    language = check ? dictionary() : QString();
    schedule(true);
}
void Preferences::open(QWidget *parent) {
    QDialog panel(parent);
    panel.setObjectName("editorSettings");
    const auto &ui = Features::workspaceUI();
    panel.setWindowTitle(ui["settingsTitle"].toString());
    panel.setWindowModality(Qt::WindowModal);
    panel.setMinimumWidth(454);
    auto outer = new QVBoxLayout(&panel);
    outer->setContentsMargins(20, 18, 20, 16);
    outer->setSpacing(16);
    auto fields = new SettingsFields;
    outer->addWidget(fields, 1);
    auto layout = new QVBoxLayout(fields->widget());
    layout->setContentsMargins(0, 0, 0, 0);
    layout->setSizeConstraint(QLayout::SetMinimumSize);
    layout->setSpacing(10);
    auto create = [layout](const QString &heading) {
        if (layout->count())
            layout->addSpacing(6);
        layout->addWidget(label(heading, true));
        auto group = settingsGroup();
        auto form = new QFormLayout(group);
        form->setContentsMargins(14, 12, 14, 12);
        form->setVerticalSpacing(12);
        form->setHorizontalSpacing(18);
        form->setLabelAlignment(Qt::AlignLeft | Qt::AlignVCenter);
        layout->addWidget(group);
        return form;
    };
    auto size = new QSpinBox;
    size->setObjectName("editorSize");
    size->setRange(ui["sizeMin"].toInt(), ui["sizeMax"].toInt());
    size->setSuffix(" " + ui["sizeUnit"].toString());
    size->setValue(editorSize());
    size->setMinimumWidth(94);
    auto languagesBox = new QComboBox;
    languagesBox->setObjectName("dictionary");
    QMap<QString, QCheckBox *> boxes;
    for (const auto &section : ui["settings"].toArray()) {
        const auto group = section.toObject();
        auto form = create(group["title"].toString());
        for (const auto &row : group["rows"].toArray()) {
            const auto field = row.toObject();
            const auto title = field["title"].toString();
            if (field["kind"] == "size") {
                auto sizeRow = new QHBoxLayout;
                sizeRow->addStretch();
                sizeRow->addWidget(size);
                size->setAccessibleName(title);
                form->addRow(title, sizeRow);
            } else if (field["kind"] == "dictionary") {
                form->addRow(title, languagesBox);
            } else if (field["kind"] == "toggle") {
                const auto key = field["key"].toString();
                auto box = new QCheckBox(title);
                box->setObjectName(key);
                box->setToolTip(field["help"].toString());
                box->setChecked(enabled(key));
                form->addRow(box);
                boxes.insert(key, box);
            }
        }
    }
    if (CosetUpdate::hasFeed()) {
        auto checks = new QCheckBox("Check GitHub for updates daily");
        checks->setObjectName("updates/automatic");
        checks->setChecked(Settings().value("updates/automatic", CosetUpdate::automaticByDefault()).toBool());
#ifdef Q_OS_WIN
        checks->setToolTip("Ask before downloading an installer or portable ZIP.");
#else
        checks->setToolTip("Ask before downloading. Ubuntu handles installation.");
#endif
        layout->addWidget(checks);
        boxes.insert("updates/automatic", checks);
    } else {
        auto releases = new QPushButton("Check for Updates…");
        releases->setObjectName("checkForUpdates");
        connect(releases, &QPushButton::clicked, &panel, [&panel] { CosetUpdate::check(&panel); });
        layout->addWidget(releases, 0, Qt::AlignLeft);
    }
    auto spelling = boxes.value("editor/spelling");
    for (auto code : languages()) {
        QLocale locale(code);
        auto name = QLocale::languageToString(locale.language());
        languagesBox->addItem(name + " (" + code + ")", code);
    }
    if (languagesBox->count() == 0) {
        spelling->setChecked(false);
        spelling->setEnabled(false);
#ifdef Q_OS_WIN
        languagesBox->addItem("No Windows dictionaries available");
#else
        languagesBox->addItem("Install a Hunspell dictionary");
#endif
    } else
        languagesBox->setCurrentIndex(languagesBox->findData(dictionary()));
    languagesBox->setEnabled(spelling->isChecked());
    connect(spelling, &QCheckBox::toggled, languagesBox, &QWidget::setEnabled);
    // Actions must remain reachable even on a short or scaled screen.
    layout->addStretch();
    auto row = new QHBoxLayout;
    auto vim = new QPushButton("Vim…");
    vim->setObjectName("openVimSettings");
    connect(vim, &QPushButton::clicked, &panel, [&panel] { VimInput::settings(&panel); });
    row->addWidget(vim);
    if (auto library = Library::current()) {
        auto account = new QPushButton("Account…");
        account->setObjectName("openAccountSettings");
        connect(account, &QPushButton::clicked, &panel, [&panel, library] { library->showAccount(&panel); });
        row->addWidget(account);
    }
    row->addStretch();
    auto buttons = new QDialogButtonBox(QDialogButtonBox::Save | QDialogButtonBox::Cancel);
    connect(buttons, &QDialogButtonBox::accepted, &panel, &QDialog::accept);
    connect(buttons, &QDialogButtonBox::rejected, &panel, &QDialog::reject);
    row->addWidget(buttons);
    outer->addLayout(row);
    panel.ensurePolished();
    panel.resize(fittedSize(&panel, panel.sizeHint().expandedTo(panel.minimumSize())));
    if (panel.exec() != QDialog::Accepted)
        return;
    Settings local;
    for (auto it = boxes.cbegin(); it != boxes.cend(); ++it)
        if (it.value()->isEnabled())
            local.setValue(it.key(), it.value()->isChecked());
    local.setValue("editor/size", size->value());
    if (languagesBox->currentData().isValid())
        local.setValue("editor/dictionary", languagesBox->currentData());
    local.sync();
    reload();
}
void Preferences::format(const QString &command) {
    if (editor->isReadOnly() || !editor->isVisible() || w->focusWidget() != editor)
        return;
    auto selection = editor->textCursor();
    auto plan = w->writing->command("format", {{"command", command},
                                               {"start", editor->rawPoint(selection.selectionStart())},
                                               {"end", editor->rawPoint(selection.selectionEnd())}});
    const auto after = plan.value("select").toObject();
    if (!after.isEmpty() && w->writing->apply(plan))
        editor->selectRaw(after["start"].toInt(), after["end"].toInt());
}
void Preferences::schedule(bool edit) {
    if (edit) {
        ++version;
        if (!flags.isEmpty()) {
            flags = {};
            editor->decorate("spelling", {});
        }
    }
    scan.start(edit ? 210 : 110);
}
void Preferences::inspect() {
    if (checking) {
        needsScan = true;
        return;
    }
    if (w->activeId().isEmpty())
        return;
    if (check && language.isEmpty() && reported.isEmpty()) {
#ifdef Q_OS_WIN
        reported = "Windows spelling is unavailable. Check your languages in Windows Settings.";
#else
        reported = "Install a spelling dictionary for your language.";
#endif
        w->feedback(reported);
    }
    const auto revision = version;
    const auto id = w->activeId(), source = editor->source();
    auto start = editor->cursorForPosition({0, 0}).block(),
         end = editor->cursorForPosition({0, editor->viewport()->height()}).block();
    const int first = editor->rawPoint(start.position()),
              last = editor->rawPoint(end.position() + end.length() - 1);
    checking = true;
    Features::run(this,
                  {{"feature", "prose"},
                   {"op", check && !language.isEmpty() ? "check" : "count"},
                   {"text", source},
                   {"language", language},
                   {"start", first},
                   {"end", last}},
                  [this, revision, id](const QJsonObject &result) {
                      checking = false;
                      if (needsScan) {
                          needsScan = false;
                          scan.start(1);
                      }
                      if (revision != version || id != w->activeId())
                          return;
                      if (result.contains("error")) {
                          if (reported != result["error"].toString())
                              w->feedback(reported = result["error"].toString());
                          return;
                      }
                      reported.clear();
                      words = result["count"].toInt();
                      w->position->setToolTip(
                          QString("Go to line (Ctrl+L) · %1 words").arg(QLocale().toString(words)));
                      flags = {};
                      QList<Editor::Decoration> marks;
                      const auto text = editor->source();
                      for (auto v : result["marks"].toArray()) {
                          const auto part = v.toObject();
                          int a = part["start"].toInt(), b = part["end"].toInt();
                          if (a < 0 || b <= a || b > text.size() || skipped.contains(text.mid(a, b - a)))
                              continue;
                          flags.append(part);
                          marks.append({a, b, QColor("#d43a42"), {}, false, true});
                      }
                      editor->decorate("spelling", marks);
                  });
}
void Preferences::replace(int start, int end, const QString &with) {
    w->writing->apply({{"edit", QJsonObject{{"start", start}, {"end", end}, {"text", with}}},
                       {"caret", int(start + with.size())}});
}
void Preferences::suggestions(QPoint point) {
    auto menu = std::unique_ptr<QMenu>(editor->createStandardContextMenu(point));
    const auto pos = editor->rawPoint(editor->cursorForPosition(point).position());
    const auto text = editor->source(), id = w->activeId();
    auto before = menu->actions().value(0);
    for (auto part : std::as_const(flags)) {
        const auto mark = part.toObject();
        int a = mark["start"].toInt(), b = mark["end"].toInt();
        if (pos < a || pos >= b)
            continue;
        auto word = text.mid(a, b - a);
        auto result =
            Features::call({{"feature", "prose"}, {"op", "suggest"}, {"language", language}, {"word", word}});
        auto add = [&](QString label, std::function<void()> invoke) {
            auto item = new QAction(label, menu.get());
            menu->insertAction(before, item);
            connect(item, &QAction::triggered, this, [this, text, id, invoke] {
                if (w->activeId() == id && editor->source() == text)
                    invoke();
                else
                    w->feedback("The source changed. Check this word again.");
            });
            return item;
        };
        for (auto choice : result["alternatives"].toArray()) {
            auto replacement = choice.toString();
            add(replacement, [=, this] { replace(a, b, replacement); })->setEnabled(!editor->isReadOnly());
        }
        add("Ignore Word", [this, word] {
            skipped.insert(word);
            schedule(true);
        });
        add("Add to Dictionary", [this, word] {
            const auto result = Features::call(
                {{"feature", "prose"}, {"op", "learn"}, {"language", language}, {"word", word}});
            if (result.contains("error"))
                w->feedback(result["error"].toString());
            else
                reload();
        });
        menu->insertSeparator(before);
        break;
    }
    w->discussions->addContext(menu.get(), point);
    if (editor->markup.hit(point).isEmpty())
        w->writing->addNavigation(menu.get(), pos);
    menu->exec(editor->viewport()->mapToGlobal(point));
}
