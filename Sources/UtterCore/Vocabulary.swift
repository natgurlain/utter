import Foundation

/// A word or name you use that speech recognition tends to get wrong.
public struct VocabularyEntry: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    /// How it should be written, e.g. "Leitro".
    public var term: String
    /// What the recognizer produces instead, e.g. ["light row", "lei tro"].
    /// These aren't real words, so they are always replaced.
    public var soundsLike: [String]
    /// Mishearings that are also ordinary words, e.g. "other" for "Utter" or
    /// "kill" for "Keel". They are only replaced when the words around them show
    /// the name is meant ("open the kill app"), never in normal sentences
    /// ("the other one"). The cleanup model is also asked to decide them from context.
    ///
    /// List the term itself in lowercase ("utter") when it is also an ordinary
    /// word, so it is only re-capitalised in context ("utter nonsense" stays).
    public var soundsLikeInContext: [String]
    /// Extra words that, near an ambiguous mishearing, show this term is meant,
    /// e.g. ["dictation", "vocabulary"] for "Utter".
    public var context: [String]

    public init(
        id: UUID = UUID(), term: String, soundsLike: [String] = [], soundsLikeInContext: [String] = [],
        context: [String] = []
    ) {
        self.id = id
        self.term = term
        self.soundsLike = soundsLike
        self.soundsLikeInContext = soundsLikeInContext
        self.context = context
    }

    private enum CodingKeys: String, CodingKey {
        case id, term, soundsLike, soundsLikeInContext, context
    }

    /// Older vocabulary files only have `id`, `term` and `soundsLike`; the rest is optional.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        term = try container.decode(String.self, forKey: .term)
        soundsLike = try container.decodeIfPresent([String].self, forKey: .soundsLike) ?? []
        soundsLikeInContext = try container.decodeIfPresent([String].self, forKey: .soundsLikeInContext) ?? []
        context = try container.decodeIfPresent([String].self, forKey: .context) ?? []
    }
}

/// Personal vocabulary: biases recognition toward your terms, fixes known
/// mishearings, and tells the cleanup model how to spell them.
public struct Vocabulary: Codable, Equatable, Sendable {
    public var entries: [VocabularyEntry]

    public init(entries: [VocabularyEntry] = []) {
        self.entries = entries
    }

    /// Words that, right after an ambiguous mishearing, show a name is meant:
    /// "the kill app", "the hunger repo". Singular only: a name is rarely
    /// followed by a plural, while "other apps" is everyday English.
    public static let defaultContext: Set<String> = [
        "app", "repo", "repository", "codebase", "project",
    ]

    /// How many words on each side are searched for an entry's own context words.
    static let contextWindow = 4

    /// Apple's analyzer accepts at most 100 contextual strings.
    public static let maxRecognizerHints = 100

    /// Unique, non-empty terms in the order they were added.
    public var terms: [String] {
        var seen = Set<String>()
        return entries.compactMap { entry in
            let term = Self.trimmed(entry.term)
            guard !term.isEmpty, seen.insert(term.lowercased()).inserted else { return nil }
            return term
        }
    }

    /// Phrases passed to the speech recognizer to bias it toward your terms.
    public var recognizerHints: [String] {
        Array(terms.prefix(Self.maxRecognizerHints))
    }

    /// Lowercased words of every term ("Psycho-Cybernetics" → "psycho", "cybernetics").
    /// The cleanup guard accepts these even though they weren't heard.
    public var termWords: Set<String> {
        Set(terms.flatMap(Self.words))
    }

    /// A term and how the recognizer tends to mishear it, for the cleanup instructions.
    public struct Mishearing: Equatable, Sendable {
        public var term: String
        /// Always wrong: "deep sick".
        public var heardAs: [String]
        /// Ordinary words that are only wrong in the right context: "other".
        public var heardAsInContext: [String]
    }

