#!/usr/bin/env bash
# Removes PTT Dictation and gives the push-to-talk key back. Your settings
# (corrections, voice commands) stay in ~/.config/ptt-dictation.
set -euo pipefail
data=${XDG_DATA_HOME:-$HOME/.local/share}/ptt-dictation
apps=${XDG_DATA_HOME:-$HOME/.local/share}/applications

pid=$(dbus-send --session --print-reply=literal --dest=org.freedesktop.DBus / \
      org.freedesktop.DBus.GetConnectionUnixProcessID string:io.github.PttDictation 2>/dev/null | awk '{print $2}') || true
if [[ -n ${pid:-} ]]; then
    kill "$pid"
    for _ in {1..50}; do kill -0 "$pid" 2>/dev/null || break; sleep .1; done
fi
[[ -x $HOME/.local/bin/ptt-dictation ]] && "$HOME/.local/bin/ptt-dictation" --release-key
rm -f "$HOME/.local/bin/ptt-dictation" "$apps/ptt-dictation.desktop" "$apps/ptt-dictation-keys.desktop" \
      "${XDG_CONFIG_HOME:-$HOME/.config}/autostart/ptt-dictation.desktop"
rm -rf "$data"
echo "Removed."
