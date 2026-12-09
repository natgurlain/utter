import Foundation

/// Which of Apple's on-device recognizers to use for a language.
public enum RecognizerChoice: Equatable, Sendable {
    /// `SpeechTranscriber`: the newer long-form model. Apple doesn't document vocabulary hints for it.
    case speech
    /// `DictationTranscriber`: more languages, and Apple documents vocabulary hints for it
    /// (`AnalysisContext.contextualStrings`).
    case dictation

    /// With a personal vocabulary, prefer the recognizer documented to use it;
    /// otherwise prefer the newer model. Falls back to whichever supports the language.
    public static func choose(
        localeID: String, speechLocales: Set<String>, dictationLocales: Set<String>, hasVocabulary: Bool
    ) -> RecognizerChoice {
        let speech = speechLocales.contains(localeID)
        let dictation = dictationLocales.contains(localeID)
        if hasVocabulary, dictation { return .dictation }
        return speech ? .speech : .dictation
    }
}
