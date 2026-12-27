#include "review.h"
#include "coset_features.h"
#include "library.h"
#include "roster.h"
#include "ui.h"
#include "window.h"
#include "writing.h"
#include <QApplication>
#include <QComboBox>
#include <QCryptographicHash>
#include <QDateTime>
#include <QDialog>
#include <QDialogButtonBox>
#include <QDir>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QKeyEvent>
#include <QLineEdit>
#include <QListWidget>
#include <QMenu>
#include <QMenuBar>
#include <QMessageBox>
#include <QPainter>
#include <QPushButton>
#include <QRegularExpression>
#include <QScopedValueRollback>
#include <QScrollBar>
#include <QStandardItemModel>
#include <QStyledItemDelegate>
#include <QTabBar>
#include <QTextBrowser>
#include <QUuid>

using namespace CosetUi;

namespace {
const QJsonObject &discussionUI() {
    static const auto ui = Features::workspaceUI()["discussion"].toObject();
    return ui;
}

QString keyFor(const QJsonObject &row) {
    return row["id"].toString();
}
QJsonObject proposal(const QJsonObject &row) {
    return row["proposal"].toObject();
}
bool comment(const QJsonObject &row) {
    auto p = proposal(row);
    return p["original"] == p["replacement"];
}
QString name(const QJsonObject &note) {
    auto author = note["author"].toString();
    return author.isEmpty() ? QString("Local") : "@" + author;
}
QString stamp(const QJsonObject &row) {
    QJsonArray parts{row["version"],   row["round"],    row["state"],    row["replies"], row["reviewers"],
                     row["placement"], row["proposal"], row["conflict"], row["held"]};
    return QString::fromLatin1(QCryptographicHash::hash(QJsonDocument(parts).toJson(QJsonDocument::Compact),
                                                        QCryptographicHash::Sha256)
                                   .toHex());
}
QString word(const QJsonObject &row) {
    if (row["state"] == "open") {
        if (row["conflict"].toBool())
            return "Overlapping suggestions";
        if (!row.contains("start") && !row["diverged"].toBool())
            return "Source changed";
    }
    return row["title"].toString("Discussion");
}
QString excerpt(const QJsonObject &row) {
    auto p = proposal(row);
    auto s = p["note"].toObject()["text"].toString();
    if (s.isEmpty())
        s = p["replacement"].toString();
    if (s.isEmpty())
        s = p["original"].toString();
    return s.simplified();
}
QString summary(const QJsonObject &row, bool dark, const QJsonObject &comparison = {}) {
    auto p = proposal(row);
    auto esc = [](QString text) {
        return text.toHtmlEscaped().replace("\n", "<br>").replace("  ", " &nbsp;");
    };
    QString html;
    auto old = p["original"].toString(), replacement = p["replacement"].toString();
    if (!comparison.isEmpty()) {
        html += "<div><b>Original</b> &nbsp;" + esc(comparison["original"].toString()) + "</div>";
        int index = 0;
        for (auto item : comparison["options"].toArray()) {
            const auto option = item.toObject();
            auto author = esc(option["author"].toString());
            if (option["id"] == row["id"])
                author = "<b>" + author + "</b>";
            else
                author = "<a href='option:" + QString::number(index) + "'>" + author + "</a>";
            auto passage = option["text"].toString();
            html += "<div style='margin-top:4px'>" + author + " &nbsp;" +
                    (passage.isEmpty() ? QString("<i>Delete</i>") : esc(passage)) + "</div>";
            ++index;
        }
    } else if (!comment(row)) {
        if (!old.isEmpty())
            html += "<div style='color:" + QString(dark ? "#ff9891" : "#a63426") + "'><s>" + esc(old) +
                    "</s></div>";
        if (!replacement.isEmpty())
            html += "<div style='color:" + QString(dark ? "#71d69d" : "#176739") + "'>" + esc(replacement) +
                    "</div>";
    } else if (!row.contains("start") && !old.isEmpty())
        html += "<i>" + esc(old) + "</i>";
    auto note = [&](const QJsonObject &n, bool author) {
        auto text = n["text"].toString();
        if (text.isEmpty())
            return;
        html += "<div style='margin-top:3px'>";
        if (author)
            html += "<b>" + name(n).toHtmlEscaped() + "</b> &nbsp;";
        qsizetype start = 0;
        if (text.contains("@")) {
            const auto response = Features::call({{"feature", "mentions"}, {"text", text}});
            for (auto range : response["ranges"].toArray()) {
                const auto at = range.toObject();
                auto a = at["start"].toInt(), b = at["end"].toInt();
                if (a < start || b <= a || b > text.size())
                    continue;
                html += esc(text.mid(start, a - start)) +
                        "<b style='color:" + QString(dark ? "#8abbff" : "#245fa1") + "'>" +
                        esc(text.mid(a, b - a)) + "</b>";
                start = b;
            }
        }
        html += esc(text.mid(start)) + "</div>";
    };
    note(p["note"].toObject(), false);
    for (auto item : row["replies"].toArray())
        note(item.toObject(), true);
    if (!row["decision"].toString().isEmpty())
        html += "<div><i>" + row["decision"].toString().toHtmlEscaped() + "</i></div>";
    return html;
}

// Only the visual layout is custom. Keep item text and full descriptions
// available to assistive technology even if the sidebar is very narrow.
class ThreadItem final : public QStyledItemDelegate {
public:
    using QStyledItemDelegate::QStyledItemDelegate;
    enum { Title = Qt::UserRole + 1, Excerpt, Location, Unread, Direct, Replies };
    QSize sizeHint(const QStyleOptionViewItem &o, const QModelIndex &index) const override {
        return {120, index.data(Title).isValid() ? 3 * o.fontMetrics.height() + 28 : 54};
    }
    void paint(QPainter *p, const QStyleOptionViewItem &o, const QModelIndex &index) const override {
        p->save();
        if (!index.data(Title).isValid()) {
            p->setPen(secondary(o.palette));
            p->drawText(o.rect, Qt::AlignCenter, index.data().toString());
            p->restore();
            return;
        }
        const auto row = o.rect.adjusted(6, 2, -6, -2);
        paintSelection(p, row, o);
        const int line = o.fontMetrics.height();
        auto part = row.adjusted(12, 9, -10, 0);
        part.setHeight(line + 2);
        auto draw = [&](int role, QFont f, QColor color, Qt::TextElideMode mode) {
            p->setFont(f);
            p->setPen(color);
            p->drawText(part, Qt::AlignLeft | Qt::AlignVCenter,
                        p->fontMetrics().elidedText(index.data(role).toString(), mode, part.width()));
            part.translate(0, line + 3);
        };
        auto title = o.font;
        title.setWeight(QFont::DemiBold);
        auto count = index.data(Replies).toInt();
        if (count > 0) {
            const auto number = QString::number(count);
            const int size = o.fontMetrics.horizontalAdvance(number) + 22;
            p->setPen(secondary(o.palette));
            p->drawText(part, Qt::AlignVCenter | Qt::AlignRight, number);
            symbol("comment").paint(p, QRect(part.right() - size, part.center().y() - 7, 14, 14));
            part.setRight(part.right() - size - 5);
        }
        if (index.data(Direct).toBool()) {
            p->setPen(accent(o.palette));
            p->setFont(title);
            p->drawText(part, Qt::AlignVCenter | Qt::AlignLeft, "@");
            part.adjust(o.fontMetrics.horizontalAdvance("@") + 5, 0, 0, 0);
        } else if (index.data(Unread).toBool()) {
            p->setRenderHint(QPainter::Antialiasing);
            p->setPen(Qt::NoPen);
            p->setBrush(o.palette.highlight());
            p->drawEllipse(QPoint(part.left() + 4, part.center().y()), 4, 4);
            part.adjust(14, 0, 0, 0);
        }
        draw(Title, title, o.palette.text().color(), Qt::ElideRight);
        part.setLeft(row.left() + 12);
        part.setRight(row.right() - 10);
        draw(Excerpt, o.font, o.palette.text().color(), Qt::ElideRight);
        auto caption = o.font;
        if (caption.pointSizeF() > 0)
            caption.setPointSizeF(qMax(9., caption.pointSizeF() - .75));
        draw(Location, caption, secondary(o.palette), Qt::ElideMiddle);
        p->restore();
    }
};

class Composer final : public QPlainTextEdit {
public:
    using QPlainTextEdit::QPlainTextEdit;
    std::function<void()> submit, close;
    bool event(QEvent *e) override {
        if (e->type() == QEvent::ShortcutOverride || e->type() == QEvent::KeyPress) {
            auto k = static_cast<QKeyEvent *>(e);
            if (k->key() == Qt::Key_Return || k->key() == Qt::Key_Enter) {
                if (e->type() == QEvent::KeyPress && !k->isAutoRepeat()) {
                    if (k->modifiers().testFlag(Qt::ShiftModifier))
                        insertPlainText("\n");
                    else
                        submit();
                }
                e->accept();
                return true;
            }
            if (k->key() == Qt::Key_Escape) {
                if (e->type() == QEvent::KeyPress)
                    close();
                e->accept();
                return true;
            }
        }
        return QPlainTextEdit::event(e);
    }
};
} // namespace

