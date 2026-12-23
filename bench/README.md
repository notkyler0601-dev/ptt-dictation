# bench — speech benchmark for PushToTalk

A command-line harness that runs audio clips through a speech engine and
records what it heard and how long it took. It compiles the app's own
`ParakeetEngine.swift`, `Transcriber.swift` and `Disfluency.swift` (symlinks
in `Sources/asrbench/`), so `asrbench app` measures the code the app ships.

It exists because "which model is better" is only answerable by measuring on
this Mac. The December 2026 switch from Whisper to Parakeet Ultra was decided
here.

## Results (M5 Pro, 24 GB, December 2026)

400 LibriSpeech clips (200 `test-clean`, 200 `test-other`), scored with the
Whisper English text normalizer. WER = word error rate, lower is better.

| engine                           | median latency | clean WER | other WER |
|----------------------------------|---------------:|----------:|----------:|
| Whisper large-v3-turbo (old)     | 636 ms         | 1.80 %    | 3.60 %    |
| **Parakeet Ultra** (new default) | 39 ms          | 1.80 %    | 2.90 %    |
| Parakeet v2                      | 40 ms          | 1.63 %    | 3.39 %    |
| Parakeet Unified                 | 37 ms          | 1.88 %    | 3.05 %    |
| Bark 3.0 Clean                   | 37 ms          | 2.13 %    | 4.32 %    |
| LFM3-Audio-2B                    | 258–303 ms     | 2.62 %    | 5.43 %    |

Loading from disk: Parakeet Ultra 0.2 s, Whisper 0.65 s.

Vocabulary (180 synthetic dictations, 30-term word list): tech names spelled
right 104 of 130 (Whisper 81, Parakeet without vocabulary 62); voice commands
recognized 19 of 20 (Whisper 15); no wrong replacement in those clips or in
the 400 LibriSpeech clips. Whisper returned nothing at all for very short
dictations such as "Yes." and "Send it."

Cutting the audio at the edges (Parakeet Ultra, `test-other`, baseline
2.90 %): cut exactly where the last word ends 3.28 %; 60 ms before it ends
3.48 %; adding digital silence afterwards changes nothing; 200 ms of real
audio after the last word 3.02 %. Hence the app's 0.2 s release tail.

## Cleanup model comparison (December 2026)

Measured with Python `mlx-lm`, 28 dictation-style cases, the app's prompt and
token cap. "Acted on" counts dictated questions or instructions the model
answered or carried out when it should only have cleaned them.

| model (4-bit)                   | 19–28 words | 130+ words | fillers left | acted on (of 7) |
|---------------------------------|------------:|-----------:|-------------:|----------------:|
| **Qwen3-4B-Instruct-2507** (kept) | 0.31 s    | 1.35 s     | 2 cases      | 1               |
| Gemma 4 E2B                     | 0.19 s      | 0.95 s     | 0            | 0               |
| Gemma 4 E4B                     | 0.37 s      | 1.75 s     | 4            | 1               |
| Qwen3.5-4B                      | 0.35 s      | 1.54 s     | 5            | 1               |
| Qwen3.5-2B                      | 0.16 s      | 0.75 s     | 13           | 0               |
| LFM2.5-1.2B-Instruct            | 0.09 s      | 0.35 s     | 4            | 3               |

Qwen3-4B stays: nothing was both faster and as faithful. Gemma 4 E2B is the
only faster one worth a second look, but it rewrites the speaker's wording
("I don't really think the new design works on mobile" became "The new design
does not work on mobile") and needs mlx-swift-lm 3.x.

Qwen3-4B returned already-clean text unchanged every time, which is why the
app now skips the pass when `Disfluency.found` says there is nothing to
clean.

Not adopted, worth knowing: adding a "known terms" sentence to the prompt
fixed misheard names (6 of 6) with no wrong changes, but only when placed in
the middle of the prompt; at the end it made the model obey a dictated
instruction once.

## Running it

```sh
cd bench
swift build -c release

# asrbench <engine> <manifest.tsv> <out.jsonl> [--limit N] [--vocab "a, b"]
.build/release/asrbench app   clips.tsv out/app.jsonl --vocab "Claude, Vercel"
.build/release/asrbench ultra clips.tsv out/ultra.jsonl
WHISPER_FOLDER=<model folder> .build/release/asrbench whisper clips.tsv out/whisper.jsonl

# The app's engine switching, concurrent loads and unload:
.build/release/asrbench switchtest some-clip.wav
# The cleanup pass's "is there anything to clean?" check:
.build/release/asrbench disfluency tools/disfluency.tsv
```

Engines: `app` (the app's ParakeetEngine, vocabulary included), `whisper`,
`ultra`, `v2`, `v3`, `unified`, `bark3`, `bark3clean`, `phonon2`, `lfm3`.
Models download on first use.

A manifest is one clip per line: `id<TAB>path<TAB>reference text`.

## Test data (not in the repo)

- LibriSpeech `test-clean` and `test-other`:
  `https://openslr.elda.org/resources/12/` (the main openslr.org server is
  very slow). Then `python3 tools/mkmanifest.py <LibriSpeech/test-clean> 200 clean200.tsv`.
- Synthetic dictations: `tools/make_tts.sh <dir>` speaks `tools/sentences.tsv`
  with five macOS voices.

## Scoring

```sh
uv run --with jiwer --with whisper-normalizer python tools/score.py out/*.jsonl
python3 tools/vocab_score.py out/ultra-tts.jsonl out/app-tts.jsonl   # baseline first
```

`vocab_score.py` counts tech names spelled right, voice commands recognized,
and harmful changes (a clip the vocabulary made worse than the baseline).
Any change to the thresholds or the `isPlausible` guard in
`ParakeetEngine.swift` should keep harmful changes at 0.
