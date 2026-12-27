#include "support.h"
#include "coset_features.h"
#include "desktop.h"
#include "files.h"
#include "library.h"
#include "ui.h"
#include "updates.h"
#include "window.h"
#include <QApplication>
#include <QClipboard>
#include <QDesktopServices>
#include <QDialog>
#include <QDialogButtonBox>
#include <QFileDialog>
#include <QFontDatabase>
#include <QGridLayout>
#include <QLineEdit>
#include <QListWidget>
#include <QMenuBar>
#include <QMessageBox>
#include <QPushButton>
#include <QRegularExpression>
#include <QSaveFile>
#include <QScrollBar>
#include <QShortcut>
#include <QSplitter>
#include <QTextEdit>
#include <QUrl>
#include <QVersionNumber>
using namespace CosetUi;

namespace {
QJsonObject diagnostic(Window *w) {
    const auto release = QStringLiteral(COSET_VERSION);
    auto version = QVersionNumber::fromString(release);
    auto qt = QVersionNumber::fromString(QString::fromLatin1(qVersion()));
    QJsonObject request{{"feature", "report"},
                        {"major", version.majorVersion()},
                        {"minor", version.minorVersion()},
                        {"patch", version.microVersion()},
                        {"rc", release.section("-rc", 1, 1).toInt()},
                        {"development", release.section("-dev", 1, 1).toInt()},
                        {"qtMajor", qt.majorVersion()},
                        {"qtMinor", qt.minorVersion()}};
    if (w) {
        auto &p = w->project;
        const auto access = p.access();
        request["folder"] =
            QJsonObject{{"shared", access["mode"] == "project"},
                        {"connected", p.ready()},
                        {"pending", p.unsent() > 0 || p.serviceStatus().value("disk") == "writing"},
                        {"problem", !p.saved()},
                        {"outside", !p.serviceStatus().value("reviews").toArray().isEmpty()},
                        {"automatic", w->projectFiles->automatic()},
                        {"building", w->typesetter.busy()},
                        {"failed", w->typesetter.report().contains("error")},
                        {"preview", bool(w->typesetter.current())},
                        {"paused", access["paused"].toBool()},
                        {"online", access["online"].toBool()}};
    }
    return Features::call(request);
}

QDialog *sheet(QWidget *parent, QString name, QString title, QSize initial) {
    if (auto existing = parent->findChild<QDialog *>(name, Qt::FindDirectChildrenOnly)) {
        existing->showNormal();
        existing->raise();
        existing->activateWindow();
        return nullptr;
    }
    auto d = new QDialog(parent);
    d->setAttribute(Qt::WA_DeleteOnClose);
    d->setObjectName(name);
    d->setWindowTitle(title);
    d->resize(fittedSize(d, initial));
    return d;
}

void shortcuts(QMenu *menu, QJsonArray &entries) {
    for (QAction *action : menu->actions()) {
        if (auto nested = action->menu()) {
            shortcuts(nested, entries);
        } else if (!action->shortcut().isEmpty()) {
            entries.append(QJsonObject{{"title", action->text().remove('&').remove("…")},
                                       {"text", action->shortcut().toString(QKeySequence::NativeText)}});
        }
    }
}

class Guide final : public QObject {
    QListWidget *topics;
    QLineEdit *query;
    QTextEdit *view;
    QJsonArray pages;

public:
    Guide(QDialog *d, Window *w) : QObject(d) {
        auto layout = new QHBoxLayout(d);
        layout->setContentsMargins(0, 0, 0, 0);
        layout->setSpacing(0);
        auto side = new QWidget;
        auto left = new QVBoxLayout(side);
        left->setContentsMargins(12, 14, 12, 12);
        left->setSpacing(12);
        query = new QLineEdit;
        query->setObjectName("guideQuery");
        query->setClearButtonEnabled(true);
        query->setPlaceholderText("Search the guide");
        query->setAccessibleName("Search the guide");
        left->addWidget(query);
        topics = new QListWidget;
        topics->setObjectName("guideTopics");
        topics->setAccessibleName("Topics");
        topics->setFrameShape(QFrame::NoFrame);
        topics->setStyleSheet("QListView::item { min-height: 32px; padding: 1px 5px; }");
        topics->setAutoFillBackground(false);
        topics->viewport()->setAutoFillBackground(false);
        left->addWidget(topics, 1);
        auto width = topics->fontMetrics().horizontalAdvance("Account and devices") + 62;
        side->setFixedWidth(qMax(203, width));
        layout->addWidget(side);
        view = new QTextEdit;
        view->setObjectName("guideArticle");
        view->setAccessibleName("Guide article");
        view->setFrameShape(QFrame::NoFrame);
        view->setReadOnly(true);
        view->document()->setDocumentMargin(24);
        layout->addWidget(view, 1);
        const auto data = Features::call({{"feature", "guide"}});
        pages = data["pages"].toArray();
        if (w) {
            QJsonArray keys;
            for (QAction *section : w->menuBar()->actions())
                if (auto menu = section->menu())
                    shortcuts(menu, keys);
            pages.append(QJsonObject{{"title", "Shortcuts"}, {"entries", keys}});
        }
        for (auto raw : pages)
            topics->addItem(raw.toObject().value("title").toString());
        new QShortcut(QKeySequence::Find, d, [this] {
            query->setFocus();
            query->selectAll();
        });
        new QShortcut(QKeySequence::Close, d, [d] { d->close(); });
        connect(query, &QLineEdit::textChanged, this, &Guide::search);
        connect(topics, &QListWidget::currentRowChanged, this, &Guide::display);
        search();
        query->setFocus();
    }

private:
    bool matches(const QJsonObject &section, const QJsonObject &entry) const {
        auto text =
            section["title"].toString() + " " + entry["title"].toString() + " " + entry["text"].toString();
        for (const auto &word : query->text().simplified().split(' ', Qt::SkipEmptyParts))
            if (!text.contains(word, Qt::CaseInsensitive))
                return false;
        return true;
    }
    void search() {
        QSignalBlocker guard(topics);
        int target = -1;
        for (int i = 0; i < pages.size(); ++i) {
            const auto v = pages[i].toObject();
            bool visible = false;
            for (auto raw : v["entries"].toArray())
                if (matches(v, raw.toObject())) {
                    visible = true;
                    break;
                }
            topics->item(i)->setHidden(!visible);
            if (visible && (target < 0 || i == topics->currentRow()))
                target = i;
        }
        topics->setCurrentRow(target);
        display(target);
    }
    void display(int row) {
        view->clear();
        if (row < 0) {
            view->setPlainText("No matching topics");
            return;
        }
        const auto page = pages[row].toObject();
        auto cursor = view->textCursor();
        auto paragraph = [&](QString text, int size, bool bold, int top) {
            QTextBlockFormat block;
            block.setTopMargin(top);
            block.setLineHeight(130, QTextBlockFormat::ProportionalHeight);
            QTextCharFormat character;
            character.setFontWeight(bold ? QFont::DemiBold : QFont::Normal);
            character.setFontPointSize(qMax(10., view->font().pointSizeF()) + size);
            if (cursor.position())
                cursor.insertBlock(block);
            else
                cursor.setBlockFormat(block);
            cursor.insertText(text, character);
        };
        bool keys = page["title"] == "Shortcuts";
        paragraph(page["title"].toString(), 7, true, 0);
        for (auto raw : page["entries"].toArray()) {
            const auto item = raw.toObject();
            if (!matches(page, item))
                continue;
            if (keys)
                paragraph(item["text"].toString() + "     " + item["title"].toString(), 0, false, 9);
            else {
                paragraph(item["title"].toString(), 1, true, 19);
                paragraph(item["text"].toString(), 0, false, 5);
            }
        }
        view->moveCursor(QTextCursor::Start);
        view->verticalScrollBar()->setValue(0);
    }
};

void openGuide(QWidget *owner, Window *w) {
    if (auto d = sheet(owner, "guide", "Coset Guide", QSize(808, 568))) {
        d->setMinimumSize(572, 356);
        new Guide(d, w);
        d->show();
    }
}

QLabel *paragraph(QVBoxLayout *layout, const QString &text) {
    auto l = label(text);
    l->setWordWrap(true);
    l->setTextInteractionFlags(Qt::TextSelectableByMouse);
    layout->addWidget(l);
    return l;
}

void problem(QWidget *owner, Window *w) {
    auto d = sheet(owner, "reportProblem", "Report a Problem", {510, 420});
    if (!d)
        return;
    const auto data = diagnostic(w);
    const auto text = data["text"].toString();
    auto layout = new QVBoxLayout(d);
    layout->setContentsMargins(18, 18, 18, 16);
    layout->setSpacing(12);
    paragraph(layout, "Describe the steps that led to the problem. You can include the details below.");
    auto details = new QPlainTextEdit;
    details->setFont(QFontDatabase::systemFont(QFontDatabase::FixedFont));
    details->setReadOnly(true);
    details->setObjectName("supportDetails");
    details->setPlainText(text);
    layout->addWidget(details, 1);
    paragraph(layout, "GitHub issues are public. Keep personal details, papers, logs and keys private. "
                      "Nothing is sent automatically.");
    auto actions = new QHBoxLayout;
    auto copy = new QPushButton("Copy Details"), save = new QPushButton("Save…"),
         link = new QPushButton("Open GitHub Issues…");
    copy->setObjectName("copyDetails");
    actions->addWidget(copy);
    actions->addWidget(save);
    actions->addStretch();
    actions->addWidget(link);
    layout->addLayout(actions);
    for (auto button : {copy, save, link})
        button->setAutoDefault(false);
    QObject::connect(copy, &QPushButton::clicked, d, [copy, text] {
        QApplication::clipboard()->setText(text);
        copy->setText("Copied");
    });
    QObject::connect(save, &QPushButton::clicked, d, [d, text] {
        auto destination =
            QFileDialog::getSaveFileName(d, "Save Report", "Coset Report.txt", "Plain text (*.txt)");
        if (destination.isEmpty())
            return;
        QSaveFile file(destination);
        auto bytes = text.toUtf8();
        if (!file.open(QIODevice::WriteOnly) || file.write(bytes) != bytes.size() || !file.commit())
            QMessageBox::warning(d, "Save Report", file.errorString());
    });
    QObject::connect(link, &QPushButton::clicked, d, [d] {
        if (!QDesktopServices::openUrl(QUrl("https://github.com/petitnau/coset/issues/new")))
            QMessageBox::warning(d, "Report a Problem", "Couldn’t open the web browser.");
    });
    d->show();
}

#ifdef Q_OS_WIN
// Only open the publisher's page on an explicit click. Never run an
// installer, or take an address from a project or a compiler message.
QPushButton *downloadPage(QWidget *owner, const QString &title, const QUrl &page) {
    auto action = new QPushButton(title, owner);
    action->setToolTip(page.toString());
    QObject::connect(action, &QPushButton::clicked, owner, [owner, page] {
        if (!QDesktopServices::openUrl(page))
            QMessageBox::information(owner, "Open in Browser",
                                     "Open this page in your browser.\n\n" + page.toString());
    });
    return action;
}

QPushButton *getTeXLive(QWidget *owner) {
    auto action = downloadPage(owner, "Get TeX Live…", QUrl("https://tug.org/texlive/windows.html"));
    action->setObjectName("getTeXLive");
    return action;
}
#endif

void setup(QWidget *owner, Window *w, const QString &font = {}) {
    auto d = sheet(owner, "texSetup", "TeX Live Setup", {510, font.isEmpty() ? 255 : 192});
    if (!d)
        return;
    auto layout = new QVBoxLayout(d);
    layout->setContentsMargins(18, 18, 18, 16);
    layout->setSpacing(12);
    auto status = label("", true);
    status->setObjectName("texStatus");
    status->setWordWrap(true);
    layout->addWidget(status);
    // Only offer fixed package names. Never run text from a document's log.
#ifdef Q_OS_WIN
    const auto description =
        font.isEmpty() ? "Install TeX Live for Windows in its default folder. Choose the full scheme, "
                         "or use TeX Live Manager to install the packages below."
                       : "Install this package in TeX Live Manager, then choose Check Again.";
    const auto instructions = font.isEmpty()
                                  ? "collection-latex collection-latexrecommended collection-latexextra "
                                    "collection-fontsrecommended collection-pictures lm cm-super bibtex"
                                  : "cm-super";
    const auto accessible = "TeX Live packages";
    const auto copyLabel = "Copy Package Names";
#else
    const auto description =
        font.isEmpty() ? "To typeset the example on Ubuntu, run this command in Terminal."
                       : "Run this command in Terminal to install the missing font, then choose Check Again.";
    const auto instructions =
        font.isEmpty() ? "sudo apt install texlive-latex-base texlive-latex-recommended texlive-latex-extra "
                         "texlive-fonts-recommended texlive-pictures lmodern cm-super"
        : font == "ectt1000" ? "sudo apt install cm-super-minimal"
                             : "sudo apt install cm-super";
    const auto accessible = "Ubuntu installation command";
    const auto copyLabel = "Copy Command";
#endif
    auto guidance = paragraph(layout, description);
    auto command = new QPlainTextEdit;
    command->setObjectName("texCommand");
    command->setAccessibleName(accessible);
    command->setReadOnly(true);
    command->setFont(sourceFont());
    textPanel(command);
    command->setPlainText(instructions);
    command->setFixedHeight((font.isEmpty() ? 5 : 1) * command->fontMetrics().lineSpacing() + 26);
    layout->addWidget(command);
    auto actions = new QDialogButtonBox(QDialogButtonBox::Close);
    auto copy = actions->addButton(copyLabel, QDialogButtonBox::ActionRole);
    auto check = actions->addButton("Check Again", QDialogButtonBox::ActionRole);
    check->setObjectName("checkTeX");
#ifdef Q_OS_WIN
    auto download = getTeXLive(d);
    actions->addButton(download, QDialogButtonBox::ActionRole);
#else
    Q_UNUSED(guidance);
#endif
    auto refresh = [=] {
        const auto [tex, bib] = Support::texTools();
#ifdef Q_OS_WIN
        download->setVisible(!tex);
        command->setVisible(tex);
        copy->setVisible(tex);
        guidance->setText(tex ? description
                              : "Use the default TeX Live folder and the full installation. "
                                "When it finishes, choose Check Again.");
#endif
        status->setText(!font.isEmpty() ? "Missing TeX font · " + font
                        : tex && bib    ? "pdfLaTeX and BibTeX are installed"
                        : !tex && !bib  ? "Install TeX Live to preview PDFs"
                        : tex           ? "BibTeX is missing"
                                        : "pdfLaTeX is missing");
        return tex;
    };
    QObject::connect(copy, &QPushButton::clicked, d, [command, copy] {
        QApplication::clipboard()->setText(command->toPlainText());
        copy->setText("Copied");
    });
    QObject::connect(check, &QPushButton::clicked, d, [d, w, refresh] {
        if (refresh() && w && w->project.ready()) {
            d->accept();
            w->typeset(true);
        }
    });
    QObject::connect(actions, &QDialogButtonBox::rejected, d, &QDialog::reject);
    layout->addWidget(actions);
    refresh();
#ifdef Q_OS_WIN
    if (!download->isHidden())
        d->adjustSize();
#endif
    d->show();
}

void options(QMenu *menu, QWidget *owner, Window *w) {
    menu->addAction("Coset Guide", owner, [owner, w] { openGuide(owner, w); })->setObjectName("openGuide");
    if (auto l = Library::current())
        menu->addAction("Open Example Paper…", owner, [l, owner] { l->example(owner); });
    menu->addAction("TeX Live Setup…", owner,
                    [owner, w] {
                        setup(owner, w,
                              w ? Support::missingECFont(w->typesetter.report()["error"].toString())
                                : QString());
                    })
        ->setObjectName("setupTeX");
    menu->addSeparator();
    menu->addAction("Report a Problem…", owner, [owner, w] { problem(owner, w); })
        ->setObjectName("showReport");
    menu->addAction("Check for Updates…", owner, [owner] { CosetUpdate::check(owner); })
        ->setObjectName("checkForUpdates");
    menu->addAction("About Coset", owner, [owner] {
        QMessageBox::about(owner, "About Coset",
                           QString("Coset for %1 %2\n\nA local-first LaTeX editor for writing together.\n\n"
                                   "The mark aH represents a left coset of a subgroup H.")
                               .arg(Desktop::platform, QStringLiteral(COSET_VERSION)));
    });
}
} // namespace

