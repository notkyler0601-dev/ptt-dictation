"""Pure text rules, ported from Disfluency.swift, VoiceCommands.swift and
Corrections.swift. Keep the two versions in step."""

import re
import unicodedata

# --- Is there anything for the cleanup model to remove? ----------------------

# The speech model already punctuates, so on fluent speech the cleanup model
# returns its input unchanged, after a noticeable wait. Looking for the marks of
# disfluent speech first lets fluent dictations skip it. Errs toward "yes": a
# false yes only costs time, a false no pastes the words exactly as spoken.
_DISFLUENT = [re.compile(p, re.IGNORECASE) for p in (
    # Hesitation sounds, however long they were drawn out.
    r"\b(um+|uh+m?|er+m?|ah+|hm+|mm+|mhm|uh-huh)\b",
    # Filler phrases. Commas mark them as fillers ("it's, like, broken") rather
    # than words that carry meaning ("I like it").
    r"(^|[,.;]\s*)(like|you know|i mean|so yeah|well),",
    r",\s*(like|you know|i mean)([,.?!]|$)",
    # A word, or two or three words, said twice in a row.
    r"\b(\w+(?:\s+\w+){0,2})[,]?\s+\1\b",
    # Broken-off starts.
    r"--|—|…|\.\.\.",
)]


def is_disfluent(text: str) -> bool:
    return any(p.search(text) for p in _DISFLUENT)


# --- Voice commands ----------------------------------------------------------


def normalize(text: str) -> str:
    """Case and punctuation removed: "CD Downloads." matches "cd downloads"."""
    kept = (c if unicodedata.category(c)[0] in "LN" else " " for c in text.lower())
    return " ".join("".join(kept).split())


def match_command(transcript: str, commands: list[dict]) -> dict | None:
    """Exact match after normalizing. Predictable beats clever for something
    that can run commands."""
    spoken = normalize(transcript)
    if not spoken:
        return None
    for command in commands:
        if command.get("replacement") and normalize(command.get("phrase", "")) == spoken:
            return command
    return None


# --- Learned corrections -----------------------------------------------------


def apply_corrections(text: str, corrections: list[dict]) -> str:
    """Replace every stored mishearing. Longest first, so a short rule can't eat
    part of a longer one; whole words only, so "cat" leaves "catalog" alone."""
    for rule in sorted(corrections, key=lambda r: -len(r.get("heard", ""))):
        if rule.get("heard"):
            pattern = r"\b" + re.escape(rule["heard"]) + r"\b"
            # A function, so backslashes in the replacement stay literal.
            text = re.sub(pattern, lambda _: rule.get("corrected", ""), text, flags=re.IGNORECASE)
    return text


def trim_punctuation(text: str) -> str:
    start, end = 0, len(text)
    while start < end and unicodedata.category(text[start])[0] == "P":
        start += 1
    while end > start and unicodedata.category(text[end - 1])[0] == "P":
        end -= 1
    return text[start:end]


def extract_corrections(original: str, edited: str) -> list[dict]:
    """Learn from the user's edit of a transcript.

    A word-level diff (longest common subsequence): unchanged words anchor the
    alignment, and each run of words replaced between two anchors becomes one
    heard -> corrected pair. Pure insertions and deletions are the user editing
    their prose, not the recognizer mishearing, so they teach nothing."""
    a, b = original.split(), edited.split()
    if not a or not b or a == b:
        return []
    # lcs[i][j] = length of the common subsequence of a[i:] and b[j:]
    lcs = [[0] * (len(b) + 1) for _ in range(len(a) + 1)]
    for i in range(len(a) - 1, -1, -1):
        for j in range(len(b) - 1, -1, -1):
            lcs[i][j] = lcs[i + 1][j + 1] + 1 if a[i] == b[j] else max(lcs[i + 1][j], lcs[i][j + 1])

    pairs, heard_run, corrected_run = [], [], []

    def flush():
        heard = trim_punctuation(" ".join(heard_run))
        corrected = trim_punctuation(" ".join(corrected_run))
        if heard and corrected and heard != corrected:
            pairs.append({"heard": heard, "corrected": corrected})
        heard_run.clear()
        corrected_run.clear()

    i = j = 0
    while i < len(a) and j < len(b):
        if a[i] == b[j]:
            flush()
            i, j = i + 1, j + 1
        elif lcs[i + 1][j] >= lcs[i][j + 1]:
            heard_run.append(a[i])
            i += 1
        else:
            corrected_run.append(b[j])
            j += 1
    heard_run += a[i:]
    corrected_run += b[j:]
    flush()
    return pairs


def merge_corrections(existing: list[dict], learned: list[dict]) -> list[dict]:
    """Add new rules; fixing the same mishearing again replaces the old rule."""
    merged = [dict(rule) for rule in existing]
    for pair in learned:
        for rule in merged:
            if rule.get("heard", "").lower() == pair["heard"].lower():
                rule["corrected"] = pair["corrected"]
                break
        else:
            merged.append(pair)
    return merged
