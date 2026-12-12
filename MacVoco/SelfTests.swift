import AVFoundation
import Foundation

enum SelfTests {
    private static var failures: [String] = []

    private static func expect(_ condition: Bool, _ message: String) {
        if !condition {
            failures.append(message)
            fputs("FAIL: \(message)\n", stderr)
        }
    }

    static func runAll() -> Int32 {
        failures.removeAll()

        testPhraseNormalization()
        testPhraseMatching()
        testEnergyVAD()
        testConfigPersistence()
        testAudioDeviceEnumeration()
        testSpeakerVerificationMath()

        if failures.isEmpty {
            print("MacVoco self-tests passed (6 suites).")
            return 0
        } else {
            fputs("MacVoco self-tests failed with \(failures.count) error(s).\n", stderr)
            return 1
        }
    }

    private static func testPhraseNormalization() {
        expect(PhraseMatcher.normalize("  Wake Up! ") == "wake up", "Should trim, lowercase, and strip punctuation")
        expect(PhraseMatcher.normalize("Open   Safari, please.") == "open safari please", "Should collapse whitespace")
        expect(PhraseMatcher.normalize("Café") == "cafe", "Should fold diacritics")
    }

    private static func testPhraseMatching() {
        let wake = VoiceCommand(phrase: "wake up", action: .wakeAndUnlock, enabled: true)
        let safari = VoiceCommand(
            phrase: "open safari",
            action: .openApp(bundlePath: "/Applications/Safari.app", displayName: "Safari"),
            enabled: true
        )
        let safariPro = VoiceCommand(
            phrase: "open safari private",
            action: .openApp(bundlePath: "/Applications/Safari.app", displayName: "Safari"),
            enabled: true
        )
        let disabled = VoiceCommand(phrase: "open notes", action: .openApp(bundlePath: "/System/Applications/Notes.app", displayName: "Notes"), enabled: false)
        let commands = [wake, safari, safariPro, disabled]

        expect(PhraseMatcher.match(transcript: "Hey Mac, wake up!", commands: commands)?.id == wake.id, "Should match wake up inside sentence")
        expect(PhraseMatcher.match(transcript: "open safari", commands: commands)?.id == safari.id, "Should match open safari")
        expect(PhraseMatcher.match(transcript: "please open safari private now", commands: commands)?.id == safariPro.id, "Should prefer longest phrase match")
        expect(PhraseMatcher.match(transcript: "open notes", commands: commands) == nil, "Should ignore disabled commands")
        expect(PhraseMatcher.match(transcript: "i am awake upstairs", commands: commands) == nil, "Should enforce word boundaries")
        expect(PhraseMatcher.match(transcript: "open safari", commands: commands, isScreenLocked: true) == nil, "Should ignore openApp commands on locked screen")
        expect(PhraseMatcher.match(transcript: "wake up", commands: commands, isScreenLocked: true)?.id == wake.id, "Should allow wakeAndUnlock on locked screen")
    }

    private static func testEnergyVAD() {
        let vad = EnergyVAD()
        vad.sensitivity = 0.55

        // Silence should keep VAD in standby (not active)
        var t: TimeInterval = 0
        for _ in 0..<10 {
            let d = vad.process(rms: 0.002, now: t)
            expect(!d.isSpeechActive, "Silence must not activate speech recognition")
            t += 0.085
        }

        // Single transient click should not trigger speech (requires 2 consecutive buffers)
        let click = vad.process(rms: 0.08, now: t)
        expect(!click.isSpeechActive, "Single transient click should not trigger speech")
        t += 0.085
        let afterClickSilence = vad.process(rms: 0.002, now: t)
        expect(!afterClickSilence.isSpeechActive, "Silence after click resets transient counter")
        t += 0.085

        // Sustained speech should trigger speech start on 2nd consecutive buffer
        let s1 = vad.process(rms: 0.09, now: t)
        expect(!s1.isSpeechActive, "First speech buffer arms VAD")
        t += 0.085
        let s2 = vad.process(rms: 0.09, now: t)
        expect(s2.didStartSpeech && s2.isSpeechActive, "Second consecutive speech buffer should start recognition")

        // Hangover keeps speech active briefly during short pauses
        t += 0.3
        let pause = vad.process(rms: 0.002, now: t)
        expect(pause.isSpeechActive && !pause.didEndSpeech, "Short pause should stay within hangover")

        // After hangover expires, VAD ends speech cleanly to return to low-CPU standby
        t += 1.3
        let end = vad.process(rms: 0.002, now: t)
        expect(end.didEndSpeech && !end.isSpeechActive, "Silence past hangover should end speech")

        // Verify vDSP RMS calculation on a synthetic PCM buffer
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
        buffer.frameLength = 1024
        if let ch = buffer.floatChannelData?[0] {
            for i in 0..<1024 { ch[i] = 0.25 }
        }
        let rms = EnergyVAD.rms(of: buffer)
        expect(abs(rms - 0.25) < 0.001, "vDSP RMS of constant 0.25 buffer should be ~0.25, got \(rms)")
    }

