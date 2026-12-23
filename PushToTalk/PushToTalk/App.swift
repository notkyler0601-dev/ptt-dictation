import AppKit
import SwiftUI
import os

/// UserDefaults keys, shared between SettingsView (@AppStorage) and the
/// pipeline (reads at dictation time).
enum Prefs {
    static let hotkey = "hotkey"
    static let rewriteHotkey = "rewriteHotkey"  // HotkeyChoice rawValue or "off"
    static let soundsEnabled = "soundsEnabled"
    static let cleanupEnabled = "cleanupEnabled"
    static let cleanupPrompt = "cleanupPrompt"
    static let voiceCommands = "voiceCommands"
    static let memorySaverMinutes = "memorySaverMinutes"  // 0 = never unload
    static let customVocabulary = "customVocabulary"  // comma-separated words
    static let corrections = "corrections"  // [Correction] as JSON
    static let avoidBluetoothMic = "avoidBluetoothMic"  // record from the Mac's mic, not the headset's
    static let speechEngine = "speechEngine"  // SpeechEngine rawValue; unset = Parakeet
}

/// What a hold of a hotkey means: plain dictation, or rewriting the
/// current selection per a spoken instruction.
enum DictationMode {
    case dictate
    case rewrite
}

/// Where the dictation pipeline currently is. The pipeline moves this
/// through idle → recording → processing → idle; the menu bar icon and the
/// HUD both mirror it.
enum DictationPhase {
    case idle
    case recording
    case processing

    /// SF Symbol shown in the menu bar. Menu bar icons render as monochrome
    /// "template" images, so states are distinguished by shape, not color.
    var symbolName: String {
        switch self {
        case .idle: "mic"
        case .recording: "mic.fill"
        case .processing: "waveform"
        }
    }

    var label: String {
        switch self {
        case .idle: "Idle — hold the hotkey to dictate"
        case .recording: "Recording…"
        case .processing: "Transcribing…"
        }
    }
}

/// Lifecycle of a resident model, surfaced in the menu (Gotcha 8: models
/// load once at launch, so the user needs to see "warming up" somewhere).
enum ModelStatus {
    case loading
    case downloading(percent: Int)
    case ready
    case unloaded
    case failed(String)

    var text: String {
        switch self {
        case .loading: "loading…"
        case .downloading(let percent): "downloading… \(percent)%"
        case .ready: "ready"
        case .unloaded: "unloaded (idle)"
        case .failed(let reason): "failed: \(reason)"
        }
    }
}

/// One finished dictation, for the menu's history list. In-memory only —
/// transcripts are never written to disk (the app's whole premise is that
/// nothing leaves the machine, or even outlives the process).
struct DictationRecord: Identifiable {
    let id = UUID()
    let text: String
    let date: Date
    let duration: TimeInterval
}

/// App-wide state. @Observable (macOS 14's Observation framework) makes any
/// SwiftUI view that *reads* a property re-render when that property changes —
/// no subscription boilerplate. Pipeline components write to this; views
/// only read it.
@Observable
final class AppState {
    /// Singleton because SwiftUI may re-evaluate the App struct's property
    /// initializers; the event tap must only ever be wired up against one
    /// long-lived instance.
    static let shared = AppState()

    var phase: DictationPhase = .idle
    /// False when the event tap couldn't start (Input Monitoring not yet
    /// granted) — drives the warning section in the menu.
    var hotkeyReady = false
    /// Rolling window of recent mic levels (0–1) for the HUD bars; newest
    /// at the end. Fixed length so the bars never jump in count.
    var hudLevels: [CGFloat] = AppState.restingLevels
    var speechStatus: ModelStatus = .loading
    var cleanupStatus: ModelStatus = .loading
    /// False until Accessibility is granted (needed to post the Cmd+V).
    var pasteReady = false
    /// Newest first, capped at 20, in-memory only.
    var history: [DictationRecord] = []
    /// Mirror of the active hotkey's display name (the manager itself is
    /// @ObservationIgnored, so views can't observe it directly).
    var hotkeyLabel = HotkeyChoice.rightOption.label
    /// Whether the current hold is dictation or selection-rewrite — drives
    /// the HUD's wording and icon.
    var mode: DictationMode = .dictate
    /// Which stage of processing is actually running, for the HUD caption.
    enum ProcessingStep { case transcribing, cleaning }
    var processingStep: ProcessingStep = .transcribing

