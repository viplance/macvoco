import Accelerate
import AVFoundation
import CoreML
import Foundation

/// On-device Apple Silicon speaker verification powered by WeSpeaker ResNet34-LM (Core ML).
/// Only runs on demand during enrollment or right when a voice command matches — 0% idle CPU.
final class SpeakerVerifier {
    static let embeddingDimension = 256
    private static let maxWaveformSamples = 160_000 // 10.0 s @ 16 kHz
    private static let maskFrameCount = 589

    private static let remoteBaseURL = "https://huggingface.co/FluidInference/speaker-diarization-coreml/resolve/main/wespeaker_v2.mlmodelc"
    private static let modelRelativeFiles = [
        "coremldata.bin",
        "metadata.json",
        "model.mil",
        "analytics/coremldata.bin",
        "weights/weight.bin"
    ]

    let modelDirectoryURL: URL
    private let lock = NSLock()
    private var loadedModel: MLModel?

    init(modelDirectoryURL: URL? = nil) {
        if let modelDirectoryURL {
            self.modelDirectoryURL = modelDirectoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            self.modelDirectoryURL = appSupport
                .appendingPathComponent("MacVoco", isDirectory: true)
                .appendingPathComponent("Models", isDirectory: true)
                .appendingPathComponent("wespeaker_v2.mlmodelc", isDirectory: true)
        }
    }

    var isModelDownloaded: Bool {
        Self.modelRelativeFiles.allSatisfy { rel in
            FileManager.default.fileExists(atPath: modelDirectoryURL.appendingPathComponent(rel).path)
        }
    }

