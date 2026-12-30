#!/usr/bin/env bash
# Installs JL Engine for this person only: no sudo, nothing outside their home folder.
#   ./install.sh              install or update
#   ./install.sh --uninstall  remove it (asks before deleting chats, keys and forged tools)
set -euo pipefail
SRC="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
DATA="${XDG_DATA_HOME:-$HOME/.local/share}"
DEST="$DATA/jl-engine/app"
BIN="$HOME/.local/bin"; DESKTOP="$DATA/applications/jl-engine.desktop"

if [ "${1:-}" = "--uninstall" ]; then
  [ -x "$DEST/jl-engine" ] && "$DEST/jl-engine" --stop || true
  rm -rf "$DEST" "$DESKTOP"; [ -L "$BIN/jl-engine" ] && rm -f "$BIN/jl-engine"
  read -r -p "Also delete your chats, API keys, browser logins and forged tools? [y/N] " yes || true
  [ "${yes:-}" = y ] || [ "${yes:-}" = Y ] && rm -rf "$DATA/jl-engine"
  echo "JL Engine is removed."; exit 0
fi

[ "$(uname -m)" = x86_64 ] || { echo "This build is for 64-bit Intel or AMD PCs (x86_64)."; exit 1; }
echo "Installing JL Engine to $DEST"
if [ -d "$DEST" ]; then
  "$DEST/jl-engine" --stop || true
  # An update replaces the engine's own parts. Keys and chats live elsewhere or are kept.
  rm -rf "$DEST/runtime" "$DEST/depot" "$DEST/python" "$DEST/BYTE" "$DEST/src"
fi
mkdir -p "$DEST" "$BIN" "$(dirname "$DESKTOP")"
cp -a "$SRC/." "$DEST/"
ln -sfn "$DEST/jl-engine" "$BIN/jl-engine"
cat >"$DESKTOP" <<EOF
[Desktop Entry]
Type=Application
Name=JL Engine
Comment=Local-first AI agents
Exec="$DEST/jl-engine"
Icon=$DEST/jl-engine.png
Terminal=false
Categories=Development;Utility;
EOF
echo "Warming up the engine. This takes a minute or two..."
if ! "$DEST/jl-engine" --prepare; then
  echo "JL Engine was copied, but it could not start its engine on this PC."
  echo "The reason is in $DATA/jl-engine/engine.log"; exit 1
fi
echo
echo "Done. Start it from your apps menu (JL Engine), or run: $BIN/jl-engine"
case ":$PATH:" in *":$BIN:"*) ;; *) echo "($BIN isn't on your PATH yet, so use the full path or the menu.)";; esac