namespace {
void offerMentions(Window *w, QToolButton *button, QPlainTextEdit *editor) {
    const auto account = w->project.access();
    const auto me = account["username"].toString(), room = account["room"].toString();
    if (me.isEmpty() || room.isEmpty())
        return;
    const auto branch = w->project.draft();
    auto menu = new QMenu(button);
    menu->setObjectName("coauthorChoices");
    QObject::connect(menu, &QMenu::aboutToHide, menu, &QMenu::deleteLater);
    auto library = Library::current();
    auto populate = [=](const QJsonObject &r) {
        if (!button->isVisible() || branch != w->project.draft())
            return;
        menu->clear();
        QStringList names;
        bool verified = r.contains("members");
        if (verified) {
            for (auto member : r["members"].toArray()) {
                const auto entry = member.toObject();
                if (!entry["pending"].toBool())
                    names.append(entry["username"].toString());
            }
        } else {
            names = w->people->names(branch);
            if (library)
                names.append(library->project(room).value("owner").toString());
            for (const auto &file : w->project.files())
                for (auto item : file.threads) {
                    const auto thread = item.toObject();
                    names.append(proposal(thread)["note"].toObject().value("author").toString());
                    for (const auto &group : {thread["replies"].toArray(), thread["reviewers"].toArray()})
                        for (auto note : group)
                            names.append(note.toObject().value("author").toString());
                }
        }
        names.removeAll(me);
        names = names.filter(QRegularExpression("^[a-z][a-z0-9_]{2,23}$"));
        names.removeDuplicates();
        names.sort();
        if (names.isEmpty())
            menu->addAction(verified ? "No other members" : "Type @username to mention someone offline")
                ->setEnabled(false);
        else if (!verified)
            menu->addSection("Recent writers");
        for (const auto &name : std::as_const(names)) {
            menu->addAction("@" + name, editor, [=] {
                if (w->project.draft() != branch || !editor->isVisible())
                    return;
                const auto old = editor->toPlainText();
                const auto updated = Features::call(
                    {{"feature", "mentions"}, {"op", "address"}, {"name", name}, {"text", old}});
                const auto next = updated["text"].toString(old);
                if (next != old) {
                    auto cursor = editor->textCursor();
                    cursor.select(QTextCursor::Document);
                    cursor.insertText(next);
                    editor->setTextCursor(cursor);
                }
                editor->setFocus();
            });
        }
        menu->adjustSize();
    };
    if (library && account["online"].toBool() && !account["paused"].toBool() && library->username() == me) {
        menu->addAction("Loading…")->setEnabled(false);
        library->directory("people", {{"room", room}}, menu, populate);
    } else
        populate({});
    menu->popup(button->mapToGlobal(QPoint(0, button->height())));
}
} // namespace

