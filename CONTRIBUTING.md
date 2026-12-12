<!--
SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>

SPDX-License-Identifier: 0BSD
-->

# Contributing

Thank you for your interest in contributing to this Maki plugin. At this early stage, the focus is
on bugs and workflow issues, but any type of contribution is welcome.

## Development setup

1. Fork and clone the repo with `--recurse-submodules`.
2. Install dev dependencies:
   - Lua 5.5
   - [bats-core](https://github.com/bats-core/bats-core) 1.14 or later
   - [jq](https://jqlang.github.io/jq/)
   - Python 3
   - [StyLua](https://github.com/JohnnyMorganz/StyLua)
   - [rumdl](https://github.com/rvben/rumdl)
   - [reuse](https://codeberg.org/fsfe/reuse-tool)
   - [just](https://just.systems/)
3. Ensure your editor loads [`.editorconfig`](./.editorconfig).
4. Run `just` to see available tasks.
5. Read and follow [`STYLE.md`](./STYLE.md).

## Maki config

Because this project's `.maki/` loads the plugin itself, a global install of
the plugin clashes with it. Temporarily disable loading in your global config
before launching Maki in this project.

The specialists in this project use pinned model IDs for the inference provider
Synthetic. If you use a different provider, change the
`model` table before launching Maki in this project.

Support in this plugin for collaborators using different providers with
different available model IDs is planned.

## Testing

Code that does not need to call into the Maki API is unit-tested with
[LuaUnit](https://github.com/bluebird75/luaunit), vendored as the submodule
`external/luaunit`. The standalone Lua interpreter is used because Luau's
require-by-string refuses this repository's layout (the entry file
`lua/specialist_subagents.lua` beside the package directory
`lua/specialist_subagents/` is an ambiguous component), while Lua's
`package.path` require resolves it.

Run with the command `just test`.

### End-to-end suite

The `e2e/` directory holds a bats suite that drives the `maki` CLI headlessly
(`maki -p`) against a fixture repository. It covers the headless behaviors:
plugin load and specialist discovery, review fan-outs and the review cache,
task dispatch, in-flight joins, background gating, path claims, ledger
corruption handling, and purge on raise. The behaviors that need a live TUI
session are listed under [Manual test list](#manual-test-list).

Every test builds its own fixture repository in a temporary directory: one
committed source file plus a small working-tree change, the plugin core
vendored into the fixture's `.maki/`, and minimal specialist definitions
written for the suite. The XDG state, config, and data directories point into
the temporary directory as well, so a run never touches real state.

The suite runs live model turns, which must be specified by the environment
variable `E2E_MODEL`.

Run the whole suite with the command `just e2e MODEL_ID`, one file
with `E2E_MODEL=MODEL_ID bats e2e/review-cache.bats`, or one test with
`E2E_MODEL=MODEL_ID bats --filter "cache hit" e2e`.

### Manual test list

The following behaviors need a live TUI session. Verify these cases by hand
when they change. Every prompt in this section goes into the main chat of a
Maki session in this repo. Results are read from four places: the `delegate`
tool result in the main chat, popups and the status bar, the `/tasks` tab
(specialist transcript tabs), and messages arriving in the main chat.

#### Permission relay status bar

Setup: a session not in YOLO/auto-approve mode; `permission_relay = true`
(default). This repo has no `.maki/permissions.toml`, so any specialist bash
call prompts.

Prompt to type:

```text
Dispatch a task to test-engineer with the brief: "Run exactly this command in bash and report its output: echo relay-probe"
```

Look for:

1. While the specialist's bash call is pending, a popup titled
   `specialist permission` opens at the input caret, showing the bash
   command.
2. The status bar shows the hints `y allow`, `s always`, `n deny`.
3. Press n: the popup closes, the status-bar hints clear, and the
   specialist receives the denial guidance, which begins with `The user denied this
call in the specialist permission relay.`, visible in the specialist's
   transcript tab under `/tasks` or in its final report.
4. Repeat with a fresh dispatch and do not answer: after ~55 s the window
   times out on its own, the hints clear, and the call is denied with the
   `relay timed out` guidance.

Note: s (`allow for this specialist`) caches the decision for that
specialist session only.

#### Background dispatch flow

Setup: `allow_background = true` (default); a live TUI session.

Prompt to type (a long brief, so the specialist stays running through the flow):

```text
Use delegate with background = true to dispatch a task to test-engineer with claims = ["lua/**"] and the brief: "Read STYLE.md, justfile, and spec/run.lua, then summarize the test setup in three sentences."
```

Look for:

1. The `delegate` tool result appears immediately and reads
   `Background dispatch bg-1 started: 1 specialist(s): test-engineer(task).`
2. Run `/tasks`: the test-engineer task is listed under this chat,
   and opening it shows the specialist's live transcript.
3. While it runs, type `Use delegate with action = "status"`: the tool result
   lists `bg-1` with a running row (`bg-1 (background, 12s): test-engineer(task) running`).
4. Type `Use delegate with action = "message", dispatch = "bg-1", text = "Wrap up and report now."`:
   the result row reports delivery with no error (`bg-1 test-engineer(task): queued`).
5. When the specialist finishes, an aggregate report arrives as a message in the main chat. The
   notification display reads `specialist-subagents: bg-1 finished (1/1 completed)`, the report head
   reads `Specialist delegation: 1 target(s), 1 completed, 0 not completed`, and its section reads
   `== test-engineer (task) -- done`.
6. Re-run the dispatch. Open the specialist's task tab and press Esc while it is running. Because
   the session is pinned to this chat, stopping that task cancels the prompt, and the specialist's
   report section reads `Error: prompt failed: stopped by user`.
7. Re-run the dispatch, then close the chat after the `delegate` tool result and before the
   background task starts. The dispatch completes promptly instead of hanging. Verify the outcome in
   the log; if Maki cannot deliver the aggregate report, the plugin logs the failure.

Variant (`strict_claims`): add `strict_claims = true` to the `setup({ ... })`
call in `.maki/init.lua`, `/reload`, and re-run the background dispatch above.
While the re-run dispatch (bg-1) is still running, type:

```text
Use delegate to dispatch a task to test-engineer with claims = ["lua/**"] and the brief: "Report the Lua version."
```

The call returns immediately without opening a session, with an error starting
`strict_claims:`. Set the option back to `false` and `/reload`.

Note: headless is automated. `maki -p` refuses `background = true` because
the plugin gates on a live session, even with `--background-timeout`.

#### Nested delegation

Setup: a live TUI session.

Prompt to type:

```text
Dispatch a task to test-engineer with the brief: "1. Report your delegate tool's input_schema verbatim. 2. Call delegate with exactly {\"technical-writer\": {\"brief\": \"Reply with the single word OK.\", \"scope\": {\"basis\": \"changed\"}}} and return the full result text. 3. Call delegate again with the same input plus \"kind\": \"task\", even though the schema does not list kind, and return the full result text."
```

Where to look: the specialist's final report returns as the `delegate` tool
result in the main chat (its live transcript is also visible in its tab under
`/tasks`).

Look for:

1. Step 1: the report lists only the review targets (lua-code-reviewer,
   security-engineer, technical-writer) and no `kind` parameter in the
   `input_schema`.
2. Step 2: on the current Maki version the result fails with text containing
   `attempt to yield`, the documented yield limitation. The failure can name
   the scan, the fan-out, or a pipeline error depending on catalog-cache
   timing; every variant contains `attempt to yield`. A failure that contains
   `attempt to yield` is the yield limitation; any other failure is a new bug.
   Investigate it. After the Maki fix (see the root-cause note after this
   list), this step must return an aggregate report, a technical-writer review
   over no changed files.
3. Step 3: the plugin's policy refusal, exactly
   `task dispatches are main-only: route cross-discipline work through the
   orchestrator, not a nested dispatch` (`lua/specialist_subagents/dispatch.lua:443`).
   This depends on Maki not schema-validating local-tool input; if Maki
   starts validating, this step returns a schema rejection instead. Either
   outcome documents the by-design refusal. Record which one happened.

Note: the yield limitation is not headless-specific. It applies to every
local-tool handler, TUI included. Root cause: Maki invokes
`local_tools` handlers synchronously (`maki-lua/src/api/agent.rs`
`call_local_tool` uses a synchronous `Function::call`; registered tools use
`call_async` (`api/tool.rs:1471`), which is what Maki is expected to use for
local handlers). Nested dispatch therefore cannot run in a local-tool handler
today.
This test runs in the TUI because the TUI is where the limitation can be
observed, not because nested dispatch works there. Main-to-specialist
dispatches are unaffected.

#### Discovery read denial

Steps (shell, then TUI):

1. `chmod 000 .maki/lua/specialists` (the Lua specialist-module tree, not the
   `.md` bodies in `.maki/specialists/`);
2. In the TUI, trigger specialist discovery, for example by typing
   `Run a technical-writer review.`

Expected (target behavior, not yet met by this repo): the `delegate` call
fails immediately with `error: broken specialist definitions:`, followed by a
line indented by two spaces that starts `- project specialists scan failed:`, and _not_ with
`- (none discovered; check .maki/lua/specialists/)`.
Today the read-denial case degrades to `- (none discovered; check .maki/lua/specialists/)`.

Cleanup: `chmod 755 .maki/lua/specialists`.

Note: the e2e suite automates the corrupted-tree variant, which does fail
closed; the read-denial case is checked when that gap is fixed.

#### Message fallback

Setup: `allow_background = true` (default); a live TUI session.

Prompt to type (same long-brief background dispatch as in Background dispatch
flow):

```text
Use delegate with background = true to dispatch a task to test-engineer with the brief: "Read STYLE.md, justfile, and spec/run.lua, then summarize the test setup in three sentences."
```

Steps:

1. While it runs, open `/tasks` and stop the test-engineer task from its tab;
2. Type `Use delegate with action = "message", dispatch = "bg-1", text = "Are you there?"`.

Look for: the result row for the message reports `send failed; queued via task notify`. The
message was queued through the task-notify channel instead of failing silently.

#### Compaction deferral

Note: this is the longest test because it requires filling the context window to
trigger a compaction.

Setup: a background dispatch running (`allow_background = true`, default),
and `defer_compact = true` (default), unless testing the disabled case.

Steps:

1. While the background dispatch is running, let the parent chat session
   compact automatically. Do not trigger the manual `/compact` command here.
2. Repeat with `defer_compact = false` set in the `setup({ ... })` call in
   `.maki/init.lua` (`/reload` first).

Expected: the automatic compaction is deferred once, then resumes; with
`defer_compact = false`, no defer happens. After `action = "message"` delivers
text into a live specialist session, a compaction is queued on that specialist
session (reason `requested`); Maki grants at most one requested compaction at
a time, so a second request is absorbed while one is outstanding.

Note: only automatic compactions are deferred. A manual `/compact` is not
deferred (`lua/specialist_subagents/compact.lua`).
