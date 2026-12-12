import AppKit
import Combine
import Foundation

final class AppController: ObservableObject {
    @Published var config: AppConfig
    @Published private(set) var microphones: [MicrophoneDevice] = []
    @Published private(set) var engineState: EngineState = .off
    @Published private(set) var inputLevel: Float = 0
    @Published private(set) var lastHeard: String = ""
    @Published private(set) var lastActionStatus: String = ""
    @Published private(set) var hasUnlockPassword: Bool = false
    @Published private(set) var lastVoiceScore: Float? = nil

    let permissions = PermissionsManager()
    let speakerVerifier = SpeakerVerifier()
    private let store: ConfigStore
    private let voiceEngine = VoiceEngine()
    private let deviceMonitor = AudioDeviceMonitor()
    private let actionExecutor = ActionExecutor()
    private let verifyQueue = DispatchQueue(label: "enotix.MacVoco.speaker-verify", qos: .userInitiated)
    private var resumeAfterCalibration = false

    private var wakeObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()

    var onEngineStateVisualChange: ((EngineState, AppMode) -> Void)?

    var supportsOnDeviceAI: Bool {
        voiceEngine.supportsOnDeviceRecognition
    }

    init(store: ConfigStore = ConfigStore()) {
        self.store = store
        var loaded = store.load()
        let supportedLocales = ["en-US", "en-GB", "ru-RU", "de-DE", "es-ES", "fr-FR"]
        if !supportedLocales.contains(loaded.localeIdentifier) {
            loaded.localeIdentifier = loaded.localeIdentifier.hasPrefix("ru") ? "ru-RU" : "en-US"
        }
        self.config = loaded
        self.hasUnlockPassword = KeychainStore.hasPassword()
        self.microphones = AudioDevices.availableMicrophones()

        // Forward permissions updates to trigger SwiftUI refresh cleanly.
        permissions.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        voiceEngine.onStateChange = { [weak self] state in
            guard let self else { return }
            self.engineState = state
            self.onEngineStateVisualChange?(state, self.config.mode)
        }
        voiceEngine.onLevelChange = { [weak self] level in
            self?.inputLevel = level
        }
        voiceEngine.onTranscript = { [weak self] transcript in
            self?.lastHeard = transcript
        }
        voiceEngine.onCommandMatched = { [weak self] command, transcript, speechSamples in
            guard let self else { return }
            self.lastHeard = transcript
            self.handleMatchedCommand(command, speechSamples: speechSamples)
        }
        voiceEngine.onDiagnostic = { [weak self] message in
            self?.lastActionStatus = message
        }

        deviceMonitor.start { [weak self] in
            DispatchQueue.main.async {
                self?.refreshMicrophones()
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.voiceEngine.handleSystemWake()
        }

        // If user previously left Mode = On and permissions are granted, resume automatically.
        if config.mode == .on {
            if permissions.canListen {
                startEngine()
            } else {
                config.mode = .off
                persistConfig()
            }
        }
    }

    deinit {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        deviceMonitor.stop()
        voiceEngine.stop()
    }

    func setPopoverVisible(_ visible: Bool) {
        voiceEngine.publishMeterUpdates = visible
        if visible {
            permissions.refresh()
            refreshMicrophones()
            hasUnlockPassword = KeychainStore.hasPassword()
        } else {
            inputLevel = 0
        }
    }

    func refreshMicrophones() {
        microphones = AudioDevices.availableMicrophones()
        if config.mode == .on {
            syncEngineConfig()
        }
    }

    func setMode(_ mode: AppMode) {
        guard config.mode != mode else { return }
        if mode == .on {
            permissions.refresh()
            if !permissions.canListen {
                permissions.requestListeningPermissions { [weak self] granted in
                    guard let self else { return }
                    if granted {
                        self.config.mode = .on
                        self.persistConfig()
                        self.startEngine()
                    } else {
                        self.config.mode = .off
                        self.persistConfig()
                        self.lastActionStatus = "Grant Microphone & Speech permissions to turn On"
                    }
                }
                return
            }
            config.mode = .on
            persistConfig()
            startEngine()
        } else {
            config.mode = .off
            persistConfig()
            voiceEngine.stop()
            onEngineStateVisualChange?(.off, .off)
        }
    }

    func selectMicrophone(uid: String?) {
        config.selectedMicrophoneUID = uid
        persistConfig()
        syncEngineConfig()
    }

    func setLocale(_ identifier: String) {
        config.localeIdentifier = identifier
        persistConfig()
        syncEngineConfig()
    }

    func setSensitivity(_ value: Double) {
        config.sensitivity = max(0.0, min(1.0, value))
        persistConfig()
        syncEngineConfig()
    }

    func setKeepSystemAwake(_ enabled: Bool) {
        config.keepSystemAwakeWhenOn = enabled
        persistConfig()
        syncEngineConfig()
    }

    func setVoiceVerificationEnabled(_ enabled: Bool) {
        config.voiceVerificationEnabled = enabled
        if !enabled {
            speakerVerifier.unloadModel()
            lastVoiceScore = nil
        }
        persistConfig()
    }

    func setVoiceVerificationThreshold(_ value: Double) {
        config.voiceVerificationThreshold = max(0.10, min(0.95, value))
        persistConfig()
    }

    func saveVoiceprint(_ voiceprint: [Float], prototypes: [[Float]], recommendedThreshold: Double? = nil) {
        config.speakerVoiceprint = voiceprint
        config.speakerVoiceprints = prototypes
        config.speakerCalibrationSamples = prototypes.count
        if let recommendedThreshold {
            config.voiceVerificationThreshold = max(0.10, min(0.95, recommendedThreshold))
        }
        config.voiceVerificationEnabled = true
        lastActionStatus = "Voice profile calibrated (\(prototypes.count) samples)"
        persistConfig()
    }

    func clearVoiceprint() {
        config.speakerVoiceprint = nil
        config.speakerVoiceprints = nil
        config.speakerCalibrationSamples = 0
        config.voiceVerificationEnabled = false
        lastVoiceScore = nil
        speakerVerifier.unloadModel()
        lastActionStatus = "Voice profile cleared"
        persistConfig()
    }

    func beginCalibrationSession() {
        if config.mode == .on {
            resumeAfterCalibration = true
            voiceEngine.stop()
        } else {
            resumeAfterCalibration = false
        }
    }

    func endCalibrationSession() {
        if resumeAfterCalibration && config.mode == .on {
            resumeAfterCalibration = false
            startEngine()
        } else {
            resumeAfterCalibration = false
        }
    }

    private func handleMatchedCommand(_ command: VoiceCommand, speechSamples: [Float]) {
        if ActionExecutor.isScreenLocked() {
            guard case .wakeAndUnlock = command.action else {
                lastActionStatus = "Ignored on lock screen: \(command.action.summary)"
                return
            }
        }

        guard config.isVoiceVerificationActive, let voiceprint = config.speakerVoiceprint else {
            executeCommand(command)
            return
        }

        let threshold = Float(config.voiceVerificationThreshold)
        let prototypes = config.speakerVoiceprints
        verifyQueue.async { [weak self] in
            guard let self else { return }
            do {
                let embedding = try self.speakerVerifier.extractEmbedding(from: speechSamples)
                let score = SpeakerVerifier.verifyScore(embedding: embedding, centroid: voiceprint, prototypes: prototypes)
                let pct = Int((score * 100).rounded())
                let reqPct = Int((threshold * 100).rounded())

                DispatchQueue.main.async {
                    self.lastVoiceScore = score
                    if score >= threshold {
                        self.lastActionStatus = "Voice verified (\(pct)%) — \(command.action.summary)"
                        self.executeCommand(command)
                    } else {
                        self.lastActionStatus = "Ignored: voice mismatch (\(pct)% < \(reqPct)%)"
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.lastActionStatus = "Voice check skipped: \(error.localizedDescription)"
                }
            }
        }
    }

    func addCommand(_ command: VoiceCommand) {
        config.commands.append(command)
        persistConfig()
        syncEngineConfig()
    }

    func updateCommand(_ command: VoiceCommand) {
        guard let index = config.commands.firstIndex(where: { $0.id == command.id }) else { return }
        config.commands[index] = command
        persistConfig()
        syncEngineConfig()
    }

    func deleteCommand(id: UUID) {
        config.commands.removeAll { $0.id == id }
        persistConfig()
        syncEngineConfig()
    }

    func toggleCommand(id: UUID) {
        guard let index = config.commands.firstIndex(where: { $0.id == id }) else { return }
        config.commands[index].enabled.toggle()
        persistConfig()
        syncEngineConfig()
    }

    func saveUnlockPassword(_ password: String) -> String? {
        let trimmed = password
        guard !trimmed.isEmpty else { return "Password cannot be empty." }
        do {
            try KeychainStore.savePassword(trimmed)
            hasUnlockPassword = true
            lastActionStatus = "Unlock password saved in Keychain"
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func clearUnlockPassword() {
        KeychainStore.deletePassword()
        hasUnlockPassword = false
        lastActionStatus = "Unlock password removed from Keychain"
    }

    func executeCommand(_ command: VoiceCommand) {
        lastActionStatus = "Running: \(command.action.summary)..."
        actionExecutor.execute(command.action) { [weak self] outcome in
            self?.lastActionStatus = outcome.message
        }
    }

    private func startEngine() {
        voiceEngine.start(
            selectedMicrophoneUID: config.selectedMicrophoneUID,
            localeIdentifier: config.localeIdentifier,
            sensitivity: config.sensitivity,
            keepSystemAwake: config.keepSystemAwakeWhenOn,
            commands: config.commands
        )
    }

    private func syncEngineConfig() {
        voiceEngine.updateConfiguration(
            selectedMicrophoneUID: config.selectedMicrophoneUID,
            localeIdentifier: config.localeIdentifier,
            sensitivity: config.sensitivity,
            keepSystemAwake: config.keepSystemAwakeWhenOn,
            commands: config.commands
        )
    }

    private func persistConfig() {
        try? store.save(config)
    }
}
