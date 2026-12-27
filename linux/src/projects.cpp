#include "coset_features.h"
#include "desktop.h"
#include "library.h"
#include "preferences.h"
#include "settings.h"
#include "support.h"
#include "ui.h"
#include "window.h"
#include <QApplication>
#include <QCheckBox>
#include <QComboBox>
#include <QDateTime>
#include <QDesktopServices>
#include <QDialogButtonBox>
#include <QFileDialog>
#include <QFormLayout>
#include <QHeaderView>
#include <QInputDialog>
#include <QLineEdit>
#include <QListWidget>
#include <QMenu>
#include <QMessageBox>
#include <QPainter>
#include <QPushButton>
#include <QShortcut>
#include <QStandardPaths>
#include <QStyledItemDelegate>

using namespace CosetUi;

namespace {
const QJsonObject &picker() {
    static const auto ui = Features::workspaceUI()["projects"].toObject();
    return ui;
}
constexpr int Presentation = Qt::UserRole + 3;
QString documents() {
    const auto path = QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation);
    return QDir(path).exists() ? path : QDir::homePath();
}
QString availableName(QString name) {
    name = name.trimmed().replace('/', '-');
    if (name.isEmpty() || name.startsWith('.'))
        name = "Paper";
    QString base = documents() + "/" + name;
    QString current = base;
    for (int n = 2; QFileInfo::exists(current); n++)
        current = base + " " + QString::number(n);
    return current;
}
QString destination(QWidget *parent, QString title, QString name) {
    return QFileDialog::getSaveFileName(parent, title, availableName(name), {}, nullptr,
                                        QFileDialog::DontConfirmOverwrite);
}
void reveal(QString path) {
    path = Desktop::path(path);
    if (QFileInfo(path).isDir())
        QDesktopServices::openUrl(QUrl::fromLocalFile(path));
}
QString compactPath(QString path) {
    path = Desktop::path(path);
#ifdef Q_OS_WIN
    return QDir::toNativeSeparators(path);
#else
    if (path.startsWith(QDir::homePath() + "/", Desktop::pathCase))
        return "~" + path.mid(QDir::homePath().size());
    return path;
#endif
}
void projectWarning(QWidget *owner, QString text) {
    QMessageBox msg(QMessageBox::Warning, "Coset", "", QMessageBox::Ok, owner);
    msg.setTextFormat(Qt::PlainText);
    msg.setText(text);
    msg.exec();
}
class ProjectQuery final : public QLineEdit {
protected:
    void resizeEvent(QResizeEvent *event) override {
        QLineEdit::resizeEvent(event);
        // Leave room for both the magnifier and the native clear button.
        const auto text = accessibleName();
        setPlaceholderText(width() >= fontMetrics().horizontalAdvance(text) + 76 ? text : tr("Find"));
    }
};

