#include "changes.h"
#include "compare.h"
#include "coset_features.h"
#include "ui.h"
#include <QBuffer>
#include <QImageReader>
#include <QKeyEvent>
#include <QListWidget>
#include <QMouseEvent>
#include <QPainter>
#include <QPdfDocument>
#include <QPushButton>
#include <QScrollArea>
#include <QStackedWidget>
#include <QStyledItemDelegate>
#include <QTabBar>
#include <QTextBlock>
#include <QTextDocument>

using namespace CosetUi;
namespace {
class ChangeDelegate final : public QStyledItemDelegate {
public:
    explicit ChangeDelegate(QListWidget *owner) : QStyledItemDelegate(owner), list(owner) {}
    QSize sizeHint(const QStyleOptionViewItem &opt, const QModelIndex &index) const override {
        QTextDocument doc;
        layout(doc, index, opt.font);
        return {qMax(1, list->viewport()->width() - 4), qCeil(doc.size().height()) + 20};
    }
    void paint(QPainter *p, const QStyleOptionViewItem &opt, const QModelIndex &index) const override {
        p->save();
        p->setClipRect(opt.rect, Qt::IntersectClip);
        if (list->selectionMode() != QAbstractItemView::NoSelection)
            paintSelection(p, opt.rect.adjusted(0, 2, 0, -2), opt);
        const int offset = indent(index);
        if (index.flags() & Qt::ItemIsUserCheckable) {
            QStyleOptionButton check;
            check.state = QStyle::State_Enabled |
                          (index.data(Qt::CheckStateRole).toInt() == Qt::Checked ? QStyle::State_On
                                                                                 : QStyle::State_Off);
            const int size = list->style()->pixelMetric(QStyle::PM_IndicatorWidth);
            check.rect = QRect(opt.rect.x() + 8, opt.rect.y() + 12, size, size);
            list->style()->drawPrimitive(QStyle::PE_IndicatorCheckBox, &check, p, list);
        }
        QTextDocument doc;
        layout(doc, index, opt.font);
        p->translate(opt.rect.left() + offset, opt.rect.top() + 9);
        doc.drawContents(p);
        p->restore();
    }
    bool editorEvent(QEvent *event, QAbstractItemModel *model, const QStyleOptionViewItem &opt,
                     const QModelIndex &index) override {
        if (!(index.flags() & Qt::ItemIsUserCheckable))
            return false;
        if (event->type() == QEvent::MouseButtonRelease) {
            auto *mouse = static_cast<QMouseEvent *>(event);
            if (mouse->button() != Qt::LeftButton || mouse->position().x() > opt.rect.left() + indent(index))
                return false;
        } else if (event->type() == QEvent::KeyPress) {
            if (static_cast<QKeyEvent *>(event)->key() != Qt::Key_Space)
                return false;
        } else
            return false;
        return model->setData(
            index, index.data(Qt::CheckStateRole).toInt() == Qt::Checked ? Qt::Unchecked : Qt::Checked,
            Qt::CheckStateRole);
    }

private:
    QListWidget *list;
    int indent(const QModelIndex &idx) const {
        return idx.flags() & Qt::ItemIsUserCheckable
                   ? list->style()->pixelMetric(QStyle::PM_IndicatorWidth) + 19
                   : 10;
    }
    void layout(QTextDocument &doc, const QModelIndex &idx, QFont font) const {
        const auto row = idx.data(Qt::UserRole).toJsonObject();
        doc.setDocumentMargin(0);
        doc.setDefaultFont(sourceFont());
        doc.setTextWidth(qMax(80, list->viewport()->width() - indent(idx) - 14));
        QTextCursor c(&doc);
        QTextCharFormat style;
        style.setFont(font);
        style.setFontWeight(QFont::DemiBold);
        style.setForeground(list->palette().text());
        c.insertText(idx.data().toString() + "\n", style);
        appendHunk(c, row, false);
        c.movePosition(QTextCursor::End);
        if (c.atBlockStart())
            c.deletePreviousChar();
        c.select(QTextCursor::Document);
        QTextCharFormat ink;
        ink.setForeground(list->palette().text());
        c.mergeCharFormat(ink);
    }
};

} // namespace

