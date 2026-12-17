import AppKit
import ApplicationServices
import Synchronization

extension Control {
    public enum ScrollDirection: String, Sendable, CaseIterable {
        case up, down
        case top, bottom

        var key: String {
            switch self {
            case .up: "pageup"
            case .down: "pagedown"
            case .top: "home"
            case .bottom: "end"
            }
        }
    }

    public enum Scrolled: Sendable, Equatable {
        case moved(position: Double?)
        case stayed
        case wheeled
    }

    public enum CantScroll: LocalizedError {
        case nothingScrolls
        case stuckInField

        public var errorDescription: String? {
            switch self {
            case .nothingScrolls: "Nothing there scrolls. Give the number of a control inside the part that should scroll."
            case .stuckInField: "The cursor stayed in a text field, where scrolling keys would only move it. Click something on the page first."
            }
        }
    }

    @concurrent
    public static func scroll(_ direction: ScrollDirection, in app: NSRunningApplication, near number: Int? = nil) async throws -> Scrolled {
        try checkNotStopped()
        let window = try await shownWindow(of: app)
        try checkAllowed(app, window: window.title)
        let start = try number.map { try find($0) }
        let area = if let start { enclosingScrollArea(of: start.element) } else { largestScrollArea(in: window.element) }
        if let start {
            try await pointCursor(at: start.element)
        } else if let area, !isMostOf(Accessibility.attributes(of: window.element).frame, Accessibility.attributes(of: area).frame) {
            try await pointCursor(at: area)
        }
        if let area, let bar = verticalBar(of: area) {
            return try await moveBar(bar, of: area, direction)
        }
        guard let page = start.map(\.element).flatMap(webArea(holding:)) ?? area.flatMap(webArea(in:)) else {
            throw CantScroll.nothingScrolls
        }
        try await bringForward(app)
        let controls = WebControls(in: page)
        if let start {
            return try await press(direction, on: start.kind.takesText ? page : start.element, watching: controls, in: app)
        }
        let site = Site(app: app, page: page)
        let tries = [page, controls.nearestMiddle(of: page)].compactMap(\.self)
        for element in scrollsAPart.withLock({ $0.contains(site) }) ? tries.reversed() : tries {
            if try await press(direction, on: element, watching: controls, in: app) != .stayed {
                let partWorked = element != page
                scrollsAPart.withLock { sites in
                    if partWorked { sites.insert(site) } else { sites.remove(site) }
                }
                return .moved(position: nil)
            }
        }
        return .stayed
    }

    @concurrent
    public static func scroll(_ direction: ScrollDirection, in app: NSRunningApplication, at spot: CGPoint) async throws -> Scrolled {
        let found = try await Control.spot(spot, in: app)
        try await pointCursor(at: found.point, in: app.processIdentifier)
        if !isOnWebPage(found.element), let area = enclosingScrollArea(of: found.element), let bar = verticalBar(of: area) {
            return try await moveBar(bar, of: area, direction)
        }
        try await pointerScroll(direction, by: wheelDistance(direction, window: found.windowFrame), at: found.point, in: app,
                                window: found.window)
        return .wheeled
    }

    static func wheelDistance(_ direction: ScrollDirection, window: CGRect) -> Double {
        let screenful = 0.8 * window.height
        return direction == .top || direction == .bottom ? 10 * screenful : screenful
    }

    private static let scrollsAPart = Mutex<Set<Site>>([])

    struct Site: Hashable, Sendable {
        let app: pid_t
        let host: String

        init(app: NSRunningApplication, page: AXUIElement) {
            self.app = app.processIdentifier
            host = (Accessibility.value(page, "AXURL") as URL?)?.host() ?? ""
        }
    }

    private static func press(_ direction: ScrollDirection, on element: AXUIElement, watching controls: WebControls,
                              in app: NSRunningApplication) async throws -> Scrolled {
        guard try await focusOutsideFields(element, app: app) else { throw CantScroll.stuckInField }
        let before = controls.places()
        try await Keys.press(KeyCombo(direction.key)!, to: app.processIdentifier)
        for _ in 0 ..< 10 {
            try await Task.sleep(for: .milliseconds(100))
            if controls.places() != before {
                try await controls.waitUntilStill()
                return .moved(position: nil)
            }
        }
        return .stayed
    }

    // MARK: Mac apps

