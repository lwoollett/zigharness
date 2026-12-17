# zigharness

A minimal coding-agent harness in Zig 0.17, persisted on the
[zom](https://github.com/lwoollett/zom) runtime. Based off pi, except more
minimal.

One binary. One loop. Four built-in tools plus `trim` and MCP tools. Sessions are zom objects.

## What it does

```
prompt ──► LLM ──► tool calls? ──no──► answer
             ▲          │
             └── yes ───┘  read / bash / edit / write run for real
```

Assistant text streams token-by-token (SSE). Each round-trip is a `Turn`
stored in the session's zom sequence the moment its tool results are in,
so a failed call mid-loop leaves a session you can resume; the prompt and
any text that had arrived are kept too. The transcript
is rebuilt from the stored turns on every start.

- `read` — file → numbered lines (offset/limit)
- `bash` — `bash -c`, captured stdout+stderr+exit code, timeout
- `edit` — exact `oldText` → `newText`; ambiguous matches are an error, never a guess
- `write` — create/overwrite, makes parent directories
- `trim` — the model trims its own context: drops older turns from view
  (the store keeps everything; resume restores full history), leaving a
  short note so the facts survive the cut, and every later one
- MCP tools — servers from `ZIGHARNESS_MCP` join every turn as
  `<server>__<tool>`, dispatched to the server's `tools/call`
- Extensions — subprocesses under `~/.zigharness/extensions/` or
  `ZIGHARNESS_EXTENSIONS` (see [Extensions](#extensions)): their tools
  join the turn as `<id>__<tool>`, `/ext <id> <command>` runs a command,
  a held key chord reaches them, and they can put text in the prompt

Limits, so a refusal is never a surprise: `read`, `edit` and `write` work
up to 16 MiB per file (`read` pages within it by line; over it, the
result says so and names a `tail -c` that works); one tool result is at
most 64 KB, with a marker saying where it was cut and how to continue.
Longer `bash` and MCP output keeps its start and, mostly, its end, where a
build says what went wrong; a command itself runs on, up to 64 MiB of
output. A `bash` command is stopped after 60 s without output or 10 minutes
in all; a `timeout` from the model limits the whole run instead. A process
it leaves in the background does not hold it up: the result comes back when
bash exits, with a note that the process is still running. An MCP server
has 60 s to answer each request at startup and 10 minutes for a tool call. A
turn has no cap on model calls: it runs until the reply calls no tools, a
tool fails, or you interrupt it (esc). Tool output
must be text, so bytes that are not valid UTF-8 are replaced with U+FFFD
before they become message content — JSON string content cannot carry
them, and the API would reject the whole request. A tool
error names the cause and, where there is one, the fix.

## Install

Requires zig 0.17.1+ and a clone of this repo (the `zom` dependency
resolves via a relative `../zom` path, so the clone must sit beside a
zom checkout — or edit `build.zig.zon` to point elsewhere).

    git clone git@github.com:lwoollett/zigharness.git ~/repos/zigharness
    cd ~/repos/zigharness
    ./install.sh

Installs `zigharness` into `~/.local/bin`, writes a starter
`~/.zigharness/.env` (set `ZIGHARNESS_API_KEY`), and keeps state in
`~/.zigharness/harness.db`. The installer runs the installed binary once
(`list`) and fails if it does not start, so a broken install is caught
before the first launch.

## Usage

```sh
zig build
export ZIGHARNESS_BASE_URL=https://integrate.api.nvidia.com/v1
export ZIGHARNESS_API_KEY=... ZIGHARNESS_MODEL=moonshotai/kimi-k3.1-pro

./zig-out/bin/zigharness               # interactive session (same as `tui`)
./zig-out/bin/zigharness tui          # interactive session
./zig-out/bin/zigharness tui 7        # resume session 7
./zig-out/bin/zigharness resume       # back into the TUI on the last session
./zig-out/bin/zigharness run "..."    # one turn, exit
./zig-out/bin/zigharness run --json "..."  # the same for programs: a JSON line per tool call, then one with the answer
./zig-out/bin/zigharness run --system FILE --tools read,bash "..."  # its own system prompt, and only these tools
./zig-out/bin/zigharness improve      # a self-improvement cycle on this repo
./zig-out/bin/zigharness list
./zig-out/bin/zigharness show 7
```

With no command at all, `zigharness` opens the TUI on a new session. `resume` with no text opens it on the most recent session instead (a new one if there is none); with text it is still the one-shot "continue the last session". `-h` / `--help` prints the usage.

### The TUI

Text prints into the normal terminal — scrollback, selection, copy and
search all work — and only the rows at the bottom are redrawn:

```
● Bash python3 test_cli.py

⠹ Running bash… (2.1s)
────────────────────────────────────────────────────────────
❯ now add a test for it
─────────━━━━━━━────────────────────────────────────────────
zigdemo (main)                                   gpt-4o-mini
○ 2.4k/128k (1%) · ↑9.1k ↓616
```

From the top: the tool call in progress; what is going on and for how
long; the prompt; the folder with its git branch, and the model; how full
the context window is — the same estimate `/cost` reports, bold from 75%
and red from 90% — and the tokens sent and received. A highlight moves
along the line under the prompt, amber while the model works and green
while a tool runs. A window of less than 12 rows gets no lines around the
prompt and no folder.

The prompt stays there, under the text as it streams, so you can keep
typing: slash commands run at once, anything else is held as type-ahead
for the next prompt. Only rows that differ are rewritten, all in one
write, and the cursor stays where you are in the input.

Typing `/` opens a menu of the slash commands at the bottom, filtered
as you type; `↑`/`↓` move the highlight, `tab` completes the highlighted
name (`enter` completes the ones that take an argument — `resume`,
`model`, `skill`, `btw` — and runs the rest), `esc` closes the menu and
leaves the text.

Assistant replies are rendered as markdown when stdout is a terminal:
headings, fenced and indented code (a dim `│` bar, body verbatim),
lists, quotes, rules, and inline `code`, **bold** and *italic*.
Anything it does not recognise passes through as text. Control characters
in what a model, tool or server sends are spelled out (`^[` for ESC), never
obeyed, so a command cannot hide part of itself; only `!command` output and
piped replies are left as they are. A reply is
rendered line by line as it streams, so a heading is styled before it
prints; a line still arriving when the turn is interrupted is printed
as-is and an open code block is closed. Piped output is the model's
text verbatim.

Your prompt is echoed in bold with a bar along it, so it is easy to find
between replies. Reasoning is hidden, and leaves a line that says how much
there was (`▸ Thought (~106 tokens)`); `ctrl+r` shows it. A tool call is a
card:

```
● Edit cli.py
│       args = p.parse_args()
│ -     print(f"{args.name}: ready")
│ +     print(render(args))
╰─ ✓ +1 −1 · 1ms
```

It opens with what is being done, whole however long: the command (every
line of a heredoc), the path, `key: value` lines for a server's tool.
Under that is what came of it: the last three lines a command printed, or
ten if it failed; one diff for an edit, up to twenty lines; the first ten
lines of a file it wrote. The closing row has the outcome, a count or the
reason it failed, and the time it took. This is cut short for the screen
only: the model gets the whole result. `NO_COLOR` gives the same shape as
plain text, and so do `run` and `resume`.

A line starting with `!` runs in bash here — the session's cwd, the
same executor and process-group handling as the `bash` tool — and its
output prints dim, stdout then stderr, with a status line only when
the exit was not clean (`exited with code 3`, `timed out` after 60 s
without output, `interrupted by user`) or a process was left running in
the background. It is for you, not the model: nothing is added to the
transcript, nothing is persisted, and `/cost` and the footer do not
move. It runs while a turn is running too (never type-ahead): the
output lands between the model's deltas and the reply goes on below
it. One at a time — a second is refused — and `esc` interrupts it
together with whatever else is running, since there is one interrupt
flag. The output is capped at 4 MiB (the command is stopped and the
line says so). `  !ls` with a
leading space is a prompt, as typed. `!` alone prints the usage.

```
▌ Read note.txt and tell me the secret word

● Read note.txt
╰─ ✓ 1 line · 1ms

The secret word is pinecone.

❯ !ls fixtures
note.txt
```

| key | |
|---|---|
| `enter` | submit |
| `alt+enter` / `ctrl+j` | newline inside the prompt |
| `↑` / `↓` | prompt history; with the slash menu open, move its highlight (`↓` off the end closes it) |
| `tab` | complete the highlighted slash command (`/` alone opens the menu) |
| `ctrl+a` `ctrl+e` | start / end of line |
| `ctrl+u` `ctrl+k` `ctrl+w` | clear line / kill to end / kill word |
| `esc` / `ctrl+c` / `/stop` | interrupt what is running: a running command's whole process group is killed within ~100ms, and a model or MCP call ends as fast, silent or not. A `!command` and a turn running together are both interrupted. `esc` closes the slash menu first if it is open; idle, both clear the input |
| `!<command>` | run it in bash here; the output prints and is not sent to the model. Works mid-turn; one at a time |
| `/btw <note>` | steer the running turn: the note reaches the model on its next call — the current round-trip is persisted first, the note follows it as a user message, and the turn continues. Tool calls the model had queued before the note are skipped and marked as such. When nothing is running the note is simply sent as the next prompt |
| `ctrl+d`, `ctrl+c` on an empty line | quit |

The slash commands, as the menu lists them: `/new` `/resume N` `/list`
`/model [name]` `/cost` `/btw <note>` `/stop` `/skills` `/skill <name>`
`/conventions` `/ext [id [command [args]]]` `/help` `/quit` (aliases
`/exit` `/q` `/agents` complete too). `/model` alone shows the model; with a
name it switches mid-session, applies from the next turn and is stored on
the session so a resume keeps it. `ctrl+r` shows or hides the model's
reasoning as it streams.

With stdin not a tty the TUI degrades to line-driven mode, one prompt per
line until EOF — `printf 'hello\n/quit\n' | zigharness tui` — which is
also how it is tested end to end.

State lives in `~/.zigharness/harness.db`.

The system prompt ends with a session meter (how full the context is, in
tenths, and the turns omitted) so the model can pace itself. It is that
coarse so the prompt stays the same from call to call and the provider's
prefix cache keeps working. Fixed-
threshold compaction is opt-in with `ZIGHARNESS_COMPACT=1` — by default
older turns are trimmed only as a last resort, when the next request
would not fit the window at all.

### Errors and stalls

A call the API refuses ends the turn with the API's own message (`error:
HTTP 401: …`). 429 and 503 get up to 8 attempts in all, with growing pauses
and the reason in the status row.

Zig's HTTP client has no read timeout, so the harness arms a watchdog per
model call: no data for `ZIGHARNESS_STALL_TIMEOUT_MS` (120s) and the socket
is shut down, which wakes the blocked read. A stall before any text arrived
is retried like a 503; after text has streamed the turn fails as `Stall`
rather than repeat itself. A server that hangs up mid-stream is the same
error instead of a silently truncated answer. The same watchdog cuts the
call when you interrupt it or quit, and an interrupt also ends one that is
still connecting.

## Project conventions

An `AGENTS.md` (or `CLAUDE.md`) tells the agent how a project works:
build and test commands, style, things not to touch. The harness reads
them into the system prompt, re-reading every turn so edits apply at
once:

- `~/.zigharness/AGENTS.md` — your rules, applied everywhere;
- `~/.agents/AGENTS.md` — the user-wide agent-files location, also
  applied everywhere (checked after the harness-specific file);
- `AGENTS.md` in the session's directory **and every parent up to the git
  root** (or `$HOME` outside a repository), root first, so a session
  started in a subdirectory still gets the repo's rules and the closest
  file reads last. Files above the repository do not apply;
- **on touch**: the first time `read`, `edit` or `write` hits a file in a
  subdirectory with its own `AGENTS.md`, that file is activated — shown
  as `conventions: +…` — and applies from the very next model call on, for
  the rest of the session. A monorepo's per-package rules load only when
  the agent actually works there.

Each file appears under a `### path` heading; 48 KB in total, larger files
are cut with a marker. `/conventions` lists what applies right now.

## Extensions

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

`zigharness-voice`, a repository of its own, is one: hold `ctrl+alt+v`
to dictate into the prompt. `zigharness-swarm` is another: the model runs
several agents at once and gets their reports back.

## Skills

A skill is a directory containing a `SKILL.md` — no frontmatter, no
metadata, the file is the whole skill. Directories live in `./skills`
(the session's directory), `~/.zigharness/skills`, or `~/.agents/skills`;
a name present in several roots resolves to the project one. `/skills`
lists them (active ones highlighted); `/skill <name>` toggles one on or
off. An active skill's SKILL.md is appended to the system prompt every
turn — the same channel as conventions, so edits apply from the very
next model call. Skill state is per-session and in-memory.

## Self-improvement

`zigharness improve` runs an improvement cycle on the harness's own
source tree: a normal agent session whose working directory is this
repo and whose first message is a cycle protocol hardcoded in the
binary — read CYCLE-NOTES.md and `git log`, pick ONE small improvement,
implement it, gate on `zig build test`, commit, then append and commit
a dated CYCLE-NOTES.md entry (What / Learned / Tests / Next-cycle
candidates). A cycle that finds nothing safe appends a no-op entry
instead of forcing a change. Completed cycles push their commits to
`origin main` automatically (the push is part of the cycle protocol).

The repo is resolved without any compiled-in path: `ZIGHARNESS_SELF_REPO`
if set (it must point at a checkout), else a walk up from the binary —
`zig-out/bin` and `.zig-cache` both sit inside the repo — else a walk
up from the process cwd. A binary copied out of its checkout says so
instead of guessing. An optional argument is an operator hint that
rides at the end of the protocol — steering, not an order:

```sh
./zig-out/bin/zigharness improve "write the missing AGENTS.md"
```

Cycles are ordinary sessions: `list`, `show` and `resume` work on them.
History: cycles 1–12 were run externally by zom's 5-hourly improvement
cycle (their entries live in `../zom/CYCLE-NOTES.md`); from cycle 13
the log lives in this repo's CYCLE-NOTES.md, and the harness runs its
own cycles. Note that a cycle inherits the launching environment — a
cron-driven `improve` needs `zig` on its PATH.

## Context window

Every turn resends the transcript, so a long session would eventually
exceed the model's window and every later turn would fail. The harness
instead keeps the model's view inside a budget (`ZIGHARNESS_CONTEXT_TOKENS`,
default 128k): it estimates the next request from the transcript plus the
fixed overhead learned from the last measured `prompt_tokens`, and above
75% of the budget drops the oldest turn groups — never the current turn —
leaving one `[N earlier turns omitted]` note, until back under 50%. An API
refusal it recognises as too long drops one more group and retries. The
store keeps everything; only the model's view is windowed, so resuming
restores the full history. `/cost` shows the numbers.

## Config

| Variable | Default |
|---|---|
| `ZIGHARNESS_BASE_URL` (or `OPENAI_BASE_URL`) | `https://api.openai.com/v1` |
| `ZIGHARNESS_API_KEY` (or `OPENAI_API_KEY`) | — |
| `ZIGHARNESS_MODEL` | `gpt-4o-mini` |
| `ZIGHARNESS_DEBUG` | off — trace the HTTP/SSE transport to stderr |
| `ZIGHARNESS_CONTEXT_TOKENS` | `128000` — the model's window, for trimming |
| `ZIGHARNESS_COMPACT` | off — `1` turns on fixed-threshold compaction (trim at 75% down to 50%); the default trims only as a last resort, when the next request would not fit the window at all |
| `ZIGHARNESS_STALL_TIMEOUT_MS` | `120000` — no data for this long ends a model call |
| `ZIGHARNESS_MCP` | off — stdio MCP servers, `;`-separated, each `name=command [args...]` (no quoting); their tools join the turn as `<server>__<tool>` |
| `ZIGHARNESS_EXTENSIONS` | unset — `:`-separated extension directories, before the ones under `~/.zigharness/extensions/`; see [Extensions](#extensions) |
| `ZIGHARNESS_SELF_REPO` | unset — pin the checkout `improve` runs on (must contain `build.zig` and `src/main.zig`); when unset it is found by walking up from the binary, then the cwd |
| `ZIGHARNESS_DB` | `~/.zigharness/harness.db` — another database for this run, so a program that runs agents keeps their sessions out of your list and off `resume`; process environment only |
| `ZIGHARNESS_REASONING` | off — print reasoning in the one-shot commands |
| `NO_COLOR` | — |

The same keys may live in `~/.zigharness/.env` (global) and `./.env`
(project overrides global). The process environment beats both. Only
`ZIGHARNESS_*` and `OPENAI_*` keys are read from those files — a coding
agent runs inside other people's repos, whose `.env` must not be able to
repoint `PATH` or `HOME`. For the same reason `./.env` cannot set
`ZIGHARNESS_MCP`, `ZIGHARNESS_EXTENSIONS`, `ZIGHARNESS_BASE_URL`,
`OPENAI_BASE_URL` or `ZIGHARNESS_SELF_REPO`, which choose the programs that start and the
server your API key is sent to: they are ignored there, with a notice at
startup. Set them in the global file or the process environment.

A session remembers the model it was created with and keeps it on resume
unless `ZIGHARNESS_MODEL` is set in the process environment for that run.
`/model <name>` switches the live session's model; the new name is stored
on the session, so it also survives resume. An explicit `ZIGHARNESS_MODEL`
in the environment still wins on resume, since it may be pinned by scripts.
Relative paths in `read`/`edit`/`write`/`bash` resolve against the
session's directory, wherever you resume it from. If that directory is
gone they fail; they never fall back to the directory you started in.

Any OpenAI-compatible `/chat/completions` endpoint with streaming works.
Transient 429/503 are retried with exponential backoff (2s → 30s cap,
8 attempts); retries only happen before the first chunk, so text already
shown is never repeated.

## Layout

```
src/main.zig      CLI entry: tui / run / resume / improve / list / show; no args = tui
src/tui.zig       inline UI: worker thread, event rendering, slash commands
src/card.zig      a tool call as the terminal shows it, with what came of it
src/markdown.zig  markdown → ANSI, line at a time (TUI and tty one-shots)
src/term.zig      terminal primitives: raw mode, key decoder, line editor, rows redrawn in place
src/agent.zig     the loop, UI-agnostic: events in, persistence out
src/llm.zig       SSE chat-completions client (std.http, TLS), stream assembly
src/tools.zig     the tools (built-ins, trim, schemas)
src/mcp.zig       stdio MCP servers
src/ext.zig       extensions: manifests, the subprocess host, catalog, chords, hooks
src/model.zig     zom classes: Session owns a Seq of Turn
src/store.zig     persistence; transcript rebuild
src/harness_test.zig
```

`zig build test` runs the suite (it builds `zig-out/bin/zigharness` and
the MCP echo server first; the pty and MCP tests fail, never skip, when
those are missing). `zig build test-direct` runs the same test binary as
a plain child, so its own `All N tests passed.` line and exit code are
the gate, with no build-runner summary in between. Each test pins
something that broke live: the `tool_calls` replay must be an array (not the whole message
object), `tx.get` strings must be copied out of the transaction arena,
API error bodies must classify as `HttpStatus` not `BadJson`, fragmented
tool-call deltas must reassemble by index.