    /// Caption for the HUD's processing face, naming the stage that is
    /// actually running. "Transcribing…" would be a lie while a
    /// memory-saver-unloaded model reloads (the one genuinely slow step)
    /// or during the LLM cleanup pass (seconds on long dictations).
    var processingCaption: String {
        // Only name a model load the pipeline is actually waiting on: the
        // cleanup model may still be reloading in the background during a
        // short dictation that will never use it.
        var waitingOn = [speechStatus]
        if processingStep == .cleaning || mode == .rewrite { waitingOn.append(cleanupStatus) }
        for status in waitingOn {
            switch status {
            case .loading: return "Loading model…"
            case .downloading(let percent): return "Downloading model… \(percent)%"
            default: break
            }
        }
        if mode == .rewrite { return "Rewriting…" }
        return processingStep == .cleaning ? "Cleaning up…" : "Transcribing…"
    }

    /// Stage timings land in the unified system log (Console.app, or
    /// `log show --predicate 'subsystem == "Kyler-Zheng.PushToTalk"'`) —
    /// print() is invisible outside Xcode, which made slowness reports
    /// undiagnosable. Numbers only, never transcript content: the unified
    /// log persists to disk, and transcripts must not outlive the process.
    private static let log = Logger(
        subsystem: "Kyler-Zheng.PushToTalk", category: "pipeline")

    private static let restingLevels = [CGFloat](repeating: 0, count: 12)
    /// Port of the prototype's MIN_RECORD_SECONDS: near-empty audio makes
    /// Whisper hallucinate phrases like "Thank you." (Gotcha 6).
    private static let minRecordSeconds = 0.3
    /// How long the mic keeps running after the key comes up, when the user
    /// let go mid-word. Letting go a beat early is the classic push-to-talk
    /// mistake and it clips the last word: in bench/, clips cut right at
    /// (or just inside) the last word had 13–20 % more errors, and 0.2 s of
    /// real audio after it won nearly all of that back. Padding with
    /// silence instead did nothing — the model needs the actual sound.
    private static let releaseTailSeconds = 0.2

    // Not UI state, so exempt them from observation tracking.
    @ObservationIgnored private let hotkey = HotkeyManager()
    @ObservationIgnored private let recorder = AudioRecorder()
    @ObservationIgnored private let transcriber = Transcriber()
    @ObservationIgnored private let cleaner = Cleaner()
    @ObservationIgnored private let paster = Paster()
    @ObservationIgnored private var overlay: OverlayPanel?
    /// Tail of the processing chain — the prototype's `_busy` lock, in Task
    /// form. Each dictation awaits the previous one, so rapid-fire
    /// dictations queue in order instead of interleaving.
    @ObservationIgnored private var pipelineTask: Task<Void, Never>?
    /// Selection capture kicked off at rewrite-key press; awaited by the
    /// rewrite pipeline after release.
    @ObservationIgnored private var selectionTask: Task<String?, Never>?
    /// The app that was frontmost when the current hold began — i.e. where
    /// the user means the text to go. Captured at key-down, snapshotted into
    /// each pipeline at key-up, and re-focused right before the paste so a
    /// slow transcription can't drop the text into whatever window the user
    /// drifted to while waiting.
    @ObservationIgnored private var targetApp: NSRunningApplication?
    /// When the current hold began — hold time, not sample count, decides
    /// whether a press was a real dictation or an accidental tap.
    @ObservationIgnored private var pressedAt = Date()
    /// Set while the mic is running on after key release (see
    /// releaseTailSeconds): calling it stops the recorder and hands the
    /// audio to the pipeline. A new key press calls it early.
    @ObservationIgnored private var pendingCapture: (() -> Void)?
    /// Last result of vocabularyTerms() and the settings it was built from.
    @ObservationIgnored private var termsCache:
        (vocabulary: String, corrections: [Correction], terms: [String])?
    /// Memory saver bookkeeping.
    @ObservationIgnored private var lastActivity = Date()
    @ObservationIgnored private var idleTimer: Timer?

