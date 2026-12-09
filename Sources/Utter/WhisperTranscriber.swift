@preconcurrency import AVFoundation
import Foundation
import UtterCore
import WhisperKit

// The only file that imports WhisperKit: it vendors its own Hub/Tokenizer types,
// which would clash with swift-transformers and MLX elsewhere.

/// Whisper models installed by scripts/download-whisper.sh in
/// ~/Library/Application Support/Utter/Whisper/<name>/.
enum WhisperModels {
    static var directory: URL {
        AppPaths.supportDirectory.appending(path: "Whisper")
    }

    /// Everything WhisperKit needs to load without the network.
    static let requiredItems = [
        "MelSpectrogram.mlmodelc", "AudioEncoder.mlmodelc", "TextDecoder.mlmodelc", "config.json",
        "tokenizer.json", "tokenizer_config.json",
    ]

    /// Complete model folders, best first (large-v3-turbo before anything else).
    static func installed() -> [URL] {
        let fileManager = FileManager.default
        let folders =
            (try? fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return folders.filter { folder in
            requiredItems.allSatisfy { fileManager.fileExists(atPath: folder.appending(path: $0).path) }
        }
        .sorted { a, b in
            let aTurbo = a.lastPathComponent.contains("turbo")
            let bTurbo = b.lastPathComponent.contains("turbo")
            return aTurbo != bTurbo ? aTurbo : a.lastPathComponent < b.lastPathComponent
        }
    }

    /// WhisperKit falls back to downloading a tokenizer from Hugging Face if the
    /// local one fails to load. Point its endpoint at a closed local port so that
    /// fallback fails on this Mac instead of reaching the network.
    static func blockNetworkFallback() {
        setenv("HF_ENDPOINT", "http://127.0.0.1:9", 1)
    }
}

/// What Whisper heard in one phrase.
struct WhisperOutput: Sendable {
    var text: String
    /// Highest "no speech" probability among the result's segments.
    var noSpeechProbability: Double
}

/// Owns the WhisperKit pipeline. One transcription at a time.
actor WhisperRunner {
    let modelURL: URL
    private let kit: WhisperKit

    /// Loads (and on first use, compiles for this Mac's Neural Engine) the model.
    /// Can take a minute the very first time.
    init(modelURL: URL) async throws {
        WhisperModels.blockNetworkFallback()
        let config = WhisperKitConfig(
            modelFolder: modelURL.path,
            tokenizerFolder: modelURL,
            verbose: false,
            logLevel: .none,
            prewarm: false,
            load: true,
            download: false)
        kit = try await WhisperKit(config)
        self.modelURL = modelURL
    }

    /// Transcribes 16 kHz mono audio (at most ~30 s).
    ///
    /// - Parameters:
    ///   - language: Whisper language code ("en", "pl"); nil to detect.
    ///   - prompt: text Whisper treats as what was said before: your vocabulary.
    func transcribe(_ samples: [Float], language: String?, prompt: String?) async throws -> WhisperOutput {
        var options = DecodingOptions()
        options.task = .transcribe
        options.language = language
        options.usePrefillPrompt = true
        // Auto-detection mistakes accented English for other languages; use the chosen one.
        options.detectLanguage = language == nil
        options.temperature = 0
        options.skipSpecialTokens = true
        options.withoutTimestamps = true
        options.chunkingStrategy = ChunkingStrategy.none
        if let prompt, let tokenizer = kit.tokenizer {
            let begin = tokenizer.specialTokens.specialTokenBegin
            options.promptTokens = tokenizer.encode(text: " " + prompt).filter { $0 < begin }
        }
        let results = try await kit.transcribe(audioArray: samples, decodeOptions: options)
        let text = results.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let noSpeech = results.flatMap { $0.segments }.map { Double($0.noSpeechProb) }.max() ?? 0
        return WhisperOutput(text: text, noSpeechProbability: noSpeech)
    }
}

/// Push-to-talk with Whisper: records 16 kHz audio into memory, cuts it at
/// pauses and transcribes each phrase while you keep talking, so text arrives
/// a phrase at a time. Silence never reaches the model, and text Whisper
/// invents on near-silence is dropped. Audio is never written to disk.
///
/// Same surface as `Transcriber`, which hands dictation to it when Whisper is the engine.
@MainActor
final class WhisperTranscriber {
    var onPartial: ((TranscriptAccumulator) -> Void)?
    var onFinal: ((String) -> Void)?
    var onLevel: ((Float) -> Void)?
    /// Whisper language code, e.g. "en"; nil to detect.
    var language: String?
    /// The vocabulary as a prompt (`WhisperPrompt`).
    var prompt: String?

    let runner: WhisperRunner
    private let audioEngine = AVAudioEngine()
    private var input: AsyncStream<[Float]>.Continuation?
    private var consumer: Task<Void, Never>?
    /// The last queued phrase; each waits for the one before, so text stays in order.
    private var queue: Task<Void, Never>?
    private var transcript = TranscriptAccumulator()
    /// Bumped on every start and cancel, so late results from an old session are ignored.
    private var session = 0