    private static func moveBar(_ bar: AXUIElement, of area: AXUIElement, _ direction: ScrollDirection) async throws -> Scrolled {
        let now = (Accessibility.value(bar, kAXValueAttribute) as NSNumber?)?.doubleValue ?? 0
        let shown = Accessibility.attributes(of: area).frame.height
        let whole = (Accessibility.value(area, "AXContents") as [AXUIElement]?)?.first.map { Accessibility.attributes(of: $0).frame.height }
        let next = barPosition(from: now, direction, shown: shown, whole: whole ?? shown * 4)
        guard abs(next - now) > 0.001 else { return .stayed }
        AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, next as CFNumber)
        try await Task.sleep(for: .milliseconds(100))
        let after = (Accessibility.value(bar, kAXValueAttribute) as NSNumber?)?.doubleValue ?? next
        return abs(after - now) > 0.001 ? .moved(position: after) : .stayed
    }

    static func barPosition(from now: Double, _ direction: ScrollDirection, shown: Double, whole: Double) -> Double {
        let screenful = 0.9 * shown / max(whole - shown, 1)
        return switch direction {
        case .top: 0
        case .bottom: 1
        case .up: max(0, now - screenful)
        case .down: min(1, now + screenful)
        }
    }

    private static func verticalBar(of area: AXUIElement) -> AXUIElement? {
        let bar: AXUIElement? = Accessibility.value(area, kAXVerticalScrollBarAttribute)
        var settable = DarwinBoolean(false)
        guard let bar, AXUIElementIsAttributeSettable(bar, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue else { return nil }
        return bar
    }

    // MARK: Finding what scrolls

    private static func enclosingScrollArea(of element: AXUIElement) -> AXUIElement? {
        ancestors(of: element).first { Accessibility.value($0, kAXRoleAttribute) == kAXScrollAreaRole as String }
    }

    private static func largestScrollArea(in window: AXUIElement) -> AXUIElement? {
        var best: (element: AXUIElement, size: Double)?
        var stack = [window], visited = 0
        while let element = stack.popLast(), visited < 3_000 {
            visited += 1
            let info = Accessibility.attributes(of: element)
            if info.role == kAXScrollAreaRole {
                let size = Double(info.frame.width * info.frame.height)
                if size > best?.size ?? 0 { best = (element, size) }
            }
            if info.role != "AXWebArea" { stack += info.children }
        }
        return best?.element
    }

    private static func webArea(in area: AXUIElement) -> AXUIElement? {
        Accessibility.children(area).first { Accessibility.value($0, kAXRoleAttribute) == "AXWebArea" }
    }

    private static func focusOutsideFields(_ element: AXUIElement, app: NSRunningApplication) async throws -> Bool {
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        for _ in 0 ..< 5 {
            if focus(in: app) == .other { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}

private struct WebControls {
    private let found: [(element: AXUIElement, kind: Control.Kind, frame: CGRect)]

    init(in page: AXUIElement) {
        var found: [(AXUIElement, Control.Kind, CGRect)] = [], stack = [page], visited = 0
        while let element = stack.popLast(), visited < 8_000, found.count < Control.mostControls {
            visited += 1
            let info = Accessibility.attributes(of: element)
            if let kind = Control.kind(ofRole: info.role) {
                found.append((element, kind, info.frame))
                if !kind.takesText { continue }
            }
            stack += info.children.reversed()
        }
        self.found = found
    }

    func places() -> [CGFloat] {
        found.map { control in
            guard let value: AXValue = Accessibility.value(control.element, kAXPositionAttribute) else { return -1 }
            var point = CGPoint.zero
            AXValueGetValue(value, .cgPoint, &point)
            return point.y
        }
    }

    func waitUntilStill() async throws {
        var last = places()
        for _ in 0 ..< 15 {
            try await Task.sleep(for: .milliseconds(100))
            let now = places()
            if now == last { return }
            last = now
        }
    }

    func nearestMiddle(of page: AXUIElement) -> AXUIElement? {
        let middle = Accessibility.attributes(of: page).frame
        let distance = { (frame: CGRect) in hypot(frame.midX - middle.midX, frame.midY - middle.midY) }
        return found.filter { !$0.kind.takesText && !Control.isOutOfView($0.frame) }
            .min { distance($0.frame) < distance($1.frame) }?.element
    }
}
