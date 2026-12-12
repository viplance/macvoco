import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import IOKit.pwr_mgt

struct ActionOutcome: Equatable {
    let success: Bool
    let message: String
}

final class ActionExecutor {
    private let queue = DispatchQueue(label: "enotix.MacVoco.action-executor", qos: .userInitiated)

    func execute(_ action: VoiceAction, completion: @escaping (ActionOutcome) -> Void) {
        switch action {
        case .wakeAndUnlock:
            queue.async { [weak self] in
                guard let self else { return }
                let outcome = self.performWakeAndUnlock()
                DispatchQueue.main.async { completion(outcome) }
            }

        case .openApp(let bundlePath, let displayName):
            wakeDisplay()
            let url = URL(fileURLWithPath: bundlePath)
            guard FileManager.default.fileExists(atPath: bundlePath) else {
                completion(ActionOutcome(success: false, message: "App not found: \(displayName)"))
                return
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
                DispatchQueue.main.async {
                    if let error {
                        completion(ActionOutcome(success: false, message: "Failed to open \(displayName): \(error.localizedDescription)"))
                    } else {
                        completion(ActionOutcome(success: true, message: "Opened \(displayName)"))
                    }
                }
            }
        }
    }

    /// Declares local user activity to wake the display from display sleep and keeps
    /// the display awake briefly so the lock screen stays visible during unlock.
    @discardableResult
    func wakeDisplay() -> Bool {
        var assertionID: IOPMAssertionID = 0
        let status = IOPMAssertionDeclareUserActivity(
            "MacVoco voice wake" as CFString,
            kIOPMUserActiveLocal,
            &assertionID
        )
        if status == kIOReturnSuccess && assertionID != 0 {
            let idToRelease = assertionID
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3.0) {
                IOPMAssertionRelease(idToRelease)
            }
        }

        // Subtle 1-pixel mouse nudge dismisses screensavers without triggering Lock Screen's
        // Escape-to-sleep shortcut.
        if AXIsProcessTrusted(), let currentEvent = CGEvent(source: nil) {
            let loc = currentEvent.location
            let nudged = CGPoint(x: loc.x + 1, y: loc.y)
            if let move1 = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: nudged, mouseButton: .left),
               let move2 = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: loc, mouseButton: .left) {
                move1.post(tap: .cghidEventTap)
                usleep(15_000)
                move2.post(tap: .cghidEventTap)
            }
        }
        return status == kIOReturnSuccess
    }

    static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool {
            return locked
        }
        if let lockedNum = dict["CGSSessionScreenIsLocked"] as? NSNumber {
            return lockedNum.boolValue
        }
        return false
    }

    private func performWakeAndUnlock() -> ActionOutcome {
        wakeDisplay()

        // Give display a moment to power on and focus the lock screen password field.
        Thread.sleep(forTimeInterval: 0.85)

        guard Self.isScreenLocked() else {
            return ActionOutcome(success: true, message: "Mac is awake (already unlocked)")
        }

        guard AXIsProcessTrusted() else {
            return ActionOutcome(success: false, message: "Woke display, but Accessibility permission is needed to enter password")
        }

        guard let password = KeychainStore.loadPassword(), !password.isEmpty else {
            return ActionOutcome(success: false, message: "Woke display, but no unlock password is saved in Keychain")
        }

        // Type password directly (never send Escape on Lock Screen, as macOS maps Escape to Sleep Display).
        typeUnicodeString(password)
        Thread.sleep(forTimeInterval: 0.1)
        postKey(virtualKey: CGKeyCode(kVK_Return))

        return ActionOutcome(success: true, message: "Woke Mac and entered unlock password")
    }

    private func postKey(virtualKey: CGKeyCode) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        if let down = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true) {
            down.flags = []
            down.post(tap: .cghidEventTap)
        }
        usleep(15_000)
        if let up = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false) {
            up.flags = []
            up.post(tap: .cghidEventTap)
        }
    }

    private func typeUnicodeString(_ text: String) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        for unit in text.utf16 {
            var char = unit
            if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) {
                down.flags = []
                down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &char)
                down.post(tap: .cghidEventTap)
            }
            usleep(15_000)
            if let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                up.flags = []
                up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &char)
                up.post(tap: .cghidEventTap)
            }
            usleep(15_000)
        }
    }
}
