# voice

Hold `ctrl+alt+v`, speak, let go: the words are in the prompt. An
extension for zigharness (`/ext` lists it; the harness owns the terminal,
this owns the microphone).

## Install

From the checkout, with `ffmpeg` installed:

    ln -s "$PWD/extensions/voice" ~/.zigharness/extensions/voice

The harness finds it under `~/.zigharness/extensions/`, or wherever
`ZIGHARNESS_EXTENSIONS` points. Then Whisper, on this machine:

    brew install whisper-cpp
    mkdir -p ~/.zigharness/models
    curl -L --fail -o ~/.zigharness/models/ggml-base.en.bin \
      https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.en.bin

The terminal needs Microphone permission (System Settings → Privacy &
Security); without it macOS records silence, which voice reports.

## How it hears

- `key_down` (the key held) starts `ffmpeg` on the microphone
  (`avfoundation`, 16 kHz mono). Speak once it says `listening…`: the
  microphone takes a moment to open.
- `key_up` stops the recording and transcribes it, and the text arrives
  as an event the harness puts in the prompt (`VOICE_ACTION=submit`
  sends it straight away, unless a turn is running).
- Letting go of `v` is what ends it, in terminals that report a release
  (Ghostty, kitty, foot, WezTerm). In one that does not, press again.
- The recording is a temporary file, deleted once it is transcribed.

## Transcribers

`VOICE_TRANSCRIBER` picks one; unset, it is the first that is set up.

- `whisper`: OpenAI's Whisper through whisper.cpp's `whisper-cli`. No
  key, and the audio stays on this machine. `VOICE_WHISPER_MODEL` is the
  model file (default `~/.zigharness/models/ggml-base.en.bin`; a larger
  one hears better and takes longer).
- `openai`: Whisper behind any OpenAI-compatible `/audio/transcriptions`
  endpoint; the audio is sent there. `VOICE_BASE_URL` (default
  `OPENAI_BASE_URL` or `https://api.openai.com/v1`), `VOICE_API_KEY`
  (default `OPENAI_API_KEY`), `VOICE_MODEL` (default `whisper-1`).
- `macos`: Apple's recognizer, not Whisper. Build it once with
  `python3 voice.py make-stt`; the first use asks for Speech Recognition
  permission. Audio may go to Apple unless `VOICE_ON_DEVICE=1`.
  `VOICE_LOCALE` (default `en-US`).

Settings come from the environment or `.env` beside `voice.py` — the
harness does not pass its own `.env` to extensions, by design. The rest:
`VOICE_DEVICE` (a microphone's index or name, default the system's input;
`/ext voice device` lists them, `/ext voice device <one>` picks one for
the session), `VOICE_KEY` (default `ctrl+alt+v`), `VOICE_LANGUAGE` (for
Whisper, default `en`), `VOICE_MAX_SECONDS` (default 120).

## Files

- `voice.py` — the extension
- `test_voice.py` — its tests: no microphone, model or network
- `stt.swift` — the macos transcriber source; `stt` is its build
- `zigharness-ext.json` — the manifest the harness reads
