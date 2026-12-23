import Foundation
import os
@preconcurrency import FluidAudio

/// Parakeet Ultra speech recognition (FluidAudio, Core ML).
///
/// Why this replaced Whisper as the default — measured on this Mac
/// (M5 Pro) with `bench/`, 400 LibriSpeech clips:
///   - speed: ~40 ms per dictation vs ~640 ms for Whisper large-v3-turbo;
///   - accuracy: 2.3 % word errors vs 2.6 % (2.9 % vs 3.6 % on the harder
///     half), and it does not drop very short utterances ("Yes.") the way
///     Whisper does;
///   - it runs on the Neural Engine, not the GPU, so a busy GPU (Ollama)
///     can no longer stall a dictation for seconds;
///   - ~150 MB resident instead of ~1.5 GB, so it never needs unloading.
///
/// Parakeet is a *transducer*, not a text-prompted decoder like Whisper:
/// there is no prompt to bias with a word list. Vocabulary works
/// differently here — after transcription, a second small model (Parakeet
/// CTC 110M) scores each vocabulary term against the audio, and a term
/// replaces the words that were heard only when it matches the sound
/// better than they do. The vocabulary is a plain list of correct
/// spellings. The library can also take known mishearings per term
/// ("aliases"), but feeding it the corrections table that way made it
/// rewrite real words in testing ("blood clot" → "blood Claude"), so the
/// corrections stay what they were: exact find-and-replace afterwards.
///
/// An `actor` for the same reasons as Transcriber: serialized access, and
/// it opts out of the app target's default MainActor isolation.
actor ParakeetEngine {
    static let version: AsrModelVersion = .ultra
    static let displayName = "Parakeet Ultra"

    enum EngineError: Error {
        case notLoaded
    }

    private static let log = Logger(
        subsystem: "Kyler-Zheng.PushToTalk", category: "parakeet")

    private var asr: AsrManager?
    private var decoderLayers = 2

    /// The vocabulary model, loaded on first use and kept. `ctcLoading`
    /// is the usual latch so a prewarm and a dictation can't both load it.
    private var ctcModels: CtcModels?
    private var ctcLoading: Task<CtcModels, Error>?
    /// Boosting sessions are built per term list (tokenizing the terms
    /// takes a moment); the list rarely changes, so keep the last few.
    private var sessions: [[String]: VocabularyBoostingSession] = [:]

    var isLoaded: Bool { asr != nil }

    /// First run downloads ~630 MB from Hugging Face and compiles it for
    /// the Neural Engine (about half a minute); after that it loads from
    /// `~/Library/Application Support/FluidAudio` in ~0.2 s and never
    /// touches the network — `downloadAndLoad` returns the local copy
    /// without a hub round-trip when the files are present.
    func load(progress: @escaping @Sendable (Double) -> Void) async throws {
        if asr != nil { return }
        let started = Date()
        let models = try await AsrModels.downloadAndLoad(
            version: Self.version,
            progressHandler: { progress($0.fractionCompleted) })
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        decoderLayers = await manager.decoderLayerCount
        asr = manager
        Self.log.notice("parakeet loaded in \(Date().timeIntervalSince(started), format: .fixed(precision: 2))s")
    }

    /// Loads the vocabulary model and builds the session for `vocabulary`
    /// ahead of time, so the first dictation doesn't pay for either.
    func prepare(vocabulary: [String]) async {
        guard !vocabulary.isEmpty else { return }
        _ = await session(for: vocabulary)
    }

    func transcribe(_ samples: [Float], vocabulary: [String]) async throws -> String {
        guard let asr else { throw EngineError.notLoaded }
        // The model refuses clips under 0.3 s; the app discards those too.
        guard samples.count >= ASRConstants.minimumRequiredSamples(forSampleRate: 16_000)
        else { return "" }

        // Fresh decoder state per dictation: each one is its own utterance,
        // nothing should carry over from the previous one.
        var state = TdtDecoderState.make(decoderLayers: decoderLayers)
        let result = try await asr.transcribe(samples, decoderState: &state)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !text.isEmpty, !vocabulary.isEmpty,
              let timings = result.tokenTimings, !timings.isEmpty
        else { return text }
        return await boost(text, timings: timings, samples: samples, vocabulary: vocabulary)
    }

    func unload() async {
        await asr?.cleanup()
        asr = nil
        ctcModels = nil
        ctcLoading = nil
        sessions = [:]
    }

    // MARK: - Vocabulary

    /// How eagerly a term may replace what was heard. Tuned with `bench/`
    /// on 130 synthetic dictations + 400 LibriSpeech clips:
    ///   - `cbw` 3: the head start a term gets over the heard words when
    ///     their fit to the audio is compared (library default 4.5);
    ///   - `minSimilarity` 0.65: how alike the spellings must be before a
    ///     term is even considered ("Versal"/"Vercel" = 0.67 passes,
    ///     "suppose"/"Supabase" = 0.63 does not);
    ///   - rescue off: the library's sound-only rescue pass rewrote short
    ///     dictations wholesale ("Yes." → "Next.js.").
    /// Result with a 30-term list: 104 of 130 tech names right (Whisper: 81,
    /// Parakeet alone: 62), and no wrong replacement in the 400 clips of
    /// ordinary speech or the look-alike sentences ("push the code").
    private static let thresholds = VocabularyBoostingSession.Thresholds(
        cbw: 3.0, minSimilarity: 0.65)
    private static let rescorerConfig = VocabularyRescorer.Config(
        spotterRescueEnabled: false)

    private func boost(
        _ text: String, timings: [TokenTiming], samples: [Float], vocabulary: [String]
    ) async -> String {
        var terms = vocabulary
        // At most a few rounds: a round that rejects a replacement drops
        // that term and rescoring runs again without it (~10 ms).
        for _ in 0..<3 {
            guard !terms.isEmpty, let session = await session(for: terms),
                  let output = await session.rescore(
                      text: text, tokenTimings: timings, audioSamples: samples),
                  output.wasModified
            else { return text }

            let rejected = output.replacements.filter { replacement in
                guard replacement.shouldReplace, let term = replacement.replacementWord
                else { return false }
                return !Self.isPlausible(heard: replacement.originalWord, term: term)
            }
            if rejected.isEmpty { return output.text }

            let banned = Set(rejected.compactMap { $0.replacementWord.map(Self.squash) })
            let before = terms.count
            terms.removeAll { banned.contains(Self.squash($0)) }
            // Couldn't identify the offending term: keep what was heard
            // rather than accept a replacement we just judged wrong.
            if terms.count == before { return text }
        }
        return text
    }

    /// A last check on replacements the rescorer wants to make. It compares
    /// sounds, so a term that *contains* a real word can swallow it: "code"
    /// became "Xcode" and "Claude to fix" became "Claude Code fix" in
    /// testing. A wrong replacement of a correctly heard word is worse than
    /// a missed name, so these are refused:
    ///   - growing a heard word into a longer term that contains it, or
    ///     shrinking it to a term inside it;
    ///   - replacing a word of one or two letters;
    ///   - for multi-word terms, replacing leftover words that look nothing
    ///     like the term's leftover words ("to" vs "Code").
    /// Pure spacing/case/punctuation fixes ("next JS" → "Next.js") pass.
    static func isPlausible(heard: String, term: String) -> Bool {
        let heardSquashed = squash(heard), termSquashed = squash(term)
        if heardSquashed == termSquashed { return true }
        guard heardSquashed.count >= 3, !termSquashed.isEmpty else { return false }
        if termSquashed.contains(heardSquashed) || heardSquashed.contains(termSquashed) {
            return false
        }

        var heardWords = words(heard)
        var termWords = words(term)
        guard heardWords.count > 1 || termWords.count > 1 else { return true }
        // Words both sides share are anchors, not what is being replaced.
        for word in termWords {
            if let index = heardWords.firstIndex(of: word) {
                heardWords.remove(at: index)
                termWords.remove(at: termWords.firstIndex(of: word)!)
            }
        }
        let heardRest = heardWords.joined(), termRest = termWords.joined()
        guard heardRest.count >= 3, !termRest.isEmpty else { return false }
        return similarity(heardRest, termRest) >= 0.4
    }

    /// Lowercased letters and digits only: "Next.js" and "next JS" compare
    /// equal.
    static func squash(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            .map(String.init)
    }

    /// 1 − (edit distance ÷ longer length): 1 for identical strings, 0 for
    /// nothing in common.
    static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(a), y = Array(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        var previous = Array(0...y.count)
        for i in 1...x.count {
            var current = [i] + [Int](repeating: 0, count: y.count)
            for j in 1...y.count {
                current[j] = min(
                    previous[j] + 1, current[j - 1] + 1,
                    previous[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            previous = current
        }
        return 1 - Double(previous[y.count]) / Double(max(x.count, y.count))
    }

    private func session(for terms: [String]) async -> VocabularyBoostingSession? {
        if let cached = sessions[terms] { return cached }
        do {
            let models = try await loadedCtcModels()
            let context = CustomVocabularyContext(
                terms: terms.map { CustomVocabularyTerm(text: $0) })
            let session = try await VocabularyBoostingSession(
                vocabulary: context, ctcModels: models,
                config: Self.rescorerConfig, thresholds: Self.thresholds)
            if sessions.count >= 4 { sessions.removeAll() }
            sessions[terms] = session
            return session
        } catch {
            // Vocabulary is an extra; a failure here (e.g. offline before
            // its model was ever downloaded) must never cost a dictation.
            Self.log.error("vocabulary unavailable: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// ~100 MB, downloaded the first time a vocabulary is in use.
    private func loadedCtcModels() async throws -> CtcModels {
        if let ctcModels { return ctcModels }
        if ctcLoading == nil {
            ctcLoading = Task { try await CtcModels.downloadAndLoad(variant: .ctc110m) }
        }
        do {
            let models = try await ctcLoading!.value
            ctcModels = models
            return models
        } catch {
            ctcLoading = nil
            throw error
        }
    }
}
