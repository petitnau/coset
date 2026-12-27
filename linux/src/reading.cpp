#include "reading.h"
#include "coset_features.h"
#include "files.h"
#include "settings.h"
#include "ui.h"
#include "vim.h"
#include "window.h"
#include "writing.h"
#include <QAction>
#include <QApplication>
#include <QInputDialog>
#include <QKeyEvent>
#include <QMenu>
#include <QScopedValueRollback>
#include <QScrollBar>
#include <QTextBlock>
#include <QWheelEvent>
#include <cmath>

using namespace CosetUi;

Reading::Reading(Window *window) : QObject(window), w(window), editor(w->editor), pdf(w->preview) {
    auto menu = w->findChild<QMenu *>("viewMenu");
    menu->addSeparator();
    const auto ui = Features::workspaceUI()["reading"].toObject();
    scroll = menu->addAction(ui["link"].toString(), QKeySequence("Ctrl+Alt+L"), this, &Reading::setLinked);
    scroll->setCheckable(true);
    scroll->setObjectName("linkScrolling");
    auto goMenu = w->findChild<QMenu *>("goMenu");
    goMenu->addSeparator();
    goMenu->addAction(ui["goToPage"].toString(), Features::shortcut("goToPage"), this, &Reading::page)
        ->setObjectName("goToPage");
    goMenu->addAction(ui["goToLine"].toString(), Features::shortcut("goToLine"), this, &Reading::line);
    goMenu->addAction("Show Definition in PDF", QKeySequence("Ctrl+Alt+J"), this, [this] {
        const auto definition = w->writing->target();
        if (definition.isEmpty()) {
            w->feedback("Choose a reference with one definition.");
            return;
        }
        toPdf(definition["line"].toInt(), 0, .32, false, definition["id"].toString());
    });
    linkButton = tool(symbol("links"), scroll->text());
    linkButton->setObjectName("linkViews");
    linkButton->setCheckable(true);
    connect(linkButton, &QToolButton::clicked, this, &Reading::setLinked);
    linkButton->setMinimumWidth(19);
    linkButton->setSizePolicy(QSizePolicy::Preferred, QSizePolicy::Fixed);
    w->pdfTools->insertWidget(0, linkButton);
    frame.setSingleShot(true);
    frame.setTimerType(Qt::PreciseTimer);
    settle.setSingleShot(true);
    connect(&frame, &QTimer::timeout, this, &Reading::follow);
    connect(&settle, &QTimer::timeout, this, [this] {
        if (frame.isActive()) {
            frame.stop();
            follow();
        }
        engaged = false;
        if (prepared())
            pinVisible();
    });
    for (QAbstractScrollArea *area :
         {static_cast<QAbstractScrollArea *>(editor), static_cast<QAbstractScrollArea *>(pdf)}) {
        auto side = area == editor ? Source : Paper;
        area->installEventFilter(this);
        area->viewport()->installEventFilter(this);
        auto bar = area->verticalScrollBar();
        bar->installEventFilter(this);
        connect(bar, &QScrollBar::valueChanged, this, [this, side] { moved(side); });
        connect(bar, &QScrollBar::sliderPressed, this, [this, side] { input(side); });
        connect(bar, &QScrollBar::actionTriggered, this, [this, side] {
            if (!moving)
                input(side);
        });
    }
    connect(pdf, &Preview::linkActivated, this, [this] { input(Paper); });
    connect(pdf, &Preview::viewChanged, this, [this] {
        // Zoom controls, Go to Page and a window resize can all move the
        // viewport outside a scroll gesture. Don't keep an obsolete pin.
        // publish() itself runs while stale, before present() restores it.
        if (!moving && prepared()) {
            pin.reset();
            settle.start(160);
        }
    });
    connect(&w->project, &Project::connected, this, &Reading::bind);
    connect(&w->project, &Project::changed, this, &Reading::changed);
    connect(&w->project, &Project::branchChanging, this, &Reading::cancel);
    connect(w, &Window::fileOpened, this, &Reading::cancel);
    connect(&w->typesetter, &Typesetter::completed, this, &Reading::present);
    connect(&w->typesetter, &Typesetter::failed, this, [this] { pending = {}; });
    showLink(false);
}
QString Reading::context() const {
    return w->project.draft() + "/" + w->project.mainId() + "/" +
           (w->project.showSuggestions() ? "suggestions" : "original");
}
QString Reading::id(const QString &path) const {
    for (const auto &file : w->project.files())
        if (file.path == path && file.source())
            return file.id;
    return {};
}
void Reading::bind() {
    showLink(Settings().value(w->projectFiles->scope() + "/link", false).toBool());
}
void Reading::showLink(bool linked) {
    linkScrolling = linked;
    followFraction = .5;
    scroll->setChecked(linked);
    linkButton->setChecked(linked);
    const auto title = Features::workspaceUI()["reading"].toObject()[linked ? "unlink" : "link"].toString();
    linkButton->setAccessibleName(title);
    linkButton->setToolTip(title + " (Ctrl+Alt+L)");
}
void Reading::setLinked(bool value) {
    if (value == linkScrolling)
        return;
    cancel();
    showLink(value);
    if (!w->project.storage().isEmpty())
        Settings().setValue(w->projectFiles->scope() + "/link", value);
    if (!value) {
        if (!pin)
            pinVisible();
        return;
    }
    if (w->mode != 1 || !pdf->publication())
        return;
    auto cursor = editor->textCursor();
    auto fraction = editor->fractionOf(editor->rawPoint(cursor.position()));
    if (fraction < 0 || fraction > 1) {
        cursor = editor->cursorForPosition(editor->viewport()->rect().center());
        fraction = .5;
    }
    toPdf(cursor.blockNumber() + 1, cursor.positionInBlock(), fraction, true);
}
bool Reading::prepared() const {
    auto published = pdf->publication();
    return published && !w->stale && published == w->typesetter.current() && published->indexed() &&
           context() == edition;
}
bool Reading::followsInput() const {
    return linked() && w->mode == 1 && prepared() && w->project.file(w->activeId());
}
void Reading::cancel() {
    engaged = false;
    leader = None;
    initial = qQNaN();
    correction = 0;
    frame.stop();
    settle.stop();
    pending = {};
}
void Reading::changed() {
    const auto previous = leader;
    cancel();
    if (context() == edition)
        leader = previous;
    if (!edition.isEmpty() && context() != edition) {
        edition.clear();
        bind();
        pin.reset();
        pdf->clear();
        w->typesetter.reset();
    }
}
int32_t Reading::location(void *context, int32_t line, double progress, int32_t page, double points,
                          double *source, double *paper) {
    auto r = static_cast<Reading *>(context);
    *source = r->editor->lineY(line, progress);
    *paper = r->pdf->pageY(page, points);
    return qIsFinite(*source) && qIsFinite(*paper);
}
double Reading::origin(Side side, bool adjust) const {
    const auto file = w->project.file(w->activeId());
    if (!file || !prepared())
        return qQNaN();
    const auto sourceHeight = editor->viewport()->height(), paperHeight = pdf->viewport()->height();
    if (sourceHeight < 5 || paperHeight < 5)
        return qQNaN();
    int row;
    double position;
    if (side == Source)
        row = editor->lineAtHeight(followFraction, &position);
    else {
        auto spot = pdf->spot(followFraction);
        row = spot.page;
        position = spot.point.y();
    }
    if (row < (side == Source ? 1 : 0))
        return qQNaN();
    return pdf->publication()->follow(file->path, side == Source, row, position, editor->sourceY(),
                                      sourceHeight, pdf->verticalScrollBar()->value(), paperHeight,
                                      pdf->factor(), followFraction, adjust ? initial : qQNaN(), correction,
                                      const_cast<Reading *>(this), location);
}

