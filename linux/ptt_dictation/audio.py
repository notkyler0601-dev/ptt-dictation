"""Records the microphone while the key is held, using PipeWire's own recorder."""

import logging
import os
import subprocess
import threading
import time

import numpy as np

log = logging.getLogger("audio")

SAMPLE_RATE = 16_000          # what the speech model expects; PipeWire converts
_BLOCK = 400                  # samples per level reading: 25 ms

# Loudest 25 ms below this means a muted or dead microphone. Measured: on such
# near-silence the speech model invents "Thank you." or "Yeah."; from 0.001 up it
# correctly says nothing, and in the test recordings speech peaks at 0.1 or more.
_SILENCE = 0.001


class Recorder:
    """One `pw-record` process per recording, writing raw samples into a pipe.

    The microphone is only open while the key is held, so KDE's microphone
    indicator tells the truth. A separate process also means a stuck sound
    device can be killed without taking the app down."""

    def __init__(self, on_level=lambda level: None):
        self._on_level = on_level      # called from the reader thread
        self._process = None
        self._reader = None
        self._chunks: list[bytes] = []
        self._last_rms = self._peak_rms = 0.0

    def start(self, microphone: str = ""):
        self.stop()
        self._chunks = []
        self._last_rms = self._peak_rms = 0.0
        command = ["pw-record", "--raw", "--rate", str(SAMPLE_RATE), "--channels", "1",
                   "--format", "f32", "--latency", "20ms"]
        if microphone:
            command += ["--target", microphone]
        started = time.monotonic()
        self._process = subprocess.Popen(
            command + ["-"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL)
        self._reader = threading.Thread(
            target=self._read, args=(self._process.stdout.fileno(), self._chunks, started),
            daemon=True)
        self._reader.start()

    def _read(self, pipe: int, chunks: list[bytes], started: float):
        pending = b""
        while True:
            try:
                data = os.read(pipe, 65536)
            except OSError:
                break
            if not data:
                break
            if not chunks:
                # Speech before this moment is lost, so it is worth knowing.
                gap = time.monotonic() - started - len(data) / 4 / SAMPLE_RATE
                log.info("microphone delivered sound %d ms after key-down", max(0, gap) * 1000)
            chunks.append(data)
            pending += data
            while len(pending) >= _BLOCK * 4:
                block = np.frombuffer(pending[:_BLOCK * 4], dtype=np.float32)
                pending = pending[_BLOCK * 4:]
                rms = float(np.sqrt(np.mean(np.square(block))))
                self._last_rms = rms
                self._peak_rms = max(self._peak_rms, rms)
                # Speech is roughly 0.01-0.3; scaled so talking moves the bars.
                self._on_level(min(1.0, rms * 10))

    @property
    def is_speech_active(self) -> bool:
        """Still mid-word? True while the newest sound is at least a tenth as
        loud as the loudest moment; room noise sits far below that."""
        return self._peak_rms > 0 and self._last_rms > self._peak_rms * 0.1

    @property
    def heard_nothing(self) -> bool:
        return self._peak_rms < _SILENCE

    def stop(self) -> np.ndarray:
        process, self._process = self._process, None
        if process is None:
            return np.zeros(0, dtype=np.float32)
        process.terminate()
        self._reader.join(timeout=1)
        if self._reader.is_alive():
            process.kill()
            self._reader.join(timeout=1)
        process.wait()
        process.stdout.close()
        raw = b"".join(self._chunks)
        return np.frombuffer(raw[:len(raw) // 4 * 4], dtype=np.float32)


def microphones() -> list[tuple[str, str]]:
    """(name, description) of every input, for the settings window."""
    import json
    try:
        listing = subprocess.run(["pactl", "--format=json", "list", "sources"],
                                 capture_output=True, timeout=3, check=True).stdout
        return [(s["name"], s.get("description") or s["name"]) for s in json.loads(listing)
                if not s["name"].endswith(".monitor")]
    except (OSError, subprocess.SubprocessError, ValueError, KeyError):
        return []


def read_wav(path: str) -> np.ndarray:
    """A 16 kHz mono sample array from any audio file (self-test only)."""
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", path, "-ac", "1", "-ar", str(SAMPLE_RATE),
                          "-f", "f32le", "-"], capture_output=True, check=True).stdout
    return np.frombuffer(raw, dtype=np.float32)
