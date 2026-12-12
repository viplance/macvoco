import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MenuBarView: View {
    @ObservedObject var controller: AppController

    @State private var isAddingCommand = false
    @State private var editingCommand: VoiceCommand? = nil
    @State private var showTuning = false
    @State private var showPasswordEditor = false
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
        .frame(width: 390, height: 560)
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
