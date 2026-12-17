#!/usr/bin/env python3
"""Voice for zigharness: hold a key, speak, let go, and the words are in
the prompt. An extension in the harness's sense — a subprocess speaking
JSON lines — so the harness keeps the terminal and this keeps the
microphone.

  key_down  (ctrl+alt+v held)   start recording with ffmpeg
  key_up    (let go)            stop, transcribe, push the text

Without release reports from the terminal the harness toggles on each
press: the first is key_down, the next key_up.

Transcribers (VOICE_TRANSCRIBER):
  whisper  OpenAI's Whisper on this machine, through whisper.cpp's
           `whisper-cli`; no key, and the audio stays here
  openai   Whisper behind any OpenAI-compatible `/audio/transcriptions`
           endpoint (OpenAI, Groq, a whisper.cpp server)
  macos    Apple's speech recognizer, through `stt` beside this file
           (built by `make-stt` below); not Whisper
Unset, it is the first of these that is set up.

Configuration, from the environment or `.env` beside this file:
  VOICE_TRANSCRIBER    whisper | openai | macos
  VOICE_WHISPER_MODEL  the ggml model file (default
                       ~/.zigharness/models/ggml-base.en.bin)
  VOICE_MODEL          the endpoint's model (default whisper-1)
  VOICE_BASE_URL       default OPENAI_BASE_URL or https://api.openai.com/v1
  VOICE_API_KEY        default OPENAI_API_KEY
  VOICE_LANGUAGE       for either Whisper (default en)
  VOICE_DEVICE         the microphone, by avfoundation index or name
                       (default: the system's input; `/ext voice device`
                       lists them)
  VOICE_KEY            the chord to hold (default ctrl+alt+v)
  VOICE_ACTION         insert | submit    (default insert)
  VOICE_MAX_SECONDS    a safety stop for a held key (default 120)
"""
import array, json, os, re, signal, subprocess, sys, tempfile, threading, time, urllib.request, urllib.error, wave, shutil

HERE = os.path.dirname(os.path.realpath(__file__))

def load_env():
    # The process environment wins; .env beside this file fills gaps.
    env = {}
    try:
        with open(os.path.join(HERE, ".env")) as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                v = v.strip().strip('"').strip("'")
                if k.strip().startswith("VOICE_") or k.strip() in ("OPENAI_API_KEY", "OPENAI_BASE_URL"):
                    env[k.strip()] = v
    except FileNotFoundError:
        pass
    for k, v in env.items():
        os.environ.setdefault(k, v)

load_env()

emit_lock = threading.Lock()

def emit(obj):
    # Recordings finish on their own threads: one frame, one write.
    with emit_lock:
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()

def say(text):
    emit({"type": "event", "name": "note", "event": {"text": text}})

def whisper_model():
    return os.path.expanduser(os.environ.get("VOICE_WHISPER_MODEL") or "~/.zigharness/models/ggml-base.en.bin")

def api_key():
    return os.environ.get("VOICE_API_KEY") or os.environ.get("OPENAI_API_KEY")

def transcriber():
    t = os.environ.get("VOICE_TRANSCRIBER")
    if t:
        return t
    if shutil.which("whisper-cli") and os.path.exists(whisper_model()):
        return "whisper"
    if api_key():
        return "openai"
    if os.path.exists(os.path.join(HERE, "stt")):
        return "macos"
    return "whisper"   # whose error says what to install

def device():
    return os.environ.get("VOICE_DEVICE") or "default"

def list_devices():
    try:
        out = subprocess.run(["ffmpeg", "-hide_banner", "-f", "avfoundation", "-list_devices", "true", "-i", ""],
                             stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10).stderr
    except FileNotFoundError:
        raise RuntimeError("ffmpeg is not installed (brew install ffmpeg)")
    audio = out.partition("audio devices:")[2]
    return re.findall(r"\] \[(\d+)\] (.+?)(?:  \[uid:.*)?$", audio, re.M)

MIC_HELP = "allow the terminal under System Settings > Privacy & Security > Microphone, or pick another input with /ext voice device"

