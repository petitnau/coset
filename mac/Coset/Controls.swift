import AppKit
import SwiftUI

enum Paint {
    static let accent = Color.accentColor
    static let button = Color(nsColor: .controlAccentColor)
    static let paper = Color(nsColor: .editorPaper)
    static let ink = Color(nsColor: .labelColor)
    static let body = Color.primary.opacity(0.83)
    static let faint = Color(nsColor: .secondaryLabelColor)
    static let subtle = Color(nsColor: .pair(0x8b96a1, 0x909ca8))
    static let line = Color(nsColor: .separatorColor)
    static let softLine = Color(nsColor: .pair(0xe8eaed, 0x333942))
    static let panel = Color(nsColor: .pair(0xf4f5f7, 0x23282e))
    static let bar = Color(nsColor: .pair(0xfbfbfc, 0x292a2d))
    static let header = Color(nsColor: .pair(0xf9fafb, 0x292d34))
    static let selected = Color.accentColor.opacity(0.145)
    static let hover = Color.primary.opacity(0.055)
    static let alert = Color(nsColor: .pair(0xb84630, 0xf2997f))
    static let blue = Color(nsColor: .pair(0x4478bb, 0x95bbed))
    static let purple = Color(nsColor: .pair(0x8656aa, 0xcfa6ef))
    static let orange = Color(nsColor: .pair(0xbd682b, 0xf4b27a))
}

struct Rule: View {
    var vertical = false
    var body: some View {
        Rectangle().fill(Paint.line).frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
    }
}

struct HoverButton: ButtonStyle {
    var selected = false
    var compact = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        Skin(label: configuration.label, selected: selected, pressed: configuration.isPressed, compact: compact)
            .opacity(enabled ? 1 : 0.38)
    }
    private struct Skin: View {
        let label: ButtonStyle.Configuration.Label
        let selected: Bool
        let pressed: Bool
        let compact: Bool
        @State var hover = false
        var body: some View {
            label
                .padding(.horizontal, compact ? 4 : 7)
                .frame(minWidth: compact ? 22 : 28, minHeight: compact ? 22 : 28)
                .background(
                    selected
                        ? Paint.selected
                        : (pressed ? Color.primary.opacity(0.12) : (hover ? Paint.hover : Color.clear)),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .contentShape(Rectangle()).onHover { hover = $0 }
        }
    }
}

struct ToolButton: View {
    let icon: String
    let hint: String
    var selected = false
    var small = false
    var action: () -> Void
    init(_ icon: String, _ hint: String, selected: Bool = false, small: Bool = false, action: @escaping () -> Void)
    {
        self.icon = icon
        self.hint = hint
        self.selected = selected
        self.small = small
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: small ? 12 : 14, weight: .medium))
                .foregroundStyle(selected ? Paint.accent : Paint.body)
        }
        .buttonStyle(HoverButton(selected: selected, compact: small)).help(hint).accessibilityLabel(hint)
    }
}

struct MainButton: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.white)
            .padding(.horizontal, 14).frame(height: 31)
            .background(
                Paint.button.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: 8)
            )
            .opacity(enabled ? 1 : 0.43)
    }
}
struct OutlineButton: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12.5, weight: .medium)).foregroundStyle(Paint.ink)
            .padding(.horizontal, 11).frame(height: 30)
            .background(configuration.isPressed ? Paint.hover : Paint.paper, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Paint.line))
            .opacity(enabled ? 1 : 0.4)
    }
}

struct Subheading: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased()).font(.system(size: 10.4, weight: .semibold)).tracking(0.85)
            .foregroundStyle(Paint.faint)
    }
}

struct FileIcon: View {
    let file: ProjectFile
    var selected = false
    var color: Color {
        if selected { return Paint.accent }
        switch file.ext {
        case "bib", "bst": return Paint.orange
        case "tex", "ltx": return Paint.blue
        case "pdf": return Paint.alert
        default: return file.isSource ? Paint.faint : Paint.purple
        }
    }
    var body: some View {
        Image(systemName: file.icon).font(.system(size: 13, weight: .regular)).foregroundStyle(color)
            .frame(width: 17)
    }
}

struct DragRule: View {
    var inverse = false
    let start: CGFloat
    let range: ClosedRange<CGFloat>
    let onChange: (CGFloat) -> Void
    @State private var anchor: CGFloat?
    @State private var over = false
    var body: some View {
        Rectangle().fill(over || anchor != nil ? Paint.accent.opacity(0.65) : Paint.line)
            .frame(width: over || anchor != nil ? 2 : 1)
            .frame(width: 7).contentShape(Rectangle())
            .onHover { v in
                guard over != v else { return }
                over = v
                if v { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { v in
                        if anchor == nil { anchor = start }
                        let w = (anchor ?? start) + (inverse ? -v.translation.width : v.translation.width)
                        onChange(max(range.lowerBound, min(range.upperBound, w)))
                    }
                    .onEnded { _ in anchor = nil }
            )
            .frame(width: 1)
            .zIndex(9)
    }
}

struct EmptyViewMessage: View {
    let symbol: String, title: String, detail: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 29, weight: .light)).foregroundStyle(Paint.faint)
            Text(title).font(.system(size: 16, weight: .semibold)).foregroundStyle(Paint.ink)
            Text(detail).font(.system(size: 12.5)).foregroundStyle(Paint.faint).multilineTextAlignment(.center)
                .lineSpacing(3).frame(maxWidth: 275)
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct Glyph: View {
    var name: String
    var help: String
    var selected: Bool
    var size: CGFloat
    var action: () -> Void
    @State var hover = false
    init(
        _ name: String, _ help: String, _ selected: Bool = false, _ size: CGFloat = 14,
        _ action: @escaping () -> Void
    ) {
        self.name = name
        self.help = help
        self.selected = selected
        self.size = size
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: size, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.accentColor : Color.primary.opacity(0.8))
                .frame(width: 28, height: 27)
                .background(
                    selected ? Paint.selected : hover ? .secondary.opacity(0.12) : .clear,
                    in: RoundedRectangle(cornerRadius: 7)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : []).help(help).accessibilityLabel(help)
        .onHover { hover = $0 }
    }
}
