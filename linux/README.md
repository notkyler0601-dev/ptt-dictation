# PTT Dictation for Linux (KDE Plasma, Wayland)

Hold **Right Alt**, speak, let go: the text appears at the cursor. Everything
runs on this computer. The network is only used by `install.sh`, to download the
models.

This is a separate app from the Mac one, with the same rules: the Mac app is
built on Apple-only parts (Core ML, MLX, AppKit), so the code can't be shared.

## Install

    ./install.sh               # everything, about 3.2 GB of models
    ./install.sh --no-cleanup  # without the cleanup model (saves 2.6 GB)

No sudo. Run it again after changing the code. It needs `uv`, a C compiler,
PipeWire and Plasma 6 on Wayland. `./uninstall.sh` removes everything except
your settings in `~/.config/ptt-dictation`.

## Use

| Do this | What happens |
|---|---|
| Hold Right Alt and speak | The text is pasted where the cursor was |
| Add Shift while holding | Rewrites the selected text: say "make this shorter" |
| Click the tray icon | History, settings, corrections, voice commands |

Quit from the tray menu. "Start when I log in" is in Settings, off at first.

## How it works

| Job | How |
|---|---|
| Hotkey | KWin reports held modifier keys, nothing else that is typed. The keyboard option `lv3:ralt_switch` makes Right Alt differ from Left Alt. It is set while the app runs and removed when it quits |
| Microphone | `pw-record`, started on key-down, so the mic is closed otherwise |
| Speech | Parakeet Ultra (int8 ONNX) on the processor, about 0.1 s per sentence |
| Cleanup | Qwen3-4B in llama.cpp on the graphics card (3.6 GB there), over a private socket. Settings can keep it in normal memory instead: 5.6 GB, and 2.5 s instead of 0.25 s for 50 words. Only for 12+ words with an "um", repeat or false start. Unloaded after 15 idle minutes |
| Paste | Swaps the clipboard, presses Ctrl+V (Ctrl+Shift+V in terminals), puts the clipboard back. If the app doesn't take the text, it stays on the clipboard and a message says so. `ptt-keys` presses the keys; its `.desktop` file is what makes KWin allow it |
| Overlay | A layer-shell surface that cannot take focus or clicks |

What you say is never written to disk or to the log. History is forgotten on quit.

## Not in the Linux version

- The custom vocabulary list. Use Corrections instead: "Fix a mistake…" in
  History teaches it a word.
- Cohere Nano and Whisper as other speech engines.
- Rewriting inside a terminal: selected text can't be replaced there.

## When something is wrong

    journalctl --user -u ptt-dictation -n 50     # the log (no spoken text in it)
    ptt-dictation --selftest recording.wav       # what would be pasted for a recording
    ptt-dictation --release-key                  # give Right Alt back after a crash

The log command covers a copy started by `install.sh`.

Tests: `python3 -B -m unittest discover tests`