// Keep the real item views for screen readers, keyboard navigation and
// selection. The same row treatment works in both halves of the library.
class ProjectRow final : public QStyledItemDelegate {
public:
    explicit ProjectRow(QWidget *parent, bool library) : QStyledItemDelegate(parent), paper(library) {}
    QSize sizeHint(const QStyleOptionViewItem &o, const QModelIndex &) const override {
        const int line = o.fontMetrics.height();
        return {140, paper ? 2 * line + 24 : qMax(35, line + 14)};
    }
    void paint(QPainter *p, const QStyleOptionViewItem &o, const QModelIndex &index) const override {
        p->save();
        auto rect = o.rect.adjusted(0, 2, 0, -2);
        const auto pal = o.palette;
        const bool selected = o.state & QStyle::State_Selected;
        const bool dark = pal.base().color().lightness() < 128;
        paintSelection(p, rect, o);
        const int side = paper ? 23 : 18;
        const auto icon = index.data(Qt::DecorationRole).value<QIcon>();
        const int y = rect.center().y() + 1;
        icon.paint(p, QRect(rect.left() + 12, y - side / 2, side, side), Qt::AlignCenter, QIcon::Normal,
                   selected && !paper ? QIcon::On : QIcon::Off);
        auto text = rect.adjusted(paper ? 48 : 40, 0, -13, 0);
        auto title = o.font;
        if (paper || selected)
            title.setWeight(QFont::DemiBold);
        auto caption = o.font;
        if (caption.pointSizeF() > 0)
            caption.setPointSizeF(qMax(9., caption.pointSizeF() - .75));
        auto detail = index.data(Qt::UserRole + 1).toString();
        auto owner = index.data(Qt::UserRole + 2).toString();
        const auto modified = index.data(Qt::UserRole + 4).toDateTime();
        const auto date = modified.isValid() && text.width() >= 330
                              ? o.locale.toString(modified.date(), QLocale::ShortFormat)
                              : QString();
        if (!owner.isEmpty() || !date.isEmpty()) {
            p->setPen(secondary(pal));
            p->setFont(caption);
            const int width = qMin(text.width() / 3, qMax(p->fontMetrics().horizontalAdvance(owner),
                                                          p->fontMetrics().horizontalAdvance(date)) +
                                                         3);
            auto captionRect = text;
            if (!owner.isEmpty() && !date.isEmpty())
                captionRect.setBottom(y);
            p->drawText(captionRect, Qt::AlignRight | Qt::AlignVCenter,
                        p->fontMetrics().elidedText(owner, Qt::ElideRight, width));
            captionRect = text;
            if (!owner.isEmpty())
                captionRect.setTop(y + 1);
            p->drawText(captionRect, Qt::AlignRight | Qt::AlignVCenter,
                        p->fontMetrics().elidedText(date, Qt::ElideRight, width));
            text.adjust(0, 0, -width - 15, 0);
        }
        auto top = text;
        const auto info = index.data(Presentation).toJsonObject();
        if (info["favorite"].toBool()) {
            symbol("star").paint(p, QRect(text.left(), y - 18, 14, 14));
            top.adjust(18, 0, 0, 0);
        }
        if (!detail.isEmpty()) {
            top.setBottom(y);
            top.setTop(y - p->fontMetrics().height() - 2);
            p->setPen(secondary(pal));
            p->setFont(caption);
            auto lower = text;
            lower.setTop(y + 1);
            lower.setHeight(p->fontMetrics().height() + 2);
            p->drawText(lower, Qt::AlignVCenter | Qt::AlignLeft,
                        p->fontMetrics().elidedText(detail, Qt::ElideMiddle, lower.width()));
        }
        p->setPen(selected && !paper && !dark ? accent(pal) : pal.text().color());
        p->setFont(title);
        p->drawText(top, Qt::AlignLeft | Qt::AlignVCenter,
                    p->fontMetrics().elidedText(index.data().toString(), Qt::ElideRight, top.width()));
        p->restore();
    }

private:
    bool paper;
};

