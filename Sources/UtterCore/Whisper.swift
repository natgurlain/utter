import Foundation

/// The vocabulary as Whisper's initial prompt. Whisper continues from the
/// prompt as if it were earlier speech, so names spelled there come out spelled
/// that way. This is the strongest vocabulary signal Utter has.
public enum WhisperPrompt {
    /// Whisper keeps at most 223 prompt tokens. A token is 2–4 characters of
    /// names, so 400 characters stays well inside that without a tokenizer.
    public static let maxCharacters = 400

    /// "Glossary: Keel, Utter, hangar, DeepSeek." with as many terms as fit,
    /// in the order they were added. nil when there are no terms.
    public static func text(for vocabulary: Vocabulary) -> String? {
        var included: [String] = []
        var length = "Glossary: .".count
        for term in vocabulary.terms {
            let added = term.count + (included.isEmpty ? 0 : 2)
            guard length + added <= maxCharacters else { break }
            included.append(term)
            length += added
        }
        guard !included.isEmpty else { return nil }
        return "Glossary: \(included.joined(separator: ", "))."
    }
}

/// Finds speech in 16 kHz mono audio by short-time energy, so Whisper is never
/// given silence (where it invents text) and live text can arrive a phrase at a time.
///
/// The threshold adapts to the room: a frame is voiced when it's clearly louder
/// than the quietest frames heard so far, and never below an absolute floor.
public struct SpeechSegmenter: Sendable {
    public static let sampleRate = 16_000
    /// 20 ms frames.
    public static let frameLength = 320

    /// RMS below this is silence however quiet the room (about -46 dBFS).
    public var absoluteFloor: Float = 0.005
    /// A frame is voiced when it's this many times louder than the noise floor.
    public var noiseRatio: Float = 3
    /// A pause this long ends a segment…
    public var pauseFrames = 35  // 0.7 s
    /// …once the segment has at least this much audio, so Whisper gets whole phrases.
    public var minSegmentFrames = 100  // 2 s
    /// Segments are cut here even without a pause (Whisper's window is 30 s).
    public var maxSegmentFrames = 1_250  // 25 s
    /// Less speech than this in a segment is treated as noise.
    public var minVoicedFrames = 10  // 0.2 s
    /// Silence kept around speech so word edges aren't clipped.
    public var paddingFrames = 10  // 0.2 s

    /// Audio not yet framed (fewer than `frameLength` samples).
    private var leftover: [Float] = []
    private var frames: [[Float]] = []
    private var voiced: [Bool] = []
    private var trailingSilence = 0
    /// Background level (RMS), for the adaptive threshold.
    private var noiseFloor: Float?

    public init() {}

    /// Adds audio and returns any segments that are now complete (speech only).
    public mutating func append(_ samples: [Float]) -> [[Float]] {
        leftover += samples
        var done: [[Float]] = []
        var start = 0
        while leftover.count - start >= Self.frameLength {
            let frame = Array(leftover[start..<start + Self.frameLength])
            start += Self.frameLength
            if let segment = add(frame) { done.append(segment) }
        }
        leftover.removeFirst(start)
        return done
    }

    /// Ends the recording: the last segment if it contains speech.
    public mutating func flush() -> [Float]? {
        if !leftover.isEmpty {
            frames.append(leftover)
            voiced.append(isVoiced(Self.rms(leftover)))
            leftover = []
        }
        return cut()
    }

    /// Seconds of speech in `samples`, by the same measure the segmenter uses.
    public static func voicedSeconds(in samples: [Float]) -> Double {
        var segmenter = SpeechSegmenter()
        var count = 0
        var start = 0
        while start + frameLength <= samples.count {
            let level = rms(samples[start..<start + frameLength])
            segmenter.updateNoiseFloor(level)
            if segmenter.isVoiced(level) { count += 1 }
            start += frameLength
        }
        return Double(count * frameLength) / Double(sampleRate)
    }

    private mutating func add(_ frame: [Float]) -> [Float]? {
        let level = Self.rms(frame)
        updateNoiseFloor(level)
        let isSpeech = isVoiced(level)
        frames.append(frame)
        voiced.append(isSpeech)
        trailingSilence = isSpeech ? 0 : trailingSilence + 1

        if frames.count >= maxSegmentFrames { return cut() }
        if trailingSilence >= pauseFrames, frames.count >= minSegmentFrames { return cut() }
        // Long silence before any speech: drop it, keeping a little padding.
        if !voiced.contains(true), frames.count > paddingFrames {
            frames.removeFirst(frames.count - paddingFrames)
            voiced.removeFirst(voiced.count - paddingFrames)
        }
        return nil
    }