class Recorder:
    """ffmpeg from the microphone to a wav of its own; SIGINT makes
    ffmpeg write the header, so the file is whole after `stop`."""
    def __init__(self, limit):
        fd, self.path = tempfile.mkstemp(prefix="zigharness-voice-", suffix=".wav")
        os.close(fd)
        # ffmpeg's own limit outlives this process: a microphone must not
        # stay open because the extension was killed.
        cmd = ["ffmpeg", "-hide_banner", "-loglevel", "error",
               "-f", "avfoundation", "-i", ":" + device(), "-t", str(limit + 5),
               "-ar", "16000", "-ac", "1", "-flush_packets", "1", "-y", self.path]
        try:
            self.proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL,
                                         stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        except FileNotFoundError:
            self.discard()
            raise RuntimeError("ffmpeg is not installed (brew install ffmpeg)")

    def hearing(self):
        """The microphone is open: audio has reached the file."""
        try:
            return os.path.getsize(self.path) > 100
        except OSError:
            return False

    def stop(self):
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGINT)
        try:
            err = self.proc.communicate(timeout=5)[1]
        except subprocess.TimeoutExpired:
            # Stuck opening it: macOS is asking, or nobody answered.
            self.proc.kill()
            self.proc.communicate()
            err = b"it did not open"
        if not self.hearing():
            err = " ".join(err.decode("utf-8", "replace").split())
            if err:
                raise RuntimeError("no audio from input %s: %s (%s)" % (device(), err[:200], MIC_HELP))

    def discard(self):
        try:
            os.unlink(self.path)
        except OSError:
            pass

def measure(path):
    """Seconds, and the loudest sample (of 32768)."""
    try:
        with wave.open(path, "rb") as w:
            samples = array.array("h", w.readframes(w.getnframes()))
            rate = w.getframerate()
    except (wave.Error, EOFError):
        return 0.0, 0
    return len(samples) / rate, max(max(samples), -min(samples)) if samples else 0

def clean(text):
    """One line of words. Whisper marks what is not speech in brackets
    (`[BLANK_AUDIO]`, `(wind)`); only that is nothing said."""
    text = " ".join(text.split())
    return "" if re.fullmatch(r"(?:[\[(][^\])]*[\])]\s*)+", text) else text

def transcribe_whisper(path):
    cli, model = shutil.which("whisper-cli"), whisper_model()
    if not cli:
        raise RuntimeError("whisper-cli is not installed (brew install whisper-cpp)")
    if not os.path.exists(model):
        raise RuntimeError("no Whisper model at %s (see extensions/voice/README.md)" % model)
    try:
        out = subprocess.run([cli, "-m", model, "-f", path, "-l", os.environ.get("VOICE_LANGUAGE", "en"), "-nt", "-np"],
                             stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120)
    except subprocess.TimeoutExpired:
        raise RuntimeError("whisper-cli did not finish in time")
    if out.returncode != 0:
        raise RuntimeError("whisper-cli failed: " + " ".join(out.stderr.split())[-300:])
    return out.stdout

