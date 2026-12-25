"""Reading and setting the clipboard without having a focused window.

Normally only the focused app may touch the clipboard on Wayland. The "data
control" interface exists for clipboard managers and allows it in the background.
Whoever sets the clipboard must also stay around to hand the content out on
request, so this runs in its own thread with its own connection to KWin."""

import logging
import os
import queue
import select
import threading
import time
from concurrent.futures import Future

from pywayland.client import Display
from pywayland.protocol.ext_data_control_v1 import ExtDataControlManagerV1
from pywayland.protocol.wayland import WlSeat

log = logging.getLogger("clipboard")

TEXT_TYPES = ("text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "STRING", "TEXT")
# Klipper, KDE's clipboard history, skips anything carrying this mark.
_KEEP_OUT_OF_HISTORY = {"x-kde-passwordManagerHint": b"secret"}
# What to save and put back around a paste, beyond plain text.
_WORTH_KEEPING = ("text/html", "text/uri-list", "x-special/gnome-copied-files",
                  "application/x-kde-cutselection")
_LIMIT = 64 * 1024 * 1024


class Clipboard(threading.Thread):
    def __init__(self):
        super().__init__(name="clipboard", daemon=True)
        self._jobs: queue.SimpleQueue = queue.SimpleQueue()
        self._wake_read, self._wake_write = os.pipe2(os.O_CLOEXEC | os.O_NONBLOCK)
        self._connected = Future()
        self._offers = {}                 # offer -> list of types
        self._current = None              # what another app has on the clipboard
        self._own: dict | None = None     # what we have on the clipboard
        self._own_source = None
        self._changes = 0                 # counts changes made by other apps
        self._writers = []                # threads handing out our content
        self._text_reads = 0              # times an app fetched our text
        self.start()
        self._connected.result(timeout=5)

    # --- called from other threads ---

    def snapshot(self) -> dict[str, bytes]:
        return self._ask(self._snapshot)

    def set_text(self, text: str, private: bool = False):
        content = {kind: text.encode() for kind in TEXT_TYPES}
        self.set(content | (_KEEP_OUT_OF_HISTORY if private else {}))

    def set(self, content: dict[str, bytes]):
        """An empty dict empties the clipboard."""
        self._ask(lambda: self._set(content))

    @property
    def changes(self) -> int:
        return self._changes

    @property
    def text_reads(self) -> int:
        return self._text_reads

    @property
    def is_ours(self) -> bool:
        return self._own is not None

    def close(self):
        self._jobs.put(None)
        os.write(self._wake_write, b"x")
        self.join(timeout=2)
        # An app cut off halfway would end up with an empty clipboard.
        for writer in self._writers:
            writer.join(timeout=1)

    def _ask(self, job):
        future = Future()
        self._jobs.put((job, future))
        os.write(self._wake_write, b"x")
        return future.result(timeout=5)

    # --- the clipboard thread ---

    def run(self):
        try:
            self._connect()
        except Exception as error:
            self._connected.set_exception(error)
            return
        self._connected.set_result(None)
        try:
            self._loop()
        except Exception:
            log.exception("clipboard connection lost")
        finally:
            while not self._jobs.empty():
                job = self._jobs.get()
                if job:
                    job[1].set_exception(RuntimeError("clipboard connection lost"))
            self._display.disconnect()

    def _connect(self):
        self._display = Display()
        self._display.connect()
        found = {}
        registry = self._display.get_registry()
        registry.dispatcher["global"] = lambda _r, name, interface, version: found.update({interface: name})
        self._display.roundtrip()
        if ExtDataControlManagerV1.name not in found:
            raise RuntimeError("this version of KDE Plasma has no background clipboard access")
        self._registry = registry
        self._seat = registry.bind(found[WlSeat.name], WlSeat, 1)
        self._manager = registry.bind(found[ExtDataControlManagerV1.name], ExtDataControlManagerV1, 1)
        self._device = self._manager.get_data_device(self._seat)
        self._device.dispatcher["data_offer"] = self._on_offer
        self._device.dispatcher["selection"] = self._on_selection
        self._device.dispatcher["primary_selection"] = self._on_primary
        self._display.roundtrip()

    def _loop(self):
        fd = self._display.get_fd()
        while True:
            self._display.flush()
            readable, _, _ = select.select([fd, self._wake_read], [], [])
            if fd in readable:
                self._display.dispatch(block=True)
            if self._wake_read in readable:
                os.read(self._wake_read, 4096)
                while not self._jobs.empty():
                    item = self._jobs.get()
                    if item is None:
                        return
                    job, future = item
                    try:
                        future.set_result(job())
                    except Exception as error:
                        future.set_exception(error)

    def _on_offer(self, _device, offer):
        self._offers[offer] = []
        offer.dispatcher["offer"] = lambda o, kind: self._offers[o].append(kind)

    def _on_selection(self, _device, offer):
        if self._current is not None:
            self._offers.pop(self._current, None)
            self._current.destroy()
        self._current = offer
        # KWin also reports our own content back to us; that is not a change.
        if self._own is None:
            self._changes += 1

    def _on_primary(self, _device, offer):
        # The middle-click selection is not used.
        if offer is not None:
            self._offers.pop(offer, None)
            offer.destroy()

    def _set(self, content: dict[str, bytes]):
        if not content:
            self._own = self._own_source = None
            self._device.set_selection(None)
        else:
            source = self._manager.create_data_source()
            for kind in content:
                source.offer(kind)
            source.dispatcher["send"] = lambda _s, kind, fd: self._send(content, kind, fd)
            source.dispatcher["cancelled"] = self._on_cancelled
            self._own, self._own_source = content, source
            self._device.set_selection(source)
        self._display.roundtrip()        # only return once KWin has it

    def _on_cancelled(self, source):
        """Something else was put on the clipboard."""
        if source is self._own_source:
            self._own = self._own_source = None
            self._changes += 1
        source.destroy()

    def _send(self, content, kind, fd):
        if kind in TEXT_TYPES:
            self._text_reads += 1

        def write():
            # The receiving app reads at its own pace, so don't hold up the rest.
            try:
                with os.fdopen(fd, "wb") as pipe:
                    pipe.write(content.get(kind, b""))
            except OSError:
                pass
        self._writers = [w for w in self._writers if w.is_alive()]
        self._writers.append(threading.Thread(target=write, daemon=True))
        self._writers[-1].start()

    def _snapshot(self) -> dict[str, bytes]:
        if self._own is not None:
            return {k: v for k, v in self._own.items() if k not in _KEEP_OUT_OF_HISTORY}
        kinds = self._offers.get(self._current, []) if self._current is not None else []
        wanted = [k for k in _WORTH_KEEPING if k in kinds]
        text = next((k for k in TEXT_TYPES if k in kinds), None)
        if text:
            wanted.insert(0, text)
        if not wanted:
            # A picture: one format is enough, PNG if there is one.
            wanted = sorted((k for k in kinds if k.startswith("image/")), key=lambda k: k != "image/png")[:1]
        deadline = time.monotonic() + 1.0
        content = {}
        for kind in wanted:
            data = self._receive(kind, deadline)
            if data:
                content[kind] = data
        if text in content:
            content |= {kind: content[text] for kind in TEXT_TYPES}
        return content

    def _receive(self, kind: str, deadline: float) -> bytes | None:
        read_end, write_end = os.pipe2(os.O_CLOEXEC)
        try:
            self._current.receive(kind, write_end)
            self._display.flush()
        finally:
            os.close(write_end)
        with os.fdopen(read_end, "rb", buffering=0) as pipe:
            parts, size = [], 0
            while True:
                left = deadline - time.monotonic()
                if left <= 0 or size > _LIMIT or not select.select([pipe], [], [], left)[0]:
                    log.warning("gave up saving clipboard type %s", kind)
                    return None
                part = pipe.read(1 << 20)
                if not part:
                    return b"".join(parts)
                parts.append(part)
                size += len(part)
