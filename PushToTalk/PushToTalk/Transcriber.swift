import Foundation
import os
// @preconcurrency: WhisperKit hasn't adopted Sendable annotations yet, so
// without this every hand-off of the pipeline across our actor boundary
// warns. It relaxes exactly those checks for this one module's types.
@preconcurrency import WhisperKit

/// Which speech recognizer turns audio into text. Parakeet is the default;
/// Whisper (the app's original engine) stays selectable in Settings as a
/// fallback, so going back is a switch rather than a rebuild.
enum SpeechEngine: String, CaseIterable, Identifiable {
    case parakeet
    case whisper

    var id: String { rawValue }

    var label: String {
        switch self {
        case .parakeet: "Parakeet Ultra (fast, recommended)"
        case .whisper: "Whisper large-v3-turbo (previous)"
        }
    }

    /// Short name for status rows.
    var modelName: String {
        switch self {
        case .parakeet: ParakeetEngine.displayName
        case .whisper: "Whisper large-v3-turbo"
        }
    }

    /// Resident memory, roughly — decides whether the memory saver bothers
    /// unloading it. Parakeet is small enough to keep forever.
    var isWorthUnloading: Bool { self == .whisper }

    static var current: SpeechEngine {
        UserDefaults.standard.string(forKey: Prefs.speechEngine)
            .flatMap(SpeechEngine.init) ?? .parakeet
    }
}

