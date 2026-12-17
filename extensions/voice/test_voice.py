#!/usr/bin/env python3
"""voice.py as the harness sees it, over its stdio, with stand-ins for
ffmpeg and whisper-cli on PATH: no microphone, model or network.

    python3 extensions/voice/test_voice.py
"""
import array, glob, http.server, json, math, os, queue, subprocess, sys, tempfile, threading, time, unittest, wave

HERE = os.path.dirname(os.path.realpath(__file__))

# Writes the sample at once, then records until it is told to stop.
FFMPEG = """#!/bin/sh
case "$*" in *list_devices*)
  echo '[AVFoundation indev @ 0x1] AVFoundation video devices:' >&2
  echo '[AVFoundation indev @ 0x1] [0] A Camera' >&2
  echo '[AVFoundation indev @ 0x1] AVFoundation audio devices:' >&2
  echo '[AVFoundation indev @ 0x1] [0] USB Audio  [uid:x:1] [serial:2]' >&2
  echo '[AVFoundation indev @ 0x1] [1] Built-in Microphone' >&2
  exit 1;;
esac
echo $$ >> "$FAKE/ffmpeg.pids"
if [ -f "$FAKE/mic-fails" ]; then echo 'Input/output error' >&2; exit 1; fi
if [ -f "$FAKE/mic-hangs" ]; then trap '' INT; : > "$FAKE/hanging"; while :; do sleep 0.1; done; fi
for out; do :; done
cp "$FAKE/sample.wav" "$out"
trap 'exit 0' INT TERM
while :; do sleep 0.02; done
"""

# Answers with what the file beside it says, once nothing holds it back.
WHISPER = """#!/bin/sh
echo "$*" >> "$FAKE/whisper.args"
while [ -f "$FAKE/whisper-waits" ]; do sleep 0.02; done
cat "$FAKE/says"
"""


def wav(path, loud, seconds=1.0):
    n = int(16000 * seconds)
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(16000)
        w.writeframes(array.array("h", [int(loud * math.sin(i / 6)) for i in range(n)]).tobytes())


