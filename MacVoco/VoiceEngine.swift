import Accelerate
import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import IOKit.pwr_mgt
import Speech

enum EngineState: Equatable {
    case off
    case standby // Low-CPU VAD listening on E-cores; Neural Engine speech recognizer idle
    case recognizing // Active speech detected; speech recognizer running
    case error(String)

    var label: String {
        switch self {
        case .off: return "Off"
        case .standby: return "Standby (Low CPU)"
        case .recognizing: return "Listening..."
        case .error(let msg): return "Error: \(msg)"
        }
    }
}

/// Pure SIMD-accelerated voice activity detector (VAD) using Accelerate/vDSP.
/// Runs on Apple Silicon efficiency cores with minimal overhead so the Neural Engine
/// speech recognizer only wakes up when speech energy is actually present.
final class EnergyVAD {
    private(set) var noiseFloor: Float = 0.003
    private var consecutiveSpeechBuffers: Int = 0
    private var lastSpeechTimestamp: TimeInterval = 0
    private(set) var isSpeechActive: Bool = false

    /// Hangover time in seconds to keep speech active after RMS drops below threshold.
    var hangoverSeconds: TimeInterval = 1.25
    /// 0.0 (less sensitive) ... 1.0 (more sensitive)
    var sensitivity: Double = 0.55

    var speechThreshold: Float {
        let clamped = max(0.0, min(1.0, sensitivity))
        let minThreshold = Float(0.025 - clamped * 0.020) // 0.025 (low sens) down to 0.005 (high sens)
        let multiplier = Float(3.2 - clamped * 1.4)       // 3.2x down to 1.8x noise floor
        return max(minThreshold, noiseFloor * multiplier)
    }

    static func rms(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData else { return 0 }
        let frameLength = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frameLength > 0, channels > 0 else { return 0 }
        var maxRMS: Float = 0
        for ch in 0..<channels {
            var value: Float = 0
            vDSP_rmsqv(channelData[ch], 1, &value, vDSP_Length(frameLength))
            if value.isFinite && value > maxRMS {
                maxRMS = value
            }
        }
        return maxRMS
    }

    struct Decision: Equatable {
        let rms: Float
        let isSpeechActive: Bool
        let didStartSpeech: Bool
        let didEndSpeech: Bool
    }

    func process(rms: Float, now: TimeInterval) -> Decision {
        let threshold = speechThreshold
        let above = rms >= threshold

        var didStart = false
        var didEnd = false

        if above {
            consecutiveSpeechBuffers += 1
            lastSpeechTimestamp = now
            if !isSpeechActive && consecutiveSpeechBuffers >= 2 {
                isSpeechActive = true
                didStart = true
            }
        } else {
            consecutiveSpeechBuffers = 0
            if !isSpeechActive {
                noiseFloor = noiseFloor * 0.96 + rms * 0.04
                noiseFloor = max(0.0005, min(0.04, noiseFloor))
            } else if now - lastSpeechTimestamp >= hangoverSeconds {
                isSpeechActive = false
                didEnd = true
            }
        }

        return Decision(
            rms: rms,
            isSpeechActive: isSpeechActive,
            didStartSpeech: didStart,
            didEndSpeech: didEnd
        )
    }

    func reset() {
        consecutiveSpeechBuffers = 0
        isSpeechActive = false
        lastSpeechTimestamp = 0
    }
}

/// Direct CoreAudio HAL input-only capture unit (same proven architecture as Sounder).
private final class HALMicrophoneCapture {
    private var unit: AudioUnit?
    private var renderBuffer: AVAudioPCMBuffer?
    private(set) var hardwareFormat: AVAudioFormat!
    private(set) var monoFormat: AVAudioFormat!
    private var running = false

    var onMonoBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onError: ((OSStatus) -> Void)?

    init(device: MicrophoneDevice) throws {
        do {
            try configure(device: device)
        } catch {
            dispose()
            throw error
        }
    }

    deinit {
        dispose()
    }