/// Speech-to-text front door: owns whichever engine is selected, loads it
/// once and keeps it resident (Gotcha 8) — the per-dictation latency
/// budget assumes a warm model.
///
/// An `actor` (not a class): all of its state is touched from whatever
/// threads the async pipeline runs on, and actor isolation makes those
/// accesses safe without manual locks. This also opts it out of the
/// target's default MainActor isolation — model loading and inference
/// must never run on the UI thread.
actor Transcriber {
    /// OpenAI's large-v3-turbo. In the argmaxinc/whisperkit-coreml repo
    /// this lives under its release date, "large-v3-v20240930" — the repo's
    /// own "_turbo"-suffixed folders are a different thing (WhisperKit's
    /// compressed variants of older models), so don't "fix" this name.
    static let whisperModelName = "large-v3-v20240930"

    enum TranscriberError: Error {
        case notLoaded
    }

    /// UserDefaults key for the Whisper model folder the first successful
    /// load resolved. Later loads go straight to this folder — loading from
    /// an explicit folder never touches the network.
    private static let cachedFolderKey = "whisperModelFolder"

    private let parakeet = ParakeetEngine()
    /// The resident Whisper pipeline, when Whisper is the engine. Stays
    /// inside the actor; a non-Sendable type that never crosses an
    /// isolation boundary needs no Sendable proof.
    private var whisper: WhisperKit?
    /// Which engine is loaded and ready right now (nil = none).
    private var loaded: SpeechEngine?
    /// "Load in progress" latch — every early caller awaits the same task,
    /// so concurrent first calls can't trigger two downloads.
    private var loading: (engine: SpeechEngine, task: Task<Void, Error>)?

    /// Kick off (or join) the model load for the selected engine, and get
    /// the vocabulary machinery ready. First run downloads the model from
    /// Hugging Face and compiles it for the Neural Engine; later loads come
    /// from disk. `progress` reports download fraction (0–1), from a
    /// background thread.
    func warmLoad(
        vocabulary: [String] = [],
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        if try await ensureLoaded(progress: progress) == .parakeet {
            await parakeet.prepare(vocabulary: vocabulary)
        }
    }

    func transcribe(_ samples: [Float], vocabulary: [String] = []) async throws -> String {
        switch try await ensureLoaded() {
        case .parakeet:
            do {
                return try await parakeet.transcribe(samples, vocabulary: vocabulary)
            } catch ParakeetEngine.EngineError.notLoaded {
                // Only reachable if the engine was switched back and forth
                // mid-load; reload once rather than lose the dictation.
                loaded = nil
                guard try await ensureLoaded() == .parakeet else {
                    return try await transcribe(samples, vocabulary: vocabulary)
                }
                return try await parakeet.transcribe(samples, vocabulary: vocabulary)
            }
        case .whisper:
            guard let whisper else { throw TranscriberError.notLoaded }
            // No vocabulary here on purpose. It used to be passed as
            // `promptTokens`; with this WhisperKit version that makes
            // large-v3-turbo return an empty transcript for nearly every
            // clip (39 of 40 in bench/), with or without special tokens
            // filtered out. A fallback engine that sometimes says nothing
            // is worse than one that ignores the word list.
            let results = try await whisper.transcribe(
                audioArray: samples, decodeOptions: DecodingOptions())
            // One result per ~30 s Whisper window; short dictations yield one.
            return results.map(\.text).joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Memory saver: drop the resident model. The next transcribe()
    /// reloads from disk automatically via ensureLoaded.
    func unload() async {
        whisper = nil
        loaded = nil
        loading = nil
        await parakeet.unload()
    }

    /// Makes sure the engine selected in Settings is loaded, and returns
    /// it. A loop, because awaiting suspends this actor method and the
    /// selection can change underneath it (the Settings picker): every
    /// pass re-reads the preference, so all callers converge on the
    /// current choice instead of fighting over which engine to load.
    @discardableResult
    private func ensureLoaded(
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> SpeechEngine {
        while true {
            let wanted = SpeechEngine.current
            if loaded == wanted { return wanted }

            if loading?.engine != wanted {
                // Task {} inside an actor inherits its isolation, so the
                // task body may touch actor state directly.
                let task = Task {
                    var pipe: WhisperKit?
                    switch wanted {
                    case .parakeet: try await self.parakeet.load(progress: progress)
                    case .whisper: pipe = try await Self.loadWhisper(progress: progress)
                    }
                    // Someone switched engines while this load ran: leave
                    // the state to the newer load.
                    guard self.loading?.engine == wanted else { return }
                    self.whisper = pipe  // nil when Parakeet won: frees Whisper
                    self.loaded = wanted
                    self.loading = nil
                    if wanted == .whisper { await self.parakeet.unload() }
                }
                loading = (wanted, task)
            }
            guard let current = loading else { continue }
            do {
                try await current.task.value
            } catch {
                // Failed load (e.g. no network on first run): clear so a
                // later dictation can retry instead of being stuck with a
                // dead task.
                if loading?.engine == current.engine { loading = nil }
                throw error
            }
        }
    }

    private static let log = Logger(
        subsystem: "Kyler-Zheng.PushToTalk", category: "whisper")

    private static func loadWhisper(
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> WhisperKit {
        let defaults = UserDefaults.standard
        let started = Date()

        // Fast path: a previous load already resolved the model folder.
        // WhisperKit.download "skips" cached files but still does a Hugging
        // Face listing round-trip to decide that — on a slow or flaky
        // connection that check stalled every post-memory-saver reload,
        // leaving dictations stuck on "Transcribing…". An explicit folder
        // skips the hub entirely.
        if let cached = defaults.string(forKey: cachedFolderKey),
           FileManager.default.fileExists(atPath: cached) {
            let config = WhisperKitConfig(model: whisperModelName, prewarm: true)
            config.modelFolder = cached
            do {
                let pipe = try await WhisperKit(config)
                log.notice("whisper loaded from cached folder in \(Date().timeIntervalSince(started), format: .fixed(precision: 1))s")
                return pipe
            } catch {
                // Folder went stale (partial delete, WhisperKit layout
                // change): forget it and fall through to a fresh download.
                print("whisper cached-folder load failed, redownloading: \(error)")
                defaults.removeObject(forKey: cachedFolderKey)
            }
        }

        let config = WhisperKitConfig(model: whisperModelName, prewarm: true)
        // Download explicitly so we can surface progress. If the check
        // fails (e.g. offline with a full cache), fall back to letting
        // init resolve the model by name.
        do {
            let folder = try await WhisperKit.download(
                variant: whisperModelName,
                progressCallback: { progress($0.fractionCompleted) }
            )
            config.modelFolder = folder.path
        } catch {
            print("whisper download check failed (trying cache): \(error)")
        }
        let pipe = try await WhisperKit(config)
        log.notice("whisper loaded via download path in \(Date().timeIntervalSince(started), format: .fixed(precision: 1))s")
        // Only remember the folder once a load from it has succeeded.
        if let folder = config.modelFolder {
            defaults.set(folder, forKey: cachedFolderKey)
        }
        return pipe
    }
}
