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
  openai  any OpenAI-compatible `/audio/transcriptions` endpoint
          (OpenAI, Groq, a local whisper.cpp server)
  macos   the system's speech recognizer, through `stt` beside this
          file (built by `make-stt` below); no key, no network

Configuration, from the environment or `.env` beside this file:
  VOICE_TRANSCRIBER   openai | macos      (default: macos if `stt` exists, else openai)
  VOICE_MODEL         the endpoint's model (default whisper-1)
  VOICE_BASE_URL      default OPENAI_BASE_URL or https://api.openai.com/v1
  VOICE_API_KEY       default OPENAI_API_KEY
  VOICE_DEVICE        ffmpeg's avfoundation audio index (default: the
                      first input, ":0"; `ffmpeg -f avfoundation
                      -list_devices true -i ""` lists them)
  VOICE_ACTION        insert | submit    (default insert)
  VOICE_MAX_SECONDS   a safety stop for a held key (default 120)
"""
import json, os, signal, subprocess, sys, tempfile, threading, time, urllib.request, urllib.error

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

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def say(text):
    emit({"type": "event", "name": "note", "event": {"text": text}})

def transcriber():
    t = os.environ.get("VOICE_TRANSCRIBER")
    if t:
        return t
    return "macos" if os.path.exists(os.path.join(HERE, "stt")) else "openai"

class Recorder:
    """ffmpeg from the microphone to a wav; SIGINT makes ffmpeg write
    the header, so the file is whole when `stop` returns."""
    def __init__(self):
        self.path = os.path.join(tempfile.gettempdir(), "zigharness-voice-%d.wav" % os.getpid())
        self.proc = None
        self.timer = None

    def start(self):
        dev = os.environ.get("VOICE_DEVICE", "0")
        cmd = ["ffmpeg", "-hide_banner", "-loglevel", "error",
               "-f", "avfoundation", "-i", ":" + dev,
               "-ar", "16000", "-ac", "1", "-y", self.path]
        try:
            self.proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL,
                                         stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        except FileNotFoundError:
            raise RuntimeError("ffmpeg is not installed (brew install ffmpeg)")
        limit = float(os.environ.get("VOICE_MAX_SECONDS", "120"))
        self.timer = threading.Timer(limit, self.stop)
        self.timer.daemon = True
        self.timer.start()

    def stop(self):
        if self.timer:
            self.timer.cancel()
            self.timer = None
        p = self.proc
        self.proc = None
        if p is None:
            return self.path
        if p.poll() is None:
            p.send_signal(signal.SIGINT)
            try:
                p.wait(timeout=5)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()
        err = p.stderr.read().decode("utf-8", "replace").strip() if p.stderr else ""
        if err and not os.path.exists(self.path):
            # No file: the device was wrong, or the microphone is denied.
            err = " ".join(err.split())
            if "Permission" in err or "not authorized" in err or "Could not open" in err or "Conversion failed" in err:
                raise RuntimeError("microphone unavailable: the terminal needs microphone access, or VOICE_DEVICE names the wrong input (ffmpeg -f avfoundation -list_devices true -i \"\")")
            raise RuntimeError("ffmpeg: " + err[:300])
        return self.path

def transcribe_openai(path):
    base = (os.environ.get("VOICE_BASE_URL") or os.environ.get("OPENAI_BASE_URL") or "https://api.openai.com/v1").rstrip("/")
    key = os.environ.get("VOICE_API_KEY") or os.environ.get("OPENAI_API_KEY")
    model = os.environ.get("VOICE_MODEL", "whisper-1")
    if not key:
        raise RuntimeError("no API key: set VOICE_API_KEY (or OPENAI_API_KEY) in the environment or in .env beside voice.py")
    boundary = "----zigharnessvoice"
    parts = []
    def field(name, value):
        parts.append(("--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n" % (boundary, name, value)).encode())
    field("model", model)
    field("response_format", "json")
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
        "commands": [{"name": "device", "description": "show or set the microphone (VOICE_DEVICE) for this session"}],
        "keys": ["ctrl+alt+v"],
        "hooks": [],
    })
    rec = None
    busy = threading.Lock()

    def finish():
        nonlocal rec
        r = rec
        rec = None
        if r is None:
            return
        try:
            path = r.stop()
            size = os.path.getsize(path) if os.path.exists(path) else 0
            if size < 1600:
                say("nothing was heard")
                return
            say("transcribing…")
            text = transcribe(path)
            if not text:
                say("nothing made out of it")
                return
            emit({"type": "event", "name": "transcript", "event": {
                "text": text, "action": os.environ.get("VOICE_ACTION", "insert")}})
        except Exception as e:
            say(str(e))
        finally:
            try:
                os.unlink(path)
            except Exception:
                pass

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            frame = json.loads(line)
        except json.JSONDecodeError:
            continue
        kind = frame.get("type")
        op = frame.get("op")
        if kind == "notify" and op == "key_down":
            with busy:
                if rec is not None:
                    continue
                rec = Recorder()
                try:
                    rec.start()
                    say("listening… release the key when done")
                except Exception as e:
                    rec = None
                    say(str(e))
        elif kind == "notify" and op == "key_up":
            with busy:
                if rec is None:
                    continue
                threading.Thread(target=finish, daemon=True).start()
        elif kind == "request":
            payload = frame.get("payload") or {}
            if op == "command":
                args = (payload.get("args") or "").strip()
                if payload.get("command") == "device":
                    if args:
                        os.environ["VOICE_DEVICE"] = args.split()[0]
                        text = "microphone input set to :%s for this session" % args.split()[0]
                    else:
                        text = "microphone input :%s (ffmpeg -f avfoundation -list_devices true -i \"\" lists them)" % os.environ.get("VOICE_DEVICE", "0")
                    emit({"type": "response", "id": frame["id"], "ok": True, "result": {"text": text}})
                else:
                    emit({"type": "response", "id": frame["id"], "ok": False, "error": "unknown command"})
            else:
                emit({"type": "response", "id": frame["id"], "ok": True, "result": None})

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
