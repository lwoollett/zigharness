# zigharness

A minimal coding agent for the terminal, in Zig. One binary, one loop, four
tools, and sessions kept in [zom](https://github.com/lwoollett/zom).

```
prompt ──► LLM ──► tool calls? ──no──► answer
             ▲          │
             └── yes ───┘  read / bash / edit / write run for real
```

- **Any OpenAI-compatible model**, from any number of providers; switch
  mid-session with `/model`.
- **Nothing lost**: each step is saved as it happens, so a session resumes
  after a crash, an interrupt or a failed call.
- **Long sessions**: a full context becomes a handoff note, not a hole.
- **Yours to extend**: `AGENTS.md` conventions, skills, MCP servers, and
  extensions in any language.

## Install

Needs Zig 0.17.1 or later. The installer also fetches `zom`, next to the
clone, if it is not there.

```sh
git clone git@github.com:lwoollett/zigharness.git
cd zigharness
./install.sh
```

This puts `zigharness` in `~/.local/bin`. Then say where your models are, in
`~/.agents/providers.yaml`, and put the key in `~/.agents/.env`:

```yaml
zai:
  api_base: https://api.z.ai/api/coding/paas/v4
  api_key: ${Z_AI_API_KEY}
  models: [glm-5.4, glm-5.3-flash]
```

## Use

```sh
zigharness                  # a new session
zigharness resume           # back into the last one
zigharness run "..."        # one prompt, then exit
zigharness list             # all sessions; `show N` prints one
```

`/` opens the menu of commands, `!ls` runs a command for you alone, `esc`
interrupts. `run --json`, `--system` and `--tools` are for programs that run
agents; `zigharness --help` has them all.

The agent runs commands and changes files without asking first. Use it where
that is all right.

## The .agents protocol

zigharness works towards the [.agents protocol](https://dotagentsprotocol.com):
one `~/.agents` folder that every agent tool reads, rather than one for each.
What it reads today:

| in `~/.agents` | |
|---|---|
| `agents.md` | instructions for every session |
| `skills/<name>/SKILL.md` | [skills](docs/conventions.md#skills), which the model picks by their descriptions |
| `agents/<name>/agent.md` | specialists with their own prompt, model and tools, through the `zigharness-agents` extension |
| `providers.yaml`, `.env` | [providers](docs/providers.md) and their keys; our addition, not part of the protocol |

A project's own `.agents/skills/` is read too.

Not yet: the rest of a project's `.agents/` folder, `mcp.json`, `models.json`,
`system-prompt.md`, `memories/` and `tasks/`.

## More

- [The TUI](docs/tui.md): keys, commands, what is on screen
- [Providers and models](docs/providers.md)
- [Context](docs/context.md): what happens when it is full
- [Conventions and skills](docs/conventions.md)
- [Extensions](docs/extensions.md): writing one
- [Configuration](docs/configuration.md): variables, errors, limits
- [Development](docs/development.md): layout, tests, `improve`
