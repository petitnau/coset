#include "ui.h"
#include <QAbstractSpinBox>
#include <QApplication>
#include <QDialogButtonBox>
#include <QFontDatabase>
#include <QPainter>
#include <QProxyStyle>
#include <QPushButton>
#include <QStyleOption>
#if defined(Q_OS_WIN) && QT_VERSION >= QT_VERSION_CHECK(6, 10, 0)
#include <QAccessibilityHints>
#include <QStyleHints>
#endif

using namespace CosetUi;

QColor CosetUi::blend(QColor surface, QColor ink, qreal weight) {
    return QColor::fromRgbF(surface.redF() + (ink.redF() - surface.redF()) * weight,
                            surface.greenF() + (ink.greenF() - surface.greenF()) * weight,
                            surface.blueF() + (ink.blueF() - surface.blueF()) * weight);
}

QColor CosetUi::divider(const QPalette &p) {
    return blend(p.base().color(), p.text().color(), .16);
}
QColor CosetUi::secondary(const QPalette &p) {
    return blend(p.base().color(), p.text().color(), .70);
}
QColor CosetUi::accent(const QPalette &p) {
    const auto c = p.highlight().color();
    return p.base().color().lightness() < 128 ? c.lighter(155) : c.darker(114);
}

QFont CosetUi::sourceFont() {
    auto f = QFontDatabase::systemFont(QFontDatabase::FixedFont);
#ifdef Q_OS_WIN
    // Qt can select the legacy Courier New as the system's fixed font.
    // Prefer a code face with distinct mathematical symbols at laptop sizes.
    f.setFamilies({"Cascadia Mono", "Consolas", f.family()});
    f.setHintingPreference(QFont::PreferVerticalHinting);
#else
    if (f.family() == "Monospace" || f.family() == "monospace" || f.family() == "DejaVu Sans Mono") {
        f.setFamilies({"Ubuntu Sans Mono", "Ubuntu Mono", "Noto Sans Mono", "DejaVu Sans Mono", f.family()});
        f.setHintingPreference(QFont::PreferNoHinting);
    }
#endif
    f.setStyleHint(QFont::Monospace);
    if (f.pointSizeF() > 0)
        f.setPointSizeF(qMax(11., f.pointSizeF()));
    return f;
}

QColor CosetUi::authorColor(const QString &name) {
    constexpr QRgb colors[] = {0x336bc8, 0xaa4772, 0x8460ba, 0x287a61, 0xaf5629, 0x536a3c};
    return QColor::fromRgb(colors[qHash(name, 0) % std::size(colors)]);
}

void CosetUi::paintSelection(QPainter *p, const QRect &rect, const QStyleOptionViewItem &o) {
    const bool selected = o.state & QStyle::State_Selected;
    const bool hover = o.state & QStyle::State_MouseOver;
    const bool focus = (o.state & QStyle::State_HasFocus) && (o.state & QStyle::State_KeyboardFocusChange);
    if (!selected && !hover && !focus)
        return;
    const auto pal = o.palette;
    const bool dark = pal.window().color().lightness() < 128;
    QColor shade = selected ? pal.highlight().color() : pal.text().color();
    shade.setAlphaF(selected ? (dark ? .36 : .13) : hover ? .06 : 0);
    p->save();
    p->setRenderHint(QPainter::Antialiasing);
    p->setPen(focus ? QPen(accent(pal)) : QPen(Qt::NoPen));
    p->setBrush(shade);
    p->drawRoundedRect(QRectF(rect).adjusted(.5, .5, -.5, -.5), 8, 8);
    p->restore();
}

