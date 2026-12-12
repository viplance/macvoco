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

        if failures.isEmpty {
            print("MacVoco self-tests passed (5 suites).")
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
}
