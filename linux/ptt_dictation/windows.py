"""Which window is active, and bringing one back to the front.

Wayland hides other apps' windows from us, so KWin does the looking: a few lines
of JavaScript, loaded over KWin's official scripting interface, report every
change of active window to this app over D-Bus."""

import json
import logging
import tempfile
import time

from PySide6.QtCore import ClassInfo, QObject, Slot
from PySide6.QtDBus import QDBusConnection, QDBusInterface, QDBusMessage

log = logging.getLogger("windows")

SERVICE = "io.github.PttDictation"
_SCRIPT = "ptt-dictation-watch"

_WATCH = """
function tell(w) {
    callDBus(%(service)s, "/", %(service)s, "windowActivated",
             w ? String(w.internalId) : "", w ? String(w.resourceClass) : "");
}
workspace.windowActivated.connect(tell);
tell(workspace.activeWindow);
"""
_FOCUS = """
const w = workspace.windowList().find(w => String(w.internalId) === %(window)s);
if (w) workspace.activeWindow = w;
"""


@ClassInfo({"D-Bus Interface": SERVICE})
class Windows(QObject):
    """Also the app's D-Bus presence, which makes sure only one copy runs."""

    def __init__(self, on_show=lambda: None):
        super().__init__()
        self.active_id = self.active_class = ""
        self._on_show = on_show
        self._bus = QDBusConnection.sessionBus()

    def claim(self, patience: float = 0) -> bool:
        """False if another copy is running, also after waiting this many seconds."""
        deadline = time.monotonic() + patience
        while not self._bus.registerService(SERVICE):
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.05)
        self._bus.registerObject("/", self, QDBusConnection.RegisterOption.ExportAllSlots)
        return True

    def ask_other_copy_to_show(self) -> bool:
        """False if it did not answer, which means it was just quitting."""
        reply = self._bus.call(QDBusMessage.createMethodCall(SERVICE, "/", SERVICE, "showWindow"))
        return reply.type() == QDBusMessage.MessageType.ReplyMessage

    @Slot(str, str)
    def windowActivated(self, window: str, window_class: str):
        self.active_id, self.active_class = window, window_class.lower()

    @Slot()
    def showWindow(self):
        self._on_show()

    def watch(self):
        self._run(_SCRIPT, _WATCH % {"service": json.dumps(SERVICE)}, keep=True)

    def stop_watching(self):
        self._scripting().call("unloadScript", _SCRIPT)

    def focus(self, window: str):
        self._run("ptt-dictation-focus", _FOCUS % {"window": json.dumps(window)}, keep=False)

    def _scripting(self) -> QDBusInterface:
        return QDBusInterface("org.kde.KWin", "/Scripting", "org.kde.kwin.Scripting", self._bus)

    def _run(self, name: str, source: str, keep: bool):
        scripting = self._scripting()
        scripting.call("unloadScript", name)      # left over from an earlier run
        with tempfile.NamedTemporaryFile("w", suffix=".js", prefix="ptt-") as file:
            file.write(source)
            file.flush()
            reply = scripting.call("loadScript", file.name, name)
            number = reply.arguments()[0] if reply.arguments() else -1
            if not isinstance(number, int) or number < 0:
                log.error("KWin did not load the script: %s", reply.errorMessage())
                return
            script = QDBusInterface("org.kde.KWin", f"/Scripting/Script{number}",
                                    "org.kde.kwin.Script", self._bus)
            script.call("run")
        if not keep:
            scripting.call("unloadScript", name)