    private func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else {
            throw NSError(
                domain: "enotix.MacVoco.audio",
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "\(operation) failed (OSStatus \(status))"]
            )
        }
    }

    private func configure(device: MicrophoneDevice) throws {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw NSError(domain: "enotix.MacVoco.audio", code: -1, userInfo: [NSLocalizedDescriptionKey: "CoreAudio HAL component unavailable"])
        }

        try check(AudioComponentInstanceNew(component, &unit), "Create audio input")
        guard let unit else {
            throw NSError(domain: "enotix.MacVoco.audio", code: -1, userInfo: [NSLocalizedDescriptionKey: "AudioUnit is nil"])
        }

        var enableIO: UInt32 = 1
        var disableIO: UInt32 = 0
        var deviceID = device.id

        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enableIO, 4), "Enable input")
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disableIO, 4), "Disable output")
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)), "Select \(device.name)")

        var hwASBD = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hwASBD, &asbdSize), "Read hardware format")
        guard hwASBD.mSampleRate > 0, hwASBD.mChannelsPerFrame > 0 else {
            throw NSError(domain: "enotix.MacVoco.audio", code: -2, userInfo: [NSLocalizedDescriptionKey: "\(device.name) has no active input stream"])
        }

        let channels = hwASBD.mChannelsPerFrame
        if channels > 2 {
            guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels) else {
                throw NSError(domain: "enotix.MacVoco.audio", code: -3, userInfo: [NSLocalizedDescriptionKey: "Unsupported channel layout (\(channels) ch)"])
            }
            hardwareFormat = AVAudioFormat(standardFormatWithSampleRate: hwASBD.mSampleRate, channelLayout: layout)
        } else {
            guard let fmt = AVAudioFormat(standardFormatWithSampleRate: hwASBD.mSampleRate, channels: channels) else {
                throw NSError(domain: "enotix.MacVoco.audio", code: -3, userInfo: [NSLocalizedDescriptionKey: "Unsupported input format"])
            }
            hardwareFormat = fmt
        }

        guard let mono = AVAudioFormat(standardFormatWithSampleRate: hwASBD.mSampleRate, channels: 1) else {
            throw NSError(domain: "enotix.MacVoco.audio", code: -3, userInfo: [NSLocalizedDescriptionKey: "Could not create mono format"])
        }
        monoFormat = mono

        var clientASBD = hardwareFormat.streamDescription.pointee
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &clientASBD, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "Set client PCM format")

        var maxFrames: UInt32 = 4096
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, 4), "Set max frames per slice")

        var callback = AURenderCallbackStruct(
            inputProc: { refCon, flags, timestamp, _, frameCount, _ in
                let capture = Unmanaged<HALMicrophoneCapture>.fromOpaque(refCon).takeUnretainedValue()
                return capture.handleRender(flags: flags, timestamp: timestamp, frameCount: frameCount)
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Install input callback")

        try check(AudioUnitInitialize(unit), "Initialize audio unit")

        var actualMax: UInt32 = 0
        var maxSize: UInt32 = 4
        if AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &actualMax, &maxSize) == noErr, actualMax > maxFrames {
            maxFrames = actualMax
        }
        let capacity = max(maxFrames, 4096)
        guard let buf = AVAudioPCMBuffer(pcmFormat: hardwareFormat, frameCapacity: capacity) else {
            throw NSError(domain: "enotix.MacVoco.audio", code: -4, userInfo: [NSLocalizedDescriptionKey: "Could not allocate render buffer"])
        }
        renderBuffer = buf
    }

    private func handleRender(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timestamp: UnsafePointer<AudioTimeStamp>,
        frameCount: UInt32
    ) -> OSStatus {
        guard let unit, let renderBuffer, frameCount > 0, frameCount <= renderBuffer.frameCapacity else {
            return noErr
        }
        renderBuffer.frameLength = frameCount
        let status = AudioUnitRender(unit, flags, timestamp, 1, frameCount, renderBuffer.mutableAudioBufferList)
        guard status == noErr else {
            onError?(status)
            return status
        }

        guard let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: frameCount),
              let src = renderBuffer.floatChannelData,
              let dst = mono.floatChannelData?[0] else {
            return noErr
        }
        mono.frameLength = frameCount
        let count = Int(frameCount)
        let channels = Int(hardwareFormat.channelCount)

        if channels == 1 {
            _ = memcpy(dst, src[0], count * MemoryLayout<Float>.size)
        } else {
            memset(dst, 0, count * MemoryLayout<Float>.size)
            for ch in 0..<channels {
                vDSP_vadd(dst, 1, src[ch], 1, dst, 1, vDSP_Length(count))
            }
            var low: Float = -1.0
            var high: Float = 1.0
            vDSP_vclip(dst, 1, &low, &high, dst, 1, vDSP_Length(count))
        }

        onMonoBuffer?(mono)
        return noErr
    }

    func start() throws {
        guard !running, let unit else { return }
        try check(AudioOutputUnitStart(unit), "Start audio input")
        running = true
    }

    func stop() {
        if running, let unit {
            AudioOutputUnitStop(unit)
            running = false
        }
    }

    private func dispose() {
        stop()
        if let unit {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            self.unit = nil
        }
        renderBuffer = nil
    }
}