extern "C" void coset_version_asset(const char *, const char *, void *,
                                    void (*)(void *, const uchar *, qsizetype));

QByteArray VersionPictures::verified(const QString &encoded, const QString &digest) {
    QByteArray bytes;
    if (encoded.isEmpty() || digest.isEmpty() || encoded.contains(QChar::Null) ||
        digest.contains(QChar::Null))
        return {};
    coset_version_asset(
        encoded.toUtf8(), digest.toUtf8(), &bytes, [](void *out, const uchar *data, qsizetype len) {
            *static_cast<QByteArray *>(out) = QByteArray(reinterpret_cast<const char *>(data), len);
        });
    return bytes;
}

QImage VersionPictures::thumbnail(const QByteArray &bytes) {
    if (bytes.isEmpty() || bytes.size() > 8 * 1024 * 1024)
        return {};
    QBuffer buffer;
    buffer.setData(bytes);
    buffer.open(QIODevice::ReadOnly);
    if (bytes.startsWith("%PDF-")) {
        QPdfDocument pdf;
        pdf.load(&buffer);
        const auto page = pdf.pagePointSize(0);
        if (pdf.status() != QPdfDocument::Status::Ready || !pdf.pageCount() || !page.isValid() ||
            page.isEmpty() || !qIsFinite(page.width()) || !qIsFinite(page.height()))
            return {};
        return pdf.render(0, page.scaled(QSizeF(960, 1152), Qt::KeepAspectRatio).toSize());
    }
    QImageReader reader(&buffer);
    const auto format = reader.format();
    if (format != "png" && format != "jpeg" && format != "webp" && format != "gif" && format != "bmp")
        return {};
    auto size = reader.size();
    if (!size.isValid() || size.isEmpty() || qint64(size.width()) * size.height() > 40000000)
        return {};
    if (size.width() > 960 || size.height() > 1152)
        reader.setScaledSize(size.scaled(960, 1152, Qt::KeepAspectRatio));
    return reader.read();
}

