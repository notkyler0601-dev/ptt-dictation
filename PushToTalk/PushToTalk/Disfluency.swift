import Foundation

/// Answers one question: does this transcript contain anything the cleanup
/// LLM exists to remove?
///
/// The speech model already punctuates and capitalizes, so on a fluent
/// dictation the LLM pass returns its input unchanged — after costing
/// 0.5–2 s (it scales with length) and a small risk of rewording. Looking
/// for the tell-tale marks of disfluent speech first lets fluent
/// dictations skip that pass and paste immediately.
///
/// Deliberately errs toward "yes": a false yes only means the LLM runs as
/// it always did; a false no pastes the words exactly as spoken.
///
/// `nonisolated` because the app target defaults everything to the main
/// actor, and this is pure string work that anything may call.
nonisolated enum Disfluency {
    private static let patterns: [NSRegularExpression] = [
        // Hesitation sounds, however long they were drawn out.
        #"\b(um+|uh+m?|er+m?|ah+|hm+|mm+|mhm|uh-huh)\b"#,
        // Filler phrases. The recognizer sets these off with commas when
        // they are fillers ("it's, like, broken") and not when they carry
        // meaning ("I like it", "do you know him").
        #"(^|[,.;]\s*)(like|you know|i mean|so yeah|well),"#,
        #",\s*(like|you know|i mean)([,.?!]|$)"#,
        // A word, or a run of two or three words, said twice in a row:
        // "the the", "I, I think", "how do I, how do I center it".
        #"\b(\w+(?:\s+\w+){0,2})[,]?\s+\1\b"#,
        // Broken-off starts.
        #"--|—|…|\.\.\."#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    static func found(in text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return patterns.contains { $0.firstMatch(in: text, range: range) != nil }
    }
}