class Voice(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = tmp.name
        self.write("ffmpeg", FFMPEG, 0o755)
        self.write("whisper-cli", WHISPER, 0o755)
        self.write("says", "\n Add a test,\n then run it.\n")
        self.write("model.bin", "")
        wav(self.at("sample.wav"), 8000)
        # The extension alone in a directory: the checkout's .env and stt
        # are the user's.
        with open(os.path.join(HERE, "voice.py")) as f:
            self.write("voice.py", f.read())
        self.env = {"PATH": self.dir + ":/usr/bin:/bin", "HOME": self.dir, "TMPDIR": self.dir, "FAKE": self.dir,
                    "VOICE_WHISPER_MODEL": self.at("model.bin")}

    def at(self, name):
        return os.path.join(self.dir, name)

    def write(self, name, text, mode=0o644):
        with open(self.at(name), "w") as f:
            f.write(text)
        os.chmod(self.at(name), mode)

    def start(self, **env):
        self.p = subprocess.Popen([sys.executable, self.at("voice.py")], env={**self.env, **env}, text=True,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.addCleanup(self.stop)
        self.frames = queue.Queue()
        threading.Thread(target=lambda: [self.frames.put(json.loads(l)) for l in self.p.stdout], daemon=True).start()
        self.assertEqual(self.next()["type"], "catalog")

    def stop(self):
        self.p.stdin.close()
        self.p.wait(5)
        self.p.stdout.close()

    def send(self, **frame):
        self.p.stdin.write(json.dumps(frame) + "\n")
        self.p.stdin.flush()

    def key(self, op, **payload):
        self.send(type="notify", op=op, payload=payload)

    def next(self):
        return self.frames.get(timeout=10)

    def note(self):
        f = self.next()
        self.assertEqual(f.get("name"), "note", f)
        return f["event"]["text"]

    def hold(self):
        self.key("key_down", releases=True)
        self.assertIn("release the key", self.note())
        self.key("key_up")

    def recordings(self):
        return glob.glob(self.at("zigharness-voice-*"))

    def wait_for(self, done):
        end = time.monotonic() + 10
        while not done() and time.monotonic() < end:
            time.sleep(0.02)
        self.assertTrue(done())

    def test_held_key_becomes_text(self):
        self.start()
        self.hold()
        self.assertEqual(self.note(), "transcribing…")
        self.assertEqual(self.next()["event"], {"text": "Add a test, then run it.", "action": "insert"})
        self.wait_for(lambda: not self.recordings())
        with open(self.at("whisper.args")) as f:
            self.assertIn("-m %s" % self.at("model.bin"), f.read())

    def test_toggle_terminal_is_told_to_press_again(self):
        self.start()
        self.key("key_down", releases=False)
        self.assertIn("press the key again", self.note())

    def test_second_hold_while_the_first_is_transcribed(self):
        self.write("whisper-waits", "")
        self.start()
        self.hold()
        self.assertEqual(self.note(), "transcribing…")
        self.hold()
        os.unlink(self.at("whisper-waits"))
        got = [self.next() for _ in range(3)]
        self.assertEqual(sum(f["name"] == "transcript" for f in got), 2, got)

    def test_silence_is_not_transcribed(self):
        wav(self.at("sample.wav"), 1)
        self.start()
        self.hold()
        self.assertIn("only silence", self.note())
        self.assertFalse(os.path.exists(self.at("whisper.args")))

    def test_no_speech(self):
        self.write("says", " [BLANK_AUDIO]\n (wind blowing)\n")
        self.start()
        self.hold()
        self.note()
        self.assertEqual(self.note(), "no speech heard")

    def test_microphone_that_will_not_open(self):
        self.write("mic-fails", "")
        self.start()
        self.key("key_down")
        self.assertIn("Input/output error", self.note())

    def test_microphone_that_hangs(self):
        self.write("mic-hangs", "")
        self.start()
        self.key("key_down")
        self.wait_for(lambda: os.path.exists(self.at("hanging")))
        self.key("key_up")
        self.assertIn("it did not open", self.note())

    def test_safety_stop_still_delivers(self):
        self.start(VOICE_MAX_SECONDS="2")
        self.key("key_down")
        self.note()
        self.assertIn("stopped after", self.note())
        self.assertEqual(self.note(), "transcribing…")
        self.assertEqual(self.next()["name"], "transcript")

    def test_quitting_closes_the_microphone(self):
        self.start()
        self.key("key_down")
        self.note()
        self.stop()
        with open(self.at("ffmpeg.pids")) as f:
            pid = int(f.read())
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)
        self.assertEqual(self.recordings(), [])

    def test_device(self):
        self.start()
        self.send(type="request", id=1, op="command", payload={"command": "device", "args": ""})
        self.assertEqual(self.next()["result"]["text"], "microphone: default\n  0  USB Audio\n  1  Built-in Microphone")
        self.send(type="request", id=2, op="command", payload={"command": "device", "args": "Built-in Microphone"})
        self.assertIn("Built-in Microphone", self.next()["result"]["text"])

    def test_missing_model_says_so(self):
        self.start(VOICE_WHISPER_MODEL=self.at("none.bin"))
        self.hold()
        self.note()
        self.assertIn("no Whisper model at", self.note())

    def test_whisper_endpoint(self):
        seen = []

        class Api(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                seen.append((self.path, self.headers["Authorization"], self.rfile.read(int(self.headers["Content-Length"]))))
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b'{"text": "From the API."}')

            def log_message(self, *a):
                pass

        api = http.server.HTTPServer(("127.0.0.1", 0), Api)
        threading.Thread(target=api.serve_forever, daemon=True).start()
        self.addCleanup(api.server_close)
        self.addCleanup(api.shutdown)
        self.start(VOICE_TRANSCRIBER="openai", VOICE_API_KEY="test", VOICE_BASE_URL="http://127.0.0.1:%d/v1" % api.server_port)
        self.hold()
        self.note()
        self.assertEqual(self.next()["event"]["text"], "From the API.")
        path, auth, body = seen[0]
        self.assertEqual((path, auth), ("/v1/audio/transcriptions", "Bearer test"))
        self.assertIn(b"whisper-1", body)
        self.assertIn(b"RIFF", body)


if __name__ == "__main__":
    unittest.main()