class Discussion final : public QFrame {
public:
    Discussion(ReviewPane *review, QString id, const QJsonObject &row, const QJsonObject &options,
               QWidget *parent)
        : QFrame(parent), owner(review), key(std::move(id)), snapshot(row), comparison(options),
          changed(review->changed(row)), reviewer(review->w->project.reviewer()),
          can(review->w->project.canAct()) {
        const auto p = proposal(row);
        const bool composing = row.isEmpty();
        const auto &ui = discussionUI();
        const auto composer = ui["composers"].toObject()[composing ? "comment" : "reply"].toObject();
        const bool open = composing || row["state"] == "open";
        setObjectName("discussion");
        setProperty("threadID", key);
        setFont(QApplication::font());
        setAutoFillBackground(true);
        setStyleSheet("QFrame#discussion { background:palette(window);border:1px solid "
                      "palette(midlight);border-radius:11px; } "
                      "QPlainTextEdit { background:palette(base);border:1px solid "
                      "palette(midlight);border-radius:7px;padding:4px; } "
                      "QPlainTextEdit:focus {border-color:palette(highlight);}");
        auto body = new QVBoxLayout(this);
        body->setContentsMargins(12, 8, 10, 10);
        body->setSpacing(6);
        auto top = new QHBoxLayout;
        top->setSpacing(7);
        const auto note = p["note"].toObject();
        const auto author = note["author"].toString();
        if (!composing && !author.isEmpty()) {
            auto avatar = label(author.left(1).toUpper(), true);
            avatar->setAlignment(Qt::AlignCenter);
            avatar->setFixedSize(24, 24);
            avatar->setStyleSheet(
                QString("color:white;background:%1;border-radius:12px;").arg(authorColor(author).name()));
            top->addWidget(avatar);
        }
        auto head = label(composing ? ui["newComment"].toString() : name(note), true);
        head->setSizePolicy(QSizePolicy::Preferred, QSizePolicy::Preferred);
        head->setMinimumWidth(0);
        top->addWidget(head);
        if (!composing) {
            auto time = QDateTime::fromMSecsSinceEpoch(note["time"].toInteger());
            head->setToolTip(
                Qt::convertFromPlainText(name(note) + " · " + time.toString("d MMM yyyy · HH:mm")));
            if (note["time"].toInteger() > 0 && comment(row) && word(row) == "Comment") {
                auto when = label(time.date() == QDate::currentDate() ? time.toString("HH:mm")
                                                                      : time.toString("d MMM"));
                when->setForegroundRole(QPalette::PlaceholderText);
                when->setMinimumWidth(0);
                top->addWidget(when);
            }
        }
        top->addStretch();
        if (!composing && word(row) != "Comment") {
            auto title = label(word(row));
            title->setToolTip(word(row));
            title->setMinimumWidth(0);
            top->addWidget(title);
        }
        auto hide = tool(symbol("close"), composing ? ui["closeDraft"].toString() : "Close thread");
        hide->setFixedSize(23, 23);
        top->addWidget(hide);
        auto collapse = [this] { owner->closeCard(key); };
        connect(hide, &QToolButton::clicked, this, collapse);
        body->addLayout(top);
        int height = 48;
        if (!composing) {
            text = new QTextBrowser;
            text->setFrameShape(QFrame::NoFrame);
            text->viewport()->setAutoFillBackground(false);
            text->setOpenLinks(false);
            text->setOpenExternalLinks(false);
            dark = palette().color(QPalette::Base).lightness() < 128;
            text->setObjectName("discussionBody");
            text->setHtml(summary(row, dark, comparison));
            connect(text, &QTextBrowser::anchorClicked, this, [this](const QUrl &url) {
                bool valid = false;
                int index = url.path().toInt(&valid);
                const auto options = comparison.value("options").toArray();
                if (url.scheme() != "option" || !valid || index < 0 || index >= options.size())
                    return;
                const auto target = keyFor(options.at(index).toObject());
                if (owner->w->project.thread(target).value("conflict").toBool())
                    owner->reveal(target);
            });
            text->document()->setDocumentMargin(1);
            text->document()->setTextWidth(qMax(150, owner->w->editor->viewport()->width() - 72));
            int h = qBound(23, qCeil(text->document()->size().height()) + 6, 133);
            text->setFixedHeight(h);
            body->addWidget(text);
            height += h + body->spacing();
            if (row["replies"].toArray().size() && comparison.isEmpty() && !changed)
                QTimer::singleShot(0, text, [this] {
                    text->verticalScrollBar()->setValue(text->verticalScrollBar()->maximum());
                });
        }
        auto bottom = new QHBoxLayout;
        bottom->setSpacing(5);
        auto action = [this, bottom](const QString &title, const QString &op) {
            auto b = new QPushButton(title);
            b->setObjectName(op);
            b->setAutoDefault(false);
            connect(b, &QPushButton::clicked, this, [this, op] { owner->submit(key, snapshot, op); });
            bottom->addWidget(b);
            return b;
        };
        if (!composing) {
            const auto controls = Features::call({{"feature", "discussionButtons"},
                                                  {"row", row},
                                                  {"reviewer", reviewer},
                                                  {"available", can},
                                                  {"changed", changed},
                                                  {"comparing", !comparison.isEmpty()},
                                                  {"hasDraft", owner->drafts.contains(key)}});
            const auto message = controls["notice"].toString();
            if (!message.isEmpty()) {
                auto notice = label(message);
                notice->setObjectName("reviewNotice");
                notice->setWordWrap(true);
                notice->setMinimumWidth(0);
                body->addWidget(notice);
                height += notice->heightForWidth(qMax(150, owner->w->editor->viewport()->width() - 72)) +
                          body->spacing();
            }
            const auto buttons = controls["buttons"].toArray();
            if (!open && !buttons.isEmpty()) {
                bottom->addStretch();
                height += 35;
            }
            for (const auto &value : buttons) {
                const auto spec = value.toObject();
                auto id = spec["id"].toString(), title = spec["title"].toString();
                QPushButton *button = nullptr;
                if (id == "latest") {
                    button = new QPushButton(title);
                    button->setObjectName("reviewLatest");
                    connect(button, &QPushButton::clicked, this,
                            [this] { owner->confirmReview(key, snapshot); });
                    bottom->addWidget(button);
                } else if (id == "reattach") {
                    button = new QPushButton(title);
                    button->setObjectName("reattach");
                    connect(button, &QPushButton::clicked, this, [this] { owner->reattach(key); });
                    bottom->addWidget(button);
                } else if (id == "accept") {
                    button = accept = action(title, "acceptSuggestion");
                } else if (id == "reject" || id == "rejectVersion" || id == "resolve") {
                    button = finish = action(title, "closeSuggestion");
                } else if (id == "reopenComment" || id == "reopenSuggestion") {
                    button = action(title, "reopenSuggestion");
                }
                if (button)
                    button->setEnabled(spec["enabled"].toBool());
            }
        }
        if (open) {
            editor = new Composer;
            editor->setObjectName(composing ? "commentComposer" : "replyComposer");
            editor->setAccessibleName(composer["title"].toString());
            editor->setPlaceholderText(composer["placeholder"].toString());
            editor->setTabChangesFocus(true);
            editor->setFixedHeight(composing ? 62 : 42);
            editor->setToolTip("Enter to send · Shift+Enter for a new line");
            editor->setPlainText(owner->drafts.value(key).toObject()["text"].toString());
            editor->moveCursor(QTextCursor::End);
            body->addWidget(editor);
            height += editor->height() + 2 * body->spacing() + 32;
            if (!owner->w->project.access().value("username").toString().isEmpty()) {
                auto mention = new QToolButton;
                mention->setText("@");
                mention->setObjectName("mention");
                mention->setAccessibleName("Mention a coauthor");
                mention->setToolTip("Mention a coauthor");
                mention->setAutoRaise(true);
                connect(mention, &QToolButton::clicked, this,
                        [this, mention] { offerMentions(owner->w, mention, editor); });
                top->insertWidget(top->count() - 1, mention);
            }
            bottom->addStretch();
            discard = new QPushButton(ui["discard"].toString());
            discard->setObjectName("discard");
            discard->setAutoDefault(false);
            bottom->addWidget(discard);
            connect(discard, &QPushButton::clicked, this, [this, composing] {
                if (composing)
                    owner->closeCard(key, true);
                else
                    editor->clear();
            });
            send = action(composer["title"].toString(), composing ? "propose" : "replySuggestion");
            send->setProperty("primary", true);
            editor->submit = [this] {
                if (send->isEnabled())
                    send->click();
            };
            editor->close = collapse;
            const int limit = ui["noteLimit"].toInt();
            const auto warning = composer["tooLong"].toString();
            auto update = [this, composing, limit, warning] {
                const auto value = editor->toPlainText();
                bool has = !value.isEmpty();
                bool tooLong = value.toUtf8().size() > limit;
                discard->setVisible(composing || has);
                send->setEnabled(can && !changed && !tooLong && !value.trimmed().isEmpty());
                send->setToolTip(tooLong ? warning : "Enter to send");
                send->setVisible(!changed && (composing || has || !finish));
                if (finish)
                    finish->setVisible(!has);
                if (accept)
                    accept->setVisible(!has);
            };
            connect(editor, &QPlainTextEdit::textChanged, this, [this, update] {
                // A compositor may finish an input-method event while retiring
                // the old box. Only the current composer owns this draft.
                if (owner->cards.value(key) != this || !owner->opened.contains(key))
                    return;
                update();
                owner->updateDraft(key, editor->toPlainText());
            });
            update();
        }
        body->addLayout(bottom);
        setMinimumWidth(0);
        desired = qMax(height, body->minimumSize().height() + 2);
    }
    void changeEvent(QEvent *event) override {
        QFrame::changeEvent(event);
        if (!text || event->type() != QEvent::PaletteChange)
            return;
        bool next = palette().color(QPalette::Base).lightness() < 128;
        if (next == dark)
            return;
        dark = next;
        const auto cursor = text->textCursor();
        int anchor = cursor.anchor(), end = cursor.position();
        auto scroll = text->verticalScrollBar()->value();
        text->setHtml(summary(snapshot, dark, comparison));
        auto restore = text->textCursor();
        restore.setPosition(anchor);
        restore.setPosition(end, QTextCursor::KeepAnchor);
        text->setTextCursor(restore);
        text->verticalScrollBar()->setValue(scroll);
    }
    QTextBrowser *text = nullptr;
    bool dark = false;
    ReviewPane *owner;
    QString key;
    QJsonObject snapshot, comparison;
    bool changed, reviewer, can;
    Composer *editor = nullptr;
    QPushButton *accept = nullptr, *finish = nullptr, *send = nullptr, *discard = nullptr;
    int desired = 0;
};

