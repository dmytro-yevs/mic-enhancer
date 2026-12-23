import AppKit
import SwiftUI

/// Menu bar entry point: a status item that toggles a panel hosting the SwiftUI controls.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let controller = AppController()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private lazy var micTest = MicTest(controller: controller)
    private lazy var panel = StatusPanel(content: PopoverView(controller: controller, test: micTest))

    func applicationDidFinishLaunching(_ notification: Notification) {
        panel.onVisibilityChange = { [weak self] visible in
            guard let self else { return }
            if !visible { self.micTest.panelClosed() }
            self.controller.panelVisible = visible
        }

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
        }
        controller.onStatusChange = { [weak self] status in self?.updateIcon(status) }
        updateIcon(controller.status)
        log.notice("Status item installed: \(self.statusItem.button?.window != nil ? "visible" : "no window", privacy: .public)")
        controller.activate()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.shutdown()
    }

    @objc private func togglePopover(_ sender: NSStatusBarButton) {
        panel.toggle(below: sender)
    }

    private func updateIcon(_ status: AppStatus) {
        let symbol: String
        switch status {
        case .running: symbol = controller.clientActive ? "mic.fill" : "mic"
        case .off: symbol = "mic.slash"
        case .standby: symbol = "mic"
        default: symbol = "exclamationmark.triangle"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Mic Enhancer: \(status.text)")
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.toolTip = "Mic Enhancer: \(status.text)"
    }
}
