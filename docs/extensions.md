# Extensions

An extension is a program the harness runs as a subprocess and talks to
over stdio, one JSON line per frame — no SDK, any language. It is found
under `~/.zigharness/extensions/<dir>/` (a symlink to a checkout is
fine) or wherever `ZIGHARNESS_EXTENSIONS` points, when the directory
holds a `zigharness-ext.json`:

```json
{ "id": "voice", "version": "0.1.0", "entry": "./zig-out/bin/zigharness-voice" }
```

`id` is `[a-z][a-z0-9-]*`; `entry` is a path relative to the manifest
(it stays inside it) or a program on `PATH`; `args` is optional. On
start the harness sends `{"type":"hello","api":1,"id":...,"exe":...}`
(`exe` is the harness's own path) and the extension answers with its
catalog:

```json
{"type":"catalog","api":1,
 "tools":[{"name":"echo","description":"...","parameters":{...json schema...}}],
 "commands":[{"name":"hello","description":"..."}],
 "keys":["ctrl+alt+v"],
 "hooks":["session_start","turn_end","tool_result"]}
```

- **tools** join every turn as `<id>__<tool>`; a call arrives as
  `{"type":"request","id":N,"op":"tool_call","payload":{"tool":...,"arguments":{...}}}`
  and is answered
  `{"type":"response","id":N,"ok":true,"result":{"text":"...","isError":false}}`
  (or `"ok":false,"error":"..."` for a refusal — a failed result, not a
  fault). One result is at most 64 KB, as a built-in's. The payload also
  has `cwd`, the session's directory. A call may take as long as it needs
  if the extension sends some frame, any event will do, at least every two
  minutes. When the user interrupts, the harness stops waiting and sends
  `{"type":"notify","op":"cancel","payload":{"id":N}}`.
- **commands** run with `/ext <id> <command> [args]` (`op` `"command"`,
  payload `{"command":...,"args":"..."}`), and the `text` of the result
  prints. `/ext` lists what is loaded and its state.
- **keys** are chords — `ctrl`, `alt`, `shift` and a key (`v`, `f5`,
  `enter`, `tab`, `space`) — the harness forwards as notifications
  `key_down` / `key_up`. Press *and* release need the kitty keyboard
  protocol (Ghostty, kitty, foot, WezTerm, iTerm2 with it on); the
  harness asks the terminal once at startup, and `key_down` carries
  `{"releases":true}` if it answered. Letting go of the key ends the
  hold, whichever modifiers are still down; a second press does too,
  which is how a chord works in a terminal that reports no release.
- **hooks** are requests at the session's edges (`session_start`,
  `turn_end`, `tool_result` with the call's name, `failed`, `ms` and the
  first 8 KB of its text); a hook may answer `{"text":"..."}`, which
  prints as a note. Nothing is waited for that you do not subscribe to.

At any time an extension may push
`{"type":"event","name":"transcript","event":{"text":"...","action":"insert"}}`
— `"action"` is `insert` (the prompt) or `submit` (send it now, or leave
it in the prompt while a turn runs); any
other event's `text` prints as a dim `<id>: ...` line (a status, an
error). The harness polls each
extension once per loop, so nothing waits for a call to be open.

An extension never sees the harness's `.env` (its process environment is
the harness's, nothing more) and never touches the session; what it
knows is what a frame carries. One that breaks the protocol, exceeds a
limit (10 s to announce, 120 s of silence during a call, 4 MB per frame) or hangs up is
taken out — its tools and commands go with it, the session does not —
and `/ext` says why. Its stderr passes through, as an MCP server's does.

Two that exist, each in a repository of its own: `zigharness-voice` (hold
`ctrl+alt+v` to dictate into the prompt) and `zigharness-agents` (several
agents at once, and specialists from `~/.agents/agents`).
