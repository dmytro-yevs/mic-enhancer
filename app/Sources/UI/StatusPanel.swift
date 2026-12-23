import AppKit
import SwiftUI

/// Borderless panel shown under the status item. Unlike NSPopover, its frame is always clamped
/// to the visible frame of the status item's screen, and content taller than the screen scrolls.
@MainActor
final class StatusPanel: NSPanel {
    var onVisibilityChange: ((Bool) -> Void)?

    private let scrollView = NSScrollView()
    private var hostingView: NSHostingView<AnyView>!
    private weak var anchor: NSStatusBarButton?
    private var contentSizeValue: CGSize = .zero
    private var monitors: [Any] = []
    /// Set when a mouse-down on the status item closed the panel (it resigns key first);
    /// the button action that follows on mouse-up must then not reopen it.
    private var closedByAnchorClick: TimeInterval?
    private var closingFromToggle = false

    private static let margin: CGFloat = 8
    private static let gapBelowMenuBar: CGFloat = 4
    private static let initialSize = CGSize(width: 340, height: 600)

    init<Content: View>(content: Content) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .statusBar
        hasShadow = true
        isOpaque = false
        backgroundColor = .clear
        hidesOnDeactivate = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        let measured = content
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { [weak self] size in
                self?.contentSizeDidChange(size)
            }
        hostingView = NSHostingView(rootView: AnyView(measured))
        // The frame is set from the measured size; without this every SwiftUI update (the live
        // waveform redraws at 30 Hz) would also invalidate Auto Layout for the whole window.
        hostingView.sizingOptions = []

        scrollView.documentView = hostingView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let background = PanelBackgroundView()
        background.material = .popover
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 22
        background.layer?.masksToBounds = true
        background.layer?.borderWidth = 0.5
        background.addSubview(scrollView)
        scrollView.autoresizingMask = [.width, .height]
        contentView = background
    }

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) { close() }

    override func resignKey() {
        super.resignKey()
        close()
    }

    func toggle(below button: NSStatusBarButton) {
        if let closedAt = closedByAnchorClick {
            closedByAnchorClick = nil
            // This click already closed the panel on mouse-down: keep it closed.
            if ProcessInfo.processInfo.systemUptime - closedAt < 1 { return }
        }
        if isVisible {
            closingFromToggle = true
            close()
            closingFromToggle = false
        } else {
            show(below: button)
        }
    }

    func show(below button: NSStatusBarButton) {
        anchor = button
        // With `sizingOptions = []` the hosting view may not report a fitting size; the content
        // reports its real size through onGeometryChange as soon as it is laid out.
        let fitting = hostingView.fittingSize
        if fitting.width > 0, fitting.height > 0 { contentSizeValue = fitting }
        else if contentSizeValue == .zero { contentSizeValue = Self.initialSize }
        layoutFrame()
        scrollView.documentView?.scroll(.zero)
        makeKeyAndOrderFront(nil)
        installMonitors()
        onVisibilityChange?(true)
    }

    override func close() {
        guard isVisible else { return }
        if !closingFromToggle, isMouseDownOnAnchor() { closedByAnchorClick = ProcessInfo.processInfo.systemUptime }
        removeMonitors()
        super.close()
        onVisibilityChange?(false)
    }

    private func isMouseDownOnAnchor() -> Bool {
        guard NSEvent.pressedMouseButtons & 1 != 0, let button = anchor, let window = button.window else { return false }
        let rect = window.convertToScreen(button.convert(button.bounds, to: nil))
        return rect.contains(NSEvent.mouseLocation)
    }

    private func contentSizeDidChange(_ size: CGSize) {
        guard size != contentSizeValue, size.width > 0, size.height > 0 else { return }
        contentSizeValue = size
        if isVisible { layoutFrame() }
    }

    /// Places the panel under the status item and keeps it fully inside the screen's visible frame.
    private func layoutFrame() {
        guard let button = anchor, let buttonWindow = button.window,
              let screen = buttonWindow.screen ?? NSScreen.main else { return }
        let buttonRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame.insetBy(dx: Self.margin, dy: Self.margin)

        let width = min(contentSizeValue.width, visible.width)
        let top = min(buttonRect.minY - Self.gapBelowMenuBar, visible.maxY + Self.margin)
        let height = min(contentSizeValue.height, top - visible.minY)
        let x = min(max(buttonRect.midX - width / 2, visible.minX), visible.maxX - width)

        setFrame(NSRect(x: x, y: top - height, width: width, height: height), display: true)
        hostingView.frame = NSRect(origin: .zero, size: contentSizeValue)
        invalidateShadow()
    }

    private func installMonitors() {
        removeMonitors()
        // Clicks in other apps close the panel.
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }) { monitors.append(global) }
        // Clicks in our own windows other than the panel and the status item close it too.
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                if event.window !== self && event.window !== self.anchor?.window { self.close() }
            }
            return event
        }) { monitors.append(local) }
    }

    private func removeMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }
}

/// The panel's blurred background with a hairline outline that suits the appearance: a light
/// line in dark mode, a dark one in light mode.
private final class PanelBackgroundView: NSVisualEffectView {
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorder()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBorder()
    }

    private func updateBorder() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.borderColor = (dark ? NSColor.white.withAlphaComponent(0.13) : NSColor.black.withAlphaComponent(0.16)).cgColor
    }
}