namespace {
void rounded(QPainter *p, const QRectF &rect, qreal radius, QColor fill, QColor stroke = Qt::transparent) {
    p->save();
    p->setRenderHint(QPainter::Antialiasing);
    p->setBrush(fill);
    p->setPen(stroke.alpha() ? QPen(stroke, 1) : QPen(Qt::NoPen));
    p->drawRoundedRect(rect.adjusted(.5, .5, -.5, -.5), radius, radius);
    p->restore();
}

class Panel final : public QWidget {
    Surface kind;

public:
    explicit Panel(Surface role) : kind(role) {}
    void paintEvent(QPaintEvent *) override {
        QPainter p(this);
        auto colors = palette();
        auto base = colors.base().color();
        auto text = colors.text().color();
        switch (kind) {
        case Surface::Segments:
            rounded(&p, rect(), 9, blend(base, text, .085));
            return;
        case Surface::Rail:
            p.fillRect(rect(), colors.window());
            return;
        case Surface::Header:
            p.fillRect(rect(), blend(base, text, .012));
            break;
        case Surface::PaneHeader:
            p.fillRect(rect(), base);
            break;
        case Surface::Notice:
            p.fillRect(rect(), blend(base, accent(colors), .10));
            break;
        case Surface::Footer:
            p.fillRect(rect(), base);
            p.fillRect(0, 0, width(), 1, divider(colors));
            return;
        }
        p.fillRect(0, height() - 1, width(), 1, divider(colors));
    }
};

// Workspace symbols already supply the selected ink. Give them the same
// tinted surface and aligned menu arrows on Fusion and Windows. All other
// controls on Windows continue to use the platform style.
class WorkspaceButtons : public QProxyStyle {
    bool fusion;
    bool systemContrast() const {
#if defined(Q_OS_WIN) && QT_VERSION >= QT_VERSION_CHECK(6, 10, 0)
        return qApp->styleHints()->accessibility()->contrastPreference() == Qt::ContrastPreference::HighContrast;
#else
        return false;
#endif
    }

public:
    explicit WorkspaceButtons(const QString &key) : QProxyStyle(key), fusion(key == "fusion") {
        setObjectName(key);
    }

protected:
    // Measure the exact space used by the toolbar painter. Some platform
    // styles omit the menu arrow for InstantPopup buttons in sizeHint().
    // That used to turn even "main" into an ellipsis on a wide window.
    static int menuSpace(const QStyleOptionToolButton &b) {
        return b.features & QStyleOptionToolButton::MenuButtonPopup ||
                       ((b.features & QStyleOptionToolButton::HasMenu) && !b.text.isEmpty())
                   ? 12 : 0;
    }
    static int textInset(int iconWidth, bool side) {
        return iconWidth + (side ? 22 : 12);
    }
    QSize sizeFromContents(ContentsType kind, const QStyleOption *o, const QSize &s,
                           const QWidget *w) const override {
        auto result = QProxyStyle::sizeFromContents(kind, o, s, w);
        if (kind != CT_ToolButton || !w || systemContrast())
            return result;
        const auto button = qstyleoption_cast<const QStyleOptionToolButton *>(o);
        if (button && button->toolButtonStyle == Qt::ToolButtonTextBesideIcon && !button->icon.isNull()) {
            const int icon = qMin(20, button->iconSize.width());
            const int inset = textInset(icon, w->property("sideAction").toBool());
            const int width = button->fontMetrics.horizontalAdvance(button->text);
            result.setWidth(qMax(result.width(), inset + width + 3 + menuSpace(*button)));
        }
        return result;
    }
    static bool primaryAction(const QWidget *w) {
        if (!w)
            return false;
        if (w->property("primary").toBool())
            return true;
        // The focused or default button can be Cancel, Close or Refresh. Do
        // not let focus transfer the visual emphasis to an unrelated action.
        auto box = qobject_cast<const QDialogButtonBox *>(w->parentWidget());
        if (!box)
            return false;
        for (auto action : box->buttons())
            if (action == w) {
                auto role = box->buttonRole(action);
                return role == QDialogButtonBox::AcceptRole || role == QDialogButtonBox::YesRole;
            }
        return false;
    }
    static bool focus(const QStyleOption *o) {
        return o->state.testFlag(State_HasFocus) && o->state.testFlag(State_KeyboardFocusChange);
    }
    void focusRing(const QStyleOption *o, QPainter *p) const {
        if (focus(o))
            rounded(p, o->rect, 7, Qt::transparent, accent(o->palette));
    }

