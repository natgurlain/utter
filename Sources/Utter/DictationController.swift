import AppKit
import Combine
import UtterCore

/// Ties the hotkey, recorder, indicator and text insertion together.
@MainActor
final class DictationController: ObservableObject {
    enum Phase: Equatable {
        case preparing(String)
        case ready
        case listening
        case finishing
        case failed(String)
    }

    @Published private(set) var phase: Phase = .preparing("Starting…")
    @Published private(set) var languages: [LanguageOption] = []
    @Published private(set) var activeLanguage: String?
    @Published private(set) var installedModels: [URL] = []
    /// What the speech engine is doing, e.g. "Whisper · large-v3-turbo" or why Apple's is used.
    @Published private(set) var speechEngineStatus = ""

    let settings = Settings.shared
    let permissions = Permissions()
    let launchAtLogin = LaunchAtLogin()
    let vocabulary = VocabularyStore()

    private let transcriber = Transcriber()
    private let indicator = IndicatorPanel()
    private let hotkey: HotkeyMonitor
    private var gesture = TriggerGesture()
    private var showIndicator: Task<Void, Never>?
    private var live: LiveCleanup?
    private var volatileText = ""
    private var accessibilityPoll: Timer?
    private var subscriptions = Set<AnyCancellable>()
    private var whisperRunner: WhisperRunner?
    private var whisperLoading: URL?

    /// Don't flash the indicator for a trigger key used in a quick shortcut.
    private static let indicatorDelay: Duration = .milliseconds(180)

