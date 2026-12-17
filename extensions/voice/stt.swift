// The macos transcriber behind voice.py: the system speech recognizer
// on one wav file, the text on stdout. Built by `python3 voice.py
// make-stt`. Recognition is Apple's; with `requiresOnDeviceRecognition`
// false it may use the network, as Dictation does.
import Foundation
import Speech

let path = CommandLine.arguments[1]
let url = URL(fileURLWithPath: path)
// Speech delivers its callbacks on the main run loop: the main thread
// must keep pumping it (RunLoop.main.run) rather than block on a
// semaphore, or nothing ever comes back.
func pumpUntil(_ done: () -> Bool, _ seconds: Double) -> Bool {
  let deadline = Date().addingTimeInterval(seconds)
  while !done() && Date() < deadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
  }
  return done()
}
let locale = Locale(identifier: ProcessInfo.processInfo.environment["VOICE_LOCALE"] ?? "en-US")

// Ask first: without authorization the task never calls back, which
// reads as a hang. `.denied` is final for the process; the user must
// allow it under System Settings > Privacy & Security > Speech
// Recognition (or Microphone, for the recording itself).
var authStatus: SFSpeechRecognizerAuthorizationStatus = .notDetermined
SFSpeechRecognizer.requestAuthorization { status in
  authStatus = status
}
_ = pumpUntil({ authStatus != .notDetermined }, 10)
if authStatus != .authorized {
  switch authStatus {
  case .denied: print("ERR speech recognition is denied for this terminal (System Settings > Privacy & Security > Speech Recognition)")
  case .restricted: print("ERR speech recognition is not available on this device")
  case .notDetermined: print("ERR speech recognition permission was not answered in time; allow it under System Settings > Privacy & Security > Speech Recognition, then try again")
  default: print("ERR speech recognition is not authorized")
  }
  exit(3)
}

guard let rec = SFSpeechRecognizer(locale: locale) else {
  print("ERR no recognizer for \(locale.identifier)")
  exit(1)
}
let req = SFSpeechURLRecognitionRequest(url: url)
req.shouldReportPartialResults = false
if #available(macOS 10.15, *) {
  req.requiresOnDeviceRecognition = ProcessInfo.processInfo.environment["VOICE_ON_DEVICE"] == "1"
}
req.taskHint = .dictation

var settled = false
var failed = false
rec.recognitionTask(with: req) { result, error in
  if let e = error {
    print("ERR \(e.localizedDescription)")
    failed = true
    settled = true
    return
  }
  if let r = result, r.isFinal {
    print(r.bestTranscription.formattedString)
    settled = true
  }
}
let limit = Double(ProcessInfo.processInfo.environment["VOICE_RECOGNIZE_SECONDS"] ?? "60") ?? 60
_ = pumpUntil({ settled }, limit)
if !settled {
  print("TIMEOUT")
  exit(2)
}
if failed {
  exit(1)
}