    void drawControl(ControlElement kind, const QStyleOption *o, QPainter *p,
                     const QWidget *w) const override {
        const auto &pal = o->palette;
        const auto base = pal.base().color(), ink = pal.text().color();
        if (kind == CE_PushButton && (fusion || (w && w->property("primary").toBool())) && !systemContrast()) {
            auto opt = qstyleoption_cast<const QStyleOptionButton *>(o);
            if (!opt)
                return;
            auto label = *opt;
            const bool enabled = opt->state & State_Enabled;
            const bool pressed = opt->state & (State_Sunken | State_On);
            const bool hover = enabled && opt->state & State_MouseOver;
            const bool strong = enabled && primaryAction(w);
            const bool flat = opt->features & QStyleOptionButton::Flat;
            QColor fill = strong ? pal.highlight().color() : blend(base, ink, enabled ? .075 : .04);
            if (hover || pressed)
                fill = blend(fill, strong ? pal.highlightedText().color() : ink, pressed ? .18 : .07);
            if (enabled && opt->state & State_On && !strong)
                fill = blend(base, pal.highlight().color(), base.lightness() < 128 ? .5 : .16);
            if (!flat || hover || pressed)
                rounded(p, o->rect, 8, fill,
                        enabled && (opt->state & State_On) ? accent(pal) : QColor(Qt::transparent));
            if (strong)
                label.palette.setColor(QPalette::ButtonText, pal.highlightedText().color());
            label.state &= ~State_HasFocus;
            if (w && w->property("optionRow").toBool()) {
                auto area = label.rect;
                auto r = visualRect(label.direction, area, area.adjusted(11, 0, -36, 0));
                drawItemText(p, r, Qt::AlignVCenter | Qt::AlignLeading, label.palette, enabled, label.text,
                             QPalette::ButtonText);
                const auto arrow = QRect(area.right() - 25, area.center().y() - 8, 16, 16);
                symbol(label.direction == Qt::LeftToRight ? "forward" : "back")
                    .paint(p, visualRect(label.direction, area, arrow), Qt::AlignCenter,
                           enabled ? QIcon::Normal : QIcon::Disabled);
            } else if (!label.icon.isNull() && !(label.features & QStyleOptionButton::HasMenu) &&
                       !label.text.isEmpty()) {
                const auto size = label.iconSize;
                const auto width = label.fontMetrics.horizontalAdvance(label.text);
                const auto area = label.rect;
                const auto inset = flat ? 12 : qMax(0, (area.width() - width - size.width() - 6) / 2);
                QRect rect(area.left() + inset, area.top() + (area.height() - size.height()) / 2,
                           size.width(), size.height());
                label.icon.paint(p, visualRect(label.direction, area, rect), Qt::AlignCenter,
                                 !enabled ? QIcon::Disabled
                                 : strong ? QIcon::Selected
                                          : QIcon::Normal);
                const auto text = visualRect(label.direction, area,
                                             area.adjusted(inset + size.width() + (flat ? 10 : 6), 0, -2, 0));
                drawItemText(p, text, Qt::AlignLeading | Qt::AlignVCenter | Qt::TextHideMnemonic,
                             label.palette, enabled, label.text, QPalette::ButtonText);
            } else
                QProxyStyle::drawControl(CE_PushButtonLabel, &label, p, w);
            if (strong && focus(o))
                rounded(p, o->rect.adjusted(3, 3, -3, -3), 6, Qt::transparent, pal.highlightedText().color());
            else
                focusRing(o, p);
            return;
        }
        QProxyStyle::drawControl(kind, o, p, w);
    }