#ifdef Q_OS_WIN
QPushButton *Support::getGit(QWidget *parent) {
    auto action = downloadPage(parent, "Get Git for Windows…", QUrl("https://gitforwindows.org/"));
    action->setObjectName("getGit");
    return action;
}
#endif

Support::TeXTools Support::texTools() {
    const auto report = diagnostic(nullptr);
    return {report["latex"].toBool(), report["bibtex"].toBool()};
}

QString Support::missingECFont(const QString &reason) {
    // pdfTeX reports a font and resolution when no scalable face or PK file is available.
    static const QRegularExpression ec(R"(\(file (ec[a-z]{2}[0-9]{4})\):\s*Font \1 at [0-9]+ not found\b)");
    return ec.match(reason).captured(1);
}

Support::TeXNotice::TeXNotice(Window *owner) : QWidget(owner->preview->viewport()), w(owner) {
    setObjectName("texNotice");
    hide();
    auto content = new QVBoxLayout(this);
    content->setContentsMargins(6, 6, 6, 6);
    content->setSpacing(8);
    content->addStretch();
    auto title = label("Install TeX Live to preview PDFs", true);
    auto font = title->font();
    if (font.pointSizeF() > 0) {
        font.setPointSizeF(font.pointSizeF() + 1);
        title->setFont(font);
    }
    detail = label("");
    for (auto line : {title, detail}) {
        line->setWordWrap(true);
        line->setAlignment(Qt::AlignCenter);
        content->addWidget(line);
    }
#ifdef Q_OS_WIN
    auto get = getTeXLive(this);
#else
    auto get = new QPushButton("TeX Live Setup…");
    connect(get, &QPushButton::clicked, this, [this] { setup(w, w); });
#endif
    get->setProperty("primary", true);
    auto retry = new QPushButton("Check Again");
    retry->setObjectName("retryTeX");
    auto actions = new QHBoxLayout;
    actions->setSpacing(8);
    actions->addStretch();
    actions->addWidget(retry);
    actions->addWidget(get);
    actions->addStretch();
    content->addLayout(actions);
    content->addStretch();
    connect(retry, &QPushButton::clicked, this, [this] {
        if (!texTools().latex) {
#ifdef Q_OS_WIN
            detail->setText("Coset couldn’t find pdfLaTeX. Use the default TeX Live installation folder.");
#else
            detail->setText("Coset couldn’t find pdfLaTeX. See TeX Live Setup for the installation command.");
#endif
            return;
        }
        hide();
        w->typeset(true);
        if (w->typesetter.busy())
            w->preview->buildActivity(Features::workspaceUI()["typesetting"].toString() + "…");
    });
    setupButton = new QPushButton("TeX Live Setup…", w->preview->viewport());
    setupButton->setObjectName("missingTeX");
    setupButton->hide();
    connect(setupButton, &QPushButton::clicked, this,
            [this] { setup(w, w, setupButton->property("missingFont").toString()); });
    // Let the notice wrap inside the viewport. Centering the entire
    // widget by its size hint can clip the second line in a narrow pane.
    auto layout = new QGridLayout(w->preview->viewport());
    layout->setContentsMargins(8, 10, 8, 16);
    layout->addWidget(this, 0, 0);
    layout->addWidget(setupButton, 0, 0, Qt::AlignBottom | Qt::AlignHCenter);
    for (auto widget : {static_cast<QWidget *>(this), static_cast<QWidget *>(setupButton)}) {
        connect(&w->typesetter, &Typesetter::preparing, widget, &QWidget::hide);
        connect(&w->typesetter, &Typesetter::completed, widget, &QWidget::hide);
    }
}

bool Support::TeXNotice::showFor(TeXTools tools, const QString &font) {
    // Keep an existing PDF visible and preserve the original error for a
    // missing font or bibliography tool on an otherwise working system.
    const bool firstRun = !tools.latex && w->preview->pageCount() == 0;
    if (firstRun && isHidden())
        detail->setText("You can keep writing while it installs.");
    setVisible(firstRun);
    setupButton->setProperty("missingFont", font);
    setupButton->setVisible(!firstRun && (!font.isEmpty() || !tools.latex || !tools.bibtex));
    return firstRun;
}

void Support::install(Window *w) {
    auto menu = w->menuBar()->addMenu("&Help");
    options(menu, w, w);
    menu->findChild<QAction *>("openGuide")->setShortcut(QKeySequence(Qt::Key_F1));
}
QToolButton *Support::projects(QWidget *owner) {
    auto button = tool(symbol("help"), "Help (F1)");
    button->setObjectName("projectHelp");
    auto menu = new QMenu(button);
    options(menu, owner, nullptr);
    button->setMenu(menu);
    button->setPopupMode(QToolButton::InstantPopup);
    new QShortcut(QKeySequence(Qt::Key_F1), owner, [owner] { openGuide(owner, nullptr); });
    return button;
}
