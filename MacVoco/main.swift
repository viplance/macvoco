import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var controller: AppController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        controller = AppController()
        controller.onEngineStateVisualChange = { [weak self] state, mode in
            self?.updateStatusIcon(state: state, mode: mode)
        }

        let contentView = MenuBarView(controller: controller)
        let hostingController = NSHostingController(rootView: contentView)

        popover = NSPopover()
        popover.contentSize = NSSize(width: 390, height: 590)
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = hostingController

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "MacVoco Voice Control"
        }
        updateStatusIcon(state: controller.engineState, mode: controller.config.mode)
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.setMode(.off)
    }

    private func updateStatusIcon(state: EngineState, mode: AppMode) {
        guard let button = statusItem?.button else { return }
        let baseConfig = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)

        switch state {
        case .off:
            if let image = NSImage(systemSymbolName: "waveform.slash", accessibilityDescription: "MacVoco Off")?.withSymbolConfiguration(baseConfig) {
                image.isTemplate = true
                button.image = image
            }
            button.appearsDisabled = true

        case .standby:
            if let image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "MacVoco Standby")?.withSymbolConfiguration(baseConfig) {
                image.isTemplate = true
                button.image = image
            }
            button.appearsDisabled = false

        case .recognizing:
            let yellowConfig = baseConfig.applying(NSImage.SymbolConfiguration(paletteColors: [.systemYellow]))
            if let image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "MacVoco Listening")?.withSymbolConfiguration(yellowConfig) {
                image.isTemplate = false
                button.image = image
            }
            button.appearsDisabled = false

        case .error:
            let orangeConfig = baseConfig.applying(NSImage.SymbolConfiguration(paletteColors: [.systemOrange]))
            if let image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "MacVoco Error")?.withSymbolConfiguration(orangeConfig) {
                image.isTemplate = false
                button.image = image
            }
            button.appearsDisabled = false
        }
    }

    @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover(sender)
            return
        }

        if event.type == .rightMouseUp {
            showContextMenu(from: sender)
        } else {
            togglePopover(sender)
        }
    }

    private func togglePopover(_ sender: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(sender)
        } else {
            controller.setPopoverVisible(true)
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func showContextMenu(from sender: NSStatusBarButton) {
        let menu = NSMenu()

        let onItem = NSMenuItem(title: "Mode: On", action: #selector(turnOn), keyEquivalent: "")
        onItem.state = controller.config.mode == .on ? .on : .off
        onItem.target = self
        menu.addItem(onItem)

        let offItem = NSMenuItem(title: "Mode: Off", action: #selector(turnOff), keyEquivalent: "")
        offItem.state = controller.config.mode == .off ? .on : .off
        offItem.target = self
        menu.addItem(offItem)

        menu.addItem(.separator())

        let openItem = NSMenuItem(title: "Open MacVoco", action: #selector(openPopoverFromMenu), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        let quitItem = NSMenuItem(title: "Quit MacVoco", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func turnOn() {
        controller.setMode(.on)
    }

    @objc private func turnOff() {
        controller.setMode(.off)
    }

    @objc private func openPopoverFromMenu() {
        if let button = statusItem.button, !popover.isShown {
            togglePopover(button)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        controller.setPopoverVisible(false)
    }
}

// Entrypoint supporting --self-test (same pattern as Sounder)
if CommandLine.arguments.contains("--self-test") {
    let exitCode = SelfTests.runAll()
    exit(exitCode)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
