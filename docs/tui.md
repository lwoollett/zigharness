# The TUI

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
and red from 90%, or only the tokens when the window is not known — and the tokens sent and received. A highlight moves
along the line under the prompt, amber while the model works and green
while a tool runs. A window of less than 12 rows gets no lines around the
prompt and no folder.

The prompt stays there, under the text as it streams, so you can keep
typing: slash commands run at once, anything else is held as type-ahead
for the next prompt. Only rows that differ are rewritten, all in one
write, and the cursor stays where you are in the input.

Typing `/` opens a menu of the commands, filtered as you type; `/model `,
`/resume ` and `/skill ` go on with a menu of what they take, where any
part of the name will do. `↑`/`↓` move, `tab` completes, `enter` picks,
`esc` closes the menu and leaves the text.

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
| `ctrl+r` | show or hide the model's reasoning |
| `ctrl+d`, `ctrl+c` on an empty line | quit |

| command | |
|---|---|
| `/new` | start a new session |
| `/resume N` | go on with a saved session |
| `/list` | the latest twenty sessions |
| `/model NAME [--default]` | switch the model, from the next turn on; `--default` also for new sessions ([providers](providers.md)) |
| `/compact [FOCUS]` | replace the conversation by a handoff note ([context](context.md)) |
| `/cost` | tokens used, and how full the context is |
| `/btw NOTE`, `/stop` | see above |
| `/skill NAME`, `/skills` | keep a [skill](conventions.md#skills) in the prompt, or no longer; list them |
| `/conventions` | the AGENTS.md files that apply here |
| `/ext [ID COMMAND]` | run an extension's command; alone, list them |
| `/help`, `/quit` | |

With stdin not a tty the TUI degrades to line-driven mode, one prompt per
line until EOF — `printf 'hello\n/quit\n' | zigharness tui` — which is
also how it is tested end to end.
