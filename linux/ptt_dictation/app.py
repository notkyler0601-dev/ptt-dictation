"""The app itself: key down -> record -> key up -> transcribe -> paste.

Two threads matter here. The main thread runs Qt: hotkey, overlay, tray. It must
never wait for anything. All slow work goes to one worker thread; because there is
only one, quick dictations queue up in order instead of mixing their pastes."""

import logging
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path

from PySide6.QtCore import QObject, QTimer, Signal

from . import hotkey, text as rules
from .audio import SAMPLE_RATE, Recorder
from .cleaner import MIN_WORDS, Cleaner, CleanupError
from .clipboard import Clipboard
from .overlay import Overlay
from .paster import Paster, PasteError
from .speech import Transcriber
from .windows import Windows

# Only numbers go into the log, never what was said: the log is kept on disk, and
# transcripts must not outlive the app.
log = logging.getLogger("app")

MIN_RECORD_SECONDS = 0.3      # shorter is an accidental tap; near-silence makes models invent words
RELEASE_TAIL_SECONDS = 0.2    # keep listening this long if the key came up mid-word
HISTORY = 20
_SOUNDS = Path("/usr/share/sounds/ocean/stereo")


@dataclass
class Dictation:
    """One finished dictation. Kept in memory only."""
    text: str
    seconds: float
    time: datetime = field(default_factory=datetime.now)


@dataclass
class Target:
    """The window that was active when the key went down: where the text goes."""
    window: str
    window_class: str


class Pipeline:
    """Sound in, final text out. No pasting here, so the self-test can run
    exactly these steps on a recording."""

    def __init__(self, settings):
        self.settings = settings
        self.transcriber = Transcriber()
        self.cleaner = Cleaner(lambda: settings["cleanup_in_ram"])
        self.on_step = lambda caption: None

    def recognize(self, samples) -> tuple[str, bool]:
        """(text, press Return afterwards?)"""
        started = time.monotonic()
        text = self.transcriber.transcribe(samples)
        # Corrections come first, so commands and cleanup see the fixed words.
        text = rules.apply_corrections(text, self.settings["corrections"])
        words = len(text.split())
        log.info("speech: %.2f s for %.1f s of sound, %d words",
                 time.monotonic() - started, len(samples) / SAMPLE_RATE, words)
        if not text:
            return "", False
        if command := rules.match_command(text, self.settings["voice_commands"]):
            return command["replacement"], bool(command.get("press_return"))
        prompt = self.settings["cleanup_prompt"].strip()
        if not self.settings["cleanup"] or words < MIN_WORDS or not self.cleaner.installed:
            return text, False
        # Nothing to clean: skip the slowest step. A prompt the user wrote may ask
        # for anything, so that one always runs.
        if not prompt and not rules.is_disfluent(text):
            return text, False
        self.on_step("Cleaning up…" if self.cleaner.is_loaded else "Loading model…")
        started = time.monotonic()
        try:
            text = self.cleaner.cleanup(text, prompt)
            log.info("cleanup: %.2f s for %d words", time.monotonic() - started, words)
        except (CleanupError, OSError, ValueError, KeyError) as error:
            # Cleanup is a bonus. The words still have to land.
            log.warning("cleanup failed, using the raw words: %s", error)
        return text, False


