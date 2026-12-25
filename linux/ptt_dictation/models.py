"""Downloads the models and the cleanup runtime, once, at install time.

Every file is pinned to an exact version and checked against its SHA-256, so what
runs here is what was tested. This is the only code that uses the network."""

import hashlib
import os
import shutil
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path

from . import paths

_SPEECH = ("https://huggingface.co/Olicorne/parakeet-tdt-0.6b-v3-ultra-onnx/resolve/"
           "1024c48eabd5238be40858ec784ddd2c67ab0a5a/")
_LLAMA_VERSION = "b13712"

# (address, destination, SHA-256)
SPEECH = [
    (_SPEECH + "int8/encoder-model.int8.onnx", paths.SPEECH_MODEL / "encoder-model.int8.onnx",
     "714047d70be4b612dce02e0ab2f9e0d6552f78adc421f408d154070796bc2dcf"),
    (_SPEECH + "int8/decoder_joint-model.int8.onnx", paths.SPEECH_MODEL / "decoder_joint-model.int8.onnx",
     "667ffde2242a560923cba6bc7f69ef03d736f8a36ca9588f2e6f9fa818cf2fc1"),
    (_SPEECH + "nemo128.onnx", paths.SPEECH_MODEL / "nemo128.onnx",
     "a9fde1486ebfcc08f328d75ad4610c67835fea58c73ba57e3209a6f6cf019e9f"),
    (_SPEECH + "vocab.txt", paths.SPEECH_MODEL / "vocab.txt", "d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d"),
    (_SPEECH + "config.json", paths.SPEECH_MODEL / "config.json", "666903c76b9798caf2c210afd4f6cd60b08a8dbf9800ec8d7a3bc0d2148ac466"),
]
CLEANUP = [
    ("https://huggingface.co/unsloth/Qwen3-4B-Instruct-2507-GGUF/resolve/"
     "a06e946bb6b655725eafa393f4a9745d460374c9/Qwen3-4B-Instruct-2507-Q4_K_M.gguf", paths.CLEANUP_MODEL,
     "3605803b982cb64aead44f6c1b2ae36e3acdb41d8e46c8a94c6533bc4c67e597"),
]
LLAMA = ("https://github.com/ggml-org/llama.cpp/releases/download/"
         f"{_LLAMA_VERSION}/llama-{_LLAMA_VERSION}-bin-ubuntu-vulkan-x64.tar.gz",
         "f6726919c8a77998565524a2e872303b9a4219947d20976e0867c845b98beb6b")


def _sha256(path: Path) -> str:
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def _download(address: str, destination: Path, checksum: str):
    if destination.exists() and _sha256(destination) == checksum:
        print(f"  have  {destination.name}")
        return
    destination.parent.mkdir(parents=True, exist_ok=True)
    part = destination.with_name(destination.name + ".part")
    digest = hashlib.sha256()
    show = sys.stdout.isatty()
    with urllib.request.urlopen(address, timeout=30) as response, part.open("wb") as file:
        total, done = int(response.headers.get("Content-Length") or 0), 0
        while block := response.read(1 << 20):
            file.write(block)
            digest.update(block)
            done += len(block)
            if show and total:
                print(f"\r  get   {destination.name}  {100 * done // total}%", end="", flush=True)
    if digest.hexdigest() != checksum:
        part.unlink()
        raise SystemExit(f"\n{destination.name} arrived damaged or was changed. Try again later.")
    os.replace(part, destination)
    print(f"\r  got   {destination.name}      ")


def _install_llama():
    marker = paths.LLAMA / "VERSION"
    if marker.exists() and marker.read_text() == _LLAMA_VERSION:
        print("  have  llama.cpp")
        return
    address, checksum = LLAMA
    paths.DATA.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=paths.DATA) as folder:
        archive = Path(folder) / "llama.cpp.tar.gz"
        _download(address, archive, checksum)
        unpacked = Path(folder) / "unpacked"
        with tarfile.open(archive) as tar:
            tar.extractall(unpacked, filter="data")
        source = next(unpacked.rglob("llama-server")).parent
        (source / "VERSION").write_text(_LLAMA_VERSION)
        if paths.LLAMA.exists():
            shutil.rmtree(paths.LLAMA)
        shutil.move(source, paths.LLAMA)


def main():
    print("Speech model (670 MB):")
    for item in SPEECH:
        _download(*item)
    if "--no-cleanup" not in sys.argv:
        print("Cleanup model (2.5 GB):")
        for item in CLEANUP:
            _download(*item)
        _install_llama()


if __name__ == "__main__":
    main()
