#!/bin/bash
# Downloads the Whisper speech model once (about 1.6 GB). Utter itself never
# downloads anything: it only loads the model from the folder below.
#
#   scripts/download-whisper.sh                       # large-v3-turbo (default)
#   scripts/download-whisper.sh <whisperkit-variant>  # e.g. openai_whisper-large-v3-v20240930_626MB
#
# Model: Core ML build of OpenAI Whisper from argmaxinc/whisperkit-coreml, plus
# the tokenizer from openai/whisper-large-v3. Files go to
# ~/Library/Application Support/Utter/Whisper/<variant>/. Delete that folder to remove it.
set -euo pipefail

VARIANT="${1:-openai_whisper-large-v3-v20240930_turbo}"
MODEL_REPO="argmaxinc/whisperkit-coreml"
TOKENIZER_REPO="openai/whisper-large-v3"
DEST="$HOME/Library/Application Support/Utter/Whisper/$VARIANT"

mkdir -p "$DEST"
echo "Downloading $MODEL_REPO/$VARIANT to $DEST"

# Every file under the variant's folder, including the nested .mlmodelc bundles.
FILES="$(curl -fsSL "https://huggingface.co/api/models/$MODEL_REPO/tree/main/$VARIANT?recursive=true" | python3 -c '
import json, sys
for item in json.load(sys.stdin):
    if item["type"] == "file":
        print(item["path"])
')"
if [ -z "$FILES" ]; then
  echo "No files found for $VARIANT in $MODEL_REPO" >&2
  exit 1
fi

for path in $FILES; do
  relative="${path#"$VARIANT"/}"
  echo "  $relative"
  mkdir -p "$DEST/$(dirname "$relative")"
  # -C - resumes a partial download.
  curl -fL --retry 3 -C - --progress-bar -o "$DEST/$relative" "https://huggingface.co/$MODEL_REPO/resolve/main/$path"
done

for file in tokenizer.json tokenizer_config.json special_tokens_map.json added_tokens.json vocab.json merges.txt normalizer.json; do
  echo "  $file"
  curl -fL --retry 3 -C - --progress-bar -o "$DEST/$file" "https://huggingface.co/$TOKENIZER_REPO/resolve/main/$file" \
    || echo "    (not available, skipped)"
done

for required in MelSpectrogram.mlmodelc AudioEncoder.mlmodelc TextDecoder.mlmodelc config.json tokenizer.json tokenizer_config.json; do
  if [ ! -e "$DEST/$required" ]; then
    echo "Missing $required: the download is incomplete. Run this script again to resume." >&2
    exit 1
  fi
done

echo "Done. Utter uses Whisper by default (menu › Speech Engine). Restart Utter if it's running."
