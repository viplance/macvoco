import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MenuBarView: View {
    @ObservedObject var controller: AppController

    @State private var isAddingCommand = false
    @State private var editingCommand: VoiceCommand? = nil
    @State private var showTuning = false
    @State private var showPasswordEditor = false
    @State private var showCalibration = false
    @State private var passwordInput = ""
    @State private var passwordError: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    permissionsSection
                    microphoneSection
                    voiceVerificationSection
                    if hasWakeUnlockCommand || showPasswordEditor {
                        unlockPasswordSection
                    }
                    commandsSection
                }
                .padding(14)
            }

            Divider()
            footerSection
        }
        .frame(width: 390, height: 590)
        .sheet(isPresented: $isAddingCommand) {
            CommandEditorSheet(existing: nil) { newCommand in
                controller.addCommand(newCommand)
                if case .wakeAndUnlock = newCommand.action, !controller.hasUnlockPassword {
                    showPasswordEditor = true
                }
            }
        }
        .sheet(item: $editingCommand) { cmd in
            CommandEditorSheet(existing: cmd) { updated in
                controller.updateCommand(updated)
            }
        }
        .sheet(isPresented: $showCalibration) {
            VoiceCalibrationSheet(controller: controller)
        }
    }

    private var hasWakeUnlockCommand: Bool {
        controller.config.commands.contains {
            if case .wakeAndUnlock = $0.action { return true }
            return false
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: statusSymbol)
                        .foregroundStyle(statusColor)
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 18, height: 18)
                    Text("MacVoco")
                        .font(.headline)
                }
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                    Text(controller.engineState.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if controller.supportsOnDeviceAI {
                        Text("· On-Device AI")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            Picker("", selection: Binding(
                get: { controller.config.mode },
                set: { controller.setMode($0) }
            )) {
                ForEach(AppMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 112)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var statusSymbol: String {
        switch controller.engineState {
        case .off: return "waveform.slash"
        case .standby, .recognizing: return "waveform"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private var statusColor: Color {
        switch controller.engineState {
        case .off: return .secondary
        case .standby: return .green
        case .recognizing: return .yellow
        case .error: return .orange
        }
    }

    // MARK: - Permissions

    @ViewBuilder
    private var permissionsSection: some View {
        let needsAny = !controller.permissions.allGranted
        if needsAny {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Permissions", systemImage: "hand.raised.fill")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("Refresh") {
                        controller.permissions.refresh()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }

                ForEach(PermissionKind.allCases) { kind in
                    let state = controller.permissions.state(for: kind)
                    HStack {
                        Image(systemName: state.isGranted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            .foregroundStyle(state.isGranted ? .green : .orange)
                            .font(.caption)
                        Text(kind.title)
                            .font(.caption)
                        Spacer()
                        if !state.isGranted {
                            Button(state == .denied ? "Open Settings" : "Grant") {
                                controller.permissions.request(kind)
                            }
                            .controlSize(.mini)
                            .buttonStyle(.bordered)
                        } else {
                            Text("Granted")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    // MARK: - Microphone & Low-CPU Tuning

    private var microphoneSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Microphone", systemImage: "mic.fill")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if controller.config.mode == .on {
                    LevelMeterBar(level: controller.inputLevel)
                        .frame(width: 72, height: 6)
                }
            }

            Picker("Input", selection: Binding(
                get: { controller.config.selectedMicrophoneUID ?? "" },
                set: { controller.selectMicrophone(uid: $0.isEmpty ? nil : $0) }
            )) {
                Text("System Default").tag("")
                ForEach(controller.microphones) { mic in
                    Text(mic.isDefault ? "\(mic.name) (Default)" : mic.name)
                        .tag(mic.uid)
                }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity)

            DisclosureGroup("Low-CPU & Wake Tuning", isExpanded: $showTuning) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Language")
                            .font(.caption)
                        Spacer()
                        Picker("Language", selection: Binding(
                            get: { controller.config.localeIdentifier },
                            set: { controller.setLocale($0) }
                        )) {
                            Text("English (US)").tag("en-US")
                            Text("English (UK)").tag("en-GB")
                            Text("Русский (RU)").tag("ru-RU")
                            Text("Deutsch (DE)").tag("de-DE")
                            Text("Español (ES)").tag("es-ES")
                            Text("Français (FR)").tag("fr-FR")
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 130)
                    }

                    HStack {
                        Text("Voice Sensitivity")
                            .font(.caption)
                        Spacer()
                        Text("\(Int(controller.config.sensitivity * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { controller.config.sensitivity },
                            set: { controller.setSensitivity($0) }
                        ),
                        in: 0.05...0.95
                    )
                    .controlSize(.small)

                    Toggle(isOn: Binding(
                        get: { controller.config.keepSystemAwakeWhenOn },
                        set: { controller.setKeepSystemAwake($0) }
                    )) {
                        Text("Keep listening while display sleeps")
                            .font(.caption)
                    }
                    .toggleStyle(.checkbox)

                    Text("Uses Apple Silicon efficiency cores for idle audio gating and only activates the on-device Neural Engine when speech is detected.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 6)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Voice Verification (Speaker Lock)

    private var voiceVerificationSection: some View {
        let isCalibrated = controller.config.speakerVoiceprint?.count == SpeakerVerifier.embeddingDimension
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Voice Verification", systemImage: "person.wave.2.fill")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Toggle("", isOn: Binding(
                    get: { controller.config.voiceVerificationEnabled && isCalibrated },
                    set: { newValue in
                        if newValue && !isCalibrated {
                            showCalibration = true
                        } else {
                            controller.setVoiceVerificationEnabled(newValue)
                        }
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
            }

            HStack(spacing: 8) {
                if isCalibrated {
                    Text(controller.config.voiceVerificationEnabled
                         ? "Only my voice (\(controller.config.speakerCalibrationSamples) samples)"
                         : "Calibrated (disabled)")
                        .font(.caption2)
                        .foregroundStyle(controller.config.voiceVerificationEnabled ? .green : .secondary)
                } else {
                    Text("Optional · accepts any voice until calibrated")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let score = controller.lastVoiceScore, controller.config.isVoiceVerificationActive {
                    Text("Last: \(Int((score * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if controller.config.isVoiceVerificationActive {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Match Strictness")
                            .font(.caption)
                        Spacer()
                        Text("\(Int((controller.config.voiceVerificationThreshold * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { controller.config.voiceVerificationThreshold },
                            set: { controller.setVoiceVerificationThreshold($0) }
                        ),
                        in: 0.10...0.95
                    )
                    .controlSize(.small)
                }
            }

            HStack(spacing: 8) {
                Button(isCalibrated ? "Recalibrate..." : "Calibrate My Voice...") {
                    showCalibration = true
                }
                .controlSize(.small)
                .buttonStyle(.bordered)

                if isCalibrated {
                    Button("Clear", role: .destructive) {
                        controller.clearVoiceprint()
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Unlock Password (Keychain)

    private var unlockPasswordSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Unlock Password (Keychain)", systemImage: "key.fill")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(controller.hasUnlockPassword ? "Saved" : "Not Set")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (controller.hasUnlockPassword ? Color.green : Color.orange).opacity(0.18),
                        in: Capsule()
                    )
                    .foregroundStyle(controller.hasUnlockPassword ? .green : .orange)
            }

            if showPasswordEditor || !controller.hasUnlockPassword {
                HStack(spacing: 6) {
                    SecureField("macOS login password", text: $passwordInput)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    Button("Save") {
                        passwordError = controller.saveUnlockPassword(passwordInput)
                        if passwordError == nil {
                            passwordInput = ""
                            showPasswordEditor = false
                        }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(passwordInput.isEmpty)
                }
                if let passwordError {
                    Text(passwordError)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
                Text("Stored encrypted in macOS Keychain. Requires Accessibility permission to type on the lock screen.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    Button("Update Password") {
                        showPasswordEditor = true
                    }
                    .controlSize(.small)
                    Button("Remove", role: .destructive) {
                        controller.clearUnlockPassword()
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Voice Commands

    private var commandsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Voice Commands", systemImage: "text.bubble.fill")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    isAddingCommand = true
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            }

            if controller.config.commands.isEmpty {
                Text("No voice commands yet. Click Add to assign a phrase to an action.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            } else {
                VStack(spacing: 6) {
                    ForEach(controller.config.commands) { command in
                        CommandRowView(
                            command: command,
                            onToggle: { controller.toggleCommand(id: command.id) },
                            onTest: { controller.executeCommand(command) },
                            onEdit: { editingCommand = command },
                            onDelete: { controller.deleteCommand(id: command.id) }
                        )
                    }
                }
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                if !controller.lastActionStatus.isEmpty {
                    Text(controller.lastActionStatus)
                        .font(.caption2)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if !controller.lastHeard.isEmpty {
                    Text("Heard: \"\(controller.lastHeard)\"")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if controller.lastActionStatus.isEmpty {
                    Text(controller.config.mode == .on ? "Ready for voice phrases" : "Voice control is Off")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

private struct LevelMeterBar: View {
    let level: Float

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.2))
                Capsule()
                    .fill(level > 0.65 ? Color.orange : Color.green)
                    .frame(width: max(2, geo.size.width * CGFloat(min(1, max(0, level)))))
                    .animation(.linear(duration: 0.08), value: level)
            }
        }
    }
}

private struct CommandRowView: View {
    let command: VoiceCommand
    let onToggle: () -> Void
    let onTest: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Toggle("", isOn: Binding(
                get: { command.enabled },
                set: { _ in onToggle() }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()

            VStack(alignment: .leading, spacing: 2) {
                Text("\"\(command.phrase)\"")
                    .font(.system(.callout, weight: .medium))
                    .foregroundStyle(command.enabled ? .primary : .secondary)
                    .lineLimit(1)
                Label(command.action.summary, systemImage: command.action.systemImage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button(action: onTest) {
                Image(systemName: "play.circle")
            }
            .buttonStyle(.borderless)
            .help("Test action now")

            Button(action: onEdit) {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .help("Edit command")

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Delete command")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
    }
}

private struct CommandEditorSheet: View {
    enum ActionKind: String, CaseIterable, Identifiable {
        case wakeAndUnlock = "Wake & Unlock Mac"
        case openApp = "Open Application"
        var id: String { rawValue }
    }

    let existing: VoiceCommand?
    let onSave: (VoiceCommand) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var phrase: String
    @State private var actionKind: ActionKind
    @State private var appPath: String
    @State private var appName: String

    init(existing: VoiceCommand?, onSave: @escaping (VoiceCommand) -> Void) {
        self.existing = existing
        self.onSave = onSave
        _phrase = State(initialValue: existing?.phrase ?? "")
        if let existing {
            switch existing.action {
            case .wakeAndUnlock:
                _actionKind = State(initialValue: .wakeAndUnlock)
                _appPath = State(initialValue: "/Applications/Safari.app")
                _appName = State(initialValue: "Safari")
            case .openApp(let path, let name):
                _actionKind = State(initialValue: .openApp)
                _appPath = State(initialValue: path)
                _appName = State(initialValue: name)
            }
        } else {
            _actionKind = State(initialValue: .openApp)
            _appPath = State(initialValue: "/Applications/Safari.app")
            _appName = State(initialValue: "Safari")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? "Add Voice Command" : "Edit Voice Command")
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Text("Spoken Phrase")
                    .font(.caption.weight(.medium))
                TextField("e.g. wake up, open safari, open terminal", text: $phrase)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Action")
                    .font(.caption.weight(.medium))
                Picker("Action", selection: $actionKind) {
                    ForEach(ActionKind.allCases) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            if actionKind == .openApp {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Application")
                        .font(.caption.weight(.medium))
                    HStack {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: appPath))
                            .resizable()
                            .frame(width: 24, height: 24)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(appName)
                                .font(.callout)
                            Text(appPath)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Button("Choose...") {
                            chooseApplication()
                        }
                    }
                    .padding(8)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                }
            } else {
                Text("Wakes the display and automatically types your Keychain-stored macOS password to unlock the Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Save") {
                    let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    let action: VoiceAction = actionKind == .wakeAndUnlock
                        ? .wakeAndUnlock
                        : .openApp(bundlePath: appPath, displayName: appName)
                    let command = VoiceCommand(
                        id: existing?.id ?? UUID(),
                        phrase: trimmed,
                        action: action,
                        enabled: existing?.enabled ?? true
                    )
                    onSave(command)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 350, height: 280)
    }

    private func chooseApplication() {
        let panel = NSOpenPanel()
        panel.title = "Choose Application"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            appPath = url.path
            appName = url.deletingPathExtension().lastPathComponent
        }
    }
}

private final class LiveCalibrationState: ObservableObject {
    enum Mode: String, CaseIterable, Identifiable {
        case train = "Train (Non-Stop)"
        case test = "Test Only"
        var id: String { rawValue }
    }

    @Published var mode: Mode = .train
    @Published var isActive: Bool = false
    @Published var liveLevel: Float = 0
    @Published var embeddings: [[Float]] = []
    @Published var latestScore: Int? = nil
    @Published var scoreHistory: [Int] = []
    @Published var statusMessage: String = "Press Start and speak freely (any phrases, commands, sentences)."
    @Published var errorMessage: String? = nil

    private let session = VoiceEngine.LiveTrainingSession()
    private let processQueue = DispatchQueue(label: "enotix.MacVoco.live-calibration-ml", qos: .userInitiated)
    private let maxPrototypes = 24
    private weak var controller: AppController?

    func attach(controller: AppController) {
        self.controller = controller
        if embeddings.isEmpty, let existing = controller.config.speakerVoiceprints, !existing.isEmpty {
            embeddings = existing
        }
    }

    func start() {
        guard let controller, !isActive else { return }
        errorMessage = nil
        isActive = true
        statusMessage = mode == .train
            ? "Training live — keep talking naturally (watch your % rise)..."
            : "Testing live — speak any phrase (not saving to profile)..."

        session.onLevel = { [weak self] level in
            self?.liveLevel = level
        }
        session.onError = { [weak self] msg in
            self?.errorMessage = msg
            self?.stop()
        }
        session.onUtterance = { [weak self] samples16k in
            self?.handleUtterance(samples16k)
        }
        session.start(selectedMicrophoneUID: controller.config.selectedMicrophoneUID)
    }

    func stop() {
        session.stop()
        isActive = false
        liveLevel = 0
        if embeddings.isEmpty {
            statusMessage = "Press Start and speak freely (any phrases, commands, sentences)."
        } else {
            statusMessage = "Saved \(embeddings.count) voice samples. Switch to Test Only to verify."
        }
    }

    func reset() {
        let wasActive = isActive
        stop()
        embeddings = []
        latestScore = nil
        scoreHistory = []
        errorMessage = nil
        controller?.clearVoiceprint()
        statusMessage = "Profile cleared. Press Start and speak freely."
        if wasActive {
            start()
        }
    }

    private func handleUtterance(_ samples16k: [Float]) {
        guard let controller else { return }
        let currentMode = mode
        let existingEmbeddings = embeddings
        let threshold = controller.config.voiceVerificationThreshold

        processQueue.async { [weak self] in
            guard let self else { return }
            do {
                let emb = try controller.speakerVerifier.extractEmbedding(from: samples16k)
                let score: Float?
                if !existingEmbeddings.isEmpty {
                    let centroid = SpeakerVerifier.averageVoiceprint(embeddings: existingEmbeddings)
                    score = SpeakerVerifier.verifyScore(embedding: emb, centroid: centroid, prototypes: existingEmbeddings)
                } else {
                    score = nil
                }

                DispatchQueue.main.async {
                    if let score {
                        let pct = max(0, min(100, Int((score * 100).rounded())))
                        self.latestScore = pct
                        self.scoreHistory.append(pct)
                        if self.scoreHistory.count > 8 {
                            self.scoreHistory.removeFirst(self.scoreHistory.count - 8)
                        }
                    }

                    if currentMode == .train {
                        var updated = self.embeddings
                        updated.append(emb)
                        if updated.count > self.maxPrototypes {
                            updated.removeFirst(updated.count - self.maxPrototypes)
                        }
                        self.embeddings = updated
                        let avg = SpeakerVerifier.averageVoiceprint(embeddings: updated)
                        controller.saveVoiceprint(avg, prototypes: updated, recommendedThreshold: nil)
                        if let pct = self.latestScore {
                            self.statusMessage = "Learned \(updated.count) samples · latest match: \(pct)%"
                        } else {
                            self.statusMessage = "Captured baseline sample 1 — keep talking..."
                        }
                    } else {
                        if let pct = self.latestScore {
                            let reqPct = Int((threshold * 100).rounded())
                            self.statusMessage = pct >= reqPct
                                ? "Test: Matched your voice (\(pct)% ≥ \(reqPct)%)"
                                : "Test: Rejected (\(pct)% < \(reqPct)%)"
                        } else {
                            self.statusMessage = "No profile yet — switch to Train first."
                        }
                    }
                }
            } catch {
                // Ignore very short noise bursts during continuous speech.
            }
        }
    }
}

private struct VoiceCalibrationSheet: View {
    @ObservedObject var controller: AppController
    @StateObject private var cal = LiveCalibrationState()
    @Environment(\.dismiss) private var dismiss

    @State private var modelReady = false
    @State private var isDownloading = false
    @State private var downloadProgress: Double = 0
    @State private var downloadError: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Live Voice Calibration", systemImage: "person.wave.2.fill")
                    .font(.headline)
                Spacer()
                Text("Apple Silicon Core ML")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if !modelReady {
                VStack(alignment: .leading, spacing: 10) {
                    Text("MacVoco uses the on-device WeSpeaker ResNet34 Core ML model (7.2 MB) to verify your voice locally with zero cloud calls.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if isDownloading {
                        ProgressView(value: downloadProgress)
                            .progressViewStyle(.linear)
                        Text("Downloading voice model... \(Int(downloadProgress * 100))%")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Download Model (7.2 MB)") {
                            startDownload()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(10)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            } else {
                Picker("Mode", selection: $cal.mode) {
                    ForEach(LiveCalibrationState.Mode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: cal.mode) { _, _ in
                    if cal.isActive {
                        cal.stop()
                        cal.start()
                    }
                }

                // Live Match % Display
                VStack(spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(cal.latestScore.map { "\($0)%" } ?? "—")
                            .font(.system(size: 36, weight: .bold, design: .rounded))
                            .foregroundStyle(scoreColor)
                            .monospacedDigit()
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("\(cal.embeddings.count) phrases learned")
                                .font(.caption.weight(.medium))
                            Text("Threshold: \(Int((controller.config.voiceVerificationThreshold * 100).rounded()))%")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if !cal.scoreHistory.isEmpty {
                        HStack(spacing: 4) {
                            Text("History:")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(cal.scoreHistory.map { "\($0)%" }.joined(separator: " → "))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                            Spacer()
                        }
                    }

                    LevelMeterBar(level: cal.liveLevel)
                        .frame(height: 8)
                }
                .padding(12)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))

                HStack(spacing: 8) {
                    if cal.isActive {
                        Button("Stop") {
                            cal.stop()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                    } else {
                        Button(cal.mode == .train ? "Start Live Training" : "Start Live Test") {
                            cal.start()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(cal.mode == .test && cal.embeddings.isEmpty)
                    }

                    Button("Reset Profile") {
                        cal.reset()
                    }
                    .disabled(cal.embeddings.isEmpty)
                }

                Text(cal.statusMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            if let err = downloadError ?? cal.errorMessage {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }

            Spacer()

            HStack {
                Spacer()
                Button("Done") {
                    cal.stop()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 375, height: 355)
        .onAppear {
            controller.beginCalibrationSession()
            cal.attach(controller: controller)
            modelReady = controller.speakerVerifier.isModelDownloaded
            if !modelReady {
                startDownload()
            }
        }
        .onDisappear {
            cal.stop()
            controller.endCalibrationSession()
        }
    }

    private var scoreColor: Color {
        guard let s = cal.latestScore else { return .secondary }
        let thresholdPct = Int((controller.config.voiceVerificationThreshold * 100).rounded())
        if s >= max(60, thresholdPct) { return .green }
        if s >= thresholdPct { return .yellow }
        return .orange
    }

    private func startDownload() {
        isDownloading = true
        downloadError = nil
        controller.speakerVerifier.downloadModel(progress: { p in
            downloadProgress = p
        }, completion: { result in
            isDownloading = false
            switch result {
            case .success:
                modelReady = true
            case .failure(let error):
                downloadError = error.localizedDescription
            }
        })
    }
}
