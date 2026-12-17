# Project conventions and skills

An `AGENTS.md` (or `CLAUDE.md`) tells the agent how a project works:
build and test commands, style, things not to touch. The harness reads
them into the system prompt, re-reading every turn so edits apply at
once:

- `~/.zigharness/AGENTS.md` — your rules, applied everywhere;
- `~/.agents/agents.md` — the user-wide agent-files location, also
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

## Skills

A skill is a directory with a `SKILL.md`: how one kind of task is done, and
optionally files beside it. They are looked for in `skills/` and
`.agents/skills/` of the session's directory, then in `~/.zigharness/skills`
and `~/.agents/skills`. The first of a name wins.

```markdown
---
name: deploy
description: Deploys the site. Use when asked to release, deploy or roll back.
---
1. ...
```

**The model uses them by itself.** It is told each skill's name, description
and file, and reads the file when a request fits, which shows as `● Skill
deploy`. So the description is what counts: say what it does and when to use
it. Without one, the first line of text stands in. One with
`disable-model-invocation: true` (or `enabled: false`) is left for you.

**You can switch one on** with `/skill NAME`: the whole file is then in the
prompt on every call of this session, until you switch it off. `/skills`
lists them all.

The list is read anew for each call, so a new or changed skill counts at
once. It costs tokens, though the provider's cache holds it: about 100 for a
skill. A description is cut at 1 KB, and the whole list is kept to about
32 KB by shortening them all.

As with `AGENTS.md`, a project's skills are followed without asking. Start
zigharness only in projects you trust.