def transcribe_openai(path):
    base = (os.environ.get("VOICE_BASE_URL") or os.environ.get("OPENAI_BASE_URL") or "https://api.openai.com/v1").rstrip("/")
    key = api_key()
    model = os.environ.get("VOICE_MODEL", "whisper-1")
    if not key:
        raise RuntimeError("no API key: set VOICE_API_KEY (or OPENAI_API_KEY) in the environment or in .env beside voice.py")
    boundary = "----zigharnessvoice"
    parts = []
    def field(name, value):
        parts.append(("--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n" % (boundary, name, value)).encode())
    field("model", model)
    field("response_format", "json")
    field("language", os.environ.get("VOICE_LANGUAGE", "en"))
    parts.append(("--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"voice.wav\"\r\nContent-Type: audio/wav\r\n\r\n" % boundary).encode())
    with open(path, "rb") as f:
        parts.append(f.read())
    parts.append(("\r\n--%s--\r\n" % boundary).encode())
    body = b"".join(parts)
    req = urllib.request.Request(base + "/audio/transcriptions", data=body, method="POST", headers={
        "Authorization": "Bearer " + key,
        "Content-Type": "multipart/form-data; boundary=" + boundary,
    })
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            data = json.loads(r.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        detail = e.read().decode("utf-8", "replace")[:300]
        raise RuntimeError("transcriber said %d: %s" % (e.code, detail))
    except urllib.error.URLError as e:
        raise RuntimeError("cannot reach %s: %s" % (base, e.reason))
    text = data.get("text", "") if isinstance(data, dict) else ""
    return text.strip()

def transcribe_macos(path):
    helper = os.path.join(HERE, "stt")
    if not os.path.exists(helper):
        raise RuntimeError("the macos transcriber needs `stt` beside voice.py: run `python3 voice.py make-stt` once")
    try:
        out = subprocess.run([helper, path], capture_output=True, text=True, timeout=90)
    except subprocess.TimeoutExpired:
        raise RuntimeError("the speech recognizer did not answer in time")
    text = out.stdout.strip()
    if text.startswith("ERR "):
        # Already the user's business, in their terms: say it as it is.
        raise RuntimeError(text[4:])
    if out.returncode != 0 or text == "TIMEOUT":
        raise RuntimeError("the speech recognizer did not answer (is Speech Recognition allowed for the terminal?)")
    return text

def transcribe(path):
    t = transcriber()
    if t == "whisper":
        return transcribe_whisper(path)
    if t == "macos":
        return transcribe_macos(path)
    if t == "openai":
        return transcribe_openai(path)
    raise RuntimeError("unknown VOICE_TRANSCRIBER " + t)

def main():
    if len(sys.argv) > 1 and sys.argv[1] == "make-stt":
        return make_stt()
    emit({
        "type": "catalog", "api": 1,
        "tools": [],   # the microphone is the user's; the model does not call it
        "commands": [{"name": "device", "description": "list the microphones, or pick one for this session"}],
        "keys": [os.environ.get("VOICE_KEY") or "ctrl+alt+v"],
        "hooks": [],
    })
    limit = float(os.environ.get("VOICE_MAX_SECONDS", "120"))
    lock = threading.Lock()   # over `rec` and `live`
    rec = None                # the recording in progress
    live = set()              # every one whose file still exists

    def finish(r):
        """Stop `r`, if nobody has, and turn it into text."""
        nonlocal rec
        with lock:
            if rec is not r:
                return
            rec = None
        threading.Thread(target=deliver, args=(r,), daemon=True).start()

    def deliver(r):
        try:
            r.stop()
            seconds, peak = measure(r.path)
            if seconds < 0.3:
                say("too short: hold the key while you speak")
                return
            # A microphone the system withholds gives zeros, not an error;
            # and Whisper makes up words for silence.
            if peak < 33:   # -60 dB
                say("input %s gave only silence: %s" % (device(), MIC_HELP))
                return
            say("transcribing…")
            text = clean(transcribe(r.path))
            if not text:
                say("no speech heard")
                return
            emit({"type": "event", "name": "transcript", "event": {
                "text": text, "action": os.environ.get("VOICE_ACTION", "insert")}})
        except Exception as e:
            say(str(e))
        finally:
            r.discard()
            with lock:
                live.discard(r)

    def watch(r, releases):
        """Say when the microphone is open (words before that are lost),
        and end a recording that failed or ran too long."""
        started, told = time.monotonic(), False
        while True:
            with lock:
                if rec is not r:
                    return
            if r.proc.poll() is not None:
                return finish(r)   # `stop` has the reason
            if not told and r.hearing():
                told = True
                say("listening… " + ("release the key when done" if releases else "press the key again when done"))
            if time.monotonic() - started > limit:
                say("stopped after %d s" % limit)
                return finish(r)
            time.sleep(0.03)

    def command(payload):
        if payload.get("command") != "device":
            raise RuntimeError("unknown command")
        want = (payload.get("args") or "").strip()
        if want:
            os.environ["VOICE_DEVICE"] = want
            return "microphone: %s, for this session (VOICE_DEVICE in .env keeps it)" % want
        return "\n".join(["microphone: " + device()] + ["  %s  %s" % d for d in list_devices()])

    for line in sys.stdin:
        try:
            frame = json.loads(line)
        except json.JSONDecodeError:
            continue
        kind, op = frame.get("type"), frame.get("op")
        payload = frame.get("payload") or {}
        if kind == "notify" and op == "key_down" and rec is None:
            try:
                r = Recorder(limit)
            except Exception as e:
                say(str(e))
                continue
            with lock:
                rec = r
                live.add(r)
            threading.Thread(target=watch, args=(r, payload.get("releases", True)), daemon=True).start()
        elif kind == "notify" and op == "key_up":
            r = rec   # `watch` may end it at any moment
            if r is not None:
                finish(r)
        elif kind == "request":
            try:
                result = {"text": command(payload)} if op == "command" else None
                emit({"type": "response", "id": frame["id"], "ok": True, "result": result})
            except Exception as e:
                emit({"type": "response", "id": frame["id"], "ok": False, "error": str(e)})

    # The harness is gone: close the microphone and leave no audio behind.
    with lock:
        left, rec = list(live), None
    for r in left:
        if r.proc.poll() is None:
            r.proc.kill()
            r.proc.wait()
        r.discard()

def make_stt():
    src = os.path.join(HERE, "stt.swift")
    if not os.path.exists(src):
        sys.stderr.write("stt.swift is missing from the extension directory\n")
        return 1
    subprocess.check_call(["swiftc", "-O", "-o", os.path.join(HERE, "stt"), src])
    sys.stderr.write("built stt\n")
    return 0

if __name__ == "__main__":
    sys.exit(main())