Changes::Changes(QWidget *parent) : QWidget(parent) {
    auto root = stack(this);
    root->setSpacing(6);
    auto top = new QHBoxLayout;
    root->addLayout(top);
    tabs = new QTabBar;
    tabs->setObjectName("changeDisplay");
    tabs->setExpanding(false);
    tabs->setDrawBase(false);
    for (auto title : {"Changes", "Previous", "Version", "Result"})
        tabs->addTab(title);
    top->addWidget(tabs);
    top->addStretch();
    totals = label({});
    top->addWidget(totals);
    all = new QPushButton("Select All");
    all->setObjectName("checkAll");
    // The diff arrives after the dialog is shown. Revealing this button
    // must not take Return away from Review Later or Close.
    all->setAutoDefault(false);
    top->addWidget(all);
    view = new QStackedWidget;
    root->addWidget(view, 1);
    list = new QListWidget;
    list->setObjectName("diffList");
    textPanel(list);
    list->setAccessibleName("Changes");
    list->setVerticalScrollMode(QAbstractItemView::ScrollPerPixel);
    list->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    list->setResizeMode(QListView::Adjust);
    list->setItemDelegate(new ChangeDelegate(list));
    view->addWidget(list);
    full = sourceView();
    full->setObjectName("versionSource");
    view->addWidget(full);
    hint = label({});
    hint->setAlignment(Qt::AlignCenter);
    hint->setWordWrap(true);
    view->addWidget(hint);
    figures = new QWidget;
    auto row = new QHBoxLayout(figures);
    row->setContentsMargins(0, 0, 0, 0);
    view->addWidget(figures);
    connect(tabs, &QTabBar::currentChanged, this, &Changes::render);
    connect(list, &QListWidget::itemChanged, this, &Changes::choose);
    connect(list, &QListWidget::itemActivated, this, [this] {
        if (!selected().isEmpty())
            emit activate(selected());
    });
    connect(all, &QPushButton::clicked, this, [this] { selectAll(edits().size() != list->count()); });
    clear();
}
void Changes::clear(QString message) {
    ++number;
    ++selection;
    loaded = allowSelection = choosing = false;
    oldText.clear();
    newText.clear();
    diff = {};
    proposal = {};
    list->clear();
    full->clear();
    hint->setText(message);
    totals->clear();
    totals->hide();
    view->setCurrentWidget(hint);
    tabs->hide();
    all->hide();
    while (auto item = figures->layout()->takeAt(0)) {
        delete item->widget();
        delete item;
    }
}
void Changes::compare(QString before, QString after, QJsonObject file, bool selectable, QString oldLabel,
                      QString newLabel) {
    clear("Comparing…");
    oldText = before;
    newText = after;
    tabs->setTabText(1, oldLabel);
    tabs->setTabText(2, newLabel);
    tabs->setCurrentIndex(0);
    const int ticket = number;
    Features::run(
        this,
        {{"feature", "diff"},
         {"before", before},
         {"after", after},
         {"file", file},
         {"outside", outside && selectable}},
        [this, ticket, selectable](const QJsonObject &value) {
            if (number != ticket)
                return;
            if (value.contains("error")) {
                clear(value["error"].toString());
                emit failed(value["error"].toString());
                return;
            }
            diff = value;
            const auto rows = diff.value("changes").toArray();
            allowSelection = selectable && !rows.isEmpty() && !diff.value("tooLarge").toBool();
            {
                QSignalBlocker quiet(list);
                for (auto v : rows) {
                    const auto row = v.toObject();
                    auto title = QString("Line %1").arg(row["line"].toInt());
                    if (row.contains("passage"))
                        title += "   " + row["passage"].toString();
                    if (!outside)
                        title += "    " + row["summary"].toString();
                    auto item = new QListWidgetItem(title, list);
                    item->setData(Qt::UserRole, row);
                    item->setData(Qt::AccessibleTextRole, title + " " + row["action"].toString() + " " +
                                                              row["removed"].toString() + " " +
                                                              row["inserted"].toString());
                    if (allowSelection && !overview)
                        item->setCheckState(Qt::Unchecked);
                    else
                        item->setFlags(item->flags() & ~Qt::ItemIsUserCheckable);
                }
            }
            if (!rows.isEmpty())
                list->setCurrentRow(0);
            tabs->setTabVisible(3, allowSelection);
            if (!rows.isEmpty())
                totals->setText(
                    QString("−%1   +%2").arg(value["deletions"].toInt()).arg(value["additions"].toInt()));
            all->setText("Select All");
            all->setEnabled(true);
            hint->setText(value["tooLarge"].toBool() ? "Open either version to compare this large file."
                                                     : "No text changes");
            loaded = true;
            render();
            emit updated();
        });
}
void Changes::assets(const QByteArray &a, const QByteArray &b, const QString &oldName, const QString &newName,
                     QString oldLabel, QString newLabel) {
    clear();
    auto side = [this](const QByteArray &bytes, QString name, QString title) {
        auto panel = new QWidget;
        auto container = stack(panel);
        container->setSpacing(6);
        container->addWidget(label(title, true));
        container->addWidget(label(name));
        auto area = new QScrollArea;
        area->setWidgetResizable(true);
        auto pix = label({});
        pix->setAlignment(Qt::AlignCenter);
        auto image = VersionPictures::thumbnail(bytes);
        if (!image.isNull())
            pix->setPixmap(
                QPixmap::fromImage(image).scaled(340, 460, Qt::KeepAspectRatio, Qt::SmoothTransformation));
        else
            pix->setText(name.isEmpty() ? "File absent" : "No preview");
        area->setWidget(pix);
        container->addWidget(area, 1);
        figures->layout()->addWidget(panel);
    };
    side(a, oldName, oldLabel);
    side(b, newName, newLabel);
    view->setCurrentWidget(figures);
    loaded = true;
    emit updated();
}
QJsonObject Changes::selected() const {
    return list->currentItem() ? list->currentItem()->data(Qt::UserRole).toJsonObject() : QJsonObject();
}
void Changes::setOutsideReview(bool selecting) {
    outside = true;
    overview = !selecting;
    list->setSelectionMode(overview ? QAbstractItemView::NoSelection : QAbstractItemView::SingleSelection);
    if (!loaded || !allowSelection)
        return;
    // Keep an unfinished selection across Back, but never offer an active
    // checkbox (including Space or accessibility) in the whole-save view.
    QSignalBlocker guard(list);
    for (int i = 0; i < list->count(); ++i) {
        auto item = list->item(i);
        item->setFlags(item->flags().setFlag(Qt::ItemIsUserCheckable, selecting));
        if (selecting) {
            item->setCheckState(item->data(Qt::UserRole + 1).toBool() ? Qt::Checked : Qt::Unchecked);
        } else if (item->data(Qt::CheckStateRole).isValid()) {
            item->setData(Qt::UserRole + 1, item->checkState() == Qt::Checked);
            item->setData(Qt::CheckStateRole, QVariant());
        }
    }
    list->doItemsLayout();
    tabs->setCurrentIndex(0);
    render();
}
void Changes::selectAll(bool checked) {
    if (!allowSelection || overview)
        return;
    {
        QSignalBlocker guard(list);
        for (int i = 0; i < list->count(); ++i)
            list->item(i)->setCheckState(checked ? Qt::Checked : Qt::Unchecked);
    }
    choose();
}
void Changes::choose() {
    if (!allowSelection || overview)
        return;
    QJsonArray chosen;
    for (int i = 0; i < list->count(); ++i) {
        auto item = list->item(i);
        if (item->checkState() == Qt::Checked)
            chosen.append(item->data(Qt::UserRole).toJsonObject().value("edit"));
    }
    const int ticket = ++selection;
    proposal = {};
    choosing = !chosen.isEmpty();
    all->setText(chosen.size() == list->count() ? "Deselect All" : "Select All");
    all->setEnabled(!choosing);
    render();
    emit updated();
    if (!choosing)
        return;
    Features::run(this, {{"feature", "history"}, {"op", "proposal"}, {"before", oldText}, {"edits", chosen}},
                  [this, ticket](const QJsonObject &value) {
                      if (ticket != selection)
                          return;
                      choosing = false;
                      all->setEnabled(true);
                      if (value.contains("error"))
                          emit failed(value["error"].toString());
                      else
                          proposal = value;
                      render();
                      emit updated();
                  });
}
void Changes::render() {
    if (!loaded)
        return;
    int index = tabs->currentIndex();
    tabs->setVisible(!overview || !allowSelection);
    totals->setVisible(!overview && !totals->text().isEmpty());
    all->setVisible(allowSelection && !overview && index == 0);
    if (!index) {
        view->setCurrentWidget(list->count() ? static_cast<QWidget *>(list) : hint);
        return;
    }
    if (index == 3 && choosing) {
        hint->setText("Updating…");
        view->setCurrentWidget(hint);
        return;
    }
    auto source = index == 2 ? newText : index == 3 ? proposal.value("result").toString(oldText) : oldText;
    full->setPlainText(source);
    auto range =
        index == 2 ? selected().value("destination").toObject() : selected().value("edit").toObject();
    if (index == 3)
        range = proposal.value("highlights").toArray().at(0).toObject();
    QTextCursor c(full->document());
    auto at = [&](int i) {
        return QStringView(source)
            .left(qBound(0, i, int(source.size())))
            .toString()
            .replace("\r\n", "\n")
            .size();
    };
    int a = at(range.value("start").toInt()), b = at(range.value("end").toInt());
    c.setPosition(qMin(a, full->document()->characterCount() - 1));
    c.setPosition(qMin(b, full->document()->characterCount() - 1), QTextCursor::KeepAnchor);
    full->setTextCursor(c);
    view->setCurrentWidget(full);
    full->centerCursor();
}
