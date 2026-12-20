# Open issues

A code and TUI review of commit `4401859` (16 December 2026, Zig 0.17.1)
found 49 issues. Items 1 to 11 are being fixed separately. These are the
other 38, under their original numbers. File and line references are to
that commit.

Items 12, 39 and 49 come from reading the code. The rest were reproduced
with a fake model server or by calling the functions directly.

Fixed since: 12, 13, 14, 17, 18, 19, 22, 24, 26, 30, 34 (partial: the stopped-server half, 14498f9), 41, 43, 44, 45, 47, 49
(see `git log --grep "issue"`). Found since: 50.

## Decide first

12. **`improve` pushes to `origin main` by itself** (`src/main.zig:374`),
    but `AGENTS.md:40` forbids it. The README agrees with the code, so
    decide which is right. Suggested: drop the push.

## TUI

13. Every character counts as one column (`src/term.zig:320`). Chinese or
    Japanese text misplaces the cursor, and a pasted tab leaves a
    duplicate row per keystroke.
14. Multi-line pastes that use carriage returns garble the prompt row.
    tmux sends these, and [xterm, GNOME Terminal and urxvt reportedly do
    too](https://lists.gnu.org/archive/html/nano-devel/2020-03/msg00026.html).
15. While a turn runs, `ctrl+w`, `ctrl+u` and `ctrl+a` do nothing, and
    Enter on typed text is silently ignored (`src/tui.zig:1046`).
16. Replies appear a whole line at a time, so a long paragraph shows only
    `thinking…` until it ends.
17. The status also says `thinking…` while a tool runs, and a successful
    command's output is never shown.
18. With reasoning on (`ctrl+r`), typing erases the line being written,
    and the prompt disappears.
19. After older turns are trimmed, the spinner, prompt and info bar vanish
    until the reply starts (`src/agent.zig:634`).
20. `/skill` then Enter runs `/skills` (`src/tui.zig:86`). A prompt
    starting with a path such as `/etc/hosts` is rejected and cleared.
21. A `/btw` note queued just before esc and `/new` goes to the new session
    (`src/tui.zig:1284`). During tool calls, "note delivered" prints twice.
22. Bash timeouts show the wrong unit: 1,000 ms appears as `1000s`
    (`src/agent.zig:953`). A test expects the mistake
    (`src/harness_test.zig:965`).
23. Markdown flattens nested lists, splits wrapped list items and never
    recognises indented code (`src/markdown.zig:245`). A fence with a space
    before the language name is missed, so the rest of the reply shows as
    code.
24. Shrinking the window leaves old bar rows, the slash menu pushes the
    prompt off a 10-row window, and quitting leaves the info bar behind.
25. Every launch saves an empty session, so `resume` opens that instead of
    the last conversation. `/list` shows no date or first prompt.
26. The UI reads the transcript while the agent changes it
    (`src/tui.zig:555`, `src/agent.zig:884`). ThreadSanitizer reported four
    races; no crash was seen.

## Model calls, agent and tools

27. A complete reply without the final `[DONE]` is reported as a stall and
    not saved (`src/llm.zig:504`).
28. A reply cut off by the length limit is treated as complete, with no
    notice.
29. A stall after the usual empty first chunk isn't retried, although the
    README says it is (`src/llm.zig:493`).
30. `temperature: 0` is always sent and can't be changed
    (`src/llm.zig:153`). [gpt-5-nano rejects it with a
    400](https://github.com/openai/openai-guardrails-js/issues/29).
31. A `null` id or name in a tool call fails the reply, and calls without
    ids all become `call_0` (`src/llm.zig:96`, `src/llm.zig:298`).
32. A streamed line over 256 KB fails with `StreamTooLong`, or about 8 KB
    if the server doesn't use chunked encoding. A large `write` can hit
    this.
33. `/btw` followed by trimming can drop the current task from the model's
    view (`src/agent.zig:443`).
34. An MCP message over 16 KB fails (`src/mcp.zig:122`): a 45-tool server
    showed as unavailable, and a 20 KB result also broke the next call. The
    fix for hung MCP calls, among items 1 to 11, should cover this half.
    Server error output also prints over the UI (`src/mcp.zig:176`).
35. The total limit on `AGENTS.md` files isn't enforced: 94 KB loaded
    against a documented 48 KB (`src/agent.zig:228`).
36. The "missing field" error can name fields that were supplied
    (`src/tools.zig:205`). Reading an empty file counts as a failure
    (`src/tools.zig:288`).
37. Interrupting a tool saves an extra empty turn (`src/agent.zig:610`).
38. Memory only grows: 295 MB at peak for a 2.4 MB transcript.
39. The system prompt is counted twice when deciding whether to trim
    (`src/agent.zig:633`, `src/agent.zig:646`).
40. Commands the model runs can read `ZIGHARNESS_API_KEY` if it's set in
    the shell that started the harness.

## CLI, install and docs

41. `ctrl+c` during `run` leaves the command running and saves nothing.
42. `resume 2` sends "2" as a prompt to the latest session, and a mistyped
    number silently uses the latest session (`src/main.zig:104`).
43. The key file and database are created readable by other users, unless
    the home folder blocks them. `chmod 700 ~/.zigharness` works around it.
44. `install.sh` builds `~/repos/zigharness`, not the checkout it is run
    from, unless `ZIGHARNESS_REPO` is set. Changes in a checkout anywhere
    else aren't installed.
45. It installs a ReleaseFast build, which turns off Zig's safety checks.
    ReleaseSafe would stop on a bug that ReleaseFast runs straight past.
46. If two copies launch at the same moment, one can fail with
    `StorageError`.
47. The README code block opened at line 135 isn't closed until line 246,
    so the key table and four sections display as code.
48. The README says a turn ends when a tool fails, but it carries on. It
    also doesn't say MCP servers must support the 2026-07-28 protocol;
    older ones show as `unavailable (ProtocolError)`.
49. `NOTES.md` stops at cycle 21, and `bash_plan.md` is a finished plan.
    `zomDebugClock` and `Root.last_session` are unused.

## Found since

50. `/skill` during a turn changes the list of active skills while the
    agent reads it (`toggleSkill` in `src/tui.zig`). ThreadSanitizer reports
    it; no crash was seen. Suggested: make it wait for the turn, as `/model`
    does.
