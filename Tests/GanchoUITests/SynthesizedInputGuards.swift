import XCTest

/// XCUITest events are GLOBAL: synthesized keys land on whatever app/element
/// really has keyboard focus, and coordinate clicks land on whatever window
/// owns that screen point. Gancho is a menu-bar agent, so foregrounding it can
/// silently fail under the runner — and then every "fallback" keystroke or raw
/// click drives an UNRELATED app on the developer's desktop (a local run once
/// select-all-deleted and typed into another app this way). Every synthesized
/// input path in this target must pass these guards first and skip otherwise.
enum SynthesizedInput {
    /// Call before any app-level `typeText`/`typeKey` or any coordinate
    /// click. Throws `XCTSkip` — not a failure: a runner that can't
    /// foreground the agent is an environment limitation, and continuing
    /// would type into someone else's windows.
    @MainActor
    static func requireForeground(_ app: XCUIApplication) throws {
        if app.state != .runningForeground {
            // A launch does not take the foreground from an app the user is in.
            app.activate()
            _ = app.wait(for: .runningForeground, timeout: 3)
        }
        guard app.state == .runningForeground else {
            throw XCTSkip("app under test is not frontmost — skipping synthesized input")
        }
    }

    /// True when `element` will actually receive synthesized keys. Element-
    /// scoped `typeText` checks this itself (and errors); app-scoped typing
    /// checks nothing, so callers must gate on this.
    @MainActor
    static func hasKeyboardFocus(_ element: XCUIElement) -> Bool {
        (element.value(forKey: "hasKeyboardFocus") as? Bool) ?? false
    }

    /// Waits briefly for `element` to hold keyboard focus (a click's focus
    /// grant is asynchronous for a window that just became key).
    @MainActor
    static func waitForKeyboardFocus(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if hasKeyboardFocus(element) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return hasKeyboardFocus(element)
    }

    /// Posts macOS's alternate context-menu gesture at an element. XCUITest
    /// exposes `rightClick()` but no control-click API, so this narrow helper is
    /// the only honest way to guard responder bridges that handle left-button
    /// drag sequences without swallowing the Control modifier path.
    @MainActor
    static func controlClick(_ element: XCUIElement, in app: XCUIApplication) throws {
        try requireForeground(app)
        guard element.exists, !element.frame.isEmpty, !element.frame.isInfinite else {
            throw XCTSkip("control-click target has no usable frame on this runner")
        }
        let point = CGPoint(x: element.frame.midX, y: element.frame.midY)
        guard CGDisplayBounds(CGMainDisplayID()).contains(point) else {
            throw XCTSkip("control-click target is outside the main display")
        }
        guard
            let source = CGEventSource(stateID: .hidSystemState),
            let down = CGEvent(
                mouseEventSource: source, mouseType: .leftMouseDown,
                mouseCursorPosition: point, mouseButton: .left),
            let up = CGEvent(
                mouseEventSource: source, mouseType: .leftMouseUp,
                mouseCursorPosition: point, mouseButton: .left)
        else {
            throw XCTSkip("the runner could not synthesize a control-click")
        }
        down.flags = .maskControl
        up.flags = .maskControl
        down.post(tap: .cghidEventTap)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        up.post(tap: .cghidEventTap)
    }
}

/// Focuses `field` and types `text` character by character, guarded end to
/// end: app frontmost, focus click, keyboard-focus grant, and a final value
/// assert so dropped characters fail here instead of corrupting the caller's
/// next assertion. Shared by every suite that fills a text field.
@MainActor
func typeTextReliably(
    _ text: String,
    into field: XCUIElement,
    in app: XCUIApplication,
    file: StaticString = #filePath,
    line: UInt = #line
) throws {
    // ⌘A + delete + typing are app-LEVEL events: if Gancho isn't frontmost or
    // the field never takes focus, they land on whatever app/element actually
    // has the keyboard — select-all-deleting someone else's text. Skip (not
    // fail) when the environment can't grant us the keyboard safely.
    try SynthesizedInput.requireForeground(app)
    // A field that exists but isn't hittable yet (overlaid during a transition,
    // or under a form's fold) gets a short wait, never a raw coordinate click:
    // the AX frame of an offscreen element is clamped to the screen edge or
    // sits over a different control, and the click lands there instead.
    guard field.waitForHittable(timeout: 2) else {
        throw XCTSkip(
            "field is not hittable — skipping synthesized input", file: file, line: line)
    }
    field.click()
    guard SynthesizedInput.waitForKeyboardFocus(field, timeout: 2) else {
        throw XCTSkip("keyboard focus not grantable to the field — skipping synthesized input")
    }

    app.typeKey("a", modifierFlags: .command)
    app.typeKey(.delete, modifierFlags: [])
    for character in text {
        app.typeText(String(character))
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }

    XCTAssertEqual(
        field.value as? String, text,
        "text entry must not drop characters before asserting picker state",
        file: file,
        line: line)
}

