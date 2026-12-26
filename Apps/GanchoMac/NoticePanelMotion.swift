import AppKit
import GanchoDesign

/// How a floating notice (a toast, the copy HUD, the run strip) enters and
/// leaves: it fades in as it drops into place and fades out where it sits.
/// Under Reduce Motion it only fades.
@MainActor
enum NoticePanelMotion {
    /// Orders `panel` front at `origin`. One already on screen is moved there
    /// without arriving again, so a notice that replaces another does not blink.
    static func present(_ panel: NSPanel, at origin: NSPoint) {
        let frame = NSRect(origin: origin, size: panel.frame.size)
        let replaces = panel.isVisible
        let reduceMotion = GanchoMotion.systemReducesMotion
        let travel = replaces ? 0 : GanchoMotion.noticeTravel(reduceMotion: reduceMotion)
        // Also ends an arrival or a fade-out still running from the last notice.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            panel.animator().alphaValue = replaces ? 1 : 0
            panel.animator().setFrame(frame.offsetBy(dx: 0, dy: travel), display: true)
        }
        panel.orderFrontRegardless()
        guard !replaces else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = GanchoMotion.arriveDuration(reduceMotion: reduceMotion)
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(frame, display: true)
        }
    }

    /// Fades `panel` out, then orders it out unless a new notice took it over.
    static func dismiss(_ panel: NSPanel) {
        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = GanchoMotion.leaveDuration(
                reduceMotion: GanchoMotion.systemReducesMotion)
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        } completionHandler: {
            Task { @MainActor in
                guard panel.alphaValue == 0 else { return }
                panel.orderOut(nil)
            }
        }
    }
}
