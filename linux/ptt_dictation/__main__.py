"""Start the app, or run one of its helpers:

    ptt-dictation                          start (or show the window if it runs)
    ptt-dictation --selftest a.wav b.wav   print what would be pasted, then quit
    ptt-dictation --release-key            give the push-to-talk key back
"""

import logging
import signal
import sys
import time


def _selftest(files: list[str]) -> int:
    """The real pipeline with the real settings, on recordings. No microphone,
    no pasting. Transcripts go to the screen only."""
    from .app import Pipeline
    from .audio import read_wav
    from .settings import Settings

    pipeline = Pipeline(Settings())
    pipeline.transcriber.load()
    failed = 0
    for path in files:
        try:
            samples = read_wav(path)
            started = time.monotonic()
            text, press_return = pipeline.recognize(samples)
            print(f"[{time.monotonic() - started:.2f} s] {text or '(nothing)'}{' + Enter' if press_return else ''}")
        except Exception as error:
            failed += 1
            print(f"FAILED {path}: {error}")
    pipeline.cleaner.unload()
    return 1 if failed else 0


def main() -> int:
    logging.basicConfig(level=logging.INFO, format="%(name)s: %(message)s")
    if "--help" in sys.argv or "-h" in sys.argv:
        print(__doc__)
        return 0
    if "--release-key" in sys.argv:
        from .hotkey import set_key
        set_key(None)
        return 0
    if "--selftest" in sys.argv:
        return _selftest(sys.argv[sys.argv.index("--selftest") + 1:])

    from PySide6.QtCore import QTimer
    from PySide6.QtWidgets import QApplication

    from .app import App
    from .settings import Settings
    from .ui import Tray
    from .windows import Windows

    qt = QApplication(sys.argv)
    qt.setApplicationName("ptt-dictation")
    qt.setApplicationDisplayName("PTT Dictation")
    qt.setDesktopFileName("ptt-dictation")
    qt.setQuitOnLastWindowClosed(False)

    windows = Windows(on_show=lambda: tray.show_window())
    if not windows.claim():
        if windows.ask_other_copy_to_show():
            return 0
        # No answer means it is quitting. Wait until it is gone and take its place.
        if not windows.claim(patience=5):
            print("Another copy is running, but it does not answer.", file=sys.stderr)
            return 1
    app = App(Settings(), windows)
    tray = Tray(app, qt.quit)
    tray.show()
    app.connection_lost.connect(lambda: qt.exit(1))
    app.start()

    # Python only notices Ctrl+C and "please stop" while it is running Python
    # code, which Qt's event loop otherwise never does. An idle tick is enough.
    for number in (signal.SIGINT, signal.SIGTERM):
        signal.signal(number, lambda *_: qt.quit())
    tick = QTimer(interval=500)
    tick.timeout.connect(lambda: None)
    tick.start()

    code = qt.exec()
    app.stop()
    return code


if __name__ == "__main__":
    sys.exit(main())