ReviewPane::ReviewPane(Window *window) : w(window) {
    auto layout = stack(this);
    QHBoxLayout *row;
    bar(layout, row);
    tabs = new QTabBar;
    tabs->setObjectName("discussionTabs");
    tabs->setDrawBase(false);
    tabs->setExpanding(true);
    const auto &ui = discussionUI();
    for (const auto &item : ui["tabs"].toArray()) {
        auto spec = item.toObject();
        tabs->setTabData(tabs->addTab(spec["title"].toString()), spec["id"].toString());
    }
    row->addWidget(tabs, 1);
    bar(layout, row);
    filter = new QComboBox;
    filter->setAccessibleName("Filter discussions");
    filter->setObjectName("discussionFilter");
    for (const auto &item : ui["filters"].toArray()) {
        auto spec = item.toObject();
        filter->addItem(spec["title"].toString(), spec["id"].toString());
    }
    filter->setMinimumWidth(80);
    filter->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Fixed);
    row->addWidget(filter, 1);
    showView = tool(symbol("suggest"), ui["showSuggestions"].toString());
    showView->setCheckable(true);
    showView->setObjectName("showSuggestions");
    row->addWidget(showView);
    auto composeButton = tool(symbol("comment"), ui["add"].toString());
    composeButton->setObjectName("compose");
    row->addWidget(composeButton);
    bar(layout, row);
    query = new QLineEdit;
    query->setObjectName("discussionSearch");
    query->setPlaceholderText(ui["search"].toString());
    query->setClearButtonEnabled(true);
    row->addWidget(query, 1);
    byAuthor = tool(symbol("filter"), ui["options"].toString());
    byAuthor->setObjectName("discussionScopes");
    byAuthor->setCheckable(true);
    row->addWidget(byAuthor);
    connect(byAuthor, &QToolButton::clicked, this, &ReviewPane::chooseFilter);
    list = new QListWidget;
    list->setObjectName("threadList");
    list->setFrameShape(QFrame::NoFrame);
    list->setItemDelegate(new ThreadItem(list));
    list->viewport()->setAutoFillBackground(false);
    list->setMouseTracking(true);
    list->setAccessibleName(ui["title"].toString());
    list->setVerticalScrollMode(QAbstractItemView::ScrollPerPixel);
    list->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    layout->addWidget(list, 1);
    w->addPanel("review", this);
    mode = w->writingMode;
    auto menu = w->menuBar()->addMenu("&" + ui["menu"].toString());
    menu->setObjectName("reviewMenu");
    toggle = mode->defaultAction();
    QHash<QString, QAction *> commands;
    for (const auto &row : ui["commands"].toArray()) {
        const auto spec = row.toObject();
        const auto id = spec["id"].toString();
        if (spec["separator"].toBool())
            menu->addSeparator();
        if (id == "suggest") {
            menu->addAction(toggle);
            continue;
        }
        auto item = menu->addAction(spec["title"].toString());
        item->setShortcut(QKeySequence(spec["shortcut"].toString()));
        commands.insert(id, item);
    }
    connect(toggle, &QAction::triggered, this, &ReviewPane::toggleMode);
    add = commands["reviewComment"];
    connect(add, &QAction::triggered, this, &ReviewPane::compose);
    composeButton->setToolTip(ui["add"].toString() + " (" +
                              add->shortcut().toString(QKeySequence::NativeText) + ")");
    connect(commands["suggestions"], &QAction::triggered, this, [this] { w->showPanel("review"); });
    auto collapse = commands["collapseDiscussions"];
    connect(collapse, &QAction::triggered, this, [this] {
        ++referenceCheck;
        for (auto key : QStringList(opened)) {
            if (drafts.contains(key) && drafts.value(key).toObject().value("text").toString().isEmpty()) {
                drafts.remove(key);
                dirty = true;
            }
        }
        opened.clear();
        activeKey.clear();
        reviewing.clear();
        clearCards();
        if (!save())
            w->feedback("Couldn’t save the drafts.");
        updateCards();
        refreshList();
        w->editor->setFocus();
    });
    collapse->setObjectName("collapseThreads");
    connect(commands["nextSuggestion"], &QAction::triggered, this, [this] { step(1); });
    connect(commands["previousSuggestion"], &QAction::triggered, this, [this] { step(-1); });
    auto readAll = commands["readDiscussions"];
    connect(readAll, &QAction::triggered, this, [this] {
        updateInbox(QJsonArray::fromStringList(unreadKeys.values()));
        refreshList();
    });
    readAll->setObjectName("readThreads");
    connect(menu, &QMenu::aboutToShow, this, [this, collapse, readAll] {
        collapse->setEnabled(!opened.isEmpty());
        readAll->setEnabled(!unreadKeys.isEmpty());
    });
    connect(composeButton, &QToolButton::clicked, this, &ReviewPane::compose);
    connect(showView, &QToolButton::clicked, &w->project, &Project::setSuggestionsVisible);
    connect(tabs, &QTabBar::currentChanged, this, [this] {
        const bool drafts = tab() == "drafts";
        resetFilter(drafts || query->property("drafts").toBool());
        query->setProperty("drafts", drafts);
        refreshList();
    });
    connect(query, &QLineEdit::textChanged, this, &ReviewPane::refreshList);
    connect(query, &QLineEdit::returnPressed, this, [this] {
        if (auto row = list->item(0); row && row->data(Qt::UserRole).isValid())
            reveal(row->data(Qt::UserRole).toString(), tab() == "drafts");
    });
    connect(filter, &QComboBox::currentIndexChanged, this, [this] {
        if (filter->currentData() == "mine")
            authorFilter.reset();
        refreshList();
    });
    connect(list, &QListWidget::itemClicked, this, [this](QListWidgetItem *item) {
        reveal(item->data(Qt::UserRole).toString(), tab() == "drafts");
    });
    connect(list, &QListWidget::itemActivated, this, [this](QListWidgetItem *item) {
        reveal(item->data(Qt::UserRole).toString(), tab() == "drafts");
    });
    connect(w->editor, &Editor::discussionClicked, this,
            [this](const QString &key) { reveal(key, false, false); });
    connect(w->editor, &Editor::markerClicked, this, [this](const QStringList &keys) {
        for (const auto &key : keys) {
            if (!opened.contains(key)) {
                reveal(key);
                return;
            }
        }
        if (!keys.isEmpty())
            closeCard(keys.contains(activeKey) ? activeKey : keys.first());
    });
    connect(&w->project, &Project::branchChanging, this, [this] {
        save();
        clearCards();
        opened.clear();
    });
    connect(&w->project, &Project::discussionsChanged, this, [this] { refreshTimer.start(0); });
    if (auto library = Library::current())
        connect(library, &Library::updated, this, [this] { refreshTimer.start(0); });
    connect(w, &Window::fileOpened, this, &ReviewPane::refresh);
    connect(&w->project, &Project::stateChanged, this, [this, composeButton] {
        const bool suggest = w->project.suggesting();
        showView->setChecked(w->project.showSuggestions());
        toggle->setChecked(suggest);
        const auto tip = Features::workspaceUI()[suggest ? "suggesting" : "editing"].toString();
        mode->setAccessibleName(tip);
        toggle->setToolTip(w->project.reviewer() ? "Suggesting as a reviewer"
                                                 : Features::hint(tip, "writingMode"));
        if (mode->property("suggest").isNull() || mode->property("suggest").toBool() != suggest) {
            mode->setProperty("suggest", suggest);
            toggle->setIcon(symbol(suggest ? "suggest" : "edit"));
            w->editor->newGroup();
        }
        add->setEnabled(w->project.canAct() && !w->activeId().isEmpty());
        composeButton->setEnabled(add->isEnabled());
    });
    refreshTimer.setSingleShot(true);
    saveTimer.setSingleShot(true);
    connect(&refreshTimer, &QTimer::timeout, this, &ReviewPane::refresh);
    connect(&saveTimer, &QTimer::timeout, this, [this] {
        if (!save())
            w->feedback("Couldn’t save your discussion draft.");
    });
}

void ReviewPane::toggleMode() {
    w->project.setSuggesting(!w->project.suggesting());
    w->showSource();
    w->editor->setFocus();
}

bool ReviewPane::save() {
    saveTimer.stop();
    if (dirty || notebook.retry()) {
        QJsonObject saved;
        for (auto i = drafts.constBegin(); i != drafts.constEnd(); ++i)
            if (!i.value().toObject().value("text").toString().isEmpty())
                saved[i.key()] = i.value();
        if (!notebook.write({{"drafts", saved}, {"seen", seen}}))
            return false;
        dirty = false;
    }
    return !notebook.pending();
}

void ReviewPane::read() {
    auto &project = w->project;
    if (!project.ready() || project.storage().isEmpty())
        return;
    QJsonObject data;
    QString warning;
    if (!notebook.select(project, data, warning, [this] {
            if (!save())
                w->feedback("Couldn’t save the previous drafts.");
        }))
        return;
    ++referenceCheck;
    branch = project.draft();
    dirty = false;
    clearCards();
    opened.clear();
    activeKey.clear();
    reviewing.clear();
    resetFilter(true);
    drafts = data["drafts"].toObject();
    seen = data["seen"].toObject();
    unreadKeys.clear();
    for (int i = 0; i < tabs->count(); ++i)
        if (tabs->tabData(i) == "drafts")
            tabs->setTabToolTip(i, notebook.persistent() ? "Private drafts on this computer"
                                                         : "Drafts are kept until this window closes");
    if (!warning.isEmpty())
        w->feedback(warning);
}

