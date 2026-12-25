"""Speech to text with Parakeet Ultra, the Mac app's default model, in its ONNX
form. Runs on the processor, so a busy graphics card can't stall a dictation."""

import logging
import os
import time

import numpy as np

from . import paths
from .audio import SAMPLE_RATE

log = logging.getLogger("speech")


class Transcriber:
    def __init__(self):
        self._model = None

    def load(self):
        if self._model is not None:
            return
        import onnx_asr
        import onnxruntime

        started = time.monotonic()
        options = onnxruntime.SessionOptions()
        # Measured on a 16-core Ryzen: 4 threads 118 ms, 8 threads 105 ms,
        # 16 threads 140 ms per sentence. More threads only get in each other's way.
        options.intra_op_num_threads = min(8, max(1, (os.cpu_count() or 2) // 2))
        # The type name stays "v3": Ultra has the same structure, other weights.
        # An explicit folder means the library never looks at the network.
        self._model = onnx_asr.load_model(
            "nemo-parakeet-tdt-0.6b-v3", str(paths.SPEECH_MODEL), quantization="int8",
            providers=["CPUExecutionProvider"], sess_options=options)
        # The first run sets up buffers; do that now, not on the first dictation.
        self._model.recognize(np.zeros(SAMPLE_RATE, dtype=np.float32), sample_rate=SAMPLE_RATE)
        log.info("speech model ready in %.1f s", time.monotonic() - started)

    def transcribe(self, samples: np.ndarray) -> str:
        self.load()
        return self._model.recognize(samples, sample_rate=SAMPLE_RATE).strip()
