#!/usr/bin/env bash
# Installs the whisper-by-pouya skill into ~/.claude/skills/ and (optionally) the app itself.
set -e
SRC="$(cd "$(dirname "$0")" && pwd)/whisper-by-pouya"
DEST="${HOME}/.claude/skills/whisper-by-pouya"
mkdir -p "$DEST"
cp -R "$SRC/." "$DEST/"
echo "Skill installiert -> $DEST"
if [[ "$1" == "--app" ]]; then
  zsh "$DEST/app/setup.sh"
else
  echo "App einrichten: zsh $DEST/app/setup.sh   (oder ./install.sh --app)"
fi
