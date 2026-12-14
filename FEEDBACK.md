# Feedback log — harness UX and tool friction

Observed from the outside (a user watching a session) and the inside
(the model driving the tools), during cycle 19 on 2026-12-14. Each item
names where the behavior lives in the source, so a future cycle can
verify it before acting. Nothing here is a commitment; the project rule
still applies: new surface only when a notes entry asks for it.

## From the user's seat

### 1. The turn limit is hit on small changes

**Observed.** "Tool limit is too low to start off with. You hit the tool
limit within a couple of minutes, doing a pretty small change."

**What the limit is.** `Turn.max_turns` (`agent.zig`) defaults to 25 and
`main.zig` passes 25 for every command except `improve` (60). One
"round" is one model call, however many tool calls it carries — so the
budget is 25 model round-trips per prompt, not 25 tool invocations. The
loop stops with `error.MaxTurns`, the sink prints
`turn failed: MaxTurns — session N is resumable`, and the session is
indeed resumable, but the work stops there and the user has to type
"continue".

**Why 25 is too few for real work.** A careful change costs far more
rounds than it looks: read the file, check a std API, read a second
file, edit, build, read the error, edit again, run the gate, review the
diff, commit. Cycle 19's `read` change — 43 lines in one function plus
two tests — took about 25 model calls *with* the author knowing the
codebase; several were spent on the tool friction in §3 below, which the
user pays for twice. The limit was chosen when the loop was younger and
the tool set smaller (cycle notes 1–12). It is a runaway guard, not a
budget: it exists so a model that loops forever stops. A loop that
repeats forever hits 25 and 80 equally; a model doing real work does not.

**Also unstated.** The README does not mention the limit, the `MaxTurns`
message does not say what the number was, and the user has no way to
see how many rounds are left (the session meter shows context, model
calls and omitted turns — the call count is there, but the *cap* is
not).

**Options, smallest first.**
- Raise the default (60 matches `improve`, which is the same loop on
  the same repo and was raised to 60 precisely because 25 was "too
  tight" — cycle 13). One-line change, plus a README line stating the
  limit and that a hit limit is resumable.
- Make the `MaxTurns` failure say the number: `MaxTurns (25 model
  calls) — session N is resumable; reply "continue" to go on`.
- Add `ZIGHARNESS_MAX_TURNS` so a long job is not forced through a
  resume. Config surface; only if the raise proves insufficient.
- Make the TUI offer "continue?" after a `MaxTurns` failure instead of
  a bare error line. New UI surface; a later cycle.

### 2. No input while the model is working

**Observed.** "I don't have an input surface while you're thinking or
doing things, so if I wanted to stop or provide additional context, I
wouldn't be able to."

**What exists.** While a turn runs, `Ui.onKey` routes only `esc` and
`ctrl+c` to `interrupt()`, which sets the atomic flag the agent polls
between steps (and `bash` polls every 100 ms). Anything else typed is
appended to the input buffer as *type-ahead for the next prompt* — but
`drawPrompt` is called only when `!busy`, so the user sees nothing as
they type. From the outside that is indistinguishable from a dead
keyboard. `ctrl+r` (reasoning toggle) is the only other live control.

**What is missing, by degree.**
- *Visibility of type-ahead (small).* Draw the prompt line under the
  status line while busy, so typed text is shown as buffered. No
  protocol change: the text is already kept, just never displayed.
- *Steering (medium).* Deliver a message to the running turn — "stop,
  you're in the wrong file", "the test fixtures are in `../zom`". The
  event queue is one-directional (`Shared.queue`, agent → UI); the only
  agent-bound channel is the interrupt flag. Steering needs a second
  queue whose contents the loop drains *between* tool calls: persist
  the partial round-trip, append the user message, continue the same
  turn. The agent already has the exact seam for this — the
  `isInterrupted` check at the top of the tool-call loop — so it is a
  matter of "why was I interrupted" rather than a new control path.
  Caveat worth a design note: a tool result already in flight changes
  what "the next prompt" means, so the steered message must land after
  the current round-trip's tool results, as a user message, which is
  exactly how `interrupt` + resume already behaves.
- *Stop is covered.* Esc/Ctrl-C already work and the README documents
  them; the user's statement is about *context*, not about the
  interrupt. The real gap is steering.

**Sequence.** Type-ahead visibility first — it is a few lines and it
makes the existing interrupt feel responsive ("I typed, it registered").
Steering is the valuable one and deserves its own cycle and a
regression test (a steered message must never be lost, never reordered
before the tool results it follows, and must appear in the stored
transcript).

## From the model's seat (the tools)

### 3. `edit` refuses valid multi-line replacements without a reason

**Observed.** Three `edit` calls with correct, unique, multi-line
`oldText`/`newText` came back `Invalid arguments for edit.` Each
retry was a blind variant (less context, more context); after the
third, the model abandoned `edit` for a Python heredoc through `bash`,
which defeats the tool's purpose (uniqueness check, "read before
edit" discipline, the `[tool edit]` trace).

**Where.** `tools.zig:edit` → `Args(EditArgs).parse`, which is
`std.json.parseFromSliceLeaky(...)` with `catch null` — every parse
failure, whatever its cause, becomes the one string "Invalid arguments".
The *helpful* errors ("not found", "matches more than once") are only
reachable after parsing succeeds.

**Why it matters more than it looks.** An unexplained refusal reads as
the model's own mistake, so it retries blindly — and each retry is a
round-trip against the limit in §1. One `catch null` is upstream of
every diagnostic the tool has.

**Candidates.** (a) Parse with the error kept: report `@errorName` plus
the byte offset the parser stopped at, so a malformed payload is
fixable in one retry. (b) Reproduce the exact rejections from cycle 19
before changing anything — the payloads contained `{d}`/`{s}` format
strings, `**`, and many braces; a JSON-escaping slip in the *model's*
output is a possible cause, and if so the fix is a clearer message, not
a parser change. (c) The `write` tool has the same `catch null`.

### 4. Tool errors name the failure but not the fix

`read`: "Cannot read {path}: {errorName}". `edit`: "Cannot write
{path}: {errorName}". These are accurate and recoverable — the design
goal ("the model should see 'No such file' and recover, not crash") is
met — but `errorName` is a Zig identifier (`FileNotFound`,
`AccessDenied`, `IsDir`). Cycle 19 added two messages that say what to
do next ("use bash (tail -c +N path)", "is a directory"); the rest
could follow the same shape. Low priority; list it so the pattern has
a home.

### 5. `read` still has no way to start past byte 65,536

Cycle 19 made an over-limit file return its head plus a working `tail
-c` hint. The hint is a workaround: `offset` is line-based and re-reads
from byte 0, so a 500 KB log can only be paged through `bash`. A
`read` that could start at a byte offset (or a `tail` mode) would close
it. New surface — needs an explicit candidate before it is built.

## What worked, for the record

- `edit`'s uniqueness rule refused a replacement whose `oldText` was
  retyped from memory with one character wrong — exactly the right
  call; the model fell back to reading the file first.
- `bash`'s process-group kill and the 100 ms interrupt poll are why
  §2's "stop" half is already fine.
- The probe-to-a-file trick (cycle 13) caught a wrong hint in cycle
  19's own `read` marker before the regression test did.