    /// Downloads the compiled 7.2 MB WeSpeaker Core ML model into Application Support.
    func downloadModel(
        progress: @escaping (Double) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        if isModelDownloaded {
            DispatchQueue.main.async {
                progress(1.0)
                completion(.success(()))
            }
            return
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            let parent = self.modelDirectoryURL.deletingLastPathComponent()
            let tempDir = parent.appendingPathComponent("wespeaker_v2.tmp-\(UUID().uuidString)", isDirectory: true)

            do {
                try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
                defer { try? fm.removeItem(at: tempDir) }

                let totalFiles = Double(Self.modelRelativeFiles.count)
                for (index, relativePath) in Self.modelRelativeFiles.enumerated() {
                    guard let url = URL(string: "\(Self.remoteBaseURL)/\(relativePath)") else {
                        throw SpeakerVerifierError.downloadFailed("Invalid URL for \(relativePath)")
                    }
                    let (data, response) = try await URLSession.shared.data(from: url)
                    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        throw SpeakerVerifierError.downloadFailed("HTTP \(http.statusCode) downloading \(relativePath)")
                    }
                    let dest = tempDir.appendingPathComponent(relativePath)
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: dest, options: .atomic)

                    let fraction = Double(index + 1) / totalFiles
                    await MainActor.run { progress(fraction) }
                }

                if fm.fileExists(atPath: self.modelDirectoryURL.path) {
                    try fm.removeItem(at: self.modelDirectoryURL)
                }
                try fm.moveItem(at: tempDir, to: self.modelDirectoryURL)

                // Verify the downloaded Core ML model actually loads on this Mac.
                _ = try self.loadModelIfNeeded()
                await MainActor.run {
                    progress(1.0)
                    completion(.success(()))
                }
            } catch {
                await MainActor.run {
                    completion(.failure(error))
                }
            }
        }
    }

    func unloadModel() {
        lock.lock()
        loadedModel = nil
        lock.unlock()
    }

    private func loadModelIfNeeded() throws -> MLModel {
        lock.lock()
        defer { lock.unlock() }
        if let loadedModel {
            return loadedModel
        }
        guard isModelDownloaded else {
            throw SpeakerVerifierError.modelNotDownloaded
        }
        let config = MLModelConfiguration()
        config.computeUnits = .all // Apple Silicon Neural Engine + GPU + CPU
        let model = try MLModel(contentsOf: modelDirectoryURL, configuration: config)
        self.loadedModel = model
        return model
    }

    /// Clean single-pass resampling from hardware sample rate to 16 kHz mono Float32.
    /// Avoids chunk-boundary filter clicks/drops that occur when resampling tiny HAL buffers.
    static func resampleTo16k(samples: [Float], fromSampleRate: Double) -> [Float] {
        guard !samples.isEmpty else { return [] }
        if abs(fromSampleRate - 16_000.0) < 1.0 {
            return samples
        }
        guard fromSampleRate > 0,
              let srcFormat = AVAudioFormat(standardFormatWithSampleRate: fromSampleRate, channels: 1),
              let dstFormat = AVAudioFormat(standardFormatWithSampleRate: 16_000.0, channels: 1),
              let converter = AVAudioConverter(from: srcFormat, to: dstFormat),
              let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return samples
        }
        srcBuf.frameLength = AVAudioFrameCount(samples.count)
        if let dst = srcBuf.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { ptr in
                _ = memcpy(dst, ptr.baseAddress!, samples.count * MemoryLayout<Float>.size)
            }
        }
        let ratio = 16_000.0 / fromSampleRate
        let outCapacity = AVAudioFrameCount(ceil(Double(samples.count) * ratio)) + 64
        guard let dstBuf = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: outCapacity) else {
            return samples
        }
        var provided = false
        var error: NSError?
        let status = converter.convert(to: dstBuf, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .endOfStream
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return srcBuf
        }
        guard status != .error, dstBuf.frameLength > 0, let outPtr = dstBuf.floatChannelData?[0] else {
            return samples
        }
        return Array(UnsafeBufferPointer(start: outPtr, count: Int(dstBuf.frameLength)))
    }

    /// Extracts active voiced frames (removing silence/pauses) from 16 kHz mono samples.
    static func trimSilence(samples: [Float], frameSize: Int = 320, threshold: Float = 0.008) -> [Float] {
        guard samples.count >= frameSize * 2 else { return samples }
        let frameCount = samples.count / frameSize
        var frameRMS = [Float](repeating: 0, count: frameCount)
        var maxRMS: Float = 0

        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for f in 0..<frameCount {
                var rms: Float = 0
                vDSP_rmsqv(base.advanced(by: f * frameSize), 1, &rms, vDSP_Length(frameSize))
                frameRMS[f] = rms
                if rms > maxRMS { maxRMS = rms }
            }
        }

        // Adaptive threshold keeps active speech frames and strips dead silence/pauses.
        let adaptiveThreshold = max(threshold, maxRMS * 0.14)
        var voiced: [Float] = []
        voiced.reserveCapacity(samples.count)
        for f in 0..<frameCount {
            let active = frameRMS[f] >= adaptiveThreshold
                || (f > 0 && frameRMS[f - 1] >= adaptiveThreshold)
                || (f + 1 < frameCount && frameRMS[f + 1] >= adaptiveThreshold)
            if active {
                let start = f * frameSize
                voiced.append(contentsOf: samples[start..<(start + frameSize)])
            }
        }
        return voiced.count >= frameSize * 4 ? voiced : samples
    }

    /// Smoothly tiles voiced speech (with 40 ms Hann crossfade seams) to fill the full 10-second
    /// WeSpeaker window so FBank Cepstral Mean Normalization is never diluted by zero-padding.
    static func tileToWindow(_ voiced: [Float], targetLength: Int = maxWaveformSamples) -> [Float] {
        guard !voiced.isEmpty else { return [Float](repeating: 0, count: targetLength) }
        if voiced.count >= targetLength {
            return Array(voiced.prefix(targetLength))
        }
        let fadeLen = min(640, voiced.count / 4) // 40ms @ 16 kHz
        var out = [Float](repeating: 0, count: targetLength)
        var pos = 0
        var first = true
        while pos < targetLength {
            let remaining = targetLength - pos
            let copyCount = min(voiced.count, remaining)
            if !first && fadeLen > 0 && pos >= fadeLen && copyCount > fadeLen {
                for i in 0..<fadeLen {
                    let phase = Float(i) / Float(fadeLen)
                    let alpha = 0.5 - 0.5 * cos(Float.pi * phase) // smooth Hann crossfade
                    out[pos - fadeLen + i] = out[pos - fadeLen + i] * (1.0 - alpha) + voiced[i] * alpha
                }
                let rest = min(voiced.count - fadeLen, remaining)
                for i in 0..<rest {
                    out[pos + i] = voiced[fadeLen + i]
                }
                pos += rest
            } else {
                for i in 0..<copyCount {
                    out[pos + i] = voiced[i]
                }
                pos += copyCount
                first = false
            }
        }
        return out
    }

    /// Extracts a 256-dim L2-normalized speaker embedding from 16 kHz mono Float32 samples.
    func extractEmbedding(from rawSamples16k: [Float]) throws -> [Float] {
        let voiced = Self.trimSilence(samples: rawSamples16k)
        // Require at least ~0.35s of active voice for a meaningful voiceprint.
        guard voiced.count >= 5_600 else {
            throw SpeakerVerifierError.audioTooShort
        }

        let model = try loadModelIfNeeded()
        var tiled = Self.tileToWindow(voiced, targetLength: Self.maxWaveformSamples)

        // Normalize RMS to a consistent level (~0.08) so microphone gain changes don't bias embeddings.
        var rms: Float = 0
        vDSP_rmsqv(tiled, 1, &rms, vDSP_Length(tiled.count))
        if rms > 0.0005 {
            var gain = min(8.0, 0.08 / rms)
            vDSP_vsmul(tiled, 1, &gain, &tiled, 1, vDSP_Length(tiled.count))
            var low: Float = -0.98
            var high: Float = 0.98
            vDSP_vclip(tiled, 1, &low, &high, &tiled, 1, vDSP_Length(tiled.count))
        }

        // Prepare [3, 160000] waveform input (slot 0 filled with full 10s tiled voice).
        let waveform = try MLMultiArray(shape: [3, NSNumber(value: Self.maxWaveformSamples)], dataType: .float32)
        let wavePtr = waveform.dataPointer.assumingMemoryBound(to: Float.self)
        let wStride0 = waveform.strides[0].intValue
        memset(wavePtr, 0, 3 * wStride0 * MemoryLayout<Float>.size)
        tiled.withUnsafeBufferPointer { src in
            _ = memcpy(wavePtr, src.baseAddress!, Self.maxWaveformSamples * MemoryLayout<Float>.size)
        }

        // Prepare [3, 589] attention mask (1.0 across all 589 frames in slot 0).
        let mask = try MLMultiArray(shape: [3, NSNumber(value: Self.maskFrameCount)], dataType: .float32)
        let maskPtr = mask.dataPointer.assumingMemoryBound(to: Float.self)
        let mStride0 = mask.strides[0].intValue
        memset(maskPtr, 0, 3 * mStride0 * MemoryLayout<Float>.size)
        for i in 0..<Self.maskFrameCount {
            maskPtr[i] = 1.0
        }

        let inputProvider = try MLDictionaryFeatureProvider(dictionary: [
            "waveform": MLFeatureValue(multiArray: waveform),
            "mask": MLFeatureValue(multiArray: mask)
        ])

        let output = try model.prediction(from: inputProvider)
        guard let embArray = output.featureValue(for: "embedding")?.multiArrayValue else {
            throw SpeakerVerifierError.invalidOutput
        }

        var vector = [Float](repeating: 0, count: Self.embeddingDimension)
        let embPtr = embArray.dataPointer.assumingMemoryBound(to: Float.self)
        for i in 0..<Self.embeddingDimension {
            let v = embPtr[i]
            vector[i] = v.isFinite ? v : 0
        }
        return Self.l2Normalize(vector)
    }

    static func l2Normalize(_ vector: [Float]) -> [Float] {
        guard !vector.isEmpty else { return [] }
        var sumSq: Float = 0
        vDSP_svesq(vector, 1, &sumSq, vDSP_Length(vector.count))
        let norm = sqrt(sumSq)
        guard norm > 1e-8 else { return vector }
        var divisor = norm
        var out = [Float](repeating: 0, count: vector.count)
        vDSP_vsdiv(vector, 1, &divisor, &out, 1, vDSP_Length(vector.count))
        return out
    }

    static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        let na = l2Normalize(a)
        let nb = l2Normalize(b)
        var dot: Float = 0
        vDSP_dotpr(na, 1, nb, 1, &dot, vDSP_Length(na.count))
        return dot.isFinite ? max(-1.0, min(1.0, dot)) : 0
    }

    static func averageVoiceprint(embeddings: [[Float]]) -> [Float] {
        guard let first = embeddings.first, !first.isEmpty else { return [] }
        let dim = first.count
        var acc = [Float](repeating: 0, count: dim)
        var count: Float = 0
        for emb in embeddings where emb.count == dim {
            let norm = l2Normalize(emb)
            vDSP_vadd(acc, 1, norm, 1, &acc, 1, vDSP_Length(dim))
            count += 1
        }
        guard count > 0 else { return [] }
        return l2Normalize(acc)
    }

    /// Multi-prototype similarity score combining centroid match and top-K closest prototypes.
    /// Gives high, stable scores for the owner across varied phrases while keeping impostors low.
    static func verifyScore(embedding: [Float], centroid: [Float], prototypes: [[Float]]?) -> Float {
        let centroidScore = cosineSimilarity(embedding, centroid)
        guard let prototypes, !prototypes.isEmpty else {
            return centroidScore
        }
        let sorted = prototypes.map { cosineSimilarity(embedding, $0) }.sorted(by: >)
        let k = min(3, sorted.count)
        let topKMean = sorted.prefix(k).reduce(0, +) / Float(k)
        return 0.50 * centroidScore + 0.50 * topKMean
    }

    /// Leave-one-out self-consistency score across calibration samples (returns 0...1).
    static func selfConsistency(embeddings: [[Float]]) -> Float {
        guard embeddings.count >= 2 else { return 0 }
        var scores: [Float] = []
        for i in 0..<embeddings.count {
            let others = embeddings.enumerated().filter { $0.offset != i }.map(\.element)
            let centroid = averageVoiceprint(embeddings: others)
            scores.append(verifyScore(embedding: embeddings[i], centroid: centroid, prototypes: others))
        }
        return scores.reduce(0, +) / Float(scores.count)
    }
}

enum SpeakerVerifierError: LocalizedError {
    case modelNotDownloaded
    case downloadFailed(String)
    case audioTooShort
    case invalidOutput

    var errorDescription: String? {
        switch self {
        case .modelNotDownloaded:
            return "Voice verification model is not downloaded yet."
        case .downloadFailed(let msg):
            return "Failed to download voice model: \(msg)"
        case .audioTooShort:
            return "Recording too short — please speak clearly for at least 1 second."
        case .invalidOutput:
            return "Voice model returned an unexpected output."
        }
    }
}