    init() {
        hotkey = HotkeyMonitor(key: settings.triggerKey)
        hotkey.onPress = { [weak self] in self?.handle(self?.gesture.press(at: Self.now) ?? .none) }
        hotkey.onRelease = { [weak self] in self?.handle(self?.gesture.release(at: Self.now) ?? .none) }
        hotkey.onInterrupt = { [weak self] in self?.handle(self?.gesture.interrupt() ?? .none) }
        hotkey.onEscape = { [weak self] in self?.handle(self?.gesture.escape() ?? .none) }

        transcriber.onPartial = { [weak self] transcript in
            self?.volatileText = transcript.volatile
            self?.refreshLiveText()
        }
        transcriber.onFinal = { [weak self] segment in self?.live?.add(final: segment) }
        transcriber.onLevel = { [weak self] level in self?.indicator.model.level = level }

        settings.$triggerKey.dropFirst().sink { [weak self] key in self?.hotkey.key = key }.store(in: &subscriptions)
        settings.$localeID.dropFirst().removeDuplicates().sink { [weak self] id in
            guard let self, id != self.activeLanguage else { return }
            Task { await self.prepare(id) }
        }.store(in: &subscriptions)

        transcriber.contextualStrings = vocabulary.vocabulary.recognizerHints
        vocabulary.$vocabulary.sink { [weak self] vocabulary in
            self?.transcriber.contextualStrings = vocabulary.recognizerHints
            self?.transcriber.whisper?.prompt = WhisperPrompt.text(for: vocabulary)
        }.store(in: &subscriptions)
        settings.$speechEngine.dropFirst().removeDuplicates().sink { [weak self] engine in
            self?.loadWhisper(engine)
        }.store(in: &subscriptions)
        // Only DictationTranscriber uses vocabulary hints: switch recognizer when the
        // vocabulary goes from empty to not (or back).
        vocabulary.$vocabulary.dropFirst()
            .map { !$0.recognizerHints.isEmpty }
            .removeDuplicates()
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] hasVocabulary in
                guard let self, let id = self.activeLanguage, self.phase == .ready,
                    hasVocabulary != self.transcriber.preparedWithVocabulary
                else { return }
                Task { await self.prepare(id) }
            }
            .store(in: &subscriptions)
        // The vocabulary is part of the cleanup instructions the local model keeps cached.
        vocabulary.$vocabulary.dropFirst()
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.warmUpCleanup() }
            .store(in: &subscriptions)

        Publishers.Merge3(
            settings.$cleanupEnabled.map { _ in () },
            settings.$preferAppleModel.map { _ in () },
            settings.$localModelName.map { _ in () }
        )
        .dropFirst(3)
        .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
        .sink { [weak self] in self?.warmUpCleanup() }
        .store(in: &subscriptions)

        hotkey.start()
        Task { await bootstrap() }
    }

    var statusText: String {
        switch phase {
        case .preparing(let message): return message
        case .ready:
            guard permissions.accessibility else { return "Needs Accessibility permission" }
            return "Ready · hold \(settings.triggerKey.label) to talk"
        case .listening: return "Listening…"
        case .finishing: return "Inserting…"
        case .failed(let message): return message
        }
    }

    var menuBarSymbol: String {
        switch phase {
        case .preparing: return "hourglass"
        case .ready: return permissions.accessibility ? "waveform" : "exclamationmark.triangle"
        case .listening: return "waveform.badge.mic"
        case .finishing: return "ellipsis"
        case .failed: return "exclamationmark.triangle"
        }
    }

    var isBusy: Bool {
        phase == .listening || phase == .finishing
    }

    func retry() {
        Task { await prepare(settings.localeID) }
    }

    // MARK: - Cleanup

    /// The model that will tidy text in the current language, if any.
    var cleanupEngine: CleanupEngine? {
        guard settings.cleanupEnabled, let locale = transcriber.locale else { return nil }
        let apple = AppleCleanup.supports(locale)
        if apple, settings.preferAppleModel { return .apple }
        if let url = selectedLocalModel { return .local(url) }
        return apple ? .apple : nil
    }

    var selectedLocalModel: URL? {
        installedModels.first { $0.lastPathComponent == settings.localModelName } ?? installedModels.first
    }

    /// One line explaining what cleanup will do right now.
    var cleanupStatus: String {
        guard settings.cleanupEnabled else { return "Cleanup is off" }
        let language = activeLanguage.flatMap { Locale.current.localizedString(forIdentifier: $0) } ?? "this language"
        switch cleanupEngine {
        case .apple: return "Tidying \(language) with Apple Intelligence"
        case .local(let url): return "Tidying \(language) with \(url.lastPathComponent) (local)"
        case nil:
            return "No cleanup model for \(language): download a local model or turn on Apple Intelligence"
        }
    }

    func refreshModels() {
        installedModels = LocalCleanup.installedModels()
        objectWillChange.send()
    }

    /// Loads the local model and caches the instructions in the background so the
    /// first dictation isn't slow, and frees its memory when it isn't the active engine.
    private func warmUpCleanup() {
        refreshModels()
        if case .local(let url) = cleanupEngine, let locale = transcriber.locale {
            let instructions = PostProcessor.instructions(locale: locale, vocabulary: vocabulary.vocabulary)
            Task.detached(priority: .utility) { await LocalCleanup.shared.preload(url, instructions: instructions) }
        } else {
            Task { await LocalCleanup.shared.unload() }
        }
    }

    // MARK: - Speech engine

    /// Whisper is the default: load it in the background (the first load compiles
    /// the model for this Mac and can take a minute). Apple's recognizer is used
    /// until it's ready, and whenever it isn't installed or fails.
    func loadWhisper(_ engine: SpeechEngineChoice) {
        guard engine == .whisper else {
            transcriber.whisper = nil
            whisperRunner = nil
            speechEngineStatus = "Apple speech recognition"
            return
        }
        guard let url = WhisperModels.installed().first else {
            transcriber.whisper = nil
            speechEngineStatus = "Whisper not installed (scripts/download-whisper.sh) · using Apple"
            return
        }
        if let runner = whisperRunner, runner.modelURL == url {
            attachWhisper(runner)
            return
        }
        guard whisperLoading != url else { return }
        whisperLoading = url
        speechEngineStatus = "Loading Whisper… · using Apple meanwhile"
        Task {
            defer { whisperLoading = nil }
            do {
                let runner = try await WhisperRunner(modelURL: url)
                whisperRunner = runner
                guard settings.speechEngine == .whisper else { return }
                attachWhisper(runner)
            } catch {
                NSLog("Utter: couldn't load Whisper: \(error.localizedDescription)")
                speechEngineStatus = "Whisper failed to load · using Apple"
            }
        }
    }

    private func attachWhisper(_ runner: WhisperRunner) {
        let whisper = WhisperTranscriber(runner: runner)
        whisper.prompt = WhisperPrompt.text(for: vocabulary.vocabulary)
        whisper.language = activeLanguage.flatMap(Self.whisperLanguage)
        transcriber.whisper = whisper
        speechEngineStatus = "Whisper · \(runner.modelURL.lastPathComponent)"
    }

    /// "en-US" → "en": Whisper takes the language alone.
    nonisolated static func whisperLanguage(_ localeID: String) -> String? {
        Locale(identifier: localeID).language.languageCode?.identifier
    }

    // MARK: - Setup

    private func bootstrap() async {
        launchAtLogin.enableOnFirstInstalledLaunch()
        languages = await Transcriber.languages()
        await permissions.requestMicrophone()
        if !permissions.accessibility {
            permissions.promptAccessibility()
            pollForAccessibility()
        }
        await prepare(settings.localeID)
    }

    private func prepare(_ id: String) async {
        let name = Locale.current.localizedString(forIdentifier: id) ?? id
        phase = .preparing("Preparing \(name) speech model…")
        do {
            let resolved = try await transcriber.prepare(localeID: id)
            activeLanguage = resolved
            if settings.localeID != resolved { settings.localeID = resolved }
            phase = .ready
            transcriber.whisper?.language = Self.whisperLanguage(resolved)
            warmUpCleanup()
            loadWhisper(settings.speechEngine)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Global key monitors only start delivering events once Accessibility is
    /// granted, so re-register them when that happens.
    private func pollForAccessibility() {
        accessibilityPoll?.invalidate()
        accessibilityPoll = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                self.permissions.refresh()
                if self.permissions.accessibility {
                    timer.invalidate()
                    self.hotkey.start()
                    self.objectWillChange.send()
                }
            }
        }
    }

    // MARK: - Gesture actions

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func handle(_ action: TriggerGesture.Action) {
        switch action {
        case .none: break
        case .start: startListening()
        case .enterHandsFree:
            indicator.model.handsFree = true
            showIndicator?.cancel()
            indicator.show()
        case .finish: finish()
        case .cancel: cancel()
        }
    }

    private func startListening() {
        guard phase == .ready else {
            gesture.reset()
            if case .failed = phase { NSSound.beep() }
            return
        }
        do {
            try transcriber.start()
        } catch {
            gesture.reset()
            phase = .failed(error.localizedDescription)
            return
        }
        phase = .listening
        indicator.model.reset()
        volatileText = ""
        if let locale = transcriber.locale {
            let live = LiveCleanup(locale: locale, vocabulary: vocabulary.vocabulary, engine: cleanupEngine)
            live.onChange = { [weak self] in self?.refreshLiveText() }
            self.live = live
        }
        showIndicator = Task { [weak self] in
            try? await Task.sleep(for: Self.indicatorDelay)
            guard let self, !Task.isCancelled, self.phase == .listening else { return }
            self.indicator.show()
        }
    }

    private func finish() {
        guard phase == .listening else { return }
        showIndicator?.cancel()
        phase = .finishing
        indicator.model.finishing = true
        let live = self.live
        Task {
            var text = ""
            do {
                // Delivers the last finalized segments to `live` before returning.
                _ = try await transcriber.stop()
                if let live {
                    if live.hasPendingWork { indicator.model.tidying = true }
                    text = await live.finish()
                }
            } catch {
                live?.cancel()
                NSLog("Utter: transcription failed: \(error.localizedDescription)")
            }
            self.live = nil
            indicator.hide()
            phase = .ready
            insert(text)
        }
    }

    private func cancel() {
        guard phase == .listening else { return }
        showIndicator?.cancel()
        indicator.hide()
        live?.cancel()
        live = nil
        phase = .finishing
        Task {
            await transcriber.cancel()
            phase = .ready
        }
    }

    /// Shows tidied sentences as soon as they're ready, then the words still being heard.
    private func refreshLiveText() {
        guard let live else { return }
        indicator.model.text = live.display(volatile: volatileText)
    }

    private func insert(_ text: String) {
        guard !text.isEmpty else { return }
        let output = settings.addTrailingSpace ? text + " " : text
        permissions.refresh()
        if permissions.accessibility {
            TextInserter.insert(output, restoreClipboard: settings.restoreClipboard)
        } else {
            // Without Accessibility we can't type into other apps; leave it on the clipboard.
            TextInserter.copy(output)
            NSSound.beep()
        }
    }
}
