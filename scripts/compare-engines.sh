#!/bin/bash
# Compares Whisper and Apple's recognizer on your own voice.
#
#   scripts/compare-engines.sh <folder-of-recordings> [--locale en-US] [--vocabulary file.json]
#
# Record a few clips first, e.g. with QuickTime Player (File › New Audio
# Recording, then save) or, with ffmpeg installed, from Terminal:
#   ffmpeg -f avfoundation -i ":0" -ac 1 -ar 16000 clip1.wav    # Ctrl-C to stop
# Include your names ("open the Keel app", "ssh into jupyter") AND ordinary
# sentences that must stay as said ("the other one", "kill the process",
# "Jupiter is a planet"), so you see over-correction too.
#
# Runs the installed app headless (no cleanup model, vocabulary rules on) and
# prints, per file: each engine's raw transcript, the final text, and the time.
# Everything runs on this Mac.
set -euo pipefail

DIR="${1:?usage: scripts/compare-engines.sh <folder> [extra Utter flags]}"
shift
UTTER="${UTTER:-$HOME/Applications/Utter.app/Contents/MacOS/Utter}"
if [ ! -x "$UTTER" ]; then
  echo "Utter isn't installed at $UTTER (run scripts/install.sh, or set UTTER=...)" >&2
  exit 1
fi

shopt -s nullglob nocaseglob
files=("$DIR"/*.wav "$DIR"/*.m4a "$DIR"/*.aiff "$DIR"/*.caf "$DIR"/*.mp3)
if [ ${#files[@]} -eq 0 ]; then
  echo "No audio files in $DIR" >&2
  exit 1
fi

run() {  # engine file -> prints "raw|final|seconds"
  local log final raw seconds
  log="$(mktemp)"
  final="$("$UTTER" --transcribe "$2" --asr "$1" --engine none "${@:3}" 2>"$log" || true)"
  raw="$(sed -n 's/^Utter: raw: *//p' "$log")"
  seconds="$(sed -n 's/^Utter: asr: *[a-z]* in //p' "$log")"
  if [ -z "$raw" ] && [ -z "$final" ]; then raw="(error: $(tail -1 "$log"))"; fi
  rm -f "$log"
  printf '%s|%s|%s' "$raw" "$final" "$seconds"
}

for file in "${files[@]}"; do
  echo "── $(basename "$file")"
  for engine in whisper apple; do
    IFS='|' read -r raw final seconds <<<"$(run "$engine" "$file" "$@")"
    printf '  %-8s %-6s raw:   %s\n' "$engine" "${seconds:-?}" "$raw"
    if [ "$final" != "$raw" ]; then printf '  %-8s %-6s final: %s\n' "" "" "$final"; fi
  done
done
