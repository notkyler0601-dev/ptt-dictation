#!/bin/zsh
# Speaks every sentence in sentences.tsv with five macOS voices and writes a
# manifest for asrbench. Synthetic speech is no substitute for a real voice,
# but it is repeatable, and it covers what LibriSpeech does not: product
# names, numbers, short commands and look-alike words.
#
#   tools/make_tts.sh <output-dir>      → <output-dir>/all.tsv
set -e
out=${1:?usage: make_tts.sh <output-dir>}
here=${0:A:h}
mkdir -p "$out"
: > "$out/all.tsv"
while IFS=$'\t' read -r id text; do
  [[ -z "$id" ]] && continue
  for voice in Samantha Daniel Karen Reed Rishi; do
    say -v "$voice" -o "$out/$id-$voice.aiff" "$text"
    printf '%s\t%s\t%s\n' "$id-$voice" "$out/$id-$voice.aiff" "$text" >> "$out/all.tsv"
  done
done < "$here/sentences.tsv"
wc -l "$out/all.tsv"
