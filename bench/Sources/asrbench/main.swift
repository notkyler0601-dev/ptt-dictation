import CoreML
import FluidAudio
import Foundation
@preconcurrency import WhisperKit

// usage: asrbench <engine> <manifest.tsv> <out.jsonl> [--limit N] [--vocab "a, b"]
//   manifest lines: <id>\t<audio path>\t<reference text>
//   engines: whisper | v2 | v3 | ultra | bark3 | bark3clean | phonon2 | unified | lfm3

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

func now() -> Double { CFAbsoluteTimeGetCurrent() }

protocol Engine {
    func transcribe(_ samples: [Float]) async throws -> String
}

struct WhisperEngine: Engine {
    let pipe: WhisperKit
    let promptTokens: [Int]?
    init(vocab: [String]) async throws {
        // Mirrors the app's Transcriber as it was before Parakeet: same
        // model, prewarm, default decoding options, vocabulary as
        // promptTokens — which is how the empty-transcript bug was found
        // (run with --vocab to see it; WHISPER_FILTER=1 drops special
        // tokens from the prompt, which does not help).
        let config = WhisperKitConfig(model: "large-v3-v20240930", prewarm: true)
        if let folder = ProcessInfo.processInfo.environment["WHISPER_FOLDER"] {
            config.modelFolder = folder
        }
        pipe = try await WhisperKit(config)
        if !vocab.isEmpty, let tokenizer = pipe.tokenizer {
            let raw = tokenizer.encode(text: " " + vocab.joined(separator: ", "))
            let filtered = raw.filter { $0 < tokenizer.specialTokens.specialTokenBegin }
            promptTokens = ProcessInfo.processInfo.environment["WHISPER_FILTER"] == "1" ? filtered : raw
        } else {
            promptTokens = nil
        }
    }
    func transcribe(_ samples: [Float]) async throws -> String {
        var options = DecodingOptions()
        options.promptTokens = promptTokens
        let results = try await pipe.transcribe(audioArray: samples, decodeOptions: options)
        return results.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

final class TdtEngine: Engine {
    let asr: AsrManager
    let layers: Int
    var boost: VocabularyBoostingSession?
    init(version: AsrModelVersion, vocab: [String], dictationThresholds: Bool) async throws {
        let models = try await AsrModels.downloadAndLoad(version: version)
        asr = AsrManager(config: .default)
        try await asr.loadModels(models)
        layers = await asr.decoderLayerCount
        if !vocab.isEmpty {
            let ctc = try await CtcModels.downloadAndLoad(variant: .ctc110m)
            // "Term=alias1|alias2" attaches known mishearings as aliases.
            let terms = vocab.map { entry -> CustomVocabularyTerm in
                let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
                let aliases = parts.count > 1 ? parts[1].split(separator: "|").map(String.init) : nil
                return CustomVocabularyTerm(text: parts[0], aliases: aliases)
            }
            let env = ProcessInfo.processInfo.environment
            var thresholds: VocabularyBoostingSession.Thresholds =
                dictationThresholds ? .init(cbw: 0, minSimilarity: 0.7) : .default
            if let cbw = env["VOCAB_CBW"].flatMap(Float.init) { thresholds.cbw = cbw }
            if let sim = env["VOCAB_SIM"].flatMap(Float.init) { thresholds.minSimilarity = sim }
            let rescueSim = env["VOCAB_RESCUE_SIM"].flatMap(Float.init)
            let config = VocabularyRescorer.Config(
                spotterRescueMinSimilarity: rescueSim ?? 0.30,
                spotterRescueMultiWordMinSimilarity: max(rescueSim ?? 0.50, 0.50),
                spotterRescueEnabled: env["VOCAB_RESCUE"] != "0")
            boost = try await VocabularyBoostingSession(
                vocabulary: CustomVocabularyContext(terms: terms), ctcModels: ctc,
                config: config, thresholds: thresholds)
        }
    }
    func transcribe(_ samples: [Float]) async throws -> String {
        var state = TdtDecoderState.make(decoderLayers: layers)
        let result = try await asr.transcribe(samples, decoderState: &state)
        var text = result.text
        if let boost, let timings = result.tokenTimings,
           let out = await boost.rescore(text: text, tokenTimings: timings, audioSamples: samples),
           out.wasModified {
            text = out.text
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct UnifiedEngine: Engine {
    let asr: UnifiedAsrManager
    init() async throws {
        asr = UnifiedAsrManager()
        try await asr.loadModels()
    }
    func transcribe(_ samples: [Float]) async throws -> String {
        try await asr.transcribe(samples).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct Lfm3Engine: Engine {
    let manager: LFM3AudioManager
    init() async throws {
        manager = try await LFM3AudioManager.downloadAndLoad(includeSpeech: false)
    }
    func transcribe(_ samples: [Float]) async throws -> String {
        try await manager.transcribe(samples, language: "English").text
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The app's own engine (symlinked source), so the benchmark exercises the
/// exact code that ships, vocabulary guard included.
struct AppEngine: Engine {
    let engine = ParakeetEngine()
    let terms: [String]
    init(vocab: [String]) async throws {
        terms = vocab
        try await engine.load(progress: { _ in })
        await engine.prepare(vocabulary: terms)
    }
    func transcribe(_ samples: [Float]) async throws -> String {
        try await engine.transcribe(samples, vocabulary: terms)
    }
}

func makeEngine(_ name: String, vocab: [String]) async throws -> Engine {
    let dictation = ProcessInfo.processInfo.environment["VOCAB_DICTATION"] == "1"
    switch name {
    case "app": return try await AppEngine(vocab: vocab)
    case "whisper": return try await WhisperEngine(vocab: vocab)
    case "v2": return try await TdtEngine(version: .v2, vocab: vocab, dictationThresholds: dictation)
    case "v3": return try await TdtEngine(version: .v3, vocab: vocab, dictationThresholds: dictation)
    case "ultra": return try await TdtEngine(version: .ultra, vocab: vocab, dictationThresholds: dictation)
    case "bark3": return try await TdtEngine(version: .bark3, vocab: vocab, dictationThresholds: dictation)
    case "bark3clean": return try await TdtEngine(version: .bark3Clean, vocab: vocab, dictationThresholds: dictation)
    case "phonon2": return try await TdtEngine(version: .phonon2, vocab: vocab, dictationThresholds: dictation)
    case "unified": return try await UnifiedEngine()
    case "lfm3": return try await Lfm3Engine()
    default: fatalError("unknown engine \(name)")
    }
}

/// Exercises the app's Transcriber through engine switches, concurrent
/// loads and an unload — the state machine a benchmark run never touches.
func switchTest(clipPath: String) async throws {
    let defaults = UserDefaults.standard
    if let folder = ProcessInfo.processInfo.environment["WHISPER_FOLDER"] {
        defaults.set(folder, forKey: "whisperModelFolder")
    }
    let samples = try AudioConverter().resampleAudioFile(URL(fileURLWithPath: clipPath))
    let transcriber = Transcriber()
    func step(_ name: String, _ body: () async throws -> String) async {
        let start = now()
        do {
            let text = try await body()
            print(String(format: "%@ [%.2fs] %@", name, now() - start, text.isEmpty ? "EMPTY!" : text))
        } catch {
            print("\(name) FAILED: \(error)")
        }
    }

    defaults.set("parakeet", forKey: Prefs.speechEngine)
    await step("1 parakeet, 2 warm-loads + transcribe at once") {
        async let a: Void = transcriber.warmLoad(vocabulary: ["Claude"])
        async let b: Void = transcriber.warmLoad()
        async let c = transcriber.transcribe(samples, vocabulary: ["Claude"])
        _ = try await (a, b)
        return try await c
    }
    defaults.set("whisper", forKey: Prefs.speechEngine)
    await step("2 switched to whisper") { try await transcriber.transcribe(samples) }
    await step("3 whisper again (warm)") { try await transcriber.transcribe(samples) }
    defaults.set("parakeet", forKey: Prefs.speechEngine)
    await step("4 switched back to parakeet") { try await transcriber.transcribe(samples, vocabulary: ["Claude"]) }
    await step("5 flip to whisper and back mid-load") {
        defaults.set("whisper", forKey: Prefs.speechEngine)
        async let a = transcriber.transcribe(samples)
        try await Task.sleep(nanoseconds: 100_000_000)
        defaults.set("parakeet", forKey: Prefs.speechEngine)
        async let b = transcriber.transcribe(samples)
        let (x, y) = try await (a, b)
        return x.isEmpty || y.isEmpty ? "" : "both returned: \(y)"
    }
    await transcriber.unload()
    await step("6 after unload") { try await transcriber.transcribe(samples) }
    await step("7 warm again") { try await transcriber.transcribe(samples) }
    defaults.removeObject(forKey: Prefs.speechEngine)
    print(String(format: "footprint %.0f MB", footprintMB()))
}

let args = CommandLine.arguments
if args.count == 3, args[1] == "disfluency" {
    // Lines of "<expected 0|1>\t<text>"; prints the misclassified ones.
    var wrong = 0, total = 0
    for line in try String(contentsOfFile: args[2], encoding: .utf8).split(separator: "\n") {
        let parts = line.split(separator: "\t", maxSplits: 1)
        guard parts.count == 2 else { continue }
        total += 1
        let got = Disfluency.found(in: String(parts[1]))
        if got != (parts[0] == "1") { wrong += 1; print("WRONG (got \(got)):", parts[1]) }
    }
    print("disfluency check: \(total - wrong)/\(total) correct")
    exit(0)
}
if args.count == 3, args[1] == "switchtest" {
    try await switchTest(clipPath: args[2])
    exit(0)
}
guard args.count >= 4 else {
    print("usage: asrbench <engine> <manifest.tsv> <out.jsonl> [--limit N] [--vocab \"a, b\"]")
    exit(2)
}
let engineName = args[1]
var limit = Int.max
var vocab: [String] = []
var i = 4
while i < args.count {
    if args[i] == "--limit", i + 1 < args.count { limit = Int(args[i + 1]) ?? limit; i += 1 }
    if args[i] == "--vocab", i + 1 < args.count {
        vocab = args[i + 1].split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        i += 1
    }
    i += 1
}

let manifest = try String(contentsOfFile: args[2], encoding: .utf8)
    .split(separator: "\n").prefix(limit).map { line -> (String, String, String) in
        let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
        return (String(parts[0]), String(parts[1]), parts.count > 2 ? String(parts[2]) : "")
    }

let loadStart = now()
let engine = try await makeEngine(engineName, vocab: vocab)
let loadSeconds = now() - loadStart
FileHandle.standardError.write("[\(engineName)] loaded in \(String(format: "%.2f", loadSeconds))s, footprint \(Int(footprintMB())) MB\n".data(using: .utf8)!)

let converter = AudioConverter()

/// Simulates a push-to-talk recording: cut the clip `keepMs` after the last
/// (and/or before the first) audible 20 ms frame, as if the key went down or
/// up right at the edge of speech, then optionally pad with digital silence.
func edgeCut(_ x: [Float], env: [String: String]) -> [Float] {
    var samples = x
    let frame = 320
    func rms(_ i: Int) -> Float {
        let slice = samples[i..<min(i + frame, samples.count)]
        return (slice.reduce(0) { $0 + $1 * $1 } / Float(slice.count)).squareRoot()
    }
    let starts = Array(stride(from: 0, to: max(samples.count - frame, 1), by: frame))
    let levels = starts.map(rms)
    let loud = levels.sorted()[Int(Double(levels.count) * 0.95)]
    let threshold = loud * 0.08
    if let keep = env["TAIL_KEEP_MS"].flatMap(Int.init),
       let last = levels.lastIndex(where: { $0 > threshold }) {
        let end = min(samples.count, starts[last] + frame + keep * 16)
        samples = Array(samples[..<end])
    }
    if let keep = env["HEAD_KEEP_MS"].flatMap(Int.init),
       let first = levels.firstIndex(where: { $0 > threshold }) {
        let begin = max(0, starts[first] - keep * 16)
        samples = Array(samples[begin...])
    }
    if let pad = env["TAIL_PAD_MS"].flatMap(Int.init) {
        samples += [Float](repeating: 0, count: pad * 16)
    }
    if let pad = env["HEAD_PAD_MS"].flatMap(Int.init) {
        samples = [Float](repeating: 0, count: pad * 16) + samples
    }
    return samples
}

// Decode all audio up front so timings cover inference only.
let environment = ProcessInfo.processInfo.environment
var clips: [(String, [Float], String)] = []
for (id, path, ref) in manifest {
    let raw = try converter.resampleAudioFile(URL(fileURLWithPath: path))
    clips.append((id, edgeCut(raw, env: environment), ref))
}

// First call after load pays one-time graph specialization; report it
// separately (it is what a post-reload dictation feels).
let firstStart = now()
_ = try await engine.transcribe(clips[0].1)
let firstSeconds = now() - firstStart

FileManager.default.createFile(atPath: args[3], contents: nil)
let out = FileHandle(forWritingAtPath: args[3])!
var totalAudio = 0.0, totalTime = 0.0
var latencies: [Double] = []
for (id, samples, ref) in clips {
    let dur = Double(samples.count) / 16_000
    let start = now()
    let hyp = try await engine.transcribe(samples)
    let latency = now() - start
    totalAudio += dur; totalTime += latency; latencies.append(latency)
    let row: [String: Any] = [
        "engine": engineName, "id": id, "dur": dur, "latency": latency, "hyp": hyp, "ref": ref,
    ]
    out.write(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]))
    out.write("\n".data(using: .utf8)!)
}
latencies.sort()
let summary: [String: Any] = [
    "engine": engineName, "summary": true, "load_s": loadSeconds, "first_call_s": firstSeconds,
    "clips": clips.count, "audio_s": totalAudio, "time_s": totalTime,
    "rtfx": totalAudio / max(totalTime, 1e-9),
    "latency_median": latencies[latencies.count / 2],
    "latency_p95": latencies[min(latencies.count - 1, Int(Double(latencies.count) * 0.95))],
    "latency_max": latencies.last ?? 0,
    "footprint_mb": footprintMB(),
]
out.write(try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]))
out.write("\n".data(using: .utf8)!)
print(String(data: try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys, .prettyPrinted]), encoding: .utf8)!)
