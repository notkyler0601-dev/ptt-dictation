"""Settings, stored as one readable JSON file (the Mac app uses UserDefaults)."""

import copy
import json
import os
import tempfile

from . import paths

DEFAULTS = {
    "hotkey": "right_alt",        # a key of hotkey.CHOICES
    "microphone": "",             # PipeWire source name; empty = system default
    "sounds": True,
    "cleanup": True,
    "cleanup_prompt": "",         # empty = the standard prompt
    "cleanup_in_ram": False,      # run the cleanup model on the processor instead
    "memory_saver_minutes": 15,   # 0 = never unload the cleanup model
    "corrections": [],            # [{"heard": ..., "corrected": ...}]
    "voice_commands": [],         # [{"phrase": ..., "replacement": ..., "press_return": bool}]
    "paste_keys": {},             # per app, e.g. {"some-terminal": "ctrl shift v"}
}


class Settings:
    def __init__(self, path=paths.SETTINGS):
        self._path = path
        self._values = copy.deepcopy(DEFAULTS)
        try:
            stored = json.loads(path.read_text())
        except FileNotFoundError:
            return
        except (OSError, ValueError):
            # A damaged file must not stop dictation, but must not be silently
            # overwritten by the next save either.
            try:
                path.rename(path.with_suffix(".broken.json"))
            except OSError:
                pass
            return
        for key, value in stored.items():
            # Skip values of the wrong type (a typo in a hand-edited file).
            if key not in DEFAULTS or type(value) is type(DEFAULTS[key]):
                self._values[key] = value

    def __getitem__(self, key):
        return self._values[key]

    def __setitem__(self, key, value):
        if self._values.get(key) == value:
            return
        self._values[key] = value
        self._save()

    def _save(self):
        """Write to a temp file, then rename: a crash can't leave half a file."""
        self._path.parent.mkdir(parents=True, exist_ok=True)
        fd, temp = tempfile.mkstemp(dir=self._path.parent, prefix=".settings-")
        with os.fdopen(fd, "w") as file:
            json.dump(self._values, file, indent=2, ensure_ascii=False)
            file.write("\n")
        os.replace(temp, self._path)