    public var mishearings: [Mishearing] {
        entries.compactMap { entry in
            let term = Self.trimmed(entry.term)
            let always = entry.soundsLike.map(Self.trimmed).filter { !$0.isEmpty }
            let ambiguous = entry.soundsLikeInContext.map(Self.trimmed)
                .filter { !$0.isEmpty && $0.lowercased() != term.lowercased() }
            guard !term.isEmpty, !always.isEmpty || !ambiguous.isEmpty else { return nil }
            return Mishearing(term: term, heardAs: always, heardAsInContext: ambiguous)
        }
    }

    /// Rewrites known mishearings to the preferred spelling and fixes the
    /// capitalization of terms that aren't all lowercase ("leitro" → "Leitro").
    ///
    /// Matches whole words, ignores case and treats spaces and hyphens alike
    /// ("deep-sick" matches "deep sick"). Longer phrases are replaced first.
    /// Mishearings that are ordinary words (`soundsLikeInContext`) are only
    /// replaced when a context word is next to them.
    public func apply(to text: String) -> String {
        var rules: [Rule] = []
        for entry in entries {
            let term = Self.trimmed(entry.term)
            guard !term.isEmpty else { continue }
            let ambiguous = Set(entry.soundsLikeInContext.map { Self.trimmed($0).lowercased() }.filter { !$0.isEmpty })
            let cues = Set(entry.context.flatMap(Self.words))
            for spoken in entry.soundsLike.map(Self.trimmed) where !spoken.isEmpty {
                rules.append(Rule(pattern: spoken, term: term, cues: nil))
            }
            for spoken in ambiguous.sorted() {
                rules.append(Rule(pattern: spoken, term: term, cues: cues))
            }
            if term != term.lowercased(), !ambiguous.contains(term.lowercased()) {
                rules.append(Rule(pattern: term, term: term, cues: nil))
            }
        }
        // Longer phrases first; at equal length, unconditional rules first.
        rules.sort { a, b in
            if a.pattern.count != b.pattern.count { return a.pattern.count > b.pattern.count }
            return a.cues == nil && b.cues != nil
        }

        var result = text
        for rule in rules {
            guard let regex = Self.wholeWordRegex(rule.pattern) else { continue }
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
            for match in matches.reversed() {
                guard let range = Range(match.range, in: result) else { continue }
                if let cues = rule.cues, !Self.hasContext(around: range, in: result, cues: cues) { continue }
                result.replaceSubrange(range, with: rule.term)
            }
        }
        return result
    }

    private struct Rule {
        let pattern: String
        let term: String
        /// nil: always replace. Otherwise only with a default or entry context word nearby.
        let cues: Set<String>?
    }

    /// True when the word right after is a default context word ("app"), or one
    /// of the entry's own context words is within a few words on either side.
    private static func hasContext(around range: Range<String.Index>, in text: String, cues: Set<String>) -> Bool {
        let before = words(String(text[..<range.lowerBound])).suffix(contextWindow)
        let after = words(String(text[range.upperBound...])).prefix(contextWindow)
        if let next = after.first, defaultContext.contains(next) { return true }
        return before.contains(where: cues.contains) || after.contains(where: cues.contains)
    }

    /// Lowercased words, split on anything that isn't a letter or digit.
    static func words(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.letters.union(.decimalDigits).inverted)
            .filter { !$0.isEmpty }
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let hyphens: Set<Character> = ["-", "\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}"]

    /// Matches the words of `phrase` separated by any run of spaces or hyphens.
    private static func wholeWordRegex(_ phrase: String) -> NSRegularExpression? {
        let words = phrase
            .split(whereSeparator: { $0.isWhitespace || hyphens.contains($0) })
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
        guard !words.isEmpty else { return nil }
        let body = words.joined(separator: "[\\s\\-\\x{2010}-\\x{2013}]+")
        return try? NSRegularExpression(
            pattern: "(?<![\\p{L}\\p{N}])\(body)(?![\\p{L}\\p{N}])", options: [.caseInsensitive])
    }
}