    private static func testConfigPersistence() {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("macvoco-selftest-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let store = ConfigStore(url: tempURL)
        var cfg = AppConfig.defaultConfig()
        cfg.mode = .on
        cfg.selectedMicrophoneUID = "test-mic-uid"
        cfg.sensitivity = 0.72
        cfg.commands.append(VoiceCommand(
            phrase: "open terminal",
            action: .openApp(bundlePath: "/System/Applications/Utilities/Terminal.app", displayName: "Terminal"),
            enabled: true
        ))

        do {
            try store.save(cfg)
            let loaded = store.load()
            expect(loaded == cfg, "Loaded config must match saved config")
        } catch {
            expect(false, "ConfigStore save threw: \(error)")
        }
    }

    private static func testAudioDeviceEnumeration() {
        // Just verifies CoreAudio HAL query executes cleanly without crashing (even in headless/sandboxed environments)
        let mics = AudioDevices.availableMicrophones()
        for mic in mics {
            expect(!mic.uid.isEmpty && !mic.name.isEmpty && mic.channels > 0, "Enumerated mic should have valid metadata")
        }
    }

    private static func testSpeakerVerificationMath() {
        let a: [Float] = [3, 4, 0]
        let b: [Float] = [6, 8, 0]
        let c: [Float] = [-3, -4, 0]
        let ortho: [Float] = [0, 0, 5]

        expect(abs(SpeakerVerifier.cosineSimilarity(a, b) - 1.0) < 0.0001, "Parallel vectors should have cosine similarity 1.0")
        expect(abs(SpeakerVerifier.cosineSimilarity(a, c) + 1.0) < 0.0001, "Opposite vectors should have cosine similarity -1.0")
        expect(abs(SpeakerVerifier.cosineSimilarity(a, ortho)) < 0.0001, "Orthogonal vectors should have cosine similarity 0.0")

        let avg = SpeakerVerifier.averageVoiceprint(embeddings: [a, b])
        expect(abs(SpeakerVerifier.cosineSimilarity(avg, a) - 1.0) < 0.0001, "Averaged voiceprint should remain unit-normalized and aligned")
        let multi = SpeakerVerifier.verifyScore(embedding: a, centroid: avg, prototypes: [a, b])
        expect(abs(multi - 1.0) < 0.0001, "Multi-prototype score should be 1.0 for identical vectors")
        let consistency = SpeakerVerifier.selfConsistency(embeddings: [a, b])
        expect(abs(consistency - 1.0) < 0.0001, "Self-consistency of parallel vectors should be 1.0")

        // Verify silence trimming preserves active voice region
        var clip = [Float](repeating: 0.0005, count: 1600)
        clip.append(contentsOf: [Float](repeating: 0.15, count: 3200))
        clip.append(contentsOf: [Float](repeating: 0.0005, count: 1600))
        let trimmed = SpeakerVerifier.trimSilence(samples: clip)
        expect(trimmed.count < clip.count && trimmed.count >= 3200, "Silence trimming should remove outer silence while keeping voice")

        let tiled = SpeakerVerifier.tileToWindow(trimmed, targetLength: 16_000)
        expect(tiled.count == 16_000, "Tiled window should fill exact target length")
        expect(tiled.contains { abs($0) > 0.1 }, "Tiled window should preserve voice signal")

        // Verify default config has verification inactive until calibrated
        let def = AppConfig.defaultConfig()
        expect(!def.isVoiceVerificationActive, "Voice verification must be inactive by default")
    }
}
