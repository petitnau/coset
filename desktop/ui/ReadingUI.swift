/// The native PDF views own scale, scrolling and rendering. Menus are
/// derived here, on demand, without calling across the bridge on scroll.
enum ReadingUI {
    enum Group: String, CaseIterable {
        case follow, pages, zoom
    }
    enum Fit: String, CaseIterable {
        case width, page, actual
        var title: String {
            switch self {
            case .width: return "Fit Width"
            case .page: return "Fit Page"
            case .actual: return "Actual Size"
            }
        }
    }

    static let step = 1.125
    static let percentages = [50, 75, 90, 100, 110, 125, 150, 200, 300]
    static let link = "Link Scrolling"
    static let unlink = "Unlink Scrolling"
    static let linkSetting = "Link source and PDF scrolling"
    static let zoom = "Zoom"
    static let zoomIn = "Zoom In"
    static let zoomOut = "Zoom Out"
    static let previous = "Previous Page"
    static let next = "Next Page"
    static let goToPage = "Go to Page…"
    static let goToLine = "Go to Line…"
    static let jump = "Jump to PDF"
    static let jumpPair = "Jump to Matching Delimiter"
    static let previousTab = "Previous Tab"
    static let nextTab = "Next Tab"
    static let findNext = "Find Next"
    static let findPrevious = "Find Previous"
    static let find = "Find in File"
    static let searchPDF = "Find in PDF"
    static let pageShortcut = WorkspaceUI.Shortcut(key: .character("p"), shift: true)
    static let jumpShortcut = WorkspaceUI.Shortcut(key: .character("j"), shift: true)
    static let lineShortcut = WorkspaceUI.Shortcut(key: .character("l"))

    static func adjacentTab(_ current: Int, count: Int, backward: Bool) -> Int? {
        guard count > 1, (0..<count).contains(current) else { return nil }
        if backward { return current == 0 ? count - 1 : current - 1 }
        return current + 1 == count ? 0 : current + 1
    }

    static func ranges(_ count: Int) -> [ClosedRange<Int>] {
        guard count > 0 else { return [] }
        return stride(from: 1, through: count, by: 40).map { first in first...min(count, first + 39) }
    }

    static func page(_ text: String, count: Int) -> Int? {
        guard let value = Int(text), value > 0, value <= count else { return nil }
        return value
    }
}
