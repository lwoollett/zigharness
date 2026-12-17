# voice

Hold `ctrl+alt+v`, speak, let go: the words are in the prompt. An
extension for zigharness (`/ext` lists it; the harness owns the terminal,
this owns the microphone).

## Install

    ln -s "$PWD/extensions/voice" ~/.zigharness/extensions/voice
    python3 ~/.zigharness/extensions/voice/voice.py make-stt   # macos transcriber, once

The harness finds it under `~/.zigharness/extensions/`, or wherever
`ZIGHARNESS_EXTENSIONS` points. Nothing else in the harness changes.

## How it hears

- `key_down` (the key held) starts `ffmpeg` on the microphone
  (`avfoundation`, 16 kHz mono). Terminals that report key release —
  Ghostty, kitty, foot, WezTerm — send `key_up` when it is let go; one
  that does not makes the harness toggle on each press instead.
- `key_up` stops the recording and transcribes it, and the text arrives
  as an event the harness puts in the prompt (`VOICE_ACTION=submit`
  sends it straight away).

## Transcribers

`VOICE_TRANSCRIBER` picks one; the default is `macos` when `stt` is
built beside `voice.py`, else `openai`.

- `macos`: Apple's speech recognizer (`stt.swift`). No key. The first
  use may ask for Speech Recognition permission; the terminal needs
  Microphone permission (System Settings → Privacy & Security).
- `openai`: any OpenAI-compatible `/audio/transcriptions` endpoint.
  `VOICE_BASE_URL` (default `OPENAI_BASE_URL` or `https://api.openai.com/v1`),
  `VOICE_API_KEY` (default `OPENAI_API_KEY`), `VOICE_MODEL`
  (default `whisper-1`; Groq takes `whisper-large-v3-turbo`, a local
  whisper.cpp server takes whatever it loaded, with `VOICE_BASE_URL=http://127.0.0.1:8080/v1`).

Settings come from the environment or `.env` beside `voice.py` — the
harness does not pass its own `.env` to extensions, by design. Other
keys: `VOICE_DEVICE` (avfoundation audio index; `/ext voice device`
shows or sets it), `VOICE_MAX_SECONDS` (default 120), `VOICE_LOCALE`
(default `en-US`).

## Files

- `voice.py` — the extension
- `stt.swift` — the macos transcriber source; `stt` is its build
- `zigharness-ext.json` — the manifest the harness reads