    /// Returns the buffered audio trimmed to its speech (plus padding), or nil if it's
    /// mostly silence, and starts a new segment.
    private mutating func cut() -> [Float]? {
        defer {
            frames = []
            voiced = []
            trailingSilence = 0
        }
        guard voiced.filter({ $0 }).count >= minVoicedFrames,
            let first = voiced.firstIndex(of: true), let last = voiced.lastIndex(of: true)
        else { return nil }
        let from = max(0, first - paddingFrames)
        let to = min(frames.count - 1, last + paddingFrames)
        return Array(frames[from...to].joined())
    }

    private mutating func updateNoiseFloor(_ level: Float) {
        // Falls quickly to quiet frames, rises slowly so speech doesn't raise it.
        // Starts as a quiet room, so speech from the first frame counts as speech.
        // Falls at once to quieter frames. Rises slowly with background noise and
        // far more slowly while someone is talking, so long speech isn't taken for noise.
        let floor = noiseFloor ?? absoluteFloor / noiseRatio
        let rise: Float = isVoiced(level) ? 0.0001 : 0.01
        noiseFloor = level < floor ? level : floor + (level - floor) * rise
    }

    private func isVoiced(_ level: Float) -> Bool {
        level >= max(absoluteFloor, (noiseFloor ?? 0) * noiseRatio)
    }

    static func rms<C: Collection>(_ samples: C) -> Float where C.Element == Float {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(Float(0)) { $0 + $1 * $1 }
        return (sum / Float(samples.count)).squareRoot()
    }
}

/// Removes text Whisper is known to invent when there's little or no speech.
public enum HallucinationFilter {
    /// Never said in dictation: subtitle and video-outro lines from Whisper's training data.
    static let alwaysInvented: [String] = [
        "thanks for watching", "thank you for watching", "thanks for watching and see you next time",
        "thank you for watching and see you next time", "please subscribe", "please subscribe to my channel",
        "like and subscribe", "don t forget to like and subscribe", "subtitles by the amara org community",
        "subtitles by amara org", "transcription by castingwords", "transcribed by esa", "see you in the next video",
        "sottotitoli creati dalla comunità amara org", "napisy stworzone przez społeczność amara org",
        "untertitel der amara org community", "untertitel im auftrag des zdf",
        "sous titres réalisés par la communauté d amara org",
    ]

    /// Real words, but what Whisper writes for a breath or a click: dropped
    /// only when there was barely any speech.
    static let inventedOnNoise: [String] = [
        "thank you", "thank you very much", "thanks", "you", "bye", "bye bye", "okay", "ok", "oh", "so", "uh",
        "um", "hmm", "mm", "the end", "dziękuję", "dziękuję bardzo", "danke", "merci",
    ]

    /// Seconds of speech below which a short stock phrase is treated as invented.
    /// Just above the segmenter's 0.2 s gate: a clearly spoken "Thanks." is longer.
    public static let noiseSeconds = 0.4
    /// Whisper's own "no speech" probability above which a stock phrase is dropped.
    public static let noSpeechThreshold = 0.5

    /// The text to keep, or nil when it's all invented.
    ///
    /// - Parameters:
    ///   - voicedSeconds: how much speech the audio contained.
    ///   - noSpeechProbability: Whisper's estimate that the audio had no speech.
    ///   - prompt: the prompt Whisper was given; output that only repeats it is dropped.
    public static func filter(
        _ text: String, voicedSeconds: Double, noSpeechProbability: Double = 0, prompt: String?
    ) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = normalizedWords(trimmed)
        guard !words.isEmpty else { return nil }
        let phrase = words.joined(separator: " ")

        if alwaysInvented.contains(phrase) { return nil }
        if inventedOnNoise.contains(phrase),
            voicedSeconds < noiseSeconds || noSpeechProbability >= noSpeechThreshold
        {
            return nil
        }
        if let prompt, echoes(words, prompt: prompt) { return nil }
        return trimmed
    }

    /// True when the output is a run of three or more words copied from the prompt
    /// (Whisper reading the glossary back).
    static func echoes(_ words: [String], prompt: String) -> Bool {
        let promptWords = normalizedWords(prompt)
        guard words.count >= 3, words.count <= promptWords.count else { return false }
        for start in 0...(promptWords.count - words.count) where Array(promptWords[start..<start + words.count]) == words {
            return true
        }
        return words.first == "glossary"
    }

    static func normalizedWords(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.letters.union(.decimalDigits).inverted)
            .filter { !$0.isEmpty }
    }
}

/// Speech engine the user picked.
public enum SpeechEngineChoice: String, CaseIterable, Sendable {
    case whisper
    case apple

    /// What actually runs: Whisper only once its model is installed and loaded.
    public func resolved(whisperReady: Bool) -> SpeechEngineChoice {
        self == .whisper && whisperReady ? .whisper : .apple
    }
}
