import Foundation
import Testing
@testable import UtterCore

/// Names that are also ordinary words: fixed in context, left alone otherwise.
@Suite struct VocabularyContextTests {
    let vocabulary = Vocabulary(entries: [
        VocabularyEntry(term: "Keel", soundsLike: ["KEL"], soundsLikeInContext: ["kill", "keel"], context: ["coach"]),
        VocabularyEntry(term: "Utter", soundsLikeInContext: ["other", "utter"], context: ["dictation", "vocabulary"]),
        VocabularyEntry(term: "hangar", soundsLikeInContext: ["hunger", "hanger"]),
        VocabularyEntry(term: "jupyter", soundsLikeInContext: ["Jupiter"], context: ["machine", "server", "ssh"]),
        VocabularyEntry(term: "DeepSeek", soundsLike: ["deep sick", "deep seek"]),
        VocabularyEntry(term: "Psycho-Cybernetics", soundsLike: ["cyber psychology"], context: ["book"]),
    ])

    @Test func fixesNamesInContext() {
        #expect(vocabulary.apply(to: "open the Keel app") == "open the Keel app")
        #expect(vocabulary.apply(to: "open the kill app") == "open the Keel app")
        #expect(vocabulary.apply(to: "open the KEL app") == "open the Keel app")
        #expect(vocabulary.apply(to: "open the keel app") == "open the Keel app")
        #expect(vocabulary.apply(to: "the other repo is fine") == "the Utter repo is fine")
        #expect(vocabulary.apply(to: "push it to the hunger repo") == "push it to the hangar repo")
        #expect(vocabulary.apply(to: "fix the other dictation bug") == "fix the Utter dictation bug")
        #expect(vocabulary.apply(to: "ssh into Jupiter and restart it") == "ssh into jupyter and restart it")
        #expect(vocabulary.apply(to: "ask the kill coach") == "ask the Keel coach")
    }

    @Test func leavesOrdinaryWordsAlone() {
        #expect(vocabulary.apply(to: "the other one") == "the other one")
        #expect(vocabulary.apply(to: "on the other hand, I disagree") == "on the other hand, I disagree")
        #expect(vocabulary.apply(to: "that was utter nonsense") == "that was utter nonsense")
        #expect(vocabulary.apply(to: "kill the process") == "kill the process")
        #expect(vocabulary.apply(to: "the boat might keel over") == "the boat might keel over")
        #expect(vocabulary.apply(to: "I'm feeling hunger") == "I'm feeling hunger")
        #expect(vocabulary.apply(to: "Jupiter is a planet") == "Jupiter is a planet")
        #expect(vocabulary.apply(to: "I use other apps too") == "I use other apps too")
        #expect(vocabulary.apply(to: "kill it next week") == "kill it next week")
    }

    @Test func alwaysFixesNonWordMishearings() {
        #expect(vocabulary.apply(to: "KEL is ready") == "Keel is ready")
        #expect(vocabulary.apply(to: "switch to deep sick") == "switch to DeepSeek")
        #expect(vocabulary.apply(to: "read Cyber Psychology again") == "read Psycho-Cybernetics again")
    }

    @Test func treatsHyphensLikeSpaces() {
        #expect(vocabulary.apply(to: "tune it for deep-sick") == "tune it for DeepSeek")
        #expect(vocabulary.apply(to: "cyber-psychology") == "Psycho-Cybernetics")
        #expect(vocabulary.apply(to: "psycho cybernetics") == "Psycho-Cybernetics")
    }

    @Test func termIsAlwaysCapitalizedWhenNotAnOrdinaryWord() {
        #expect(vocabulary.apply(to: "deepseek works") == "DeepSeek works")
    }

    @Test func listsMishearingsForTheModel() {
        let keel = vocabulary.mishearings.first { $0.term == "Keel" }
        #expect(keel?.heardAs == ["KEL"])
        #expect(keel?.heardAsInContext == ["kill"])
        let prompt = CleanupPrompt.instructions(languageName: "English", vocabulary: vocabulary)
        #expect(prompt.contains("- Utter, heard as \"other\" (only when it clearly means the name)"))
        #expect(prompt.contains("- DeepSeek, heard as \"deep sick\", \"deep seek\""))
        #expect(prompt.contains("keep the ordinary word"))
    }

    @Test func termWordsSplitHyphens() {
        #expect(vocabulary.termWords.isSuperset(of: ["psycho", "cybernetics", "keel", "deepseek"]))
    }

    @Test func recognizerHintsAreCapped() {
        let many = Vocabulary(entries: (0..<150).map { VocabularyEntry(term: "term\($0)") })
        #expect(many.recognizerHints.count == Vocabulary.maxRecognizerHints)
    }

    @Test func decodesOlderVocabularyFiles() throws {
        let json = """
            {"entries":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","term":"Leitro","soundsLike":["light row"]}]}
            """
        let decoded = try JSONDecoder().decode(Vocabulary.self, from: Data(json.utf8))
        #expect(decoded.entries.first?.term == "Leitro")
        #expect(decoded.entries.first?.soundsLikeInContext == [])
        #expect(decoded.entries.first?.context == [])
        #expect(decoded.apply(to: "light row") == "Leitro")
    }

    @Test func roundTripsNewFields() throws {
        let data = try JSONEncoder().encode(vocabulary)
        #expect(try JSONDecoder().decode(Vocabulary.self, from: data) == vocabulary)
    }
}

@Suite struct CleanupGuardVocabularyTests {
    @Test func acceptsVocabularySubstitutions() {
        let words = Vocabulary(entries: [VocabularyEntry(term: "Psycho-Cybernetics")]).termWords
        let original = "I read cyber psychology"
        let cleaned = "I read Psycho-Cybernetics."
        #expect(CleanupGuard.accept(original: original, cleaned: cleaned) == nil)
        #expect(CleanupGuard.accept(original: original, cleaned: cleaned, allowedWords: words) == cleaned)
    }
}

@Suite struct RecognizerChoiceTests {
    let speech: Set<String> = ["en-US", "de-DE"]
    let dictation: Set<String> = ["en-US", "de-DE", "pl-PL"]

    @Test func prefersTheRecognizerThatUsesVocabulary() {
        #expect(RecognizerChoice.choose(localeID: "en-US", speechLocales: speech, dictationLocales: dictation, hasVocabulary: true) == .dictation)
        #expect(RecognizerChoice.choose(localeID: "en-US", speechLocales: speech, dictationLocales: dictation, hasVocabulary: false) == .speech)
        #expect(RecognizerChoice.choose(localeID: "pl-PL", speechLocales: speech, dictationLocales: dictation, hasVocabulary: false) == .dictation)
        #expect(RecognizerChoice.choose(localeID: "en-US", speechLocales: speech, dictationLocales: [], hasVocabulary: true) == .speech)
    }
}