void Reading::input(Side side) {
    if (moving)
        return;
    pending = {};
    if (side != leader) {
        frame.stop();
        engaged = false;
        if (side == Paper && linked())
            w->vim->stopScrolling();
    }
    leader = side;
    if (side == Paper)
        pin.reset();
    if (!engaged) {
        initial = qQNaN();
        correction = 0;
        if (followsInput()) {
            QScopedValueRollback<bool> guard(moving, true);
            const auto nominal = origin(leader, false);
            const double actual = leader == Source ? pdf->verticalScrollBar()->value() : editor->sourceY();
            const auto height = leader == Source ? pdf->viewport()->height() : editor->viewport()->height();
            const auto distance = actual - nominal;
            if (qIsFinite(nominal) && qAbs(distance) > 1 && qAbs(distance) < height) {
                initial = nominal;
                correction = distance;
            }
        }
        engaged = true;
    }
    settle.start(160);
}
void Reading::moved(Side side) {
    if (moving || !engaged || side != leader)
        return;
    settle.start(160);
    if (followsInput() && !frame.isActive())
        frame.start(9);
}
void Reading::follow() {
    if (moving || !engaged || !followsInput())
        return;
    QScopedValueRollback<bool> guard(moving, true);
    auto target = origin(leader, true);
    if (!qIsFinite(target))
        return;
    if (leader == Source) {
        pdf->verticalScrollBar()->setValue(qRound(target));
        pin.reset();
    } else {
        const bool distant = qAbs(target - editor->sourceY()) > editor->viewport()->height();
        editor->follow(target);
        // Qt lays out wrapping lazily. Refine a distant estimate with the
        // visible line boxes in this same frame, without moving the caret.
        if (distant)
            editor->follow(origin(Paper, true));
    }
    ++frames;
    emit followed();
}
bool Reading::eventFilter(QObject *watched, QEvent *event) {
    const auto side =
        (watched == editor || watched == editor->viewport() || watched == editor->verticalScrollBar())
            ? Source
            : Paper;
    if (event->type() == QEvent::Wheel) {
        auto wheel = static_cast<QWheelEvent *>(event);
        if (wheel->modifiers() & Qt::ControlModifier) {
            cancel();
            return false;
        }
        if (followsInput() && wheel->phase() == Qt::ScrollMomentum && leader != None && leader != side) {
            wheel->accept();
            return true;
        }
        if (wheel->pixelDelta().y() || wheel->angleDelta().y())
            input(side);
    }
    if (event->type() == QEvent::MouseButtonPress) {
        if (watched == editor->verticalScrollBar() || watched == pdf->verticalScrollBar())
            input(side);
        else if (!moving)
            cancel();
    }
    if (event->type() == QEvent::KeyPress) {
        const auto key = static_cast<QKeyEvent *>(event);
        const auto k = key->key();
        bool navigation = k == Qt::Key_PageUp || k == Qt::Key_PageDown || k == Qt::Key_Up ||
                          k == Qt::Key_Down || k == Qt::Key_Home || k == Qt::Key_End || k == Qt::Key_Left ||
                          k == Qt::Key_Right;
        if (side == Source && w->vim->active() && w->vim->mode() != "INSERT")
            navigation |= k == Qt::Key_D || k == Qt::Key_U || k == Qt::Key_F || k == Qt::Key_B ||
                          k == Qt::Key_J || k == Qt::Key_K || k == Qt::Key_G;
        if (navigation)
            input(side);
        else if (side == Paper && k == Qt::Key_Space) {
            input(side);
            auto bar = pdf->verticalScrollBar();
            bar->setValue(bar->value() + ((key->modifiers() & Qt::ShiftModifier) ? -1 : 1) * bar->pageStep());
            return true;
        }
    }
    return false;
}
void Reading::turn(int page) {
    if (page < 0 || page >= pdf->pageCount())
        return;
    input(Paper);
    pdf->goTo(page);
    moved(Paper);
}
void Reading::page() {
    if (!pdf->pageCount())
        return;
    bool ok = false;
    int n = QInputDialog::getInt(w, "Go to Page", "Page", pdf->pageNumber(), 1, pdf->pageCount(), 1, &ok);
    if (ok) {
        if (w->mode == 0)
            w->showLayout(1);
        turn(n - 1);
    }
}
void Reading::line() {
    if (w->activeId().isEmpty())
        return;
    bool ok = false;
    int n = QInputDialog::getInt(w, "Go to Line", "Line", editor->textCursor().blockNumber() + 1, 1,
                                 editor->blockCount(), 1, &ok);
    if (ok) {
        w->showSource();
        w->remember();
        input(Source);
        editor->jump(n, .35);
        moved(Source);
    }
}
void Reading::bookmark(const QJsonObject &hit) {
    const auto file = id(hit["path"].toString());
    auto page = hit["page"].toInt(-1);
    auto at = hit["start"].toInt();
    auto length = hit["length"].toInt();
    if (file.isEmpty() || !length || page < 0)
        return;
    const auto f = (pdf->pageY(page, hit["y"].toDouble()) - pdf->verticalScrollBar()->value()) /
                   qMax(1, pdf->viewport()->height());
    if (!qIsFinite(f) || f < 0 || f > 1)
        return;
    auto mark = w->project.mark(file, at, at + length);
    if (!mark.isEmpty())
        pin = Pin{file, mark, f, hit["progress"].toDouble()};
}
void Reading::pinVisible() {
    if (!prepared() || w->mode == 0 || !pdf->isVisible())
        return;
    for (double fraction : {followFraction, .5, .35, .65, .2, .8}) {
        auto spot = pdf->spot(fraction);
        auto hit = pdf->publication()->hit({{"op", "reverse"},
                                            {"page", spot.page},
                                            {"y", spot.point.y()},
                                            {"radius", pdf->viewport()->height() * .24 / pdf->factor()}});
        if (!hit.isEmpty()) {
            bookmark(hit);
            return;
        }
    }
}
void Reading::captureBeforeEdit() {
    if (!pin && prepared())
        pinVisible();
}
void Reading::present() {
    if (pdf->publication() != w->typesetter.current())
        return;
    const auto previous = edition;
    edition = context();
    if (prepared() && pin && previous == edition) {
        const auto heldLine = std::exchange(pin, std::nullopt).value();
        auto f = w->project.file(heldLine.file);
        const auto range = w->project.resolve(heldLine.file, heldLine.mark);
        const int start = range["start"].toInt(-1), end = range["end"].toInt(-1);
        if (f && start >= 0 && end > start && end <= f->text.size()) {
            auto line = QStringView(f->text).first(start).count('\n') + 1;
            const auto next = pdf->publication()->hit(
                {{"op", "jump"}, {"path", f->path}, {"line", int(line)}, {"progress", heldLine.progress}});
            if (next.contains("page")) {
                auto height = heldLine.fraction;
                if (linked() && leader == Source && w->mode == 1 && heldLine.file == w->activeId()) {
                    const auto visible = editor->fractionOf(next["offset"].toInt());
                    if (visible >= 0 && visible <= 1)
                        height = visible;
                }
                QScopedValueRollback<bool> guard(moving, true);
                pdf->align(next["page"].toInt(), next["y"].toDouble(), height);
                bookmark(next);
            }
        }
    }
    if (!pending.isEmpty())
        go(std::exchange(pending, {}));
    else if (!pin)
        pinVisible();
}
void Reading::layoutChanging(int next) {
    if (w->mode == next)
        return;
    cancel();
    if (next == 2 && !w->activeId().isEmpty()) {
        auto cursor = editor->textCursor();
        auto at = editor->rawPoint(cursor.position());
        auto f = editor->fractionOf(at);
        if (f < 0 || f > 1) {
            auto center = editor->cursorForPosition(editor->viewport()->rect().center());
            at = editor->rawPoint(center.position());
            f = .5;
        }
        hiddenFile = w->activeId();
        savedHeight = f;
        savedSource = w->project.mark(hiddenFile, at, at);
    }
    if (next == 0)
        pinVisible();
}
void Reading::layoutReady() {
    if (w->mode != 2 && !savedSource.isEmpty()) {
        const auto mark = std::exchange(savedSource, {});
        if (hiddenFile == w->activeId()) {
            auto at = w->project.resolve(hiddenFile, mark);
            if (!at.isEmpty())
                editor->keepRaw(at.value("start").toInt(), savedHeight);
        }
    }
}
void Reading::toPdf(int line, int column, double height, bool writing, QString definition) {
    cancel();
    if (w->mode == 0)
        w->showLayout(1);
    const auto key = definition.isEmpty() ? w->activeId() : definition;
    if (!w->project.file(key))
        return;
    QJsonObject request{{"line", line},
                        {"column", column},
                        {"height", height},
                        {"id", key},
                        {"definition", !definition.isEmpty()},
                        {"writing", writing}};
    if (!prepared()) {
        if (w->typesetter.busy() || w->debounce.isActive()) {
            pending = request;
            return;
        }
        if (!writing)
            w->feedback("Typeset this version to jump to the PDF.");
        return;
    }
    go(request);
}
void Reading::go(QJsonObject request) {
    auto file = w->project.file(request.value("id").toString());
    if (!file || !prepared() || w->mode == 0)
        return;
    const auto line = request.value("line").toInt();
    auto height = request.value("height").toDouble(.5);
    bool definition = request.value("definition").toBool();
    auto match = pdf->publication()->hit(
        {{"op", "jump"}, {"path", file->path}, {"line", line}, {"column", request.value("column")}});
    if (!match.contains("page")) {
        for (auto raw : match.value("neighbors").toArray()) {
            const auto candidate = raw.toObject();
            if (definition && qAbs(candidate["line"].toInt() - line) <= 1) {
                match = candidate;
                break;
            }
            if (request.value("writing").toBool()) {
                auto f = editor->fractionOf(candidate["offset"].toInt());
                if (f >= 0 && f <= 1) {
                    match = candidate;
                    height = f;
                    break;
                }
            }
        }
    }
    if (!match.contains("page")) {
        if (!request.value("writing").toBool())
            w->feedback("No typeset location for this line.");
        return;
    }
    QScopedValueRollback<bool> guard(moving, true);
    if (pdf->jump({match.value("page").toInt(), {match.value("x").toDouble(), match.value("y").toDouble()}},
                  height)) {
        // A definition is a temporary lookup. Keep the saved link preference.
        if (definition)
            showLink(false);
        else if (linked() && !request.value("writing").toBool())
            followFraction = qBound(0., height, 1.);
        leader = definition ? Paper : Source;
        bookmark(match);
        emit jumped();
    }
}
void Reading::toSource(int page, QPointF point, double height) {
    cancel();
    if (!prepared()) {
        w->feedback("Typeset this version to jump to the source.");
        return;
    }
    const auto match = pdf->publication()->hit({{"op", "reverse"},
                                                {"page", page},
                                                {"x", point.x()},
                                                {"y", point.y()},
                                                {"word", pdf->word(page, point)}});
    const auto file = id(match.value("path").toString());
    if (file.isEmpty()) {
        w->feedback("No source position for this passage.");
        return;
    }
    w->remember();
    w->showSource();
    w->openFile(file);
    if (w->activeId() != file)
        return;
    QScopedValueRollback<bool> guard(moving, true);
    editor->jumpToRaw(match.value("offset").toInt(), height);
    if (linked())
        followFraction = qBound(0., height, 1.);
    bookmark(match);
    leader = Paper;
    emit jumped();
}
