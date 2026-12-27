#include "ui.h"
#include <QActionGroup>
#include <QApplication>
#include <QHeaderView>
#include <QLineEdit>
#include <QPainter>
#include <QPlainTextEdit>
#include <QScreen>
#include <QStyledItemDelegate>

namespace CosetUi {
QSize fittedSize(const QWidget *window, QSize preferred) {
    // A dialog can be constructed before it has a native window. Use the
    // owner's monitor in that case, including its taskbar and scale factor.
    const auto owner = window->parentWidget() ? window->parentWidget() : window;
    const auto screen = owner->screen();
    if (!screen)
        return preferred;
    const int title = qMax(24, window->style()->pixelMetric(QStyle::PM_TitleBarHeight, nullptr, window));
    const auto available = screen->availableGeometry().size() - QSize(16, 16 + title);
    return available.isValid() ? preferred.boundedTo(available) : preferred;
}

QIcon themed(const QString &name, QStyle::StandardPixmap fallback) {
    return QIcon::fromTheme(name, qApp->style()->standardIcon(fallback));
}

QToolButton *tool(const QIcon &icon, const QString &label) {
    auto *button = new QToolButton;
    button->setIcon(icon);
    button->setIconSize(QSize(18, 18));
    button->setAutoRaise(true);
    button->setToolTip(label);
    button->setAccessibleName(label.section(" (", 0, 0));
    button->setFixedSize(32, 30);
    return button;
}

QWidget *bar(QVBoxLayout *parent, QHBoxLayout *&row) {
    auto *w = new QWidget;
    row = new QHBoxLayout(w);
    row->setSpacing(4);
    row->setContentsMargins(10, 4, 10, 4);
    parent->addWidget(w);
    return w;
}

QVBoxLayout *stack(QWidget *parent) {
    auto *layout = new QVBoxLayout(parent);
    layout->setContentsMargins(0, 0, 0, 0);
    layout->setSpacing(0);
    return layout;
}

QLabel *label(const QString &text, bool strong) {
    auto *l = new QLabel(text);
    l->setTextFormat(Qt::PlainText);
    if (strong) {
        auto f = l->font();
        f.setWeight(QFont::DemiBold);
        l->setFont(f);
    }
    return l;
}
QIcon fileSymbol(const QString &path) {
    return symbol(path.endsWith(".bib", Qt::CaseInsensitive) ? "bibliography" : "sourceFile");
}

// Keep full names for accessibility and elide only when there is too little space.
class PathLabel final : public QLabel {
public:
    explicit PathLabel(bool file = false) : file(file) {
        if (file)
            setContentsMargins(24, 0, 0, 0);
        setTextFormat(Qt::PlainText);
        auto f = font();
        f.setWeight(QFont::DemiBold);
        setFont(f);
    }
    QSize minimumSizeHint() const override { return {0, QLabel::minimumSizeHint().height()}; }
    void paintEvent(QPaintEvent *) override {
        QPainter p(this);
        if (file && !text().isEmpty())
            fileSymbol(text()).paint(&p, QRect(0, (height() - 18) / 2, 18, 18));
        p.setPen(palette().windowText().color());
        const auto area = contentsRect();
        p.drawText(area, Qt::AlignLeading | Qt::AlignVCenter,
                   fontMetrics().elidedText(text(), Qt::ElideMiddle, area.width()));
    }

private:
    bool file;
};

QLabel *pathLabel(bool file) {
    return new PathLabel(file);
}

// One continuous selection, including the branch triangle. The delegate still
// lays out icons, text, disabled items and file-name elision using Qt metrics.
class TreeItem final : public QStyledItemDelegate {
public:
    using QStyledItemDelegate::QStyledItemDelegate;
    QSize sizeHint(const QStyleOptionViewItem &o, const QModelIndex &index) const override {
        auto size = QStyledItemDelegate::sizeHint(o, index);
        size.setHeight(qMax(34, size.height() + 10));
        return size;
    }
    void paint(QPainter *p, const QStyleOptionViewItem &o, const QModelIndex &index) const override {
        auto opt = o;
        opt.state &= ~(QStyle::State_Selected | QStyle::State_MouseOver | QStyle::State_HasFocus);
        opt.rect.adjust(4, 0, -7, 0);
        QStyledItemDelegate::paint(p, opt, index);
    }
};

class NavigationTree final : public QTreeWidget {
public:
    NavigationTree() {
        setMouseTracking(true);
        viewport()->setAutoFillBackground(false);
        setItemDelegate(new TreeItem(this));
    }

protected:
    void drawRow(QPainter *p, const QStyleOptionViewItem &style, const QModelIndex &index) const override {
        auto opt = style;
        if (selectionModel()->isSelected(index))
            opt.state |= QStyle::State_Selected;
        if (hasFocus() && index == currentIndex() && testAttribute(Qt::WA_KeyboardFocusChange))
            opt.state |= QStyle::State_KeyboardFocusChange | QStyle::State_HasFocus;
        paintSelection(p, QRect(6, style.rect.y() + 1, viewport()->width() - 12, style.rect.height() - 2),
                       opt);
        opt.palette.setColor(QPalette::Highlight, Qt::transparent);
        opt.state &= ~(QStyle::State_Selected | QStyle::State_MouseOver | QStyle::State_HasFocus);
        QTreeWidget::drawRow(p, opt, index);
    }
};

QTreeWidget *tree(const QString &name) {
    auto *t = new NavigationTree;
    t->setAccessibleName(name);
    t->setHeaderHidden(true);
    t->setFrameShape(QFrame::NoFrame);
    t->setIndentation(20);
    t->setUniformRowHeights(true);
    t->setIconSize({18, 18});
    t->setTextElideMode(Qt::ElideMiddle);
    t->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    t->header()->setSectionResizeMode(QHeaderView::Stretch);
    return t;
}

QHBoxLayout *paneHeader(QVBoxLayout *layout) {
    auto pane = surface(Surface::PaneHeader);
    pane->setFixedHeight(42);
    layout->addWidget(pane);
    auto row = new QHBoxLayout(pane);
    row->setContentsMargins(10, 4, 10, 5);
    row->setSpacing(2);
    return row;
}

QWidget *layoutSelector(QActionGroup *actions, const QString &title) {
    auto layoutChoice = surface(Surface::Segments);
    layoutChoice->setObjectName("layoutChoice");
    auto segments = new QHBoxLayout(layoutChoice);
    segments->setSpacing(1);
    segments->setContentsMargins(3, 3, 3, 3);
    layoutChoice->setAccessibleName(title);
    for (auto *action : actions->actions()) {
        auto b = new QToolButton;
        b->setDefaultAction(action);
        b->setAutoRaise(true);
        b->setAccessibleName(action->text());
        b->setToolTip(action->text() + " (" + action->shortcut().toString(QKeySequence::NativeText) + ")");
        b->setProperty("segment", true);
        b->setFixedSize(35, 28);
        b->setIconSize(QSize(20, 20));
        segments->addWidget(b);
    }
    return layoutChoice;
}

SourceFind::SourceFind(QPlainTextEdit *source, const QString &title) : editor(source) {
    auto row = new QHBoxLayout(this);
    row->setSpacing(4);
    row->setContentsMargins(10, 4, 10, 4);
    hide();
    query = new QLineEdit;
    query->setPlaceholderText(title);
    query->setAccessibleName(title);
    query->setClearButtonEnabled(true);
    row->addWidget(query, 1);
    auto back = tool(symbol("up"), "Previous match");
    auto forward = tool(symbol("down"), "Next match");
    auto close = tool(symbol("close"), "Close search (Esc)");
    row->addWidget(back);
    row->addWidget(forward);
    row->addWidget(close);
    connect(query, &QLineEdit::textEdited, this, [this] { search(false, true); });
    connect(query, &QLineEdit::returnPressed, this, [this] { search(false); });
    connect(back, &QToolButton::clicked, this, [this] { search(true); });
    connect(forward, &QToolButton::clicked, this, [this] { search(false); });
    connect(close, &QToolButton::clicked, this, [this] {
        hide();
        editor->setFocus();
    });
    auto escape = addAction("Close search", QKeySequence(Qt::Key_Escape), close, &QToolButton::click);
    escape->setShortcutContext(Qt::WidgetWithChildrenShortcut);
}

void SourceFind::open() {
    show();
    if (editor->textCursor().hasSelection())
        query->setText(editor->textCursor().selectedText());
    query->setFocus();
    query->selectAll();
}

void SourceFind::search(bool backwards, bool incremental) {
    if (query->text().isEmpty())
        return;
    if (incremental) {
        auto c = editor->textCursor();
        c.setPosition(c.selectionStart());
        editor->setTextCursor(c);
    }
    auto flags = backwards ? QTextDocument::FindBackward : QTextDocument::FindFlags{};
    auto c = editor->textCursor();
    auto next = editor->document()->find(query->text(), c, flags);
    if (next.isNull()) {
        c.movePosition(backwards ? QTextCursor::End : QTextCursor::Start);
        next = editor->document()->find(query->text(), c, flags);
    }
    if (!next.isNull()) {
        editor->setTextCursor(next);
        editor->ensureCursorVisible();
    } else
        emit noMatches();
}

} // namespace CosetUi
