"""Puts text at the cursor: swap the clipboard, press paste, put it back."""

import logging
import subprocess
import time

from . import paths
from .clipboard import Clipboard

log = logging.getLogger("paste")

# Terminals use Ctrl+V for something else, so they paste with Shift added.
TERMINALS = {"kitty", "org.kde.konsole", "konsole", "org.kde.yakuake", "yakuake", "alacritty",
             "foot", "footclient", "org.wezfurlong.wezterm", "com.mitchellh.ghostty",
             "org.gnome.terminal", "gnome-terminal-server", "org.gnome.ptyxis", "tilix",
             "xfce4-terminal"}

_MIN_WAIT = 0.4       # the Mac app's delay before the clipboard goes back
_MAX_WAIT = 2.0       # ... but wait this long for an app that is slow to paste


class PasteError(Exception):
    pass


class Paster:
    """Runs on the pipeline thread; every method may block."""

    def __init__(self, clipboard: Clipboard, focus, active_window, custom_keys, keys_clear):
        self._clipboard = clipboard
        self._focus = focus                    # focus(window_id), any thread
        self._active_window = active_window    # () -> id of the active window
        self._custom_keys = custom_keys        # () -> {window class: "ctrl v"}
        self._keys_clear = keys_clear          # waits until Shift, Ctrl... are up

    @property
    def permitted(self) -> bool:
        """KWin only lets our helper press keys once its .desktop file is known."""
        try:
            return subprocess.run([str(paths.KEYS_HELPER), "--check"], timeout=5,
                                  capture_output=True).returncode == 0
        except (OSError, subprocess.SubprocessError):
            return False

    def is_terminal(self, window_class: str) -> bool:
        return window_class in TERMINALS

    def press(self, *keys: str):
        try:
            result = subprocess.run([str(paths.KEYS_HELPER), *keys], timeout=5,
                                    capture_output=True, text=True)
        except (OSError, subprocess.SubprocessError) as error:
            raise PasteError(str(error)) from error
        if result.returncode:
            raise PasteError(result.stderr.strip() or f"code {result.returncode}")

    def paste(self, text: str, window: str, window_class: str):
        self._keys_clear()
        saved = self._clipboard.snapshot()
        self._clipboard.set_text(text, private=True)
        self._return_to(window)
        keys = self._custom_keys().get(window_class) or (
            "ctrl shift v" if self.is_terminal(window_class) else "ctrl v")
        reads = self._clipboard.text_reads
        # On failure the text stays on the clipboard, so nothing is lost and the
        # user can paste it by hand.
        self.press(*keys.split())

        # The app fetches the text in its own time. Taking it away too early would
        # paste the old clipboard instead, so wait until it has been fetched.
        started = time.monotonic()
        while time.monotonic() - started < _MAX_WAIT:
            time.sleep(0.02)
            if time.monotonic() - started >= _MIN_WAIT and self._clipboard.text_reads > reads:
                break
        # If something was copied in the meantime, that is what the user wants now.
        if self._clipboard.is_ours:
            self._clipboard.set(saved)

    def _return_to(self, window: str):
        """Go back to where the user started speaking, if they have moved on."""
        if not window or self._active_window() == window:
            return
        self._focus(window)
        deadline = time.monotonic() + 0.5
        while self._active_window() != window and time.monotonic() < deadline:
            time.sleep(0.01)
        time.sleep(0.05)      # the app itself must notice that it has focus

    def copy_selection(self) -> str | None:
        """The selected text in the active app, by pressing copy. Ctrl+Insert,
        not Ctrl+C: they do the same, but in a terminal Ctrl+C would stop
        whatever is running there."""
        self._keys_clear()
        saved = self._clipboard.snapshot()
        before = self._clipboard.changes
        self.press("ctrl", "insert")
        deadline = time.monotonic() + 0.4
        while self._clipboard.changes == before:
            if time.monotonic() > deadline:
                return None
            time.sleep(0.01)
        copied = self._clipboard.snapshot()
        self._clipboard.set(saved)
        text = copied.get("text/plain;charset=utf-8")
        return text.decode(errors="replace") if text else None
