#if DEBUG
import AppKit
import ObjectiveC

/// For SNIFIX_SNAPSHOT: no window of this process may be seen, whoever opens it, and the app never takes the focus.
/// Sheets, popovers and menus are windows of their own, so every window is made transparent right before it is shown
/// and stays that way. Pictures are drawn from the views and don't depend on it. (Same idea as in Postix.)
enum QuietWindows {
    nonisolated(unsafe) private static var on = false

    static func start() {
        guard !on, ProcessInfo.processInfo.environment["SNIFIX_SNAPSHOT"] != nil else { return }
        on = true
        swap(#selector(setter: NSWindow.alphaValue), #selector(NSWindow.quiet_setAlphaValue(_:)))
        swap(#selector(NSWindow.order(_:relativeTo:)), #selector(NSWindow.quiet_order(_:relativeTo:)))
        swap(#selector(NSWindow.orderFront(_:)), #selector(NSWindow.quiet_orderFront(_:)))
        swap(#selector(NSWindow.orderFrontRegardless), #selector(NSWindow.quiet_orderFrontRegardless))
        swap(#selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.quiet_makeKeyAndOrderFront(_:)))
        swap(#selector(NSWindow.addChildWindow(_:ordered:)), #selector(NSWindow.quiet_addChildWindow(_:ordered:)))
    }

    static var isOn: Bool { on }

    private static func swap(_ a: Selector, _ b: Selector) {
        guard let x = class_getInstanceMethod(NSWindow.self, a), let y = class_getInstanceMethod(NSWindow.self, b) else { return }
        method_exchangeImplementations(x, y)
    }
}

extension NSWindow {
    fileprivate func hush() { alphaValue = 0; hasShadow = false; ignoresMouseEvents = true }
    @objc fileprivate func quiet_setAlphaValue(_ v: CGFloat) { quiet_setAlphaValue(0) }
    @objc fileprivate func quiet_order(_ place: NSWindow.OrderingMode, relativeTo other: Int) { if place != .out { hush() }; quiet_order(place, relativeTo: other) }
    @objc fileprivate func quiet_orderFront(_ s: Any?) { hush(); quiet_orderFront(s) }
    @objc fileprivate func quiet_orderFrontRegardless() { hush(); quiet_orderFrontRegardless() }
    @objc fileprivate func quiet_makeKeyAndOrderFront(_ s: Any?) { hush(); quiet_makeKeyAndOrderFront(s) }
    @objc fileprivate func quiet_addChildWindow(_ w: NSWindow, ordered: NSWindow.OrderingMode) { w.hush(); quiet_addChildWindow(w, ordered: ordered) }
}
#endif
