import AppKit
import ApplicationServices
import AVFoundation
import Foundation
import Speech

enum PermissionKind: String, CaseIterable, Identifiable {
    case microphone
    case speech
    case accessibility

    var id: String { rawValue }

    var title: String {
        switch self {
        case .microphone: return "Microphone"
        case .speech: return "Speech Recognition"
        case .accessibility: return "Accessibility (Unlock)"
        }
    }

    var settingsURL: URL? {
        switch self {
        case .microphone:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        case .speech:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")
        case .accessibility:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        }
    }
}

enum PermissionState: Equatable {
    case granted
    case notDetermined
    case denied

    var isGranted: Bool { self == .granted }
}

final class PermissionsManager: ObservableObject {
    @Published private(set) var microphone: PermissionState = .notDetermined
    @Published private(set) var speech: PermissionState = .notDetermined
    @Published private(set) var accessibility: PermissionState = .notDetermined

    var canListen: Bool {
        microphone.isGranted && speech.isGranted
    }

    var allGranted: Bool {
        microphone.isGranted && speech.isGranted && accessibility.isGranted
    }

    init() {
        refresh()
    }

    func refresh() {
        let micStatus: PermissionState
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: micStatus = .granted
        case .notDetermined: micStatus = .notDetermined
        case .denied, .restricted: micStatus = .denied
        @unknown default: micStatus = .denied
        }

        let speechStatus: PermissionState
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: speechStatus = .granted
        case .notDetermined: speechStatus = .notDetermined
        case .denied, .restricted: speechStatus = .denied
        @unknown default: speechStatus = .denied
        }

        let axStatus: PermissionState = AXIsProcessTrusted() ? .granted : .denied

        if Thread.isMainThread {
            self.microphone = micStatus
            self.speech = speechStatus
            self.accessibility = axStatus
        } else {
            DispatchQueue.main.async {
                self.microphone = micStatus
                self.speech = speechStatus
                self.accessibility = axStatus
            }
        }
    }

    func state(for kind: PermissionKind) -> PermissionState {
        switch kind {
        case .microphone: return microphone
        case .speech: return speech
        case .accessibility: return accessibility
        }
    }

    func request(_ kind: PermissionKind, completion: (() -> Void)? = nil) {
        switch kind {
        case .microphone:
            if microphone == .denied {
                openSettings(for: .microphone)
                completion?()
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                DispatchQueue.main.async {
                    self?.refresh()
                    completion?()
                }
            }

        case .speech:
            if speech == .denied {
                openSettings(for: .speech)
                completion?()
                return
            }
            SFSpeechRecognizer.requestAuthorization { [weak self] _ in
                DispatchQueue.main.async {
                    self?.refresh()
                    completion?()
                }
            }

        case .accessibility:
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            openSettings(for: .accessibility)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.refresh()
                completion?()
            }
        }
    }

    func requestListeningPermissions(completion: @escaping (Bool) -> Void) {
        request(.microphone) { [weak self] in
            guard let self else { completion(false); return }
            self.request(.speech) { [weak self] in
                guard let self else { completion(false); return }
                self.refresh()
                completion(self.canListen)
            }
        }
    }

    func openSettings(for kind: PermissionKind) {
        guard let url = kind.settingsURL else { return }
        NSWorkspace.shared.open(url)
    }
}
