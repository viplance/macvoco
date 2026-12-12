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
    var commands: [VoiceCommand]

    static func defaultConfig() -> AppConfig {
        AppConfig(
            mode: .off,
            selectedMicrophoneUID: nil,
            localeIdentifier: "en-US",
            sensitivity: 0.55,
            keepSystemAwakeWhenOn: true,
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
    static func match(transcript: String, commands: [VoiceCommand]) -> VoiceCommand? {
        let normalizedTranscript = normalize(transcript)
        guard !normalizedTranscript.isEmpty else { return nil }
        let paddedTranscript = " \(normalizedTranscript) "

        var best: (command: VoiceCommand, length: Int)? = nil
        for command in commands where command.enabled {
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
