import Foundation

enum AppMode: String, Codable, CaseIterable, Equatable {
    case on
    case off

    var title: String {
        switch self {
        case .on: return "On"
        case .off: return "Off"
        }
    }
}

enum VoiceAction: Codable, Equatable, Hashable {
    case wakeAndUnlock
    case openApp(bundlePath: String, displayName: String)

    var summary: String {
        switch self {
        case .wakeAndUnlock:
            return "Wake & Unlock Mac"
        case .openApp(_, let displayName):
            return "Open \(displayName)"
        }
    }

    var systemImage: String {
        switch self {
        case .wakeAndUnlock:
            return "lock.open.fill"
        case .openApp:
            return "app.badge"
        }
    }
}

struct VoiceCommand: Codable, Equatable, Identifiable, Hashable {
    var id: UUID
    var phrase: String
    var action: VoiceAction
    var enabled: Bool

    init(id: UUID = UUID(), phrase: String, action: VoiceAction, enabled: Bool = true) {
        self.id = id
        self.phrase = phrase
        self.action = action
        self.enabled = enabled
    }
}

struct AppConfig: Codable, Equatable {
    var mode: AppMode
    var selectedMicrophoneUID: String?
    var localeIdentifier: String
    /// 0.0 (less sensitive / noisy room) ... 1.0 (more sensitive / quiet room)
    var sensitivity: Double
    /// Prevents idle system sleep (display can still sleep & lock) while Mode is On
    /// so MacVoco can hear "wake up" even with the display off.
    var keepSystemAwakeWhenOn: Bool
    /// Optional speaker verification: when enabled AND calibrated, commands only execute
    /// when the speaker's voiceprint matches the calibrated owner.
    var voiceVerificationEnabled: Bool
    /// Cosine similarity threshold (0.45...0.85) for speaker verification.
    var voiceVerificationThreshold: Double
    /// 256-dimensional L2-normalized WeSpeaker centroid embedding for the owner's voice.
    var speakerVoiceprint: [Float]?
    /// Individual L2-normalized calibration embeddings (multi-prototype matching for short phrases).
    var speakerVoiceprints: [[Float]]?
    var speakerCalibrationSamples: Int
    var commands: [VoiceCommand]

    enum CodingKeys: String, CodingKey {
        case mode
        case selectedMicrophoneUID
        case localeIdentifier
        case sensitivity
        case keepSystemAwakeWhenOn
        case voiceVerificationEnabled
        case voiceVerificationThreshold
        case speakerVoiceprint
        case speakerVoiceprints
        case speakerCalibrationSamples
        case commands
    }

    init(
        mode: AppMode,
        selectedMicrophoneUID: String?,
        localeIdentifier: String,
        sensitivity: Double,
        keepSystemAwakeWhenOn: Bool,
        voiceVerificationEnabled: Bool = false,
        voiceVerificationThreshold: Double = 0.62,
        speakerVoiceprint: [Float]? = nil,
        speakerVoiceprints: [[Float]]? = nil,
        speakerCalibrationSamples: Int = 0,
        commands: [VoiceCommand]
    ) {
        self.mode = mode
        self.selectedMicrophoneUID = selectedMicrophoneUID
        self.localeIdentifier = localeIdentifier
        self.sensitivity = sensitivity
        self.keepSystemAwakeWhenOn = keepSystemAwakeWhenOn
        self.voiceVerificationEnabled = voiceVerificationEnabled
        self.voiceVerificationThreshold = voiceVerificationThreshold
        self.speakerVoiceprint = speakerVoiceprint
        self.speakerVoiceprints = speakerVoiceprints
        self.speakerCalibrationSamples = speakerCalibrationSamples
        self.commands = commands
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let def = AppConfig.defaultConfig()
        mode = try c.decodeIfPresent(AppMode.self, forKey: .mode) ?? def.mode
        selectedMicrophoneUID = try c.decodeIfPresent(String.self, forKey: .selectedMicrophoneUID)
        localeIdentifier = try c.decodeIfPresent(String.self, forKey: .localeIdentifier) ?? def.localeIdentifier
        sensitivity = try c.decodeIfPresent(Double.self, forKey: .sensitivity) ?? def.sensitivity
        keepSystemAwakeWhenOn = try c.decodeIfPresent(Bool.self, forKey: .keepSystemAwakeWhenOn) ?? def.keepSystemAwakeWhenOn
        voiceVerificationEnabled = try c.decodeIfPresent(Bool.self, forKey: .voiceVerificationEnabled) ?? false
        voiceVerificationThreshold = try c.decodeIfPresent(Double.self, forKey: .voiceVerificationThreshold) ?? 0.62
        speakerVoiceprint = try c.decodeIfPresent([Float].self, forKey: .speakerVoiceprint)
        speakerVoiceprints = try c.decodeIfPresent([[Float]].self, forKey: .speakerVoiceprints)
        speakerCalibrationSamples = try c.decodeIfPresent(Int.self, forKey: .speakerCalibrationSamples) ?? 0
        commands = try c.decodeIfPresent([VoiceCommand].self, forKey: .commands) ?? def.commands
    }