/// Low-CPU Apple Silicon voice recognition engine:
/// 1. Captures mono downmixed audio directly from the selected CoreAudio HAL microphone.
/// 2. Coalesces audio into ~80 ms chunks and resamples to 16 kHz mono Float32 for Apple Speech.
/// 3. Runs vDSP energy VAD on a .utility QoS queue (Apple Silicon E-cores) with a pre-roll buffer.
/// 4. Wakes SFSpeechRecognizer (preferring on-device Neural Engine, with automatic fallback if
///    offline assets are unavailable) only during active speech.
final class VoiceEngine {
    private let workQueue = DispatchQueue(label: "enotix.MacVoco.voice-engine", qos: .utility)
    private let vad = EnergyVAD()

    private var capture: HALMicrophoneCapture?
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var recognitionSessionID: UInt64 = 0
    private var recognitionStartedAt: TimeInterval = 0
    private var receivedTranscriptInSession: Bool = false
    private var preferOnDevice: Bool = true
    private var lastRecognitionErrorTime: TimeInterval = 0

    // Resampler to 16 kHz mono Float32 (native format for Apple Speech)
    private let speechFormat = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    private var resampler: AVAudioConverter?

    // Chunk accumulator (~80 ms per VAD step to keep CPU wakeups very low)
    private var accumulator: [Float] = []
    private var accumulatorSampleRate: Double = 48_000
    private var accumulatorFormat: AVAudioFormat?

    // Pre-roll ring buffer (stored in 16 kHz speechFormat for SpeechRecognizer, plus native-rate for artifact-free verification)
    private var preRollBuffers: [AVAudioPCMBuffer] = []
    private var preRollNativeChunks: [[Float]] = []
    private let maxPreRollBuffers = 8
    // Active recognition session native-rate mono samples (resampled in one clean pass on command match)
    private var sessionNativeSamples: [Float] = []
    private let maxSessionNativeDurationSeconds: Double = 10.0

    // Configuration state (guarded on workQueue)
    private var isRunning = false
    private var selectedMicUID: String?
    private var localeIdentifier: String = "en-US"
    private var commands: [VoiceCommand] = []
    private var keepSystemAwake: Bool = true
    private var lastTriggerByCommandID: [UUID: TimeInterval] = [:]
    private let commandCooldownSeconds: TimeInterval = 3.0
    private let maxContinuousRecognitionSeconds: TimeInterval = 12.0

    // Power assertion (prevents idle system sleep while allowing display to sleep & lock)
    private var sleepAssertionID: IOPMAssertionID = 0
    private var hasSleepAssertion = false

    // Level callback throttling (only publish when UI is observing)
    private var lastLevelReportTime: TimeInterval = 0
    private var _publishMeterUpdates: Bool = false
    var publishMeterUpdates: Bool {
        get { _publishMeterUpdates }
        set {
            workQueue.async { [weak self] in
                self?._publishMeterUpdates = newValue
            }
        }
    }

    // Callbacks (always delivered on main queue)
    var onStateChange: ((EngineState) -> Void)?
    var onLevelChange: ((Float) -> Void)?
    var onTranscript: ((String) -> Void)?
    var onCommandMatched: ((VoiceCommand, String, [Float]) -> Void)?
    var onDiagnostic: ((String) -> Void)?

    deinit {
        stop()
    }

    var supportsOnDeviceRecognition: Bool {
        let recognizer = makeRecognizer(localeIdentifier: localeIdentifier)
        return recognizer?.supportsOnDeviceRecognition ?? false
    }