void ReviewPane::refresh() {
    if (!w->project.ready() || refreshing)
        return;
    QScopedValueRollback<bool> lock(refreshing, true);
    read();
    if (file != w->activeId()) {
        file = w->activeId();
        clearCards();
    }
    updateInbox();
    refreshList();
    updateCards();
}

QJsonObject ReviewPane::selection() const {
    auto f = w->project.file(w->activeId());
    if (!f || !f->source())
        return {};
    auto c = w->editor->textCursor();
    if (!c.hasSelection())
        c.select(QTextCursor::WordUnderCursor);
    int start = w->editor->rawPoint(c.selectionStart()), end = w->editor->rawPoint(c.selectionEnd());
    auto mark = w->project.mark(f->id, start, end);
    if (mark.isEmpty() || mark.contains("first") || mark.contains("last"))
        return {};
    const auto at = w->project.originalRange(f->id, mark);
    auto text = f->text.mid(start, end - start);
    if (at.isEmpty() || at["end"].toInt() - at["start"].toInt() != text.size() ||
        f->approved.mid(at["start"].toInt(), text.size()) != text || text.toUtf8().size() > 65536)
        return {};
    return {{"a", mark["a"]}, {"b", mark["b"]}, {"file", f->id}, {"original", text}};
}

void ReviewPane::addContext(QMenu *menu, QPoint point) {
    auto &project = w->project;
    const auto id = w->activeId();
    auto file = project.file(id);
    if (!project.canAct() || !file || !file->source())
        return;
    auto editor = w->editor;
    const int pos = editor->rawPoint(editor->cursorForPosition(point).position());
    auto key = editor->markup.hit(point);
    if (key.isEmpty()) {
        for (auto item : file->threads) {
            const auto row = item.toObject();
            const auto at = row["shown"].toObject();
            if (row["state"] != "open" || at.isEmpty() || (!comment(row) && !project.showSuggestions()))
                continue;
            const int first = at["start"].toInt(), last = at["end"].toInt();
            if (first <= pos && pos <= last) {
                key = keyFor(row);
                break;
            }
        }
    }
    const auto before = menu->actions().value(0);
    const auto shown = project.draft();
    auto add = [this, menu, before, id, shown](QString title, QString name, std::function<void()> invoke) {
        auto action = new QAction(title, menu);
        action->setObjectName(name);
        connect(action, &QAction::triggered, this, [this, id, shown, invoke] {
            if (w->activeId() == id && shown == w->project.draft() && w->project.canAct())
                invoke();
        });
        menu->insertAction(before, action);
    };
    if (key.isEmpty()) {
        add(discussionUI()["add"].toString() + "…", "newComment", [this, editor, source = file->text, pos] {
            if (editor->source() != source) {
                w->feedback("The source changed. Select the passage again.");
                return;
            }
            const auto cursor = editor->textCursor();
            if (!cursor.hasSelection() || editor->rawPoint(cursor.selectionStart()) > pos ||
                editor->rawPoint(cursor.selectionEnd()) < pos)
                editor->selectRaw(pos, pos);
            compose();
        });
    } else {
        const auto row = project.thread(key);
        if (!project.reviewer() && !changed(row) && !drafts.contains(key)) {
            if (!comment(row) && !row["held"].toBool() && row.contains("start"))
                add("Accept Suggestion", "acceptInline",
                    [this, key, row] { submit(key, row, "acceptSuggestion"); });
            add(comment(row) ? "Resolve Comment" : "Reject Suggestion", "closeInline",
                [this, key, row] { submit(key, row, "closeSuggestion"); });
        }
        add("View Discussion…", "viewInline", [this, key] { reveal(key); });
    }
    menu->insertSeparator(before);
}

void ReviewPane::compose() {
    if (!w->project.canAct())
        return;
    read();
    w->showSource();
    if (auto f = w->project.file(w->activeId())) {
        const auto cursor = w->editor->textCursor();
        const int a = w->editor->rawPoint(cursor.selectionStart());
        const int b = w->editor->rawPoint(cursor.selectionEnd());
        for (auto item : f->threads) {
            const auto row = item.toObject();
            const auto at = row["shown"].toObject();
            if (!row["highlight"].toBool() || at.isEmpty())
                continue;
            const auto first = at["start"].toInt(), last = at["end"].toInt();
            if ((a == b && a >= first && a <= last) || (a < last && first < b)) {
                reveal(keyFor(row), true);
                return;
            }
        }
    }
    auto at = selection();
    if (at.isEmpty()) {
        w->feedback("Choose a passage in the original text, or reply to its suggestion.");
        return;
    }
    for (auto entry = drafts.constBegin(); entry != drafts.constEnd(); ++entry) {
        const auto prior = entry.value().toObject();
        if (entry.key().startsWith("draft-") && prior["file"] == at.value("file") &&
            prior["a"] == at.value("a") && prior["b"] == at.value("b") &&
            prior["original"] == at.value("original")) {
            reveal(entry.key(), true);
            return;
        }
    }
    auto key = "draft-" + QUuid::createUuid().toString(QUuid::WithoutBraces);
    drafts.insert(key, at);
    reveal(key, true);
}

QJsonObject ReviewPane::range(const QString &key) const {
    if (!key.startsWith("draft-"))
        return w->project.thread(key)["shown"].toObject();
    const auto draft = drafts.value(key).toObject();
    auto f = w->project.file(draft["file"].toString());
    if (!f)
        return {};
    auto pos = w->project.originalRange(f->id, draft);
    int start = pos["start"].toInt(-1), end = pos["end"].toInt(-1);
    if (start < 0 || end < start || f->approved.mid(start, end - start) != draft["original"].toString())
        return {};
    const auto check = w->project.originalMark(f->id, start, end);
    if (check.value("a") != draft["a"] || check.value("b") != draft["b"])
        return {};
    return w->project.resolve(f->id, draft);
}

void ReviewPane::reveal(const QString &key, bool focus, bool navigate) {
    if (key.isEmpty())
        return;
    const auto row = w->project.thread(key);
    const auto draft = drafts.value(key).toObject();
    auto target = (row.isEmpty() ? draft : row)["file"].toString();
    if (target.isEmpty())
        return;
    w->showSource();
    if (w->activeId() != target && w->project.file(target))
        w->openFile(target);
    auto at = range(key);
    activeKey = key;
    if (!row.isEmpty()) {
        if (!reviewing.contains(key))
            reviewing.insert(key, row["version"].toString());
        if (!changed(row))
            markRead(key);
    }
    if (at.isEmpty() || target != w->activeId() ||
        (!draft.isEmpty() && !row.isEmpty() && row["state"] != "open" && focus)) {
        openDetached(key);
        return;
    }
    if (!opened.contains(key))
        opened.append(key);
    if (navigate) {
        auto pos = at["end"].toInt();
        w->editor->selectRaw(pos, pos);
        w->editor->centerCursor();
    }
    updateCards();
    if (auto card = cards.value(key)) {
        if (auto text = card->editor; text && (focus || row.isEmpty() || !draft.isEmpty()))
            text->setFocus();
    }
    refreshList();
}
bool ReviewPane::changed(const QJsonObject &row) const {
    if (row.isEmpty() || row["state"] != "open")
        return false;
    const auto key = keyFor(row);
    const auto author = proposal(row).value("note").toObject().value("author").toString();
    if (reviewing.contains(key) &&
        (comment(row) || author != w->project.access().value("username").toString()) &&
        reviewing.value(key) != row["version"].toString())
        return true;
    const auto draft = drafts.value(key).toObject();
    return !draft.isEmpty() && (draft["version"] != row["version"] || draft["round"] != row["round"]);
}