    func start() {
        UserDefaults.standard.register(defaults: [
            Prefs.soundsEnabled: true,
            Prefs.cleanupEnabled: true,
            Prefs.rewriteHotkey: HotkeyChoice.rightCommand.rawValue,
            Prefs.memorySaverMinutes: 15,
            Prefs.avoidBluetoothMic: true,
        ])

        // Self-test mode: no hotkey, no mic, no pasting — see runSelfTest.
        if let files = ProcessInfo.processInfo.environment["PTT_SELFTEST"] {
            Task { await runSelfTest(files.split(separator: ":").map(String.init)) }
            return
        }

        if let raw = UserDefaults.standard.string(forKey: Prefs.hotkey),
           let choice = HotkeyChoice(rawValue: raw) {
            hotkey.hotkey = choice
            hotkeyLabel = choice.label
        }
        if let raw = UserDefaults.standard.string(forKey: Prefs.rewriteHotkey) {
            hotkey.rewriteHotkey = HotkeyChoice(rawValue: raw)  // nil for "off"
        }
        hotkey.onPress = { [weak self] in self?.beginDictation() }
        hotkey.onRelease = { [weak self] in self?.endDictation() }
        hotkey.onRewritePress = { [weak self] in self?.beginRewrite() }
        hotkey.onRewriteRelease = { [weak self] in self?.endRewrite() }
        hotkeyReady = hotkey.start()

        // Memory saver: check once a minute whether the models have sat
        // idle long enough to be worth their ~4 GB.
        idleTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            DispatchQueue.main.async { AppState.shared.checkIdleUnload() }
        }

        recorder.onLevel = { [weak self] level in self?.pushLevel(CGFloat(level)) }
        // Settle the mic permission dialog at launch, not mid-dictation.
        recorder.requestPermission()

        // Same for Accessibility (the synthetic Cmd+V needs it).
        pasteReady = paster.requestPermission()