    func updateConfiguration(
        selectedMicrophoneUID: String?,
        localeIdentifier: String,
        sensitivity: Double,
        keepSystemAwake: Bool,
        commands: [VoiceCommand]
    ) {
        workQueue.async { [weak self] in
            guard let self else { return }
            let micChanged = self.selectedMicUID != selectedMicrophoneUID
            let localeChanged = self.localeIdentifier != localeIdentifier
            let awakeChanged = self.keepSystemAwake != keepSystemAwake

            self.selectedMicUID = selectedMicrophoneUID
            self.localeIdentifier = localeIdentifier
            self.vad.sensitivity = sensitivity
            self.keepSystemAwake = keepSystemAwake
            self.commands = commands

            guard self.isRunning else { return }

            if awakeChanged {
                self.updatePowerAssertion(enabled: keepSystemAwake)
            }
            if localeChanged {
                self.preferOnDevice = true
                self.speechRecognizer = self.makeRecognizer(localeIdentifier: localeIdentifier)
            }
            if micChanged {
                self.restartAudioPipelineLocked()
            }
        }
    }

    func start(
        selectedMicrophoneUID: String?,
        localeIdentifier: String,
        sensitivity: Double,
        keepSystemAwake: Bool,
        commands: [VoiceCommand]
    ) {
        workQueue.async { [weak self] in
            guard let self else { return }
            self.selectedMicUID = selectedMicrophoneUID
            self.localeIdentifier = localeIdentifier
            self.vad.sensitivity = sensitivity
            self.keepSystemAwake = keepSystemAwake
            self.commands = commands
            self.preferOnDevice = true
            self.isRunning = true
            self.updatePowerAssertion(enabled: keepSystemAwake)
            self.restartAudioPipelineLocked()
        }
    }

    func stop() {
        workQueue.async { [weak self] in
            guard let self else { return }
            self.isRunning = false
            self.teardownRecognitionLocked()
            self.teardownCaptureLocked()
            self.accumulator.removeAll(keepingCapacity: false)
            self.preRollBuffers.removeAll(keepingCapacity: false)
            self.preRollNativeChunks.removeAll(keepingCapacity: false)
            self.vad.reset()
            self.updatePowerAssertion(enabled: false)
            self.emitState(.off)
            self.emitLevel(0)
        }
    }