QFrame *rule(bool vertical = false) {
    auto line = new QFrame;
    if (vertical)
        line->setFixedWidth(1);
    else
        line->setFixedHeight(1);
    line->setStyleSheet("background: palette(midlight);");
    return line;
}
} // namespace
Projects::Projects(Library *lib) : library(lib) {
    const auto &ui = picker();
    setWindowTitle(ui["title"].toString() + " — Coset");
    setObjectName("projects");
    resize(920, 580);
    setMinimumSize(680, 420);
    auto layout = new QHBoxLayout(this);
    layout->setContentsMargins(0, 0, 0, 0);
    layout->setSpacing(0);
    auto rail = surface(Surface::Rail);
    rail->setFixedWidth(qBound(196, fontMetrics().horizontalAdvance("This Computer") + 112, 255));
    layout->addWidget(rail);
    layout->addWidget(rule(true));
    auto left = new QVBoxLayout(rail);
    left->setContentsMargins(10, 0, 10, 9);
    left->setSpacing(0);
    auto heading = label(ui["title"].toString(), true);
    auto font = heading->font();
    font.setPointSizeF(font.pointSizeF() + 3);
    heading->setFont(font);
    heading->setContentsMargins(10, 0, 0, 0);
    heading->setFixedHeight(58);
    left->addWidget(heading);
    sections = new QListWidget;
    sections->setObjectName("projectSections");
    sections->setAccessibleName("Project categories");
    sections->setFrameShape(QFrame::NoFrame);
    sections->viewport()->setAutoFillBackground(false);
    sections->setMouseTracking(true);
    sections->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    sections->setItemDelegate(new ProjectRow(sections, false));
    for (const auto &v : ui["sections"].toArray()) {
        auto spec = v.toObject();
        auto item = new QListWidgetItem(symbol(spec["icon"].toString()), spec["title"].toString(), sections);
        item->setData(Qt::UserRole, spec);
    }
    sections->setCurrentRow(0);
    sections->setFixedHeight(sections->sizeHintForRow(0) * sections->count());
    left->addWidget(sections);
    left->addSpacing(10);
    left->addWidget(rule());
    left->addSpacing(9);
    auto sideButton = [left](const QString &name, const QString &icon) {
        auto b = tool(symbol(icon), name);
        b->setProperty("sideAction", true);
        b->setText(name);
        b->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
        b->setMinimumSize(0, 36);
        b->setMaximumWidth(QWIDGETSIZE_MAX);
        b->setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Fixed);
        left->addWidget(b);
        return b;
    };
    for (const auto &v : ui["sidebar"].toArray()) {
        auto action = v.toObject();
        const auto id = action["id"].toString();
        auto b = sideButton(action["title"].toString(), id == "importZip" ? "import" : "book");
        b->setObjectName(id);
        if (id == "importZip")
            connect(b, &QToolButton::clicked, this, [this] { library->importPaper(this); });
        else if (id == "example")
            connect(b, &QToolButton::clicked, this, [this] { library->example(this); });
    }
    favorites = new QListWidget;
    favorites->setObjectName("favorites");
    favorites->setAccessibleName(ui["favorites"].toString());
    favorites->setFrameShape(QFrame::NoFrame);
    favorites->viewport()->setAutoFillBackground(false);
    favorites->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    favorites->setVerticalScrollMode(QAbstractItemView::ScrollPerPixel);
    favorites->setMouseTracking(true);
    favorites->setItemDelegate(new ProjectRow(favorites, false));
    favorites->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Ignored);
    favorites->setMinimumHeight(sections->sizeHintForRow(0));
    left->addWidget(favorites, 1);
    left->addWidget(rule());
    left->addSpacing(8);
    auto preferences = new QHBoxLayout;
    preferences->setSpacing(0);
    account = new QPushButton(symbol("account"), "Account");
    account->setObjectName("account");
    account->setFlat(true);
    account->setIconSize(QSize(18, 18));
    account->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Fixed);
    preferences->addWidget(account, 1);
    auto settings = tool(symbol("settings"),
                         Features::hint(Features::workspaceUI()["settingsTitle"].toString(), "settings"));
    settings->setObjectName("projectPreferences");
    preferences->addWidget(settings);
    preferences->addWidget(Support::projects(this));
    left->addLayout(preferences);
    connect(settings, &QToolButton::clicked, this, [this] { Preferences::open(this); });
    new QShortcut(Features::shortcut("settings"), this, [this] { Preferences::open(this); });

    auto content = new QWidget;
    content->setAutoFillBackground(true);
    content->setBackgroundRole(QPalette::Base);
    layout->addWidget(content, 1);
    auto body = stack(content);
    header = surface(Surface::Header);
    body->addWidget(header);
    auto top = new QHBoxLayout(header);
    top->setContentsMargins(14, 12, 14, 13);
    top->setSpacing(7);
    query = new ProjectQuery;
    query->setObjectName("projectSearch");
    query->setPlaceholderText(ui["search"].toString());
    query->setClearButtonEnabled(true);
    query->setAccessibleName(ui["search"].toString());
    query->addAction(symbol("find"), QLineEdit::LeadingPosition)->setEnabled(false);
    query->setMinimumWidth(120);
    query->setMinimumHeight(33);
    query->setMaximumWidth(280);
    refresh = tool(symbol("refresh"), ui["refresh"].toString());
    refresh->setObjectName("refreshProjects");
    sort = tool(symbol("sort"), "Sort projects");
    sort->setObjectName("sortProjects");
    connect(sort, &QToolButton::clicked, this, &Projects::sortMenu);
    top->addWidget(query, 1);
    top->addWidget(sort);
    top->addWidget(refresh);
    top->addStretch(0);
    auto folder = new QPushButton(symbol("folder"), QString());
    auto add = new QPushButton(symbol("plus"), QString());
    add->setObjectName("newProject");
    add->setProperty("primary", true);
    startActions = new QWidget;
    auto create = new QHBoxLayout(startActions);
    create->setContentsMargins(0, 0, 0, 0);
    create->setSpacing(8);
    for (const auto &v : ui["start"].toArray()) {
        const auto action = v.toObject();
        auto button = action["id"] == "openFolder" ? folder : add;
        button->setText(action["title"].toString());
        create->addWidget(button);
    }
    top->addWidget(startActions);

    // Reuse the same buttons and keyboard shortcuts before the first paper.
    // Once there is a library, the actions move next to its search field.
    welcome = new QWidget;
    welcome->setObjectName("welcome");
    auto intro = new QVBoxLayout(welcome);
    intro->setSpacing(8);
    intro->addStretch();
    auto mark = new QLabel;
    mark->setPixmap(qApp->windowIcon().pixmap(QSize(84, 84), devicePixelRatioF()));
    intro->addWidget(mark, 0, Qt::AlignCenter);
    auto name = label("Coset", true);
    auto titleFont = name->font();
    if (titleFont.pointSizeF() > 0)
        titleFont.setPointSizeF(titleFont.pointSizeF() + 8);
    name->setFont(titleFont);
    intro->addWidget(name, 0, Qt::AlignCenter);
    intro->addSpacing(14);
    intro->addStretch();
    body->addWidget(welcome, 1);
    notice = label("");
    notice->setContentsMargins(24, 12, 24, 8);
    notice->setWordWrap(true);
    notice->hide();
    body->addWidget(notice);
    list = new QTreeWidget;
    list->setAccessibleName(ui["title"].toString());
    list->setObjectName("papers");
    list->setHeaderHidden(true);
    list->setFrameShape(QFrame::NoFrame);
    list->setRootIsDecorated(false);
    list->setMouseTracking(true);
    list->setUniformRowHeights(true);
    list->setSelectionBehavior(QAbstractItemView::SelectRows);
    list->setItemDelegate(new ProjectRow(list, true));
    list->setVerticalScrollMode(QAbstractItemView::ScrollPerPixel);
    list->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    list->setContextMenuPolicy(Qt::CustomContextMenu);
    list->header()->setSectionResizeMode(QHeaderView::Stretch);
    auto rows = new QVBoxLayout;
    rows->setContentsMargins(12, 9, 12, 8);
    rows->addWidget(list, 1);
    empty = label("", true);
    auto emptyFont = empty->font();
    emptyFont.setPointSizeF(emptyFont.pointSizeF() + 2);
    empty->setFont(emptyFont);
    empty->setAlignment(Qt::AlignCenter);
    empty->setWordWrap(true);
    rows->addWidget(empty, 1);
    body->addLayout(rows);
    actions = surface(Surface::Footer);
    auto footer = new QHBoxLayout(actions);
    footer->setContentsMargins(14, 10, 14, 10);
    more = tool(symbol("more"), "Project actions");
    more->setObjectName("projectActions");
    secondary = new QPushButton;
    open = new QPushButton("Open Project");
    open->setObjectName("openProject");
    open->setDefault(true);
    open->setProperty("primary", true);
    footer->addWidget(more);
    footer->addStretch();
    footer->addWidget(secondary);
    footer->addWidget(open);
    body->addWidget(actions);
    connect(library, &Library::updated, this, &Projects::refreshList);
    connect(library, &Library::issueChanged, this, &Projects::warn);
    connect(add, &QPushButton::clicked, this, [this] {
        const auto create = sections->currentItem()->data(Qt::UserRole).toJsonObject()["create"].toObject();
        const bool shared = create["id"] == "createShared";
        if (shared && !library->available()) {
            library->showAccount(this);
            return;
        }
        library->create(this, shared);
    });
    connect(folder, &QPushButton::clicked, this, [this] {
        QMenu menu(this);
        menu.addAction("Open Project Folder…", this, [this] {
            auto path = QFileDialog::getExistingDirectory(this, "Open Project Folder", documents());
            if (!path.isEmpty())
                library->open(path);
        });
        menu.addAction("Open LaTeX File…", this, [this] { library->openSource(this); });
        auto b = qobject_cast<QPushButton *>(sender());
        menu.exec(b ? b->mapToGlobal(QPoint(0, b->height())) : QCursor::pos());
    });
    auto openFavorite = [this](QListWidgetItem *item) {
        const auto key = item->data(Qt::UserRole).toString();
        QTimer::singleShot(0, this, [this, key] {
            chooseSection("projects");
            query->clear();
            select(key);
            if (presentation()["key"] == key)
                act();
        });
    };
    connect(favorites, &QListWidget::itemClicked, this, openFavorite);
    connect(favorites, &QListWidget::itemActivated, this, openFavorite);
    connect(account, &QPushButton::clicked, this, [this] { library->showAccount(this); });
    connect(refresh, &QToolButton::clicked, this, [this] {
        library->catalog("list", {}, {}, this, {});
        library->reload();
    });
    connect(query, &QLineEdit::textChanged, this, &Projects::refreshList);
    connect(sections, &QListWidget::currentRowChanged, this, [this] {
        QSignalBlocker lock(query);
        query->clear();
        refreshList();
    });
    connect(list, &QTreeWidget::itemSelectionChanged, this, &Projects::controls);
    connect(list, &QTreeWidget::itemActivated, this, [this] {
        if (!selected()["pending"].toBool())
            act();
    });
    connect(list, &QWidget::customContextMenuRequested, this, [this](QPoint pt) {
        if (list->itemAt(pt))
            options();
    });
    connect(open, &QPushButton::clicked, this, [this] { act(); });
    connect(secondary, &QPushButton::clicked, this, [this] { act(true); });
    connect(more, &QToolButton::clicked, this, &Projects::options);
    connect(query, &QLineEdit::returnPressed, this, [this] {
        if (!selected()["pending"].toBool())
            act();
    });
    new QShortcut(QKeySequence::New, this, [add] { add->click(); });
    new QShortcut(QKeySequence::Open, this, [folder] { folder->click(); });
    new QShortcut(QKeySequence::Find, this, [this] {
        query->setFocus();
        query->selectAll();
    });
    new QShortcut(QKeySequence::Close, this, [this] { close(); });
    refreshList();
    query->setFocus(Qt::OtherFocusReason);
}
void Projects::warn(QString text) {
    notice->setText(text);
    notice->setVisible(!text.isEmpty());
}
void Projects::showInvites() {
    chooseSection("invitations");
}
void Projects::showLocal() {
    chooseSection("local");
}
QString Projects::section() const {
    return sections->currentItem()->data(Qt::UserRole).toJsonObject()["id"].toString();
}
void Projects::chooseSection(const QString &id) {
    for (int i = 0; i < sections->count(); ++i)
        if (sections->item(i)->data(Qt::UserRole).toJsonObject()["id"] == id) {
            sections->setCurrentRow(i);
            return;
        }
}
QString Projects::favoritesKey() const {
    return "library/favorites/" + Settings::project(library->username());
}
void Projects::favorite(const QString &key, bool on) {
    const auto storage = favoritesKey();
    auto ids = Settings().value(storage).toStringList();
    ids.removeAll(key);
    if (on)
        ids.append(key);
    Settings().setValue(storage, ids);
    refreshList();
}
void Projects::sortMenu() {
    QMenu menu(this);
    for (const auto &value : picker()["columns"].toArray()) {
        const auto spec = value.toObject();
        const auto id = spec["id"].toString();
        auto action = menu.addAction(spec["title"].toString(), this, [this, id] {
            sortColumn = id;
            descending = id == "modified";
            refreshList();
        });
        action->setCheckable(true);
        action->setChecked(sortColumn == id);
    }
    menu.addSeparator();
    auto reverse = menu.addAction("Descending", this, [this] {
        descending = !descending;
        refreshList();
    });
    reverse->setCheckable(true);
    reverse->setChecked(descending);
    menu.exec(sort->mapToGlobal(QPoint(0, sort->height())));
}
void Projects::select(QString path) {
    for (int i = 0; i < list->topLevelItemCount(); i++) {
        auto item = list->topLevelItem(i);
        const auto data = item->data(0, Qt::UserRole).toJsonObject();
        if (data["id"] == path || data["path"] == path ||
            item->data(0, Presentation).toJsonObject()["key"] == path) {
            list->setCurrentItem(item);
            list->scrollToItem(item);
            return;
        }
    }
}
QJsonObject Projects::selected() const {
    auto *item = list->currentItem();
    return item ? item->data(0, Qt::UserRole).toJsonObject() : QJsonObject{};
}
QJsonObject Projects::presentation() const {
    auto item = list->currentItem();
    return item ? item->data(0, Presentation).toJsonObject() : QJsonObject{};
}
void Projects::refreshList() {
    // Keep folder identities, device bindings and project access packets on
    // this side of the bridge. Only send display metadata to the shared view.
    const auto prior = presentation()["key"].toString();
    const auto pinned = Settings().value(favoritesKey()).toStringList();
    const auto active = section();
    QJsonArray rows;
    QList<QJsonObject> sources;
    QSet<QString> linked;
    auto append = [&](const QJsonObject &item, const QJsonObject &folder, bool shared) {
        const auto path = folder["path"].toString();
        const auto key =
            Settings::project(shared ? "shared:" + item["id"].toString() : "local:" + item["key"].toString());
        const bool pending = item["pending"].toBool();
        const auto modified = shared ? item[pending ? "invited" : "updated"] : item["modified"];
        const auto successor = item["successor"].toString();
        QJsonObject metadata{
            {"key", key},
            {"name", item["name"]},
            {"available", folder["available"]},
            {"path", path},
            {"archived", item["archived"]},
            {"modified", modified},
            {"favorite", pinned.contains(key)},
            {"pending", pending},
            {"reviewer", item["reviewer"]},
            {"uploading", item["uploading"]},
            {"offered", !successor.isEmpty() && successor == library->username()},
            {"removable", item["room"].toString().isEmpty() && item["retired"].toString().isEmpty()}};
        if (shared)
            metadata["owner"] = item["owner"].toString();
        rows.append(metadata);
        auto source = item;
        source["folder"] = folder;
        sources.append(source);
    };
    for (const auto &v : library->projects()) {
        const auto item = v.toObject();
        const auto folder = library->location(item["id"].toString());
        if (!folder.isEmpty())
            linked.insert(folder.value("path").toString());
        append(item, folder, true);
    }
    for (const auto &v : library->folders()) {
        const auto folder = v.toObject();
        if (!linked.contains(folder["path"].toString()))
            append(folder, folder, false);
    }
    const auto view = Features::call({{"feature", "projectsUI"},
                                      {"rows", rows},
                                      {"section", active},
                                      {"selected", prior},
                                      {"query", query->text()},
                                      {"viewer", library->username()},
                                      {"sort", sortColumn},
                                      {"descending", descending},
                                      {"active", library->active()},
                                      {"available", library->available()},
                                      {"manage", library->supportsProjects()},
                                      {"warning", !library->warning().isEmpty()}});
    if (view.contains("error")) {
        warn(view["error"].toString());
        return;
    }
    {
        QSignalBlocker block(list);
        list->clear();
        for (const auto &value : view["rows"].toArray()) {
            const auto spec = value.toObject();
            int i = spec["index"].toInt(-1);
            if (i < 0 || i >= sources.size())
                continue;
            const auto &item = sources.at(i);
            const auto data = rows.at(i).toObject();
            const auto path = data["path"].toString(), name = data["name"].toString();
            const auto where = spec["showPath"].toBool() ? compactPath(path) : spec["status"].toString();
            const auto by = spec["owner"].toString();
            auto row = new QTreeWidgetItem(list, QStringList{name});
            row->setIcon(0, symbol(item.contains("id") ? "book" : "folder"));
            row->setData(0, Qt::UserRole + 1, where);
            row->setData(0, Qt::UserRole + 2, by);
            row->setData(0, Presentation, spec);
            QStringList description{name};
            if (spec["favorite"].toBool())
                description.append("Favorite");
            if (!by.isEmpty())
                description.append("Owner " + by);
            if (!where.isEmpty())
                description.append(where);
            if (data["modified"].toDouble() > 0) {
                const auto date = QDateTime::fromSecsSinceEpoch(qint64(data["modified"].toDouble()));
                description.append("Modified " + locale().toString(date, QLocale::ShortFormat));
                row->setData(0, Qt::UserRole + 4, date);
            }
            row->setData(0, Qt::AccessibleTextRole, description.join(", "));
            if (!path.isEmpty() && path != where)
                description.append(path);
            row->setToolTip(0, Qt::convertFromPlainText(description.join("\n")));
            row->setData(0, Qt::UserRole, item);
            if (spec["key"] == view["selected"])
                list->setCurrentItem(row);
        }
    }
    favorites->clear();
    for (const auto &index : view["favorites"].toArray()) {
        const auto item = rows.at(index.toInt()).toObject();
        auto entry = new QListWidgetItem(symbol("star"), item["name"].toString(), favorites);
        entry->setData(Qt::UserRole, item["key"].toString());
        entry->setToolTip(Qt::convertFromPlainText(item["name"].toString()));
    }
    favorites->setFocusPolicy(favorites->count() ? Qt::StrongFocus : Qt::NoFocus);
    const auto count = list->topLevelItemCount();
    const bool firstUse = view["firstUse"].toBool();
    if (firstUse != (startActions->parentWidget() == welcome)) {
        if (firstUse)
            static_cast<QVBoxLayout *>(welcome->layout())
                ->insertWidget(welcome->layout()->count() - 1, startActions, 0, Qt::AlignCenter);
        else
            header->layout()->addWidget(startActions);
        startActions->show();
    }
    header->setVisible(!firstUse);
    welcome->setVisible(firstUse);
    list->setVisible(count > 0);
    empty->setVisible(!count && !firstUse);
    actions->setVisible(count > 0);
    empty->setText(view["empty"].toString());
    sort->setEnabled(active != "invitations" && count > 1);
    const auto identity = library->active() ? "@" + library->username() : "Account";
    account->setToolTip(identity);
    account->setAccessibleName(identity);
    account->setText(
        account->fontMetrics().elidedText(identity, Qt::ElideRight, sections->parentWidget()->width() - 122));
    for (int i = 0; i < sections->count(); ++i) {
        auto row = sections->item(i);
        const auto spec = row->data(Qt::UserRole).toJsonObject();
        if (spec["id"] == "invitations") {
            const auto invites = view["invitations"].toInt();
            row->setText(spec["title"].toString() + (invites ? QString(" (%1)").arg(invites) : QString()));
        }
    }
    refresh->setEnabled(!library->loading());
    warn(library->warning());
    controls();
}
void Projects::controls() {
    const auto spec = presentation();
    const auto main = spec["primary"].toObject(), other = spec["secondary"].toObject();
    open->setText(main["title"].toString());
    open->setEnabled(main["enabled"].toBool());
    secondary->setText(other["title"].toString());
    secondary->setVisible(!other.isEmpty());
    secondary->setEnabled(other["enabled"].toBool());
    more->setEnabled(!spec["menu"].toArray().isEmpty());
}
void Projects::act(bool other) {
    const auto item = selected();
    if (item.isEmpty() || !(other ? secondary : open)->isEnabled())
        return;
    if (item["pending"].toBool()) {
        if (!library->available())
            return;
        secondary->setEnabled(false);
        open->setEnabled(false);
        library->change(other ? "decline" : "accept", item, {}, this,
                        [this, other, item](const QJsonObject &r) {
                            if (r.contains("error"))
                                warn(r["error"].toString());
                            else if (!other) {
                                chooseSection("shared");
                                select(item["id"].toString());
                            }
                            controls();
                        });
        return;
    }
    if (item.contains("id")) {
        if (other)
            library->showPeople(this, item["id"].toString());
        else
            library->openShared(item, this);
    } else if (other)
        reveal(item["path"].toString());
    else if (!item["available"].toBool())
        library->promptRelink(this, item);
    else
        library->open(item["path"].toString());
}

