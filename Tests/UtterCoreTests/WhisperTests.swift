import Foundation
import Testing
@testable import UtterCore

@Suite struct WhisperPromptTests {
    @Test func listsTermsAsAGlossary() {
        let vocabulary = Vocabulary(entries: [
            VocabularyEntry(term: "Keel"), VocabularyEntry(term: "Utter"), VocabularyEntry(term: "NEAR AI"),
        ])
        #expect(WhisperPrompt.text(for: vocabulary) == "Glossary: Keel, Utter, NEAR AI.")
    }

    @Test func emptyVocabularyHasNoPrompt() {
        #expect(WhisperPrompt.text(for: Vocabulary()) == nil)
    }

    @Test func staysWithinWhispersPromptLimit() {
        let many = Vocabulary(entries: (0..<200).map { VocabularyEntry(term: "Term\($0)") })
        let prompt = WhisperPrompt.text(for: many) ?? ""
        #expect(prompt.count <= WhisperPrompt.maxCharacters)
        #expect(prompt.hasPrefix("Glossary: Term0, Term1,"))
        #expect(prompt.hasSuffix("."))
    }
}

@Suite struct SpeechSegmenterTests {
    static let rate = SpeechSegmenter.sampleRate

    static func tone(_ seconds: Double, amplitude: Float = 0.2) -> [Float] {
        (0..<Int(seconds * Double(rate))).map { amplitude * sin(Float($0) * 2 * .pi * 220 / Float(rate)) }
    }

    static func silence(_ seconds: Double, level: Float = 0.0005) -> [Float] {
        (0..<Int(seconds * Double(rate))).map { $0 % 2 == 0 ? level : -level }
    }

    @Test func silenceProducesNothing() {
        var segmenter = SpeechSegmenter()
        #expect(segmenter.append(Self.silence(5)).isEmpty)
        #expect(segmenter.flush() == nil)
    }

    @Test func aClickIsNotSpeech() {
        var segmenter = SpeechSegmenter()
        _ = segmenter.append(Self.silence(1) + Self.tone(0.06) + Self.silence(1))
        #expect(segmenter.flush() == nil)
    }

    @Test func cutsAtPausesAndTrimsSilence() {
        var segmenter = SpeechSegmenter()
        let audio = Self.silence(2) + Self.tone(2.5) + Self.silence(1) + Self.tone(2.5) + Self.silence(0.3)
        var segments: [[Float]] = []
        // Arrives in small buffers, like the microphone tap.
        var start = 0
        while start < audio.count {
            let end = min(start + 1024, audio.count)
            segments += segmenter.append(Array(audio[start..<end]))
            start = end
        }
        if let last = segmenter.flush() { segments.append(last) }
        #expect(segments.count == 2)
        for segment in segments {
            let seconds = Double(segment.count) / Double(Self.rate)
            #expect(seconds > 2.5 && seconds < 3.0)  // speech plus at most 0.2 s padding each side
        }
    }

    @Test func speechFromTheFirstFrameIsKept() {
        var segmenter = SpeechSegmenter()
        _ = segmenter.append(Self.tone(1.5))
        let segment = segmenter.flush()
        #expect(segment?.count == Self.tone(1.5).count)
    }

    @Test func shortPausesInsideAPhraseDontCut() {
        var segmenter = SpeechSegmenter()
        let segments = segmenter.append(Self.tone(1) + Self.silence(0.3) + Self.tone(1) + Self.silence(0.3))
        #expect(segments.isEmpty)
        #expect(segmenter.flush() != nil)
    }

    @Test func longSpeechIsCutAtTheWindow() {
        var segmenter = SpeechSegmenter()
        let segments = segmenter.append(Self.tone(30))
        #expect(segments.count == 1)
        #expect(segments.first.map { $0.count / Self.rate } == 25)
    }

    @Test func measuresVoicedSeconds() {
        let seconds = SpeechSegmenter.voicedSeconds(in: Self.silence(1) + Self.tone(2) + Self.silence(1))
        #expect(abs(seconds - 2) < 0.05)
        #expect(SpeechSegmenter.voicedSeconds(in: Self.silence(3)) == 0)
    }
}

@Suite struct HallucinationFilterTests {
    let prompt = "Glossary: Keel, Utter, hangar, jupyter, DeepSeek, NEAR AI."

    @Test func dropsSubtitleLinesAlways() {
        #expect(HallucinationFilter.filter(" Thanks for watching!", voicedSeconds: 5, prompt: nil) == nil)
        #expect(HallucinationFilter.filter("Subtitles by the Amara.org community", voicedSeconds: 5, prompt: nil) == nil)
    }

    @Test func dropsStockPhrasesOnlyOnNoise() {
        #expect(HallucinationFilter.filter("Thank you.", voicedSeconds: 0.3, prompt: nil) == nil)
        #expect(HallucinationFilter.filter("Thank you.", voicedSeconds: 1.4, prompt: nil) == "Thank you.")
        #expect(HallucinationFilter.filter("you", voicedSeconds: 0.2, prompt: nil) == nil)
        // Whisper itself says there was no speech.
        #expect(HallucinationFilter.filter("Thank you.", voicedSeconds: 1.4, noSpeechProbability: 0.8, prompt: nil) == nil)
    }

    @Test func keepsShortRealReplies() {
        #expect(HallucinationFilter.filter("Thank you.", voicedSeconds: 0.6, prompt: nil) == "Thank you.")
        #expect(HallucinationFilter.filter("OK", voicedSeconds: 0.5, noSpeechProbability: 0.1, prompt: nil) == "OK")
        #expect(HallucinationFilter.filter("Bye!", voicedSeconds: 0.45, prompt: nil) == "Bye!")
    }

    @Test func keepsRealSentences() {
        let text = "Thank you for the review, I'll fix the Keel app."
        #expect(HallucinationFilter.filter(text, voicedSeconds: 0.5, prompt: prompt) == text)
        #expect(HallucinationFilter.filter("Keel.", voicedSeconds: 0.6, prompt: prompt) == "Keel.")
    }

    @Test func dropsPromptEcho() {
        #expect(HallucinationFilter.filter("Keel, Utter, hangar.", voicedSeconds: 0.4, prompt: prompt) == nil)
        #expect(HallucinationFilter.filter("Glossary: Keel, Utter, hangar", voicedSeconds: 0.4, prompt: prompt) == nil)
        #expect(HallucinationFilter.filter("open Keel and Utter", voicedSeconds: 2, prompt: prompt) == "open Keel and Utter")
    }

    @Test func dropsEmpty() {
        #expect(HallucinationFilter.filter("  ...  ", voicedSeconds: 3, prompt: nil) == nil)
    }
}

@Suite struct SpeechEngineChoiceTests {
    @Test func usesWhisperOnlyWhenReady() {
        #expect(SpeechEngineChoice.whisper.resolved(whisperReady: true) == .whisper)
        #expect(SpeechEngineChoice.whisper.resolved(whisperReady: false) == .apple)
        #expect(SpeechEngineChoice.apple.resolved(whisperReady: true) == .apple)
    }

    /// Context-aware aliases still apply to Whisper's text.
    @Test func aliasRulesApplyToWhisperOutput() {
        let vocabulary = Vocabulary(entries: [VocabularyEntry(term: "Utter", soundsLikeInContext: ["other", "utter"])])
        #expect(vocabulary.apply(to: "Pick the other one.") == "Pick the other one.")
        #expect(vocabulary.apply(to: "Open the other app.") == "Open the Utter app.")
    }
}