void ReviewPane::confirmReview(const QString &key, const QJsonObject &row) {
    if (branch != w->project.draft() || stamp(w->project.thread(key)) != stamp(row))
        return;
    reviewing.insert(key, row["version"].toString());
    if (drafts.contains(key)) {
        auto draft = drafts.value(key).toObject();
        draft.insert("version", row["version"]);
        draft.insert("round", row["round"]);
        drafts[key] = draft;
        dirty = true;
        saveTimer.start(240);
    }
    reveal(key);
}

void ReviewPane::chooseFilter() {
    QMenu menu(this);
    auto people = menu.addMenu("Author");
    auto files = menu.addMenu("File");
    QSet<QString> writers;
    for (const auto &f : w->project.files()) {
        if (f.threads.isEmpty())
            continue;
        auto file = files->addAction(QString(f.path).replace("&", "&&"));
        file->setCheckable(true);
        file->setChecked(fileFilter == f.id);
        connect(file, &QAction::triggered, this, [this, key = f.id](bool checked) {
            fileFilter = checked ? std::optional(key) : std::nullopt;
        });
        for (auto item : f.threads)
            writers.insert(proposal(item.toObject()).value("note").toObject().value("author").toString());
    }
    auto names = writers.values();
    names.sort(Qt::CaseInsensitive);
    for (const auto &username : names) {
        auto author = people->addAction(username.isEmpty() ? "Local" : "@" + username);
        author->setCheckable(true);
        author->setChecked(authorFilter == username);
        connect(author, &QAction::triggered, this, [this, username](bool checked) {
            authorFilter = checked ? std::optional(username) : std::nullopt;
            if (filter->currentData() == "mine")
                filter->setCurrentIndex(filter->findData("all"));
        });
    }
    people->setEnabled(!people->isEmpty());
    files->setEnabled(!files->isEmpty());
    menu.addSeparator();
    menu.addAction(discussionUI()["clear"].toString(), this, [this] { resetFilter(false); });
    menu.exec(byAuthor->mapToGlobal(QPoint(0, byAuthor->height())));
    refreshList();
}

QString ReviewPane::tab() const {
    return tabs->tabData(tabs->currentIndex()).toString();
}

void ReviewPane::resetFilter(bool clearQuery) {
    QSignalBlocker choices(filter), field(query);
    authorFilter.reset();
    fileFilter.reset();
    filter->setCurrentIndex(filter->findData("all"));
    if (clearQuery)
        query->clear();
}

QJsonObject ReviewPane::order(int direction) const {
    QJsonArray rows, ids;
    QJsonObject paths, lines, receipts;
    for (const auto &f : w->project.files()) {
        ids.append(f.id);
        paths[f.id] = f.path;
        QMultiMap<int, QString> positions;
        for (auto item : f.threads) {
            rows.append(item);
            if (direction)
                continue;
            const auto row = item.toObject();
            const auto key = keyFor(row);
            if (unreadKeys.contains(key) && seen.contains(key))
                receipts.insert(key, seen.value(key));
            const int start = row["shown"].toObject().value("start").toInt(-1);
            if (start >= 0 && start <= f.text.size())
                positions.insert(start, key);
        }
        // Keep document text on the native side. Scan each file at most once.
        int prior = 0, line = 1;
        for (auto it = positions.cbegin(); it != positions.cend(); ++it) {
            line += QStringView(f.text).sliced(prior, it.key() - prior).count('\n');
            prior = it.key();
            lines.insert(it.value(), line);
        }
    }
    const bool reset = tab() == "drafts";
    QJsonObject request{{"feature", "reviewList"},
                        {"rows", rows},
                        {"paths", paths},
                        {"lines", lines},
                        {"seen", receipts},
                        {"files", ids},
                        {"master", w->project.mainId()},
                        {"name", w->project.access().value("username").toString()},
                        {"unread", QJsonArray::fromStringList(unreadKeys.values())},
                        {"tab", reset ? "open" : tab()},
                        {"choice", reset ? "all" : filter->currentData().toString()},
                        {"query", reset ? QString() : query->text()},
                        {"step", direction}};
    if (!reset && authorFilter)
        request["author"] = *authorFilter;
    if (!reset && fileFilter)
        request["file"] = *fileFilter;
    if (!activeKey.isEmpty())
        request["focused"] = activeKey;
    if (direction) {
        request["active"] = w->activeId();
        request["at"] = w->editor->rawPoint(w->editor->textCursor().selectionStart());
    }
    return Features::call(request);
}

void ReviewPane::step(int direction) {
    const auto key = order(direction).value("next").toString();
    if (key.isEmpty()) {
        w->showPanel("review");
        return;
    }
    reveal(key);
}

void ReviewPane::clearCards() {
    for (auto card : std::as_const(cards)) {
        card->hide();
        card->deleteLater();
    }
    cards.clear();
    w->editor->markup.set({});
    w->editor->setCards({});
    w->editor->decorate("threads", {});
}

void ReviewPane::updateCards() {
    const auto active = w->project.file(w->activeId());
    if (!active) {
        clearCards();
        return;
    }
    QList<Editor::Decoration> marks;
    QList<ReviewMarkup::Mark> labels;
    for (auto v : active->threads) {
        const auto row = v.toObject();
        auto pos = row["shown"].toObject();
        if (row["state"] != "open" || pos.isEmpty() || (!comment(row) && !w->project.showSuggestions()))
            continue;
        auto ink = comment(row)               ? QColor("#c18c19")
                   : row["conflict"].toBool() ? QColor("#bd5953")
                                              : QColor("#278567");
        marks.append({pos["start"].toInt(), pos["end"].toInt(), ink, keyFor(row)});
        const auto deleted =
            row["highlight"].toBool() ? proposal(row).value("original").toString() : QString();
        labels.append({pos["start"].toInt(), keyFor(row), deleted, opened.contains(keyFor(row))});
    }
    w->editor->markup.set(std::move(labels));
    w->editor->decorate("threads", marks);
    QList<Editor::Card> layout;
    QSet<QString> visible;
    for (auto &id : std::as_const(opened)) {
        const auto row = w->project.thread(id);
        const auto draft = drafts.value(id).toObject();
        const auto target = row.isEmpty() ? draft["file"] : row["file"];
        if (target != active->id)
            continue;
        auto pos = range(id);
        if (pos.isEmpty())
            continue;
        visible.insert(id);
        auto card = cards.value(id);
        bool focus = false;
        int position = 0, anchor = 0;
        QJsonObject comparison;
        if (row["conflict"].toBool()) {
            const auto result = Features::call({{"feature", "reviewCompare"},
                                                {"id", id},
                                                {"source", active->approved},
                                                {"rows", active->threads}});
            if (result.contains("options"))
                comparison = result;
        }
        if (card && (card->can != w->project.canAct() || card->reviewer != w->project.reviewer() ||
                     card->comparison != comparison || card->changed != changed(row) ||
                     stamp(row) != stamp(card->snapshot) ||
                     row.contains("start") != card->snapshot.contains("start") ||
                     card->snapshot.value("diverged") != row["diverged"])) {
            focus = card->editor && w->focusWidget() == card->editor;
            if (focus) {
                position = card->editor->textCursor().position();
                anchor = card->editor->textCursor().anchor();
            }
            card->hide();
            card->deleteLater();
            card = nullptr;
        }
        if (!card) {
            card = new Discussion(this, id, row, comparison, w->editor->viewport());
            cards.insert(id, card);
        }
        layout.append({pos["end"].toInt(), card->desired, card});
        if (focus && card->editor) {
            card->editor->setFocus();
            auto cursor = card->editor->textCursor();
            auto end = card->editor->document()->characterCount() - 1;
            cursor.setPosition(qMin(end, anchor));
            cursor.setPosition(qMin(end, position), QTextCursor::KeepAnchor);
            card->editor->setTextCursor(cursor);
        }
    }
    for (auto id : cards.keys())
        if (!visible.contains(id)) {
            auto card = cards.take(id);
            card->hide();
            card->deleteLater();
        }
    w->editor->setCards(layout);
}