void Projects::options() {
    const auto item = selected();
    if (item.isEmpty() || item["pending"].toBool())
        return;
    const auto path = item["folder"].toObject().value("path").toString();
    const bool remote = item.contains("id");
    const auto view = presentation();
    auto apply = [=, this](const QString &op, QJsonObject fields) {
        auto done = [this](const QJsonObject &r) {
            if (r.contains("error"))
                warn(r["error"].toString());
        };
        if (remote)
            library->change(op == "rename" ? "renameProject" : op, item, fields, this, done);
        else {
            fields["key"] = item["key"];
            library->catalog(op, path, fields, this, done);
        }
    };
    QMenu menu(this);
    for (const auto &value : view["menu"].toArray()) {
        const auto spec = value.toObject();
        const auto id = spec["id"].toString();
        if (id == "forget")
            menu.addSeparator();
        auto action = menu.addAction(spec["title"].toString());
        action->setData(id);
        action->setEnabled(spec["enabled"].toBool() && (id != "forget" || !library->find(path)));
    }
    auto chosen =
        menu.exec(more->underMouse() ? more->mapToGlobal(QPoint(0, more->height())) : QCursor::pos());
    // A refresh can arrive inside the native menu's event loop.
    if (!chosen || view != presentation() || item != selected())
        return;
    const auto id = chosen->data().toString();
    if (id == "open" || id == "locate" || id == "download")
        act();
    else if (id == "existing" && remote)
        library->openShared(item, this, true);
    else if (id == "people" || id == "ownership")
        act(true);
    else if (id == "reveal")
        reveal(path);
    else if (id == "favorite" || id == "unfavorite")
        favorite(view["key"].toString(), id == "favorite");
    else if (id == "rename") {
        bool ok = false;
        auto next = QInputDialog::getText(this, "Rename Project", "Name", QLineEdit::Normal,
                                          item["name"].toString(), &ok)
                        .trimmed();
        if (ok && !next.isEmpty() && selected() == item)
            apply("rename", {{"name", next}});
    } else if (id == "archive" || id == "unarchive")
        apply("archive", {{"archived", id == "archive"}});
    else if (id == "forget" && !remote && !library->find(path)) {
        if (QMessageBox::question(this, "Remove from Projects",
                                  "Remove the entry? Your files and history stay on this computer.",
                                  QMessageBox::Yes | QMessageBox::Cancel,
                                  QMessageBox::Cancel) == QMessageBox::Yes &&
            selected() == item && !library->find(path))
            apply("forget", {});
    }
}

