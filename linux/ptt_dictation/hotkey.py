"""The push-to-talk key: seeing it held, and choosing which key it is.

On Wayland an app cannot watch the keyboard, and the usual workaround (reading
/dev/input as a member of the "input" group) lets every program see everything
you type, passwords included. KWin offers something much narrower: it tells
programs whether Shift, Ctrl, Alt, Meta and AltGr are down, and nothing else.

That list has no left and right, so "right Alt" needs one more step: a standard
keyboard option turns that key into AltGr, which on a US keyboard does nothing.
Two gains: left Alt keeps working normally, and holding the key no longer opens
the menu bar in apps such as Firefox, which would swallow the paste."""

import logging
import subprocess

from PySide6.QtCore import QObject, QSocketNotifier, QTimer, Signal
from pywayland.client import Display

from .protocol.keystate import OrgKdeKwinKeystate

log = logging.getLogger("hotkey")

# setting value -> (label, keyboard option that turns the key into AltGr)
CHOICES = {
    "right_alt": ("Right Alt", "lv3:ralt_switch"),
    "right_ctrl": ("Right Ctrl", "lv3:switch"),
    "menu": ("Menu key", "lv3:menu_switch"),
    "right_meta": ("Right Meta (Windows key)", "lv3:rwin_switch"),
    "caps_lock": ("Caps Lock", "lv3:caps_switch"),
}
_OURS = {option for _, option in CHOICES.values()}


def _read_option(key: str) -> str:
    return subprocess.run(
        ["kreadconfig6", "--file", "kxkbrc", "--group", "Layout", "--key", key],
        capture_output=True, text=True, timeout=5).stdout.strip()


def _write_option(key: str, value: str | None):
    # --notify is what makes KWin apply it right away instead of at next login.
    subprocess.run(["kwriteconfig6", "--notify", "--file", "kxkbrc", "--group", "Layout",
                    "--key", key] + (["--delete"] if value is None else [value]),
                   check=True, timeout=5)


def set_key(choice: str | None):
    """Make `choice` the push-to-talk key, or None to give all keys back.
    Other keyboard options the user has set are left as they are."""
    current = [o for o in _read_option("Options").split(",") if o]
    wanted = [o for o in current if o not in _OURS]
    if choice is not None:
        wanted.append(CHOICES[choice][1])
    if wanted == current:
        return
    if wanted:
        # KWin ignores "Options" unless this is on.
        if _read_option("ResetOldOptions") != "true":
            _write_option("ResetOldOptions", "true")
        _write_option("Options", ",".join(wanted))
    else:
        _write_option("Options", None)
        _write_option("ResetOldOptions", None)
    log.info("keyboard options are now %s", wanted or "empty")


class WaylandConnection(QObject):
    """One connection to KWin, served by Qt's event loop. Shared by the hotkey
    and the overlay."""

    lost = Signal()

    def __init__(self):
        super().__init__()
        self.display = Display()
        self.display.connect()
        self.registry = self.display.get_registry()
        self._globals = {}
        self.registry.dispatcher["global"] = self._on_global
        self.display.roundtrip()
        self._notifier = QSocketNotifier(self.display.get_fd(), QSocketNotifier.Type.Read, self)
        self._notifier.activated.connect(self._readable)

    def _on_global(self, _registry, name, interface, version):
        self._globals[interface] = (name, version)

    def bind(self, interface, version: int):
        """None if KWin doesn't offer it in at least this version."""
        name, offered = self._globals.get(interface.name, (None, 0))
        return self.registry.bind(name, interface, version) if offered >= version else None

    def _readable(self):
        try:
            self.display.dispatch(block=True)
            self.display.flush()
        except Exception:
            log.exception("connection to the window manager lost")
            self._notifier.setEnabled(False)
            self.lost.emit()

    def close(self):
        self._notifier.setEnabled(False)
        self.display.disconnect()


class Hotkey(QObject):
    pressed = Signal()
    released = Signal()
    shift_changed = Signal(bool)

    def __init__(self, connection: WaylandConnection):
        super().__init__()
        self._connection = connection
        self.is_down = self.shift_down = False
        self._down = set()
        self._keystate = connection.bind(OrgKdeKwinKeystate, 5)
        if self._keystate is None:
            raise RuntimeError("this version of KDE Plasma does not report held keys")
        self._keystate.dispatcher["stateChanged"] = self._on_state
        # KWin sends one event per modifier for every change. Look at the result
        # once the whole batch is in, so Shift and AltGr are always consistent.
        self._settle = QTimer(self, singleShot=True, interval=0)
        self._settle.timeout.connect(self._apply)
        # A lost release would leave the microphone open. While the key is
        # believed down, ask again four times a second.
        self._watchdog = QTimer(self, interval=250)
        self._watchdog.timeout.connect(self._ask)
        self._ask()

    def _ask(self):
        self._keystate.fetchStates()
        self._connection.display.flush()

    def _on_state(self, _keystate, key, state):
        if state == OrgKdeKwinKeystate.state.pressed:
            self._down.add(key)
        else:
            self._down.discard(key)
        self._settle.start()

    @property
    def shortcut_keys_held(self) -> bool:
        """Held keys change what a paste key press means: Ctrl+V with Shift down
        is Ctrl+Shift+V. The push-to-talk key itself (AltGr) is harmless, so a
        paste can land while the next dictation is already being spoken."""
        keys = OrgKdeKwinKeystate.key
        return any(key in self._down for key in (keys.shift, keys.control, keys.alt, keys.meta))

    def _apply(self):
        shift = OrgKdeKwinKeystate.key.shift in self._down
        altgr = OrgKdeKwinKeystate.key.altgr in self._down
        if shift != self.shift_down:
            self.shift_down = shift
            self.shift_changed.emit(self.shift_down)
        if altgr != self.is_down:
            self.is_down = altgr
            (self.pressed if self.is_down else self.released).emit()
            if self.is_down:
                self._watchdog.start()
            else:
                self._watchdog.stop()