void ReviewPane::updateDraft(const QString &key, const QString &text) {
    auto entry = drafts.value(key).toObject();
    if (!key.startsWith("draft-")) {
        const auto row = w->project.thread(key);
        if (entry.isEmpty()) {
            entry["file"] = row["file"];
            entry["version"] = row["version"];
            entry["round"] = row["round"];
        }
    }
    if (text.isEmpty() && !key.startsWith("draft-"))
        drafts.remove(key);
    else {
        entry["text"] = text;
        entry["time"] = QDateTime::currentMSecsSinceEpoch();
        drafts[key] = entry;
    }
    dirty = true;
    saveTimer.start(240);
    if (tab() == "drafts")
        refreshList();
}

void ReviewPane::closeCard(const QString &key, bool discard) {
    ++referenceCheck;
    opened.removeAll(key);
    reviewing.remove(key);
    if (activeKey == key)
        activeKey.clear();
    if (auto card = cards.value(key); card && card->editor)
        card->editor->disconnect(card);
    if (discard || drafts.value(key).toObject()["text"].toString().isEmpty()) {
        if (drafts.contains(key)) {
            drafts.remove(key);
            dirty = true;
        }
    }
    if (!save())
        w->feedback("Couldn’t save changes to the draft.");
    updateCards();
    refreshList();
    w->editor->setFocus();
}

void ReviewPane::checkReferences(const QString &key, const QJsonObject &row) {
    const auto request = ++referenceCheck;
    const auto context = branch;
    const auto source = w->project.paper();
    auto job = source;
    job["feature"] = "pendingDefinitions";
    job["row"] = row;
    const auto current = [this, source, request, context, row, key] {
        if (request != referenceCheck || !opened.contains(key))
            return false;
        if (!w->project.canAct() || w->project.draft() != context ||
            w->activeId() != row["file"].toString() || w->project.paper() != source) {
            w->feedback("The paper changed. Review the suggestion again.");
            return false;
        }
        return true;
    };
    Features::run(this, job, [=, this](const QJsonObject &response) {
        if (!current())
            return;
        if (response.contains("error")) {
            w->feedback(response["error"].toString());
            return;
        }
        const auto entries = response["keys"].toArray();
        if (entries.isEmpty()) {
            submit(key, row, "acceptSuggestion", true);
            return;
        }
        auto warning = new QMessageBox(QMessageBox::Warning, "Review References",
                                       entries.size() == 1 ? "This reference depends on another suggestion."
                                                           : "These references depend on other suggestions.",
                                       QMessageBox::Cancel, w);
        warning->setTextFormat(Qt::PlainText);
        warning->setAttribute(Qt::WA_DeleteOnClose);
        warning->setObjectName("pendingDefinitions");
        QStringList details;
        for (auto item : entries) {
            const auto entry = item.toObject();
            if (details.size() == 4) {
                details << QString("And %1 more").arg(entries.size() - 4);
                break;
            }
            details << entry["kind"].toString() + " “" + entry["name"].toString().left(80) + "”";
        }
        warning->setInformativeText(
            details.join("\n") +
            "\n\nAccepting this edit alone would leave unresolved references in the approved paper.");
        auto inspect = warning->addButton("Show in References", QMessageBox::ActionRole);
        auto accept = warning->addButton("Accept This Edit Only", QMessageBox::AcceptRole);
        inspect->setObjectName("inspectDefinition");
        accept->setObjectName("acceptOnly");
        warning->setDefaultButton(inspect);
        connect(accept, &QPushButton::clicked, this, [=, this] {
            if (current())
                submit(key, row, "acceptSuggestion", true);
        });
        connect(inspect, &QPushButton::clicked, this, [=, this] {
            if (!current())
                return;
            w->project.setSuggestionsVisible(true);
            w->writing->inspectKey(entries.first().toObject().value("name").toString());
        });
        warning->open();
    });
}

void ReviewPane::submit(const QString &key, const QJsonObject &row, QString action, bool checked) {
    if (!w->project.canAct() || w->project.draft() != branch)
        return;
    const auto draft = drafts.value(key).toObject();
    const auto text = draft["text"].toString().trimmed();
    if ((action == "propose" || action == "replySuggestion") &&
        draft["text"].toString().toUtf8().size() > discussionUI()["noteLimit"].toInt()) {
        auto kind = action == "propose" ? "comment" : "reply";
        w->feedback(discussionUI()["composers"].toObject()[kind].toObject()["tooLong"].toString());
        return;
    }
    QJsonObject cmd{{"op", action}, {"id", w->activeId()}};
    if (action == "propose") {
        if (text.isEmpty() || draft["file"] != w->activeId() || range(key).isEmpty()) {
            w->feedback("The passage changed. Choose a new selection first.");
            return;
        }
        cmd["a"] = draft["a"];
        cmd["b"] = draft["b"];
        cmd["original"] = draft["original"];
        cmd["replacement"] = draft["original"];
        cmd["comment"] = text;
    } else {
        auto current = w->project.thread(key);
        if (current.value("file") != w->activeId() || stamp(current) != stamp(row) || changed(current) ||
            (action == "acceptSuggestion" &&
             (current.value("held").toBool() || !current.contains("start")))) {
            w->feedback("Review the latest version first.");
            refresh();
            return;
        }
        cmd["thread"] = key;
        cmd["version"] = row["version"];
        cmd["round"] = row["round"];
        if (action == "replySuggestion") {
            if (text.isEmpty())
                return;
            if (draft["version"] != row["version"] || draft["round"] != row["round"]) {
                if (QMessageBox::question(
                        w, "Discussion changed", "Send your draft as a reply to the latest version?",
                        QMessageBox::Yes | QMessageBox::Cancel, QMessageBox::Cancel) != QMessageBox::Yes)
                    return;
                if (stamp(w->project.thread(key)) != stamp(row))
                    return;
            }
            cmd["comment"] = text;
        } else if (!text.isEmpty()) {
            w->feedback("Send or discard your reply first.");
            return;
        }
    }
    if (!checked && action == "acceptSuggestion") {
        const auto active = w->project.file(w->activeId());
        const auto suffix = active ? QFileInfo(active->path).suffix().toLower() : QString();
        if (suffix == "tex" || suffix == "ltx") {
            for (const auto &file : w->project.files())
                for (auto item : file.threads) {
                    const auto other = item.toObject();
                    if (other["id"] != key && other["state"] == "open" && !comment(other)) {
                        checkReferences(key, row);
                        return;
                    }
                }
        }
    }
    const auto result = w->project.apply(cmd);
    if (result.contains("error")) {
        w->feedback(result["error"].toString());
        return;
    }
    QString next = action == "propose" ? result["id"].toString() : key;
    markRead(next);
    closeCard(key, true);
    if (action == "propose" || action == "replySuggestion" || action == "reopenSuggestion")
        reveal(next, false, false);
}

bool ReviewPane::unread(const QJsonObject &row) const {
    return unreadKeys.contains(keyFor(row));
}
QJsonArray ReviewPane::followUps() const {
    QJsonArray result;
    for (const auto &file : w->project.files()) {
        for (auto raw : file.threads) {
            const auto row = raw.toObject();
            if (!unread(row) && (comment(row) || row["state"] != "open"))
                continue;
            const auto text = excerpt(row);
            auto title = file.path + "   ·   " + word(row) + "   " + text.simplified().left(60);
            result.append(QJsonObject{{"thread", row}, {"title", title}, {"text", text}});
        }
    }
    return result;
}
void ReviewPane::markRead(const QString &key) {
    if (!key.isEmpty())
        updateInbox({key});
}

void ReviewPane::updateInbox(const QJsonArray &read) {
    QJsonArray rows;
    for (const auto &file : w->project.files())
        for (auto item : file.threads)
            rows.append(item);
    if (rows.isEmpty()) {
        unreadKeys.clear();
        return;
    }
    const auto result = Features::call({{"feature", "reviewInbox"},
                                        {"name", w->project.access().value("username").toString()},
                                        {"rows", rows},
                                        {"seen", seen},
                                        {"read", read}});
    if (result.contains("error"))
        return;
    unreadKeys.clear();
    for (auto id : result["unread"].toArray())
        unreadKeys.insert(id.toString());
    const auto receipts = result["read"].toObject();
    for (auto it = receipts.constBegin(); it != receipts.constEnd(); ++it) {
        if (seen.value(it.key()) == it.value())
            continue;
        seen.insert(it.key(), it.value());
        dirty = true;
        saveTimer.start(250);
    }
}