    init(runner: WhisperRunner) {
        self.runner = runner
    }

    func start() throws {
        let inputNode = audioEngine.inputNode
        let hardwareFormat = inputNode.outputFormat(forBus: 0)
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
            throw TranscriberError.noInputDevice
        }
        let format = Self.whisperFormat()
        guard let converter = AVAudioConverter(from: hardwareFormat, to: format) else {
            throw TranscriberError.noAudioFormat
        }

        session += 1
        transcript = TranscriptAccumulator()
        queue = nil
        let (stream, continuation) = AsyncStream.makeStream(of: [Float].self)
        input = continuation
        consumer = Task { [weak self] in
            var segmenter = SpeechSegmenter()
            for await samples in stream {
                for segment in segmenter.append(samples) { self?.enqueue(segment) }
            }
            if let rest = segmenter.flush() { self?.enqueue(rest) }
        }

        inputNode.installTap(
            onBus: 0, bufferSize: 1024, format: hardwareFormat,
            block: Self.makeTap(converter: converter, format: format, input: continuation, level: onLevel))
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            continuation.finish()
            consumer?.cancel()
            reset()
            throw error
        }
    }

    /// Stops recording, transcribes what's left and returns the whole transcript.
    func stop() async throws -> String {
        stopAudio()
        input?.finish()
        await consumer?.value
        await queue?.value
        let result = transcript.result
        reset()
        return result
    }

    func cancel() async {
        session += 1
        stopAudio()
        input?.finish()
        consumer?.cancel()
        reset()
    }

    /// Debug path for `Utter --transcribe`: the same segmenting, model and filter as the microphone.
    func transcribe(file url: URL) async throws -> String {
        let samples = try Self.loadSamples(url)
        var segmenter = SpeechSegmenter()
        var segments = segmenter.append(samples)
        if let rest = segmenter.flush() { segments.append(rest) }
        var transcript = TranscriptAccumulator()
        for segment in segments {
            let output = try await runner.transcribe(segment, language: language, prompt: prompt)
            let voiced = SpeechSegmenter.voicedSeconds(in: segment)
            if let text = HallucinationFilter.filter(
                output.text, voicedSeconds: voiced, noSpeechProbability: output.noSpeechProbability, prompt: prompt)
            {
                transcript.apply(text, isFinal: true)
            }
        }
        return transcript.result
    }

    // MARK: - Private

    private func enqueue(_ segment: [Float]) {
        let previous = queue
        let (runner, language, prompt, session) = (runner, language, prompt, session)
        queue = Task { [weak self] in
            await previous?.value
            guard let self, self.session == session else { return }
            let voiced = SpeechSegmenter.voicedSeconds(in: segment)
            do {
                let output = try await runner.transcribe(segment, language: language, prompt: prompt)
                guard self.session == session,
                    let text = HallucinationFilter.filter(
                        output.text, voicedSeconds: voiced, noSpeechProbability: output.noSpeechProbability,
                        prompt: prompt)
                else { return }
                self.transcript.apply(text, isFinal: true)
                self.onFinal?(text)
                self.onPartial?(self.transcript)
            } catch {
                NSLog("Utter: Whisper couldn't transcribe a phrase: \(error.localizedDescription)")
            }
        }
    }

    private func stopAudio() {
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
    }

    private func reset() {
        input = nil
        consumer = nil
        queue = nil
    }

    /// 16 kHz mono Float32: what Whisper expects.
    nonisolated static func whisperFormat() -> AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    }

    nonisolated static func loadSamples(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = whisperFormat()
        guard let converter = AVAudioConverter(from: file.processingFormat, to: format) else {
            throw TranscriberError.noAudioFormat
        }
        var samples: [Float] = []
        while file.framePosition < file.length,
            let chunk = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096)
        {
            try file.read(into: chunk)
            if let converted = convert(chunk, with: converter, to: format) { samples += floats(converted) }
        }
        return samples
    }

    /// Built outside the main actor: the tap runs on the real-time audio thread.
    nonisolated private static func makeTap(
        converter: AVAudioConverter,
        format: AVAudioFormat,
        input: AsyncStream<[Float]>.Continuation,
        level: ((Float) -> Void)?
    ) -> AVAudioNodeTapBlock {
        return { buffer, _ in
            guard let converted = convert(buffer, with: converter, to: format) else { return }
            let samples = floats(converted)
            input.yield(samples)
            if let level {
                let value = normalizedLevel(samples)
                DispatchQueue.main.async { level(value) }
            }
        }
    }

    nonisolated private static func convert(
        _ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, to format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        return status == .error || output.frameLength == 0 ? nil : output
    }

    nonisolated private static func floats(_ buffer: AVAudioPCMBuffer) -> [Float] {
        guard let data = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
    }

    /// RMS level mapped from -50…0 dB to 0…1 for the indicator.
    nonisolated private static func normalizedLevel(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(Float(0)) { $0 + $1 * $1 }
        let rms = (sum / Float(samples.count)).squareRoot()
        let decibels = 20 * log10(max(rms, 1e-7))
        return min(max((decibels + 50) / 50, 0), 1)
    }
}
