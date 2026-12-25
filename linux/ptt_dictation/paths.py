"""Where things live. Everything is inside the home folder; nothing needs sudo."""

import os
from pathlib import Path


def _xdg(variable: str, fallback: str) -> Path:
    return Path(os.environ.get(variable) or Path.home() / fallback)


DATA = _xdg("XDG_DATA_HOME", ".local/share") / "ptt-dictation"
CONFIG = _xdg("XDG_CONFIG_HOME", ".config") / "ptt-dictation"
RUNTIME = _xdg("XDG_RUNTIME_DIR", ".cache") / "ptt-dictation"

SETTINGS = CONFIG / "settings.json"
SPEECH_MODEL = DATA / "models" / "parakeet-ultra"
CLEANUP_MODEL = DATA / "models" / "cleanup" / "Qwen3-4B-Instruct-2507-Q4_K_M.gguf"
LLAMA = DATA / "llama"
KEYS_HELPER = DATA / "bin" / "ptt-keys"
AUTOSTART = _xdg("XDG_CONFIG_HOME", ".config") / "autostart" / "ptt-dictation.desktop"
LAUNCHER = _xdg("XDG_DATA_HOME", ".local/share") / "applications" / "ptt-dictation.desktop"