void ReviewPane::refreshList() {
    const bool privateDrafts = tab() == "drafts";
    const auto count = unreadKeys.size();
    QString selection;
    if (list->currentItem())
        selection = list->currentItem()->data(Qt::UserRole).toString();
    auto scroll = list->verticalScrollBar()->value();
    QSignalBlocker lock(list);
    list->clear();
    const auto &ui = discussionUI();
    const bool account = !w->project.access().value("username").toString().isEmpty();
    const auto choices = ui["filters"].toArray();
    if (auto model = qobject_cast<QStandardItemModel *>(filter->model()))
        for (int i = 0; i < choices.size(); ++i) {
            const auto info = choices.at(i).toObject();
            const bool enabled =
                (account || !info["account"].toBool()) && (tab() != "closed" || info["closed"].toBool());
            model->item(i)->setEnabled(enabled);
            if (!enabled && filter->currentIndex() == i)
                resetFilter(false);
        }
    filter->setVisible(!privateDrafts);
    const auto placeholder = ui[privateDrafts ? "searchDrafts" : "search"].toString();
    query->setPlaceholderText(placeholder);
    query->setAccessibleName(placeholder);
    const bool filtered = authorFilter || fileFilter;
    byAuthor->setChecked(filtered);
    byAuthor->setVisible(!privateDrafts);
    QStringList activeFilters;
    if (authorFilter)
        activeFilters << (authorFilter->isEmpty() ? QString("Local") : "@" + *authorFilter);
    if (fileFilter) {
        const auto f = w->project.file(*fileFilter);
        activeFilters << (f ? f->path : "Source unavailable");
    }
    byAuthor->setToolTip(filtered ? Qt::convertFromPlainText(activeFilters.join(" · "))
                                  : ui["options"].toString());
    QJsonObject presentation;
    if (privateDrafts) {
        QJsonArray rows;
        for (auto i = drafts.constBegin(); i != drafts.constEnd(); ++i) {
            const auto d = i.value().toObject();
            const auto *f = w->project.file(d["file"].toString());
            QJsonObject row{{"id", i.key()},
                            {"reply", !i.key().startsWith("draft-")},
                            {"text", d["text"]},
                            {"time", d["time"]}};
            if (f)
                row["path"] = f->path;
            rows.append(row);
        }
        presentation =
            Features::call({{"feature", "discussionDrafts"}, {"drafts", rows}, {"query", query->text()}});
    } else {
        presentation = order();
    }
    QMultiMap<qint64, QListWidgetItem *> sorted;
    for (const auto &v : presentation["rows"].toArray()) {
        const auto row = v.toObject();
        auto item = new QListWidgetItem;
        const auto title = row["title"].toString(), location = row["location"].toString();
        const auto text = row["snippet"].toString().simplified();
        const bool direct = row["direct"].toBool(), fresh = row["unread"].toBool();
        item->setData(Qt::UserRole, row["id"].toString());
        item->setText(title + "\n" + text);
        item->setData(ThreadItem::Title, title);
        item->setData(ThreadItem::Location, location);
        item->setData(ThreadItem::Excerpt, text);
        item->setData(ThreadItem::Unread, fresh);
        item->setData(ThreadItem::Direct, direct);
        item->setData(ThreadItem::Replies, row["replies"].toInt());
        item->setData(Qt::AccessibleDescriptionRole, (direct  ? "Unread mention · "
                                                      : fresh ? "Unread · "
                                                              : "") +
                                                         location);
        item->setToolTip(Qt::convertFromPlainText(location + "\n" + text));
        sorted.insert(privateDrafts ? -row["time"].toInteger() : sorted.size(), item);
    }
    for (auto item : std::as_const(sorted)) {
        list->addItem(item);
        if (item->data(Qt::UserRole) == (activeKey.isEmpty() ? selection : activeKey))
            list->setCurrentItem(item);
    }
    list->verticalScrollBar()->setValue(scroll);
    if (!list->count()) {
        auto item = new QListWidgetItem(presentation["empty"].toString("Couldn’t load discussions"), list);
        item->setFlags(Qt::NoItemFlags);
        item->setSizeHint(QSize(0, 54));
        item->setTextAlignment(Qt::AlignCenter);
    }
    int open = 0;
    for (const auto &file : w->project.files())
        for (const auto &thread : file.threads)
            if (thread.toObject()["state"] == "open")
                ++open;
    w->panelIndicator("review", open, count, 0);
}

void ReviewPane::openDetached(const QString &key) {
    const auto row = w->project.thread(key);
    const auto draft = drafts.value(key).toObject();
    QDialog dialog(w);
    dialog.setWindowTitle(row.isEmpty() ? "Draft" : word(row));
    auto layout = new QVBoxLayout(&dialog);
    auto info = label("The original passage is no longer available.");
    info->setWordWrap(true);
    layout->addWidget(info);
    auto details = new QTextBrowser;
    details->setOpenLinks(false);
    details->setHtml(summary(row, palette().color(QPalette::Base).lightness() < 128));
    if (!row.isEmpty())
        layout->addWidget(details);
    auto edit = new QPlainTextEdit;
    edit->setPlainText(draft["text"].toString());
    layout->addWidget(edit);
    edit->setVisible(!draft.isEmpty());
    auto buttons = new QDialogButtonBox(QDialogButtonBox::Close);
    layout->addWidget(buttons);
    connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
    if (!draft.isEmpty()) {
        auto discard =
            buttons->addButton(discussionUI()["discard"].toString(), QDialogButtonBox::DestructiveRole);
        connect(discard, &QPushButton::clicked, &dialog, [&] {
            closeCard(key, true);
            dialog.accept();
        });
        connect(edit, &QPlainTextEdit::textChanged, &dialog, [&] { updateDraft(key, edit->toPlainText()); });
    }
    const auto file = (row.isEmpty() ? draft : row)["file"].toString();
    if (file == w->activeId() &&
        (key.startsWith("draft-") || (comment(row) && row["state"] == "open" && !w->project.reviewer()))) {
        auto attach = buttons->addButton("Attach to Selection", QDialogButtonBox::ActionRole);
        attach->setEnabled(w->editor->textCursor().hasSelection());
        connect(attach, &QPushButton::clicked, &dialog, [&] {
            dialog.accept();
            reattach(key);
        });
    }
    if (changed(row)) {
        auto confirm = buttons->addButton("Review Latest", QDialogButtonBox::ActionRole);
        connect(confirm, &QPushButton::clicked, &dialog, [&] {
            dialog.accept();
            confirmReview(key, row);
        });
    } else if (!row.isEmpty() && row["state"] == "open" && !w->project.reviewer() && draft.isEmpty()) {
        auto end = buttons->addButton(comment(row) ? "Resolve" : "Reject", QDialogButtonBox::ActionRole);
        connect(end, &QPushButton::clicked, &dialog, [&] {
            dialog.accept();
            submit(key, row, "closeSuggestion");
        });
    }
    dialog.resize(500, 290);
    dialog.exec();
}
void ReviewPane::reattach(const QString &key) {
    auto info = selection();
    if (info.isEmpty() || info["original"].toString().isEmpty()) {
        w->feedback("Select the passage first.");
        return;
    }
    if (key.startsWith("draft-")) {
        info["text"] = drafts.value(key).toObject()["text"];
        drafts[key] = info;
        dirty = true;
        save();
    } else {
        const auto row = w->project.thread(key);
        info["op"] = "reattachComment";
        info["thread"] = key;
        info["version"] = row["version"];
        info["round"] = row["round"];
        info["id"] = row["file"];
        const auto result = w->project.apply(info);
        if (result.contains("error")) {
            w->feedback(result["error"].toString());
            return;
        }
    }
    reveal(key);
}