        // Warm-load the models so the first dictation doesn't pay the load
        // cost (Gotcha 8). Sequential like the prototype: speech first
        // (the must-have), then the cleanup LLM. Dictations that finish
        // before a load simply queue behind it.
        Task {
            await loadSpeechModel()
            do {
                try await cleaner.warmLoad { fraction in
                    Task { @MainActor in
                        AppState.shared.setDownloadProgress(fraction, for: \.cleanupStatus)
                    }
                }
                cleanupStatus = .ready
            } catch {
                cleanupStatus = .failed(error.localizedDescription)
            }
        }
    }

    private func loadSpeechModel() async {
        do {
            try await transcriber.warmLoad(vocabulary: vocabularyTerms()) { fraction in
                // Progress arrives on a background thread; hop to main
                // before touching observable state.
                Task { @MainActor in
                    AppState.shared.setDownloadProgress(fraction, for: \.speechStatus)
                }
            }
            speechStatus = .ready
        } catch {
            speechStatus = .failed(error.localizedDescription)
        }
    }

    /// Settings changed the speech engine: load the new one now (the
    /// transcriber frees the old one) rather than on the next dictation.
    func speechEngineChanged() {
        speechStatus = .loading
        Task { await loadSpeechModel() }
    }

    /// The word list handed to the recognizer: the custom vocabulary from
    /// Settings, plus the name-like words on the right-hand side of the
    /// corrections — if "clod" had to be fixed to "Claude" once, "Claude"
    /// is a word worth listening for. Terms under three letters are left
    /// out (too easy to mistake for ordinary short words).
    ///
    /// Remembered between calls: it runs at every key-down, and building
    /// it asks the spell checker about each correction.
    private func vocabularyTerms() -> [String] {
        let vocabulary = UserDefaults.standard.string(forKey: Prefs.customVocabulary) ?? ""
        let corrections = CorrectionStore.load()
        if let cache = termsCache, cache.vocabulary == vocabulary, cache.corrections == corrections {
            return cache.terms
        }
        let custom = vocabulary
            .split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var seen = Set<String>()
        let terms = (custom + CorrectionStore.vocabularyCandidates(in: corrections)).filter { term in
            term.filter { $0.isLetter || $0.isNumber }.count >= 3
                && term.split(separator: " ").count <= 4
                && seen.insert(term.lowercased()).inserted
        }
        termsCache = (vocabulary, corrections, terms)
        return terms
    }

    /// Called at key-down. Anything the memory saver unloaded starts
    /// reloading *now*, while the user is still talking, instead of after
    /// they let go — the reload (about a second) then hides inside the
    /// time it takes to say the sentence. Also readies the vocabulary for
    /// the current word list. A no-op when everything is already warm.
    private func prewarmModels(cleanup: Bool) {
        if case .unloaded = speechStatus { speechStatus = .loading }
        let terms = vocabularyTerms()
        Task {
            // On failure do nothing here: transcribe() retries the load
            // and reports the error through the normal path.
            if (try? await transcriber.warmLoad(vocabulary: terms)) != nil {
                speechStatus = .ready
            }
        }
        if cleanup, case .unloaded = cleanupStatus {
            cleanupStatus = .loading
            Task {
                if (try? await cleaner.warmLoad()) != nil { cleanupStatus = .ready }
            }
        }
    }

    func retryHotkey() {
        hotkeyReady = hotkey.start()
    }

    func setHotkey(_ choice: HotkeyChoice) {
        hotkey.hotkey = choice
        hotkeyLabel = choice.label
        UserDefaults.standard.set(choice.rawValue, forKey: Prefs.hotkey)
    }

    func setRewriteHotkey(_ raw: String) {
        hotkey.rewriteHotkey = HotkeyChoice(rawValue: raw)  // nil for "off"
        UserDefaults.standard.set(raw, forKey: Prefs.rewriteHotkey)
    }

    /// Coalesce noisy Progress callbacks into whole-percent menu updates.
    func setDownloadProgress(_ fraction: Double, for status: ReferenceWritableKeyPath<AppState, ModelStatus>) {
        let percent = Int(fraction * 100)
        if case .downloading(let current) = self[keyPath: status], current == percent { return }
        // Don't regress a model that already finished (a late callback
        // can land after .ready is set).
        if case .ready = self[keyPath: status] { return }
        self[keyPath: status] = .downloading(percent: percent)
    }

    func retryPaste() {
        pasteReady = paster.hasPermission
    }

    func openInputMonitoringSettings() {
        let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        NSWorkspace.shared.open(URL(string: pane)!)
    }

    func openAccessibilitySettings() {
        let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        NSWorkspace.shared.open(URL(string: pane)!)
    }

    private func beginDictation() {
        // Ignore if the other hotkey already has a recording going.
        guard phase != .recording else { return }
        // A previous dictation may still be capturing its last 0.2 s.
        flushPendingCapture()
        mode = .dictate
        pressedAt = Date()
        // Snapshot where the user is *now* — we're a background agent, so
        // pressing the hotkey doesn't steal frontmost from their target app.
        // This is where the paste must land, however long transcription takes.
        targetApp = NSWorkspace.shared.frontmostApplication
        lastActivity = Date()
        phase = .recording
        hudLevels = Self.restingLevels
        play("Tink")

        do {
            try recorder.start()
        } catch {
            // Most likely: mic permission missing, so there's no input
            // format to record from. The HUD still shows; bars stay flat.
            print("recorder failed to start: \(error)")
        }

        // Created lazily so no window work happens during app startup.
        if overlay == nil { overlay = OverlayPanel(state: self) }
        overlay?.show()
        // Last, so nothing stands between the key going down and the mic
        // starting: every millisecond before recorder.start() is speech
        // that never gets captured.
        prewarmModels(cleanup: UserDefaults.standard.bool(forKey: Prefs.cleanupEnabled))
    }

    private func endDictation() {
        guard phase == .recording, mode == .dictate else { return }
        // Keep the HUD up — it switches to its "Transcribing…" face via the
        // phase change, and hides when the pipeline goes idle.
        processingStep = .transcribing
        // Snapshot per-pipeline: if the user fires another dictation while
        // this one is still transcribing, beginDictation overwrites
        // targetApp — carry our own copy into the task so the paste returns
        // to the right window.
        let target = targetApp
        finishCapture { samples in
            self.pipelineTask = Task { [previous = self.pipelineTask] in
                // Serialization point: wait for the previous dictation's
                // pipeline before starting ours.
                _ = await previous?.result
                await self.process(samples, target: target)
            }
        }
    }

    /// Ends the current recording and passes the audio to `handle` — right
    /// away if the user had stopped talking, or after a short tail if they
    /// released the key mid-word (see releaseTailSeconds). Accidental taps
    /// are dropped.
    private func finishCapture(_ handle: @escaping ([Float]) -> Void) {
        guard Date().timeIntervalSince(pressedAt) >= Self.minRecordSeconds else {
            _ = recorder.stop()
            print("  (ignored tap)")
            phase = .idle
            overlay?.hide()
            return
        }

        phase = .processing
        let deliver = { [weak self] in
            guard let self else { return }
            let samples = self.recorder.stop()
            // The mic can start late or fail outright; near-empty audio
            // makes a recognizer invent text (Gotcha 6), so check what was
            // actually captured too.
            guard Double(samples.count) / AudioRecorder.sampleRate >= Self.minRecordSeconds else {
                print("  (ignored: too little audio captured)")
                if self.phase == .processing {
                    self.phase = .idle
                    self.overlay?.hide()
                }
                return
            }
            handle(samples)
        }

        if recorder.isSpeechActive {
            pendingCapture = deliver
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.releaseTailSeconds) { [weak self] in
                self?.flushPendingCapture()
            }
        } else {
            deliver()
        }
    }

    /// Finishes a capture that is still running its release tail. Runs when
    /// the tail timer fires — or earlier, if the user presses a hotkey
    /// again first (the recorder can only hold one recording).
    private func flushPendingCapture() {
        guard let deliver = pendingCapture else { return }
        pendingCapture = nil
        deliver()
    }

    /// What a dictation turned into, before anything is pasted.
    private enum Outcome {
        case nothing
        case command(VoiceCommand)
        case text(String)
    }

    /// Audio in, final text out: speech recognition → learned corrections →
    /// either a voice command match or (for longer dictations) LLM cleanup.
    /// No pasting and no history here, so the self-test can run the very
    /// same steps on a recorded file.
    private func recognize(_ samples: [Float]) async throws -> Outcome {
        // A memory-saver-unloaded model reloads inside transcribe();
        // reflect that in the menu instead of looking frozen.
        if case .unloaded = speechStatus { speechStatus = .loading }
        var started = Date()
        var text = try await transcriber.transcribe(
            samples, vocabulary: vocabularyTerms())
        speechStatus = .ready
        let speechTime = Date().timeIntervalSince(started)
        // Learned corrections run before everything downstream — voice
        // command matching and cleanup both see the fixed text.
        text = CorrectionStore.apply(to: text)
        if text.isEmpty {
            // Borderline audio: skip rather than paste junk.
            print("  (empty transcript)")
            return .nothing
        }
        if let command = VoiceCommandStore.match(text) {
            // Voice command: paste the mapped text instead of the
            // transcript; cleanup is skipped (it's a command, not prose).
            print("  voice command: \"\(text)\" → \"\(command.replacement)\""
                  + (command.pressReturn ? " ⏎" : ""))
            return .command(command)
        }

        print(String(format: "  speech [%.2fs]: \"%@\"", speechTime, text))
        let audioSeconds = Double(samples.count) / AudioRecorder.sampleRate
        let words = text.split(whereSeparator: \.isWhitespace).count
        Self.log.notice("speech (\(SpeechEngine.current.rawValue, privacy: .public)): \(speechTime, format: .fixed(precision: 2))s for \(audioSeconds, format: .fixed(precision: 1))s of audio, \(words) words")

        // Short utterances paste raw — keeps them instant
        // (prototype: CLEANUP_MIN_WORDS).
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Prefs.cleanupEnabled), words >= Cleaner.minWords else {
            return .text(text)
        }
        let prompt = defaults.string(forKey: Prefs.cleanupPrompt) ?? Cleaner.systemPrompt
        // The standard prompt removes fillers and repairs stumbles, and the
        // speech model has already done the punctuation. So when the
        // transcript has no fillers or stumbles, the LLM hands back its
        // input unchanged — after 0.3–1.2 s, the slowest step left in the
        // pipeline. Skip it then. A prompt the user rewrote in Settings may
        // ask for anything, so that one always runs.
        if prompt == Cleaner.systemPrompt, !Disfluency.found(in: text) {
            Self.log.notice("cleanup skipped: nothing to clean in \(words) words")
            return .text(text)
        }

        if case .unloaded = cleanupStatus { cleanupStatus = .loading }
        processingStep = .cleaning
        started = Date()
        do {
            text = try await cleaner.cleanup(text, prompt: prompt)
            cleanupStatus = .ready
            print(String(format: "  cleanup [%.2fs]: \"%@\"",
                         Date().timeIntervalSince(started), text))
        } catch {
            // Cleanup is best-effort; the transcript still lands.
            print("  cleanup failed (pasting raw): \(error)")
        }
        Self.log.notice("cleanup: \(Date().timeIntervalSince(started), format: .fixed(precision: 2))s for \(words) words")
        return .text(text)
    }

    private func process(_ samples: [Float], target: NSRunningApplication?) async {
        do {
            let outcome = try await recognize(samples)
            let pasted: String? = switch outcome {
            case .nothing: nil
            case .command(let command): command.replacement
            case .text(let text): text
            }
            if let pasted {
                // Record before pasting so the transcript is recoverable
                // from the menu even if the paste itself can't run.
                let duration = Double(samples.count) / AudioRecorder.sampleRate
                history.insert(
                    DictationRecord(text: pasted, date: Date(), duration: duration), at: 0)
                if history.count > 20 { history.removeLast(history.count - 20) }

                if !paster.hasPermission {
                    print("  (paste skipped: Accessibility not granted)")
                    pasteReady = false
                } else {
                    Self.log.notice("pasting \(pasted.count) chars")
                    finishProcessing()
                    await paster.paste(pasted, into: target)
                    if case .command(let command) = outcome, command.pressReturn {
                        paster.pressReturn()
                    }
                    play("Pop")
                }
            }
        } catch {
            print("  transcription failed: \(error)")
            Self.log.error("transcription failed: \(error)")
        }
        // Don't clobber the phase (or the HUD) if the user is already
        // holding the key for the next dictation.
        if phase == .processing {
            phase = .idle
            overlay?.hide()
        }
        lastActivity = Date()
    }

    /// Ends the user-visible part of a dictation the moment the paste is
    /// about to post — paste() keeps running ~0.4 s after Cmd+V to restore
    /// the clipboard, and holding the "Transcribing…" pill through that
    /// delay made every dictation feel slower than it was. The pipeline
    /// task itself keeps running; the next dictation still serializes
    /// behind the restore.
    private func finishProcessing() {
        if phase == .processing {
            phase = .idle
            overlay?.hide()
        }
        lastActivity = Date()
    }

    // MARK: Self-test

    /// Runs recorded audio through the real pipeline and prints what would
    /// have been pasted, then quits. This is how the pipeline gets checked
    /// without a human holding the hotkey:
    ///
    ///     PTT_SELFTEST=/path/a.wav:/path/b.wav \
    ///         /Applications/PushToTalk.app/Contents/MacOS/PushToTalk
    ///
    /// Uses the real settings (engine, vocabulary, corrections, voice
    /// commands, cleanup). Transcripts go to stdout only — never the log.
    private func runSelfTest(_ files: [String]) async {
        print("SELFTEST engine: \(SpeechEngine.current.modelName), vocabulary: \(vocabularyTerms())")
        for path in files {
            let name = (path as NSString).lastPathComponent
            do {
                let samples = try SelfTestAudio.load(path)
                let started = Date()
                let outcome = try await recognize(samples)
                let seconds = Date().timeIntervalSince(started)
                let result = switch outcome {
                case .nothing: "(nothing)"
                case .command(let command): "COMMAND → \(command.replacement)"
                case .text(let text): text
                }
                print(String(format: "SELFTEST %@ [%.2fs] %@", name, seconds, result))
            } catch {
                print("SELFTEST \(name) FAILED: \(error)")
            }
        }
        exit(0)
    }

    // MARK: Rewrite mode

    private func beginRewrite() {
        guard phase != .recording else { return }
        flushPendingCapture()
        mode = .rewrite
        pressedAt = Date()
        targetApp = NSWorkspace.shared.frontmostApplication
        lastActivity = Date()
        phase = .recording
        hudLevels = Self.restingLevels
        play("Tink")

        // Snapshot the selection now, while we record the instruction —
        // by release time both are ready.
        selectionTask = Task { await self.paster.captureSelection() }

        do {
            try recorder.start()
        } catch {
            print("recorder failed to start: \(error)")
        }

        if overlay == nil { overlay = OverlayPanel(state: self) }
        overlay?.show()
        prewarmModels(cleanup: true)
    }

    private func endRewrite() {
        guard phase == .recording, mode == .rewrite else { return }
        let selection = selectionTask
        let target = targetApp
        finishCapture { samples in
            self.pipelineTask = Task { [previous = self.pipelineTask] in
                _ = await previous?.result
                await self.processRewrite(samples, selection: await selection?.value, target: target)
            }
        }
    }

    private func processRewrite(_ samples: [Float], selection: String?, target: NSRunningApplication?) async {
        do {
            if case .unloaded = speechStatus { speechStatus = .loading }
            let instruction = CorrectionStore.apply(
                to: try await transcriber.transcribe(
                    samples, vocabulary: vocabularyTerms()))
            speechStatus = .ready
            guard !instruction.isEmpty else {
                print("  (rewrite: empty instruction)")
                return finishRewrite()
            }
            guard let selection, !selection.isEmpty else {
                print("  (rewrite: no text selected)")
                return finishRewrite()
            }
            print("  rewrite: \"\(instruction)\" on \(selection.count) chars")

            if case .unloaded = cleanupStatus { cleanupStatus = .loading }
            let started = Date()
            guard let rewritten = try await cleaner.rewrite(selection, instruction: instruction) else {
                cleanupStatus = .ready
                print("  (rewrite refused by rails — leaving text unchanged)")
                return finishRewrite()
            }
            cleanupStatus = .ready
            print(String(format: "  rewrite [%.2fs]: \"%@\"",
                         Date().timeIntervalSince(started), rewritten))

            history.insert(
                DictationRecord(text: rewritten, date: Date(),
                                duration: Double(samples.count) / AudioRecorder.sampleRate),
                at: 0)
            if history.count > 20 { history.removeLast(history.count - 20) }

            if !paster.hasPermission {
                print("  (paste skipped: Accessibility not granted)")
                pasteReady = false
            } else {
                finishRewrite()
                // The original selection is still highlighted in the target
                // app, so this paste replaces it.
                await paster.paste(rewritten, into: target)
                play("Pop")
            }
        } catch {
            print("  rewrite failed: \(error)")
            Self.log.error("rewrite failed: \(error)")
        }
        finishRewrite()
    }

    private func finishRewrite() {
        if phase == .processing {
            phase = .idle
            overlay?.hide()
        }
        mode = .dictate
        lastActivity = Date()
    }

    // MARK: Learning from fixes

    /// Called when the user saves an edited transcript from the menu's
    /// history. The diff against the original becomes correction rules
    /// (applied to every future transcript), and corrected words that carry
    /// name-like words feed the custom vocabulary so the recognizer listens for them.
    func saveFix(for record: DictationRecord, editedText: String) {
        let edited = editedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !edited.isEmpty else { return }

        let pairs = CorrectionStore.extract(from: record.text, to: edited)
        if !pairs.isEmpty {
            var all = CorrectionStore.load()
            for pair in pairs {
                if let index = all.firstIndex(where: {
                    $0.heard.caseInsensitiveCompare(pair.heard) == .orderedSame
                }) {
                    // Re-fixing the same mishearing: the latest fix wins.
                    all[index].corrected = pair.corrected
                } else {
                    all.append(pair)
                }
            }
            CorrectionStore.save(all)
            addToVocabulary(CorrectionStore.vocabularyCandidates(in: pairs))
        }

        // Reflect the fix in the menu so the row shows what it should have
        // said (and copy copies the good version).
        if let index = history.firstIndex(where: { $0.id == record.id }) {
            history[index] = DictationRecord(
                text: edited, date: record.date, duration: record.duration)
        }
    }

    private func addToVocabulary(_ words: [String]) {
        guard !words.isEmpty else { return }
        let defaults = UserDefaults.standard
        let vocabulary = defaults.string(forKey: Prefs.customVocabulary) ?? ""
        let existing = Set(vocabulary
            .split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        let new = words.filter { !existing.contains($0.lowercased()) }
        guard !new.isEmpty else { return }

        let addition = new.joined(separator: ", ")
        defaults.set(
            vocabulary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? addition : "\(vocabulary), \(addition)",
            forKey: Prefs.customVocabulary)
    }

    // MARK: Memory saver

    /// Unload resident models after the configured idle period; the next
    /// dictation's ensureLoaded() brings them back transparently (paying a
    /// few seconds, once). A deliberate, user-configurable exception to
    /// Gotcha 8's models-stay-resident rule.
    func checkIdleUnload() {
        let minutes = UserDefaults.standard.integer(forKey: Prefs.memorySaverMinutes)
        guard minutes > 0, phase == .idle,
              Date().timeIntervalSince(lastActivity) > Double(minutes) * 60
        else { return }

        var unloadWhisper = false, unloadCleaner = false
        // Parakeet is ~150 MB and reloads slower than it runs — not worth
        // unloading. Only the big ones go: Whisper (if selected) and the LLM.
        if case .ready = speechStatus, SpeechEngine.current.isWorthUnloading { unloadWhisper = true }
        if case .ready = cleanupStatus { unloadCleaner = true }
        guard unloadWhisper || unloadCleaner else { return }

        print("(memory saver: unloading models after \(minutes) min idle)")
        Self.log.notice("memory saver: unloading models after \(minutes) min idle — next dictation pays a reload")
        if unloadWhisper { speechStatus = .unloaded }
        if unloadCleaner { cleanupStatus = .unloaded }
        Task {
            if unloadWhisper { await transcriber.unload() }
            if unloadCleaner { await cleaner.unload() }
        }
    }

    private func pushLevel(_ level: CGFloat) {
        guard phase == .recording else { return }
        hudLevels.removeFirst()
        hudLevels.append(level)
    }

    /// System sound feedback (prototype: Tink on start, Pop on paste).
    private func play(_ name: String) {
        guard UserDefaults.standard.bool(forKey: Prefs.soundsEnabled) else { return }
        NSSound(named: name)?.play()
    }
}

@main
struct PushToTalkApp: App {
    @State private var appState = AppState.shared

    init() {
        // App.init is the earliest launch hook a pure-SwiftUI app has
        // (no AppDelegate). Idempotent: start() no-ops if already running.
        AppState.shared.start()
    }

    var body: some Scene {
        // MenuBarExtra is the whole UI — no WindowGroup, and LSUIElement=YES
        // in the target settings keeps the app out of the Dock and Cmd+Tab.
        // .window style turns the dropdown into a real SwiftUI panel
        // (MenuView) instead of a text-only menu.
        MenuBarExtra {
            MenuView(state: appState)
        } label: {
            Image(systemName: appState.phase.symbolName)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
        }
    }
}
