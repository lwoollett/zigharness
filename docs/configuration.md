# Configuration

| Variable | Default |
|---|---|
| `ZIGHARNESS_BASE_URL` (or `OPENAI_BASE_URL`) | `https://api.openai.com/v1` |
| `ZIGHARNESS_API_KEY` (or `OPENAI_API_KEY`) | — |
| `ZIGHARNESS_MODEL` | see [providers](providers.md); `gpt-4o-mini` when nothing else is set |
| `ZIGHARNESS_DEBUG` | off — trace the HTTP/SSE transport to stderr |
| `ZIGHARNESS_CONTEXT_TOKENS` | unset: the model's context window, for whichever model; see [context](context.md) |
| `ZIGHARNESS_STALL_TIMEOUT_MS` | `120000` — no data for this long ends a model call |
| `ZIGHARNESS_MCP` | off — stdio MCP servers, `;`-separated, each `name=command [args...]` (no quoting); their tools join the turn as `<server>__<tool>` |
| `ZIGHARNESS_EXTENSIONS` | unset — `:`-separated extension directories, before the ones under `~/.zigharness/extensions/`; see [extensions](extensions.md) |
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

Relative paths in `read`/`edit`/`write`/`bash` resolve against the
session's directory, wherever you resume it from. If that directory is
gone they fail; they never fall back to the directory you started in.

## Errors and stalls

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

## Limits

`read`, `edit` and `write` work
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