class App(QObject):
    changed = Signal()                       # phase, history or a status changed
    problem = Signal(str)                    # something the user should read
    connection_lost = Signal()

    _level = Signal(float)                   # recorder thread -> main thread
    _step = Signal(str)                      # worker -> main thread, and so on
    _focus = Signal(str)
    _pasting = Signal()
    _done = Signal(object)
    _status = Signal(str, str)

    def __init__(self, settings, windows: Windows):
        super().__init__()
        self.settings = settings
        self.windows = windows
        self.phase = "idle"                  # idle | recording | processing
        self.history: list[Dictation] = []   # newest first
        self.speech_status = "loading…"
        self.cleanup_status = "loading…"

        self.pipeline = Pipeline(settings)
        self.pipeline.on_step = self._step.emit
        self.clipboard = Clipboard()
        self.paster = Paster(self.clipboard, self._focus.emit,
                             lambda: windows.active_id, lambda: settings["paste_keys"],
                             self._wait_for_keys)
        self.recorder = Recorder(self._level.emit)
        self._worker = ThreadPoolExecutor(max_workers=1, thread_name_prefix="pipeline")

        self._connection = hotkey.WaylandConnection()
        self._connection.lost.connect(self.connection_lost)
        self.overlay = Overlay(self._connection)
        self.hotkey = hotkey.Hotkey(self._connection)
        self.hotkey.pressed.connect(self._key_down)
        self.hotkey.released.connect(self._key_up)
        self.hotkey.shift_changed.connect(self._shift_changed)

        self._rewrite = False
        self._target = Target("", "")
        self._pressed_at = 0.0
        self._last_activity = time.monotonic()
        self._jobs = 0                       # dictations not finished yet
        self._tail = QTimer(self, singleShot=True, interval=int(RELEASE_TAIL_SECONDS * 1000))
        self._tail.timeout.connect(self._finish_capture)
        self._put_keys_away = QTimer(self, singleShot=True, interval=1000)
        self._put_keys_away.timeout.connect(self._release_keys)
        self._idle_check = QTimer(self, interval=60_000)
        self._idle_check.timeout.connect(self._save_memory)

        self._level.connect(self.overlay.push_level)
        self._step.connect(self._show_step)
        self._focus.connect(windows.focus)
        self._pasting.connect(self._hide_when_done)
        self._done.connect(self._finished)
        self._status.connect(self._set_status)
        self.problem.connect(lambda message: log.warning("told the user: %s", message))

    def start(self):
        hotkey.set_key(self.settings["hotkey"])
        self.windows.watch()
        self._idle_check.start()
        self._worker.submit(self._load)

    def stop(self):
        self.recorder.stop()
        self.windows.stop_watching()
        # Without the app the key would do nothing at all, so give it back.
        hotkey.set_key(None)
        self._worker.submit(self.paster.release)
        self._worker.submit(self.pipeline.cleaner.unload)
        self._worker.shutdown(wait=True)
        self.overlay.hide()
        self.clipboard.close()
        self._connection.close()

    # --- loading (worker thread) ---

    def _load(self):
        try:
            self.pipeline.transcriber.load()
            self._status.emit("speech", "ready")
        except Exception as error:
            log.exception("speech model failed to load")
            self._status.emit("speech", f"failed: {error}")
            self.problem.emit("The speech model could not be loaded. Run install.sh again.")
        if not self.paster.permitted:
            self.problem.emit("KDE does not allow pasting yet. Log out and back in once; "
                              "until then the text is on the clipboard, press Ctrl+V.")
        self._load_cleaner()

    def _load_cleaner(self):
        cleaner = self.pipeline.cleaner
        if not self.settings["cleanup"]:
            self._status.emit("cleanup", "off")
        elif not cleaner.installed:
            self._status.emit("cleanup", "not installed")
        elif not cleaner.is_loaded:
            try:
                cleaner.wait_ready()
                self._status.emit("cleanup", "ready")
            except (CleanupError, OSError) as error:
                log.warning("cleanup model failed to load: %s", error)
                self._status.emit("cleanup", f"failed: {error}")

    def _start_cleaner(self):
        """Begin loading without waiting: the load hides in the time spent talking."""
        try:
            self.pipeline.cleaner.start()
        except (CleanupError, OSError) as error:
            log.warning("cleanup model failed to start: %s", error)

    def cleanup_setting_changed(self):
        if self.settings["cleanup"]:
            self._status.emit("cleanup", "loading…")
            self._worker.submit(self._load_cleaner)
        else:
            self._worker.submit(self.pipeline.cleaner.unload)
            self._status.emit("cleanup", "off")

    def cleanup_place_changed(self):
        """Graphics card <-> normal memory: load it again in the other place."""
        self._worker.submit(self.pipeline.cleaner.unload)
        self.cleanup_setting_changed()

    def _set_status(self, what: str, status: str):
        setattr(self, f"{what}_status", status)
        self.changed.emit()

    def _save_memory(self):
        minutes = self.settings["memory_saver_minutes"]
        idle = time.monotonic() - self._last_activity
        if (minutes > 0 and self.phase == "idle" and self._jobs == 0
                and idle > minutes * 60 and self.cleanup_status == "ready"):
            log.info("unloading the cleanup model after %d idle minutes", minutes)
            self._worker.submit(self.pipeline.cleaner.unload)
            self._set_status("cleanup", "resting (loads when needed)")

    # --- the key (main thread) ---

    def _key_down(self):
        if self.phase == "recording":
            return
        if self._tail.isActive():            # the last dictation is still in its tail
            self._tail.stop()
            self._finish_capture()
        self._pressed_at = time.monotonic()
        # Microphone first: every millisecond before this is speech that is lost.
        try:
            self.recorder.start(self.settings["microphone"])
        except OSError as error:
            self.problem.emit(f"The microphone could not be opened: {error}")
            return
        self._put_keys_away.stop()
        self._worker.submit(self.paster.prepare)
        self._target = Target(self.windows.active_id, self.windows.active_class)
        self._rewrite = self.hotkey.shift_down
        self._set_phase("recording")
        self.overlay.show_recording(self._rewrite)
        self._play("button-pressed")
        if (self.settings["cleanup"] or self._rewrite) and self.pipeline.cleaner.installed:
            self._worker.submit(self._start_cleaner)

    def _shift_changed(self, down: bool):
        # Right Alt and Shift rarely go down at the same instant, so adding Shift
        # at any point while talking also means "rewrite".
        if down and self.phase == "recording" and not self._rewrite:
            self._rewrite = True
            self.overlay.show_recording(True)

    def _key_up(self):
        if self.phase != "recording":
            return
        if time.monotonic() - self._pressed_at < MIN_RECORD_SECONDS:
            self.recorder.stop()
            self._set_phase("processing" if self._jobs else "idle")
            self._hide_when_done()
            return
        self._set_phase("processing")
        self.overlay.show_processing("Transcribing…")
        if self.recorder.is_speech_active:
            self._tail.start()
        else:
            self._finish_capture()

    def _finish_capture(self):
        samples = self.recorder.stop()
        # The microphone can start late or fail, so check what really came in.
        if len(samples) < MIN_RECORD_SECONDS * SAMPLE_RATE:
            log.warning("only %.2f s of sound arrived", len(samples) / SAMPLE_RATE)
            self.problem.emit("No sound came from the microphone. Check which one is chosen in Settings.")
            self._hide_when_done()
            return
        if self.recorder.heard_nothing:
            self.problem.emit("The microphone is silent. Is it muted?")
            self._hide_when_done()
            return
        self._jobs += 1
        job = self._rewrite_selection if self._rewrite else self._dictate
        self._worker.submit(self._guarded, job, samples, self._target)

    def _hide_when_done(self):
        """Take the overlay away, unless the user is already dictating again."""
        if self.phase == "recording" or self._tail.isActive():
            return
        self.overlay.hide()
        self._set_phase("idle")
        self._last_activity = time.monotonic()
        self._put_keys_away.start()

    def _release_keys(self):
        if self.phase == "idle" and self._jobs == 0:
            self._worker.submit(self.paster.release)

    def _show_step(self, caption: str):
        if self.phase == "processing":
            self.overlay.show_processing(caption)

    def _set_phase(self, phase: str):
        if phase != self.phase:
            self.phase = phase
            self.changed.emit()

    # --- one dictation (worker thread) ---

    def _guarded(self, job, samples, target):
        result = None
        try:
            result = job(samples, target)
        except PasteError as error:
            log.warning("paste failed: %s", error)
            self.problem.emit("The text could not be pasted. It is on the clipboard: press Ctrl+V.")
        except Exception:
            log.exception("dictation failed")
            self.problem.emit("Something went wrong with that dictation. The log has the details.")
        finally:
            self._done.emit(result)

    def _dictate(self, samples, target: Target):
        text, press_return = self.pipeline.recognize(samples)
        if text:
            self._deliver(text, len(samples) / SAMPLE_RATE, target)
            if press_return:
                self.paster.press("enter")
        return bool(text)

    def _rewrite_selection(self, samples, target: Target):
        if self.paster.is_terminal(target.window_class):
            self.problem.emit("Rewriting doesn't work in a terminal: selected text can't be replaced there.")
            return False
        selection = self.paster.copy_selection()
        if not selection or not selection.strip():
            self.problem.emit("Select the text you want to rewrite first.")
            return False
        instruction = rules.apply_corrections(
            self.pipeline.transcriber.transcribe(samples), self.settings["corrections"])
        if not instruction:
            return False
        self._step.emit("Rewriting…")
        started = time.monotonic()
        try:
            rewritten = self.pipeline.cleaner.rewrite(selection, instruction)
        except (CleanupError, OSError, ValueError, KeyError) as error:
            log.warning("rewrite failed: %s", error)
            self.problem.emit("The rewrite failed. Your text was not changed.")
            return False
        log.info("rewrite: %.2f s", time.monotonic() - started)
        if rewritten is None:
            self.problem.emit("The rewrite didn't look right, so your text was not changed.")
            return False
        self._deliver(rewritten, len(samples) / SAMPLE_RATE, target)
        return True

    def _wait_for_keys(self):
        """Hold a paste back while a key is down that would change its meaning:
        for as long as the next dictation is being spoken, else two seconds."""
        deadline = time.monotonic() + 2
        while self.hotkey.shortcut_keys_held and (self.hotkey.is_down or time.monotonic() < deadline):
            time.sleep(0.01)

    def _deliver(self, text: str, seconds: float, target: Target):
        # Into the history first: if the paste fails, the text can still be found.
        self.history.insert(0, Dictation(text, seconds))
        del self.history[HISTORY:]
        # The overlay goes when the paste does; waiting for the clipboard to be put
        # back as well would make every dictation feel slower than it is.
        self._pasting.emit()
        self.paster.paste(text, target.window, target.window_class)

    def _finished(self, pasted):
        self._jobs -= 1
        if pasted:
            self._play("message-sent-instant")
        if self.settings["cleanup"] and self.pipeline.cleaner.is_loaded:
            self.cleanup_status = "ready"
        self._hide_when_done()
        self.changed.emit()

    # --- history ---

    def save_fix(self, dictation: Dictation, edited: str) -> int:
        """Learn from an edited transcript. Returns how many rules were learned."""
        edited = edited.strip()
        if not edited:
            return 0
        learned = rules.extract_corrections(dictation.text, edited)
        if learned:
            self.settings["corrections"] = rules.merge_corrections(self.settings["corrections"], learned)
        dictation.text = edited
        self.changed.emit()
        return len(learned)

    def _play(self, name: str):
        sound = _SOUNDS / f"{name}.oga"
        if self.settings["sounds"] and sound.exists():
            subprocess.Popen(["pw-play", "--volume", "0.5", str(sound)], stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