    void drawComplexControl(ComplexControl cc, const QStyleOptionComplex *o, QPainter *p,
                            const QWidget *w) const override {
        const auto &pal = o->palette;
        const auto base = pal.base().color(), ink = pal.text().color();
        const bool hover = (o->state & State_Enabled) && (o->state & State_MouseOver);
        const bool selected = o->state & State_On;
        const bool down = o->state & State_Sunken;
        if (cc == CC_ToolButton && w && (o->state & State_AutoRaise) && !systemContrast()) {
            const auto button = qstyleoption_cast<const QStyleOptionToolButton *>(o);
            if (button && !button->arrowType && !w->property("avatar").toBool()) {
                auto label = *button;
                const bool segment = w->property("segment").toBool();
                if (segment && selected) {
                    rounded(p, o->rect.translated(0, 1), 7, QColor(0, 0, 0, 18));
                    rounded(p, o->rect, 7, base.lightness() < 128 ? blend(base, ink, .21) : base);
                } else if (selected || hover || down) {
                    auto fill = (selected && !segment) ? pal.highlight().color() : ink;
                    fill.setAlphaF(selected && !segment ? (base.lightness() < 128 ? .38 : .14)
                                   : down               ? .13
                                                        : .07);
                    rounded(p, o->rect, 7, fill);
                }
                label.state &= ~(State_Sunken | State_Raised | State_HasFocus);
                if (segment)
                    label.state &= ~State_On;
                if (const int space = menuSpace(*button)) {
                    QRect arrow(o->rect.right() - space, o->rect.center().y() - 5, 11, 11);
                    symbol("down").paint(p, visualRect(o->direction, o->rect, arrow), Qt::AlignCenter,
                                         o->state & State_Enabled ? QIcon::Normal : QIcon::Disabled);
                    label.rect = visualRect(o->direction, o->rect, o->rect.adjusted(0, 0, -space, 0));
                }
                if (button->toolButtonStyle == Qt::ToolButtonTextBesideIcon && !button->icon.isNull()) {
                    auto line = label.rect;
                    const bool side = w->property("sideAction").toBool();
                    const int indent = side ? 12 : 6;
                    auto size = label.iconSize.boundedTo(QSize(20, 20));
                    QRect icon(line.left() + indent, line.top() + (line.height() - size.height()) / 2,
                               size.width(), size.height());
                    button->icon.paint(p, visualRect(o->direction, line, icon), Qt::AlignCenter,
                                       o->state & State_Enabled ? QIcon::Normal : QIcon::Disabled);
                    auto text =
                        visualRect(o->direction, line, line.adjusted(textInset(size.width(), side), 0, -2, 0));
                    drawItemText(p, text, Qt::AlignVCenter | Qt::AlignLeading, pal, o->state & State_Enabled,
                                 button->fontMetrics.elidedText(button->text, Qt::ElideMiddle, text.width()),
                                 QPalette::ButtonText);
                } else
                    QProxyStyle::drawControl(CE_ToolButtonLabel, &label, p, w);
                focusRing(o, p);
                return;
            }
        }
        QProxyStyle::drawComplexControl(cc, o, p, w);
    }
};

// Qt's fallback on stock Ubuntu is Fusion. Keep its widget semantics, metrics
// and keyboard handling, and draw the surfaces from the live system palette.
class DesktopStyle final : public WorkspaceButtons {
public:
    DesktopStyle() : WorkspaceButtons("fusion") {}

    int pixelMetric(PixelMetric key, const QStyleOption *o, const QWidget *w) const override {
        switch (key) {
        case PM_IndicatorHeight:
        case PM_IndicatorWidth:
            return 17;
        case PM_CheckBoxLabelSpacing:
            return 7;
        case PM_ScrollBarExtent:
            return 11;
        case PM_ScrollBarSliderMin:
            return 32;
        case PM_ButtonShiftVertical:
        case PM_ButtonShiftHorizontal:
            return 0;
        case PM_TabBarTabOverlap:
            return 0;
        case PM_MenuVMargin:
            return 5;
        case PM_MenuHMargin:
            return 4;
        case PM_ToolBarIconSize:
            return 18;
        case PM_MenuButtonIndicator:
            return 12;
        default:
            return QProxyStyle::pixelMetric(key, o, w);
        }
    }

    QSize sizeFromContents(ContentsType kind, const QStyleOption *o, const QSize &s,
                           const QWidget *w) const override {
        auto result = WorkspaceButtons::sizeFromContents(kind, o, s, w);
        switch (kind) {
        case CT_PushButton:
            result.setHeight(qMax(32, result.height() + 4));
            result.setWidth(qMax(result.width(), s.width() + 26));
            break;
        case CT_MenuItem:
            if (result.height() > 8)
                result += QSize(10, 5);
            break;
        case CT_LineEdit:
        case CT_ComboBox:
        case CT_SpinBox:
            result = result.expandedTo(QSize(0, 30));
            result.rwidth() += 8;
            break;
        case CT_TabBarTab:
            result.setHeight(qMax(30, result.height()));
            break;
        default:
            break;
        }
        return result;
    }

