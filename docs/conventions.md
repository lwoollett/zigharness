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

A skill is a directory containing a `SKILL.md` — no frontmatter, no
metadata, the file is the whole skill. Directories live in `./skills`
(the session's directory), `~/.zigharness/skills`, or `~/.agents/skills`;
a name present in several roots resolves to the project one. `/skills`
lists them (active ones highlighted); `/skill <name>` toggles one on or
off. An active skill's SKILL.md is appended to the system prompt every
turn — the same channel as conventions, so edits apply from the very
next model call. Skill state is per-session and in-memory.
