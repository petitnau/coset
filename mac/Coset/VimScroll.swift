import AppKit
import QuartzCore

/// The text selection changes immediately. Only the local viewport animates,
/// so a scroll never generates a stream of intermediate coauthor cursors.
final class VimScroll: NSObject {
    private weak var view: SourceView?
    private var display: CADisplayLink?
    private var deadline: DispatchWorkItem?
    private var began: CFTimeInterval?
    private var duration = 0.0
    private var start: CGFloat = 0
    private(set) var destination: CGFloat?
    private(set) var cursor: CGRect?
    private var fromCaret: CGRect = .zero
    private var toCaret: CGRect = .zero

    init(_ view: SourceView) { self.view = view }

    func stop(finish: Bool = false) {
        guard let target = destination else { return }
        display?.invalidate()
        deadline?.cancel()
        display = nil
        deadline = nil
        destination = nil
        cursor = nil
        if let view {
            if finish {
                view.restore(CGPoint(x: view.visibleRect.minX, y: target))
                view.project?.reading.moved(.source)
            }
            view.needsDisplay = true
        }
    }

    /// Receiving a new document revision need not interrupt a half page.
    /// Continue the current curve when the target row stayed in place.
    func retarget(to offset: Int) {
        guard destination != nil else { return }
        guard let next = view?.position(offset) else {
            stop()
            return
        }
        if next.minY == toCaret.minY {
            toCaret = next
            return
        }
        page(from: toCaret, to: next, animated: true)
    }

    /// Retarget from the currently displayed position toward the accumulated
    /// endpoint. Quick repeats and direction reversals never queue animations.
    func page(from old: CGRect, to new: CGRect, animated: Bool) {
        guard let view, let clip = view.enclosingScrollView?.contentView else { return }
        view.project?.reading.input(.source)
        let origin = clip.bounds.origin
        var y = (destination ?? origin.y) + new.minY - old.minY
        y = max(new.maxY - clip.bounds.height, min(y, new.minY))
        let goal =
            clip.constrainBoundsRect(
                CGRect(x: origin.x, y: y, width: clip.bounds.width, height: clip.bounds.height)
            )
            .minY
        let previous = cursor ?? old
        stop()
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            view.window != nil, abs(goal - origin.y) > 0.5
        else {
            view.restore(CGPoint(x: origin.x, y: goal))
            view.project?.reading.moved(.source)
            return
        }
        start = origin.y
        destination = goal
        fromCaret = previous
        toCaret = new
        cursor = previous
        began = nil
        #if COSET_QA
            firstFrameY = nil
        #endif
        duration = min(0.24, 0.12 + 0.13 * Double(abs(goal - start) / max(1, clip.bounds.height)))
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        display = link
        link.add(to: .main, forMode: .common)
        scheduleFinish()
    }

    // A window can stop getting display callbacks before or during a scroll.
    private func scheduleFinish() {
        deadline?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.stop(finish: true) }
        deadline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.07, execute: work)
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard link === display else { return }
        advance(at: CACurrentMediaTime(), frameDuration: link.targetTimestamp - link.timestamp)
    }

    private func advance(at now: CFTimeInterval, frameDuration: CFTimeInterval) {
        // Layout can delay the first callback by almost the entire animation.
        // Give that frame one refresh interval, then use real elapsed time.
        if began == nil {
            began = now - min(1.0 / 60, max(1.0 / 240, frameDuration))
            scheduleFinish()
        }
        guard let began else { return }
        render(at: min(1, max(0, (now - began) / duration)))
    }

    #if COSET_QA
        private(set) var firstFrameY: CGFloat?
        /// AppKit suspends CADisplayLink for occluded test windows.
        func sampleOccludedFrame() { advance(at: CACurrentMediaTime(), frameDuration: 1.0 / 60) }
    #endif

    private func render(at t: Double) {
        guard let goal = destination, let view else {
            stop()
            return
        }
        if t >= 1 {
            stop(finish: true)
            return
        }
        let eased = CGFloat(1 - (1 - t) * (1 - t) * (1 - t))
        let y = start + (goal - start) * eased
        var caret = fromCaret
        caret.origin.x += (toCaret.minX - fromCaret.minX) * eased
        caret.origin.y += (toCaret.minY - fromCaret.minY) * eased
        cursor = caret
        view.restore(CGPoint(x: view.visibleRect.minX, y: y))
        #if COSET_QA
            if firstFrameY == nil { firstFrameY = view.visibleRect.minY }
        #endif
        view.project?.reading.moved(.source)
        view.needsDisplay = true
    }
}