void Library::openSource(QWidget *owner) {
    auto path = QFileDialog::getOpenFileName(owner, "Open LaTeX File", documents(),
                                             "TeX sources (*.tex *.ltx *.bib *.sty *.cls);;All files (*)");
    if (!path.isEmpty())
        open(path);
}
void Library::create(QWidget *owner, bool remote) {
    QDialog d(owner);
    d.setWindowTitle("New Project");
    auto *form = new QFormLayout(&d);
    form->setContentsMargins(20, 18, 20, 16);
    form->setHorizontalSpacing(16);
    form->setVerticalSpacing(12);
    form->setLabelAlignment(Qt::AlignLeft | Qt::AlignVCenter);
    form->setFieldGrowthPolicy(QFormLayout::AllNonFixedFieldsGrow);
    auto *name = new QLineEdit;
    name->setObjectName("projectName");
    name->setMinimumWidth(315);
    auto *where = new QComboBox;
    const auto &ui = picker();
    where->setObjectName("projectDestination");
    for (const auto &v : ui["locations"].toArray()) {
        auto spec = v.toObject();
        if (spec["id"] == "shared" && !available())
            continue;
        where->addItem(spec["title"].toString(), spec);
        if (spec["id"] == (remote ? "shared" : "local"))
            where->setCurrentIndex(where->count() - 1);
    }
    auto *paper = new QComboBox;
    paper->setObjectName("projectTemplate");
    for (const auto &v : ui["templates"].toArray()) {
        const auto spec = v.toObject();
        paper->addItem(spec["title"].toString(), spec["id"].toString());
    }
    form->addRow("&" + ui["name"].toString(), name);
    if (where->count() > 1)
        form->addRow("&" + ui["location"].toString(), where);
    else {
        where->setParent(&d);
        where->hide();
    }
    form->addRow("&" + ui["template"].toString(), paper);
    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Cancel);
    auto *next = buttons->addButton("Choose Folder…", QDialogButtonBox::AcceptRole);
    next->setDefault(true);
    form->addRow(buttons);
    connect(buttons, &QDialogButtonBox::accepted, &d, &QDialog::accept);
    connect(buttons, &QDialogButtonBox::rejected, &d, &QDialog::reject);
    auto change = [=] {
        next->setText(where->currentData().toJsonObject()["submit"].toString());
        next->setEnabled(!name->text().trimmed().isEmpty());
    };
    connect(name, &QLineEdit::textChanged, &d, change);
    connect(where, &QComboBox::currentIndexChanged, &d, change);
    change();
    if (d.exec() != QDialog::Accepted)
        return;
    const auto title = name->text().trimmed();
    const QJsonObject fields{{"name", title}, {"blank", paper->currentData() == "blank"}};
    if (where->currentData().toJsonObject()["id"] == "shared") {
        directory("create", fields, this, [this](const QJsonObject &r) {
            showProjects();
            if (r.contains("error")) {
                problem(r["error"].toString());
                return;
            }
            const auto room = r["room"].toString();
            directory("list", {}, this, [this, room](const QJsonObject &result) {
                if (result.contains("error")) {
                    problem(result["error"].toString());
                    return;
                }
                received(result);
                if (browser && !project(room).isEmpty()) {
                    browser->select(room);
                    openShared(project(room), browser);
                }
            });
        });
        return;
    }
    auto path = destination(owner, "New Project Folder", title);
    if (path.isEmpty())
        return;
    catalog("new", path, fields, this, [this](const QJsonObject &r) {
        if (r.contains("error"))
            problem(r["error"].toString());
        else
            open(r["path"].toString());
    });
}
void Library::importPaper(QWidget *owner, QString path) {
    if (path.isEmpty())
        path =
            QFileDialog::getOpenFileName(owner, "Import Project", documents(), "ZIP archives (*.zip *.ZIP)");
    if (path.isEmpty())
        return;
    auto folder = destination(owner, "Import into a New Folder", QFileInfo(path).completeBaseName());
    if (folder.isEmpty())
        return;
    catalog("import", folder, {{"archive", path}}, this, [this](const QJsonObject &r) {
        if (r.contains("error"))
            problem(r["error"].toString());
        else
            open(r["path"].toString());
    });
}
void Library::example(QWidget *owner) {
    const auto path = destination(owner, "Save Example Paper", "Cosets");
    if (path.isEmpty())
        return;
    catalog("example", path, {}, this, [this](const QJsonObject &r) {
        if (r.contains("error"))
            problem(r["error"].toString());
        else
            open(r["path"].toString());
    });
}
void Library::openShared(const QJsonObject &item, QWidget *owner, bool existing) {
    const auto id = item["id"].toString();
    const auto current = project(id);
    if (current.isEmpty() || current["pending"].toBool())
        return;
    const auto folder = location(id);
    if (folder["available"].toBool()) {
        // Reopening a bound folder uses its own sync state, including a
        // pending first upload. Never attach a new folder to that upload.
        open(folder["path"].toString());
        return;
    }
    if (current["uploading"].toBool()) {
        problem("Finish sharing this paper from its original folder before downloading it here.");
        return;
    }
    if (!existing && !folder.isEmpty()) {
        promptRelink(owner, folder);
        return;
    }
    if (!available()) {
        problem("Connect to your account to download this paper.");
        return;
    }
    const auto name = current["name"].toString();
    const auto identity = account;
    const auto directory =
        existing ? QFileDialog::getExistingDirectory(owner, "Choose an Empty Folder for " + name, documents())
                 : destination(owner, "Open “" + name + "”", name);
    if (!directory.isEmpty() && identity == account)
        attach(id, directory, !existing);
}
void Library::promptRelink(QWidget *owner, QJsonObject item, QString to, QString file) {
    const auto old = item.value("path").toString();
    if (to.isEmpty())
        to = QFileDialog::getExistingDirectory(owner, "Locate " + item.value("name").toString(),
                                               QFileInfo(old).absolutePath());
    else if (QMessageBox::question(
                 owner, "Moved Project", "Connect this folder to its original Coset history?",
                 QMessageBox::Yes | QMessageBox::Cancel, QMessageBox::Cancel) != QMessageBox::Yes)
        return;
    if (to.isEmpty())
        return;
    if (find(old) || find(to)) {
        projectWarning(owner, "Close the project before locating the moved folder.");
        return;
    }
    catalog("relink", old, {{"key", item.value("key")}, {"to", to}}, this,
            [this, file](const QJsonObject &r) {
                if (r.contains("error")) {
                    problem(r["error"].toString());
                    return;
                }
                const auto folder = r["path"].toString();
                open(file.isEmpty() ? folder : folder + "/" + file);
            });
}
