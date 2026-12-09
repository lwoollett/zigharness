# zigharness

A minimal coding-agent harness in Zig 0.17, persisted on the
[zom](https://github.com/lwoollett/zom) runtime. Based off pi, except more
minimal.

One binary. One loop. Four tools. Sessions are zom objects.

## What it does

```
prompt ──► LLM ──► tool calls? ──no──► answer
             ▲          │
             └── yes ───┘  read / bash / edit / write run for real
```

Each round-trip is a `Turn` stored in the session's zom sequence the moment
its tool results are in, so a failed call mid-loop leaves a session you can
`resume`. The transcript is rebuilt from the stored turns on every start.

- `read` — file → numbered lines (offset/limit)
- `bash` — `bash -c`, captured stdout+stderr+exit code, timeout
- `edit` — exact `oldText` → `newText`; ambiguous matches are an error, never a guess
- `write` — create/overwrite, makes parent directories

## Usage

```sh
zig build
ZIGHARNESS_BASE_URL=https://integrate.api.nvidia.com/v1 \
ZIGHARNESS_API_KEY=... ZIGHARNESS_MODEL=moonshotai/kimi-k3.1-pro \
  ./zig-out/bin/zigharness run "explain what build.zig does"

./zig-out/bin/zigharness resume "now make it print the version too"
./zig-out/bin/zigharness resume 7 "..."   # a specific session
./zig-out/bin/zigharness list
./zig-out/bin/zigharness show 7
```

State lives in `~/.zigharness/harness.db`.

## Config

| Variable | Default |
|---|---|
| `ZIGHARNESS_BASE_URL` (or `OPENAI_BASE_URL`) | `https://api.openai.com/v1` |
| `ZIGHARNESS_API_KEY` (or `OPENAI_API_KEY`) | — |
| `ZIGHARNESS_MODEL` | `gpt-4o-mini` |

Any OpenAI-compatible `/chat/completions` endpoint works. Transient 429/503
are retried with exponential backoff (2s → 30s cap, 8 attempts).

## Layout

```
src/main.zig      CLI + agent loop
src/model.zig     zom classes: Session owns a Seq of Turn
src/store.zig     persistence; transcript rebuild
src/llm.zig       chat-completions client (std.http, TLS)
src/tools.zig     the four tools
src/harness_test.zig
```

`zig build test` runs the suite. Each test pins something that broke live:
the `tool_calls` replay must be an array (not the whole message object),
`tx.get` strings must be copied out of the transaction arena, API error
bodies must classify as `HttpStatus` not `BadJson`.