    var isVoiceVerificationActive: Bool {
        voiceVerificationEnabled && (speakerVoiceprint?.count == 256)
    }

    static func defaultConfig() -> AppConfig {
        AppConfig(
            mode: .off,
            selectedMicrophoneUID: nil,
            localeIdentifier: "en-US",
            sensitivity: 0.55,
            keepSystemAwakeWhenOn: true,
            voiceVerificationEnabled: false,
            voiceVerificationThreshold: 0.62,
            speakerVoiceprint: nil,
            speakerCalibrationSamples: 0,
            commands: [
                VoiceCommand(phrase: "wake up", action: .wakeAndUnlock, enabled: true),
                VoiceCommand(
                    phrase: "open safari",
                    action: .openApp(bundlePath: "/Applications/Safari.app", displayName: "Safari"),
                    enabled: true
                )
            ]
        )
    }
}

final class ConfigStore {
    let url: URL

    init(url: URL? = nil) {
        if let url {
            self.url = url
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            self.url = appSupport
                .appendingPathComponent("MacVoco", isDirectory: true)
                .appendingPathComponent("config.json")
        }
    }

    func load() -> AppConfig {
        guard let data = try? Data(contentsOf: url) else {
            return AppConfig.defaultConfig()
        }
        let decoder = JSONDecoder()
        return (try? decoder.decode(AppConfig.self, from: data)) ?? AppConfig.defaultConfig()
    }

    func save(_ config: AppConfig) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: url, options: .atomic)
    }
}

enum PhraseMatcher {
    /// Normalizes text to lowercase alphanumeric words separated by single spaces.
    static func normalize(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        var words: [String] = []
        var current = ""
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                words.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            words.append(current)
        }
        return words.joined(separator: " ")
    }

    /// Returns the best matching enabled command for a recognized transcript.
    /// Matches on whole-word boundaries and prefers the longest phrase.
    /// When `isScreenLocked` is true, only `.wakeAndUnlock` commands are eligible.
    static func match(transcript: String, commands: [VoiceCommand], isScreenLocked: Bool = false) -> VoiceCommand? {
        let normalizedTranscript = normalize(transcript)
        guard !normalizedTranscript.isEmpty else { return nil }
        let paddedTranscript = " \(normalizedTranscript) "

        var best: (command: VoiceCommand, length: Int)? = nil
        for command in commands where command.enabled {
            if isScreenLocked {
                guard case .wakeAndUnlock = command.action else { continue }
            }
            let phrase = normalize(command.phrase)
            guard !phrase.isEmpty else { continue }
            let needle = " \(phrase) "
            if paddedTranscript.contains(needle) {
                if best == nil || phrase.count > best!.length {
                    best = (command, phrase.count)
                }
            }
        }
        return best?.command
    }
}