    QRect subElementRect(SubElement type, const QStyleOption *o, const QWidget *w) const override {
        auto rect = QProxyStyle::subElementRect(type, o, w);
        if (type == SE_LineEditContents) {
            auto frame = qstyleoption_cast<const QStyleOptionFrame *>(o);
            if (frame && frame->lineWidth)
                rect.adjust(6, 0, -6, 0);
        }
        return rect;
    }

    void drawPrimitive(PrimitiveElement kind, const QStyleOption *o, QPainter *p,
                       const QWidget *w) const override {
        const auto &pal = o->palette;
        if (kind == PE_IndicatorCheckBox || kind == PE_IndicatorItemViewItemCheck) {
            const bool checked = o->state & (State_On | State_NoChange);
            const auto ink = pal.text().color();
            auto color = checked ? pal.highlight().color() : pal.base().color();
            if (!(o->state & State_Enabled))
                color = blend(pal.base().color(), color, .42);
            else if (o->state & State_MouseOver)
                color = blend(color, ink, .06);
            auto box = QRectF(o->rect).adjusted(.5, .5, -.5, -.5);
            rounded(p, box, 4, color, checked ? color : blend(pal.base().color(), ink, .4));
            if (checked) {
                p->save();
                p->setRenderHint(QPainter::Antialiasing);
                p->translate(box.center());
                p->setPen(
                    QPen(pal.highlightedText().color(), 1.9, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
                if (o->state & State_NoChange)
                    p->drawLine(-4, 0, 4, 0);
                else
                    p->drawPolyline(QPolygonF{{-4, 0}, {-1, 3}, {4, -3}});
                p->restore();
            }
            return;
        }
        if (kind == PE_IndicatorBranch) {
            if (!(o->state & State_Children))
                return;
            p->save();
            p->setRenderHint(QPainter::Antialiasing);
            p->translate(QRectF(o->rect).center());
            if (!(o->state & State_Open))
                p->rotate(o->direction == Qt::LeftToRight ? -90 : 90);
            p->setPen(QPen(secondary(pal), 1.6, Qt::SolidLine, Qt::RoundCap, Qt::RoundJoin));
            p->drawPolyline(QPolygonF{{-3, -1.5}, {0, 1.5}, {3, -1.5}});
            p->restore();
            return;
        }
        if (kind == PE_PanelLineEdit || kind == PE_FrameLineEdit) {
            const auto frame = qstyleoption_cast<const QStyleOptionFrame *>(o);
            if (frame && frame->lineWidth) {
                rounded(p, o->rect, 7, pal.base().color(),
                        o->state & State_HasFocus ? accent(pal) : divider(pal));
                return;
            }
        }
        if (kind == PE_FrameStatusBarItem)
            return;
        if (kind == PE_IndicatorTabClose) {
            if (o->state & State_MouseOver)
                rounded(p, o->rect, 7, blend(pal.base().color(), pal.text().color(), .12));
            symbol("close").paint(p, o->rect, Qt::AlignCenter);
            return;
        }
        QProxyStyle::drawPrimitive(kind, o, p, w);
    }

    void drawControl(ControlElement kind, const QStyleOption *o, QPainter *p,
                     const QWidget *w) const override {
        const auto &pal = o->palette;
        const auto base = pal.base().color(), ink = pal.text().color();
        if (kind == CE_TabBarTabShape) {
            if (o->state & State_Selected)
                rounded(p, o->rect.adjusted(1, 0, -1, 0), 7, blend(base, pal.highlight().color(), .14));
            else if (o->state & State_MouseOver)
                rounded(p, o->rect.adjusted(1, 0, -1, 0), 7, blend(base, ink, .07));
            return;
        }
        if (kind == CE_HeaderSection) {
            p->fillRect(o->rect, base);
            p->fillRect(o->rect.left(), o->rect.bottom(), o->rect.width(), 1, divider(pal));
            return;
        }
        if (kind == CE_MenuBarItem && !(o->state & (State_Selected | State_Sunken))) {
            auto opt = qstyleoption_cast<const QStyleOptionMenuItem *>(o);
            if (opt) {
                drawItemText(p, o->rect, Qt::AlignCenter | Qt::TextHideMnemonic, pal,
                             o->state & State_Enabled, opt->text, QPalette::WindowText);
                return;
            }
        }
        WorkspaceButtons::drawControl(kind, o, p, w);
    }

    QRect subControlRect(ComplexControl cc, const QStyleOptionComplex *o, SubControl s,
                         const QWidget *w) const override {
        if (cc == CC_ComboBox) {
            if (s == SC_ComboBoxArrow)
                return visualRect(o->direction, o->rect,
                                  QRect(o->rect.right() - 24, o->rect.top(), 24, o->rect.height()));
            if (s == SC_ComboBoxEditField)
                return visualRect(o->direction, o->rect, o->rect.adjusted(8, 2, -24, -2));
        }
        if (cc == CC_ScrollBar) {
            const auto bar = qstyleoption_cast<const QStyleOptionSlider *>(o);
            if (bar) {
                if (s == SC_ScrollBarSubLine || s == SC_ScrollBarAddLine)
                    return {};
                const bool horizontal = bar->orientation == Qt::Horizontal;
                const int length = horizontal ? bar->rect.width() : bar->rect.height();
                const auto range = qint64(bar->maximum) - bar->minimum;
                const int thumb =
                    range ? qBound(qMin(32, length),
                                   int(length * qint64(bar->pageStep) / (range + bar->pageStep)), length)
                          : length;
                const int position = sliderPositionFromValue(bar->minimum, bar->maximum, bar->sliderPosition,
                                                             length - thumb, bar->upsideDown);
                auto box = [&](int start, int size) {
                    const auto area = horizontal ? QRect(start, 0, size, bar->rect.height())
                                                 : QRect(0, start, bar->rect.width(), size);
                    return visualRect(o->direction, bar->rect, area.translated(bar->rect.topLeft()));
                };
                if (s == SC_ScrollBarSlider)
                    return box(position, thumb);
                if (s == SC_ScrollBarSubPage)
                    return box(0, position);
                if (s == SC_ScrollBarAddPage)
                    return box(position + thumb, length - position - thumb);
                if (s == SC_ScrollBarGroove)
                    return bar->rect;
            }
        }
        return QProxyStyle::subControlRect(cc, o, s, w);
    }

    void drawComplexControl(ComplexControl cc, const QStyleOptionComplex *o, QPainter *p,
                            const QWidget *w) const override {
        const auto &pal = o->palette;
        const auto base = pal.base().color(), ink = pal.text().color();
        const bool hover = (o->state & State_Enabled) && (o->state & State_MouseOver);
        const bool down = o->state & State_Sunken;
        if (cc == CC_ComboBox) {
            const auto box = qstyleoption_cast<const QStyleOptionComboBox *>(o);
            if (box && box->frame) {
                const auto fill = box->editable ? base : blend(base, ink, down ? .16 : hover ? .11 : .075);
                rounded(p, o->rect, 7, fill, box->editable ? divider(pal) : QColor(Qt::transparent));
                auto r = subControlRect(cc, o, SC_ComboBoxArrow, w);
                auto center = r.center();
                symbol("down").paint(p, QRect(center.x() - 7, center.y() - 7, 15, 15), Qt::AlignCenter,
                                     o->state & State_Enabled ? QIcon::Normal : QIcon::Disabled);
                focusRing(o, p);
                return;
            }
        }
        if (cc == CC_SpinBox) {
            const auto spin = qstyleoption_cast<const QStyleOptionSpinBox *>(o);
            if (spin && spin->frame) {
                rounded(p, o->rect, 7, base, o->state & State_HasFocus ? accent(pal) : divider(pal));
                for (auto part : {SC_SpinBoxUp, SC_SpinBoxDown}) {
                    if (!(spin->subControls & part))
                        continue;
                    auto rect = subControlRect(cc, o, part, w);
                    if (hover && spin->activeSubControls & part)
                        rounded(p, rect, 4, blend(base, ink, down ? .17 : .09));
                    const bool up = part == SC_SpinBoxUp;
                    const bool enabled = (spin->state & State_Enabled) &&
                                         spin->stepEnabled.testFlag(up ? QAbstractSpinBox::StepUpEnabled
                                                                       : QAbstractSpinBox::StepDownEnabled);
                    symbol(up ? "up" : "down")
                        .paint(p, rect, Qt::AlignCenter, enabled ? QIcon::Normal : QIcon::Disabled);
                }
                return;
            }
        }
        if (cc == CC_ScrollBar) {
            auto r = subControlRect(cc, o, SC_ScrollBarSlider, w);
            const int pad = hover || down ? 1 : 2;
            auto color = ink;
            color.setAlphaF(down ? .58 : hover ? .42 : .22);
            rounded(p, r.adjusted(pad, pad, -pad, -pad), 4, color);
            return;
        }
        WorkspaceButtons::drawComplexControl(cc, o, p, w);
    }
};
} // namespace

QWidget *CosetUi::surface(Surface kind) {
    return new Panel(kind);
}

QFrame *CosetUi::settingsGroup() {
    auto group = new QFrame;
    group->setObjectName("settingGroup");
    group->setStyleSheet("QFrame#settingGroup { background:palette(base); border: 1px solid "
                         "palette(midlight); border-radius: 10px; }");
    return group;
}

void CosetUi::textPanel(QWidget *panel) {
    if (dynamic_cast<DesktopStyle *>(qApp->style()))
        panel->setStyleSheet("QPlainTextEdit, QListWidget { background:palette(base);border:1px solid "
                             "palette(midlight);border-radius:8px; padding: 5px;} "
                             "QPlainTextEdit:focus, QListWidget:focus {border-color:palette(highlight);}");
}

void CosetUi::installStyle() {
    // Desktop themes (for instance Breeze or a user-specified high contrast
    // style) provide their own controls. Only replace the generic fallback.
    if (!qEnvironmentVariableIsEmpty("QT_STYLE_OVERRIDE"))
        return;
    const auto key = qApp->style()->objectName().toLower();
#ifdef Q_OS_WIN
    if (key == "windows11" || key == "windowsvista" || key == "windows") {
        QApplication::setStyle(new WorkspaceButtons(key));
        return;
    }
#endif
    if (key != "fusion")
        return;
    auto pal = qApp->palette();
    const auto normal = qApp->font();
    QApplication::setStyle(new DesktopStyle);
    if (normal.family() == "Sans Serif" || normal.family() == "DejaVu Sans") {
        auto font = normal;
        font.setFamilies({"Ubuntu Sans", "Cantarell", "Noto Sans", normal.family()});
        if (font.pointSizeF() > 0)
            font.setPointSizeF(qMax<qreal>(10.5, font.pointSizeF()));
        font.setHintingPreference(QFont::PreferNoHinting);
        qApp->setFont(font);
    }
    if (pal.base().color() == Qt::white && pal.windowText().color() == Qt::black) {
        pal.setColor(QPalette::Window, QColor("#f5f6f7"));
        pal.setColor(QPalette::Button, QColor("#f0f1f3"));
        pal.setColor(QPalette::AlternateBase, QColor("#f6f7f8"));
        pal.setColor(QPalette::Midlight, QColor("#dfe1e5"));
        pal.setColor(QPalette::Mid, QColor("#c7cbd0"));
        for (auto role : {QPalette::WindowText, QPalette::Text, QPalette::ButtonText}) {
            pal.setColor(role, QColor("#292d35"));
            pal.setColor(QPalette::Disabled, role, QColor("#8c929c"));
        }
        pal.setColor(QPalette::PlaceholderText, QColor("#727985"));
        if (pal.highlight().color() == QColor("#308cc6")) {
            pal.setColor(QPalette::Highlight, QColor("#2166c2"));
            pal.setColor(QPalette::HighlightedText, Qt::white);
            pal.setColor(QPalette::Link, QColor("#185db7"));
        }
    }
    qApp->setPalette(pal);
}