    func handleSystemWake() {
        workQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.restartAudioPipelineLocked()
        }
    }

    private func makeRecognizer(localeIdentifier: String) -> SFSpeechRecognizer? {
        if let rec = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)), rec.isAvailable {
            return rec
        }
        if let fallback = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), fallback.isAvailable {
            return fallback
        }
        return SFSpeechRecognizer()
    }

    private func restartAudioPipelineLocked() {
        teardownRecognitionLocked()
        teardownCaptureLocked()
        accumulator.removeAll(keepingCapacity: true)
        preRollBuffers.removeAll(keepingCapacity: true)
        preRollNativeChunks.removeAll(keepingCapacity: true)
        vad.reset()

        guard let mic = AudioDevices.resolveMicrophone(uid: selectedMicUID) else {
            emitState(.error("No microphone available"))
            return
        }

        let recognizer = makeRecognizer(localeIdentifier: localeIdentifier)
        guard let recognizer, recognizer.isAvailable else {
            emitState(.error("Speech recognition unavailable"))
            return
        }
        self.speechRecognizer = recognizer

        do {
            let hal = try HALMicrophoneCapture(device: mic)
            self.accumulatorFormat = hal.monoFormat
            self.accumulatorSampleRate = hal.monoFormat.sampleRate
            self.resampler = AVAudioConverter(from: hal.monoFormat, to: speechFormat)
            hal.onMonoBuffer = { [weak self] monoBuffer in
                guard let self else { return }
                self.workQueue.async { [weak self] in
                    self?.ingestMonoBufferLocked(monoBuffer)
                }
            }
            hal.onError = { [weak self] status in
                guard let self else { return }
                self.workQueue.async { [weak self] in
                    guard let self, self.isRunning else { return }
                    self.emitState(.error("Audio stream error (\(status))"))
                }
            }
            try hal.start()
            self.capture = hal
            emitState(.standby)
        } catch {
            emitState(.error(error.localizedDescription))
        }
    }

    private func teardownCaptureLocked() {
        capture?.stop()
        capture = nil
        resampler = nil
    }

    private func ingestMonoBufferLocked(_ buffer: AVAudioPCMBuffer) {
        guard isRunning, let data = buffer.floatChannelData?[0], let format = accumulatorFormat else { return }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return }

        accumulator.append(contentsOf: UnsafeBufferPointer(start: data, count: frameCount))
        let chunkFrames = max(1024, Int((accumulatorSampleRate * 0.08).rounded()))

        while accumulator.count >= chunkFrames {
            guard let chunkBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames)),
                  let dst = chunkBuffer.floatChannelData?[0] else {
                accumulator.removeAll(keepingCapacity: true)
                return
            }
            chunkBuffer.frameLength = AVAudioFrameCount(chunkFrames)
            accumulator.withUnsafeBufferPointer { src in
                _ = memcpy(dst, src.baseAddress!, chunkFrames * MemoryLayout<Float>.size)
            }
            accumulator.removeFirst(chunkFrames)
            processChunkLocked(chunkBuffer)
        }
    }

    private func convertToSpeechBufferLocked(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        if abs(input.format.sampleRate - speechFormat.sampleRate) < 1.0 && input.format.channelCount == 1 {
            return input
        }
        guard let converter = resampler else { return input }
        let ratio = speechFormat.sampleRate / input.format.sampleRate
        let outFrames = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: speechFormat, frameCapacity: outFrames) else {
            return input
        }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return input
        }
        if status == .error || output.frameLength == 0 {
            return input
        }
        return output
    }

    private func processChunkLocked(_ buffer: AVAudioPCMBuffer) {
        guard isRunning else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let rms = EnergyVAD.rms(of: buffer)

        if _publishMeterUpdates && (now - lastLevelReportTime >= 0.06) {
            lastLevelReportTime = now
            let normalized = min(1.0, max(0.0, pow(rms * 14.0, 0.75)))
            emitLevel(normalized)
        }

        let decision = vad.process(rms: rms, now: now)
        let speechBuf = convertToSpeechBufferLocked(buffer)
        let nativeChunk: [Float]
        if let ptr = buffer.floatChannelData?[0], buffer.frameLength > 0 {
            nativeChunk = Array(UnsafeBufferPointer(start: ptr, count: Int(buffer.frameLength)))
        } else {
            nativeChunk = []
        }

        if !decision.isSpeechActive {
            preRollBuffers.append(speechBuf)
            preRollNativeChunks.append(nativeChunk)
            if preRollBuffers.count > maxPreRollBuffers {
                preRollBuffers.removeFirst(preRollBuffers.count - maxPreRollBuffers)
            }
            if preRollNativeChunks.count > maxPreRollBuffers {
                preRollNativeChunks.removeFirst(preRollNativeChunks.count - maxPreRollBuffers)
            }
            if decision.didEndSpeech {
                finishRecognitionLocked()
            }
            return
        }

        if decision.didStartSpeech || (recognitionRequest == nil && now - lastRecognitionErrorTime >= 1.2) {
            startRecognitionLocked(now: now)
        }

        if recognitionRequest != nil {
            recognitionRequest?.append(speechBuf)
            appendSessionNativeLocked(nativeChunk)
        }

        if recognitionRequest != nil && (now - recognitionStartedAt >= maxContinuousRecognitionSeconds) {
            finishRecognitionLocked()
            vad.reset()
        }
    }

    private func startRecognitionLocked(now: TimeInterval) {
        teardownRecognitionLocked()

        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = false
        request.taskHint = .confirmation
        let usingOnDevice = preferOnDevice && recognizer.supportsOnDeviceRecognition
        request.requiresOnDeviceRecognition = usingOnDevice

        let activePhrases = commands.filter(\.enabled).map(\.phrase).filter { !$0.isEmpty }
        if !activePhrases.isEmpty {
            request.contextualStrings = activePhrases
        }

        sessionNativeSamples.removeAll(keepingCapacity: true)
        for chunk in preRollNativeChunks {
            appendSessionNativeLocked(chunk)
        }
        preRollNativeChunks.removeAll(keepingCapacity: true)
        for buffered in preRollBuffers {
            request.append(buffered)
        }
        preRollBuffers.removeAll(keepingCapacity: true)

        recognitionSessionID &+= 1
        let sessionID = recognitionSessionID
        recognitionRequest = request
        recognitionStartedAt = now
        receivedTranscriptInSession = false
        emitState(.recognizing)

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            self.workQueue.async { [weak self] in
                guard let self, self.recognitionSessionID == sessionID else { return }

                if let result {
                    let transcript = result.bestTranscription.formattedString
                    if !transcript.isEmpty {
                        self.receivedTranscriptInSession = true
                        self.emitTranscript(transcript)
                        self.evaluateTranscriptLocked(transcript)
                    }
                    if result.isFinal {
                        self.teardownRecognitionLocked()
                        if self.isRunning {
                            self.emitState(.standby)
                        }
                    }
                }

                if let error {
                    let nsErr = error as NSError
                    // Ignore benign "no speech detected" / cancellation codes
                    let isBenign = (nsErr.domain == "kAFAssistantErrorDomain" && (nsErr.code == 1110 || nsErr.code == 216 || nsErr.code == 203))
                    if !isBenign {
                        if usingOnDevice && !self.receivedTranscriptInSession {
                            // On-device model assets may not be downloaded yet; fall back cleanly.
                            self.preferOnDevice = false
                            self.emitDiagnostic("On-device model unavailable; switched to standard Apple Speech")
                        } else {
                            self.emitDiagnostic("Speech: \(error.localizedDescription)")
                        }
                        self.lastRecognitionErrorTime = ProcessInfo.processInfo.systemUptime
                    }
                    self.teardownRecognitionLocked()
                    if self.isRunning {
                        self.emitState(.standby)
                    }
                }
            }
        }
    }

    private func finishRecognitionLocked() {
        recognitionRequest?.endAudio()
        let sessionID = recognitionSessionID
        workQueue.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.recognitionSessionID == sessionID else { return }
            self.teardownRecognitionLocked()
            if self.isRunning {
                self.emitState(.standby)
            }
        }
    }

    private func teardownRecognitionLocked() {
        recognitionSessionID &+= 1
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        sessionNativeSamples.removeAll(keepingCapacity: false)
    }

    private func appendSessionNativeLocked(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let maxSamples = Int(accumulatorSampleRate * maxSessionNativeDurationSeconds)
        guard sessionNativeSamples.count < maxSamples else { return }
        let remaining = maxSamples - sessionNativeSamples.count
        if samples.count <= remaining {
            sessionNativeSamples.append(contentsOf: samples)
        } else {
            sessionNativeSamples.append(contentsOf: samples.prefix(remaining))
        }
    }

    private func evaluateTranscriptLocked(_ transcript: String) {
        let locked = ActionExecutor.isScreenLocked()
        guard let matched = PhraseMatcher.match(transcript: transcript, commands: commands, isScreenLocked: locked) else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastTriggerByCommandID[matched.id], now - last < commandCooldownSeconds {
            return
        }
        lastTriggerByCommandID[matched.id] = now

        let nativeSamples = sessionNativeSamples
        let nativeRate = accumulatorSampleRate
        teardownRecognitionLocked()
        vad.reset()
        if isRunning {
            emitState(.standby)
        }

        // Single-pass artifact-free resample to 16 kHz for speaker verification.
        let capturedAudio16k = SpeakerVerifier.resampleTo16k(samples: nativeSamples, fromSampleRate: nativeRate)

        DispatchQueue.main.async { [weak self] in
            self?.onCommandMatched?(matched, transcript, capturedAudio16k)
        }
    }

    /// Continuous non-stop voice capture for live calibration & real-time speaker testing.
    /// Automatically detects spoken segments via EnergyVAD and emits clean, single-pass
    /// resampled 16 kHz utterances every ~1.6s of active speech (or on pause >= 0.8s).
    final class LiveTrainingSession {
        private let queue = DispatchQueue(label: "enotix.MacVoco.live-training", qos: .userInitiated)
        private var capture: HALMicrophoneCapture?
        private var sampleRate: Double = 48_000
        private var chunkAccumulator: [Float] = []
        private var voicedNativeSamples: [Float] = []
        private var preRollNative: [[Float]] = []
        private let vad = EnergyVAD()
        private var lastLevelTime: TimeInterval = 0
        private var running = false

        var onLevel: ((Float) -> Void)?
        var onUtterance: (([Float]) -> Void)?
        var onError: ((String) -> Void)?

        init() {
            vad.sensitivity = 0.60
            vad.hangoverSeconds = 0.55
        }

        func start(selectedMicrophoneUID: String?) {
            queue.async { [weak self] in
                guard let self else { return }
                self.stopLocked()
                guard let mic = AudioDevices.resolveMicrophone(uid: selectedMicrophoneUID) else {
                    DispatchQueue.main.async { self.onError?("No microphone available") }
                    return
                }
                do {
                    let hal = try HALMicrophoneCapture(device: mic)
                    self.sampleRate = hal.monoFormat.sampleRate
                    self.running = true
                    self.vad.reset()
                    self.chunkAccumulator.removeAll(keepingCapacity: true)
                    self.voicedNativeSamples.removeAll(keepingCapacity: true)
                    self.preRollNative.removeAll(keepingCapacity: true)

                    hal.onMonoBuffer = { [weak self] monoBuf in
                        guard let self, let ptr = monoBuf.floatChannelData?[0], monoBuf.frameLength > 0 else { return }
                        let copy = Array(UnsafeBufferPointer(start: ptr, count: Int(monoBuf.frameLength)))
                        self.queue.async { [weak self] in
                            self?.ingestLocked(copy)
                        }
                    }
                    try hal.start()
                    self.capture = hal
                } catch {
                    DispatchQueue.main.async { self.onError?(error.localizedDescription) }
                }
            }
        }

        func stop() {
            queue.async { [weak self] in
                self?.stopLocked()
            }
        }

        private func stopLocked() {
            running = false
            capture?.stop()
            capture = nil
            chunkAccumulator.removeAll(keepingCapacity: false)
            voicedNativeSamples.removeAll(keepingCapacity: false)
            preRollNative.removeAll(keepingCapacity: false)
            DispatchQueue.main.async { [weak self] in
                self?.onLevel?(0)
            }
        }

        private func ingestLocked(_ samples: [Float]) {
            guard running else { return }
            chunkAccumulator.append(contentsOf: samples)
            let chunkFrames = max(1024, Int((sampleRate * 0.08).rounded()))

            while chunkAccumulator.count >= chunkFrames {
                let chunk = Array(chunkAccumulator.prefix(chunkFrames))
                chunkAccumulator.removeFirst(chunkFrames)
                processChunkLocked(chunk)
            }
        }

        private func processChunkLocked(_ chunk: [Float]) {
            let now = ProcessInfo.processInfo.systemUptime
            var rms: Float = 0
            vDSP_rmsqv(chunk, 1, &rms, vDSP_Length(chunk.count))

            if now - lastLevelTime >= 0.05 {
                lastLevelTime = now
                let normalized = min(1.0, max(0.0, pow(rms * 14.0, 0.75)))
                DispatchQueue.main.async { [weak self] in self?.onLevel?(normalized) }
            }

            let decision = vad.process(rms: rms, now: now)
            if !decision.isSpeechActive {
                preRollNative.append(chunk)
                if preRollNative.count > 4 {
                    preRollNative.removeFirst(preRollNative.count - 4)
                }
                if decision.didEndSpeech {
                    emitIfReadyLocked(minSeconds: 0.75)
                }
                return
            }

            if decision.didStartSpeech && voicedNativeSamples.isEmpty {
                for pre in preRollNative {
                    voicedNativeSamples.append(contentsOf: pre)
                }
                preRollNative.removeAll(keepingCapacity: true)
            }
            voicedNativeSamples.append(contentsOf: chunk)

            // Emit a clean ~1.6s utterance continuously while speaking non-stop!
            if Double(voicedNativeSamples.count) >= sampleRate * 1.65 {
                emitIfReadyLocked(minSeconds: 0.75)
            }
        }

        private func emitIfReadyLocked(minSeconds: Double) {
            let minSamples = Int(sampleRate * minSeconds)
            guard voicedNativeSamples.count >= minSamples else {
                voicedNativeSamples.removeAll(keepingCapacity: true)
                return
            }
            let raw = voicedNativeSamples
            voicedNativeSamples.removeAll(keepingCapacity: true)
            let resampled16k = SpeakerVerifier.resampleTo16k(samples: raw, fromSampleRate: sampleRate)
            DispatchQueue.main.async { [weak self] in
                self?.onUtterance?(resampled16k)
            }
        }

        deinit {
            capture?.stop()
        }
    }

    private func updatePowerAssertion(enabled: Bool) {
        if enabled {
            guard !hasSleepAssertion else { return }
            let reason = "MacVoco listening for wake voice command" as CFString
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason,
                &sleepAssertionID
            )
            hasSleepAssertion = (result == kIOReturnSuccess)
        } else if hasSleepAssertion {
            IOPMAssertionRelease(sleepAssertionID)
            sleepAssertionID = 0
            hasSleepAssertion = false
        }
    }

    private func emitState(_ state: EngineState) {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(state)
        }
    }

    private func emitLevel(_ level: Float) {
        DispatchQueue.main.async { [weak self] in
            self?.onLevelChange?(level)
        }
    }

    private func emitTranscript(_ transcript: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onTranscript?(transcript)
        }
    }

    private func emitDiagnostic(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onDiagnostic?(message)
        }
    }
}
