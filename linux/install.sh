#!/usr/bin/env bash
# Installs PTT Dictation for this user. No sudo; everything goes in your home
# folder. Run it again after changing the code: it updates and restarts the app.
#
#   ./install.sh               everything
#   ./install.sh --no-cleanup  without the cleanup model (saves 2.6 GB)
set -euo pipefail
here=$(dirname "$(realpath "$0")")
data=${XDG_DATA_HOME:-$HOME/.local/share}/ptt-dictation
apps=${XDG_DATA_HOME:-$HOME/.local/share}/applications
bin=$HOME/.local/bin
service=io.github.PttDictation

missing=()
for tool in uv cc pw-record pw-play pactl notify-send kwin_wayland kreadconfig6 kwriteconfig6; do
    command -v "$tool" >/dev/null || missing+=("$tool")
done
if ((${#missing[@]})); then
    echo "These programs are needed first: ${missing[*]}" >&2
    exit 1
fi

echo "Python packages…"
[[ -x $data/env/bin/python ]] || uv venv --quiet --managed-python --python 3.13 "$data/env"
uv pip sync --quiet --require-hashes --python "$data/env/bin/python" "$here/requirements.txt"

echo "Program files…"
mkdir -p "$data/bin" "$data/app" "$apps" "$bin"
cc -O2 -Wall -o "$data/bin/ptt-keys" "$here/ptt_keys.c"
rm -rf "$data/app/ptt_dictation"
cp -r "$here/ptt_dictation" "$data/app/ptt_dictation"

cat >"$bin/ptt-dictation" <<EOF
#!/bin/sh
# Installed by ptt-dictation/linux/install.sh
PYTHONPATH="$data/app" exec "$data/env/bin/python" -m ptt_dictation "\$@"
EOF
chmod +x "$bin/ptt-dictation"

cat >"$apps/ptt-dictation.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=PTT Dictation
Comment=Hold a key, speak, and the text appears at the cursor
Exec=$bin/ptt-dictation
Icon=audio-input-microphone
Categories=Utility;
StartupNotify=false
EOF
# This file is what lets the paste helper, and only that, press keys.
cat >"$apps/ptt-dictation-keys.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=PTT Dictation paste helper
Exec=$data/bin/ptt-keys
NoDisplay=true
X-KDE-Wayland-Interfaces=org_kde_kwin_fake_input
EOF
command -v kbuildsycoca6 >/dev/null && kbuildsycoca6 >/dev/null 2>&1 || true

PYTHONPATH="$data/app" "$data/env/bin/python" -m ptt_dictation.models "$@"

# Replace a running copy, so an update takes effect.
pid=$(dbus-send --session --print-reply=literal --dest=org.freedesktop.DBus / \
      org.freedesktop.DBus.GetConnectionUnixProcessID "string:$service" 2>/dev/null | awk '{print $2}') || true
if [[ -n ${pid:-} ]]; then
    kill "$pid"
    for _ in {1..50}; do kill -0 "$pid" 2>/dev/null || break; sleep .1; done
fi
if [[ ${XDG_CURRENT_DESKTOP:-} == *KDE* && -n ${WAYLAND_DISPLAY:-} ]]; then
    systemd-run --user --quiet --collect --unit=ptt-dictation "$bin/ptt-dictation"
    echo "Done. PTT Dictation is running: hold Right Alt, speak, let go."
else
    echo "Done. Start “PTT Dictation” from the app menu in a Plasma (Wayland) session."
fi