extension XCUIElement {
    /// `waitForExistence` first looks after a second even when the element is
    /// already there; one check up front skips that second.
    @MainActor
    func appears(within timeout: TimeInterval) -> Bool {
        exists || waitForExistence(timeout: timeout)
    }

    /// Shared replacement for the per-file `exists == false` expectations:
    /// polls until the element leaves the hierarchy instead of asserting a
    /// single stale snapshot.
    @MainActor
    func waitForNonexistence(timeout: TimeInterval) -> Bool {
        if !exists { return true }
        let predicate = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: self)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    /// Polls until the element's label reads `label`, checking once up front
    /// (only when it exists: reading `label` on a missing element fails the test).
    @MainActor
    func waitForLabel(_ label: String, timeout: TimeInterval = 5) -> Bool {
        if exists, self.label == label { return true }
        let predicate = NSPredicate(format: "label == %@", label)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: self)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    /// Polls until the element reports itself hittable. XCTest evaluates a
    /// predicate expectation once per second, so a timeout under one second
    /// gets only the check up front — pass at least 1. A caller that falls
    /// back to a coordinate click when this times out must check
    /// `isCenterOnDisplay` first (see `MCPAccessUITests.revokeGrant`). The MCP
    /// revoke failures once blamed on a misreported hittable flag were a
    /// window opening partly off-screen: XCTest was right, and the fallback
    /// clicked a point clamped to the screen edge.
    @MainActor
    func waitForHittable(timeout: TimeInterval) -> Bool {
        if exists && isHittable { return true }
        let predicate = NSPredicate(format: "exists == true AND hittable == true")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: self)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    /// Clicks, then waits for `predicate` on `target`, and clicks once more if it
    /// doesn't hold: a click right after typing can land while the panel redraws
    /// the refreshed list, and the app drops it.
    @MainActor
    func click(until predicate: NSPredicate, on target: XCUIElement? = nil) -> Bool {
        let holds = { (timeout: TimeInterval) in
            let expectation = XCTNSPredicateExpectation(
                predicate: predicate, object: target ?? self)
            return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
        }
        for _ in 0..<2 where exists {
            click()
            if holds(2) { return true }
        }
        return holds(3)
    }

    /// Scrolls `container` until `self` is hittable and reports the outcome, so
    /// the caller decides between skip and fail. The wheel sign that moves
    /// content toward the fold depends on the host's scroller settings, so the
    /// probe walks one way and then back past the origin. `scroll` already
    /// waits for the app to idle, so one hittability snapshot per step is
    /// enough. Wheel events land on the window under the pointer: call
    /// `SynthesizedInput.requireForeground` first.
    @MainActor
    func revealByScrolling(
        in container: XCUIElement,
        deltas: [CGFloat]? = nil
    ) -> Bool {
        if isHittable { return true }
        for delta in deltas ?? Self.revealDeltas(visibleHeight: container.frame.height) {
            container.scroll(byDeltaX: 0, deltaY: delta)
            if isHittable { return true }
        }
        return false
    }

    /// 1200 pt one way, then 1200 pt past the origin the other way, in steps
    /// shorter than the visible height so no row can sit between two of them.
    nonisolated static func revealDeltas(visibleHeight: CGFloat) -> [CGFloat] {
        let step = min(400, max(100, visibleHeight / 2))
        let count = Int((1200 / step).rounded(.up))
        return Array(repeating: -step, count: count) + Array(repeating: step, count: 2 * count)
    }

    /// True when the element's center lies on an active display. A coordinate
    /// click aimed anywhere else is clamped to the nearest screen edge and
    /// lands on whatever sits there.
    @MainActor
    var isCenterOnDisplay: Bool {
        guard exists, !frame.isEmpty, !frame.isInfinite else { return false }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var displayCount: UInt32 = 0
        guard
            CGGetActiveDisplayList(UInt32(displays.count), &displays, &displayCount) == .success
        else { return false }
        return displays.prefix(Int(displayCount)).contains { display in
            CGDisplayBounds(display).contains(center)
        }
    }
}
