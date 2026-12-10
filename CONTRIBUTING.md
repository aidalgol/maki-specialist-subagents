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
when they change:

- **Compaction deferral**: with a background dispatch running, force a
  compaction of the parent chat session, and confirm that it is deferred once
  and then resumes; with `defer_compact = false`, confirm that no defer
  happens. The same session-state limitation applies to specialist-side
  compaction after `action = "message"`.
- **Permission relay status bar**: in a non-YOLO session, trigger a specialist
  permission relay window, and confirm that the status bar shows the y/s/n
  hints and clears them on both an answer and the timeout.
- **Background dispatch flow**: dispatch `background = true`, and confirm
  that the receipt names a `bg-<n>` id and returns immediately, that the
  aggregate report arrives as a message, that `action = "status"` /
  `"message"` / `"stop"` reach the running dispatch, and that the `/tasks`
  tab lists the backgrounded specialists. With `strict_claims = true`, also
  confirm that the harness refuses a foreground dispatch with overlapping
  claims while a background dispatch is still running. The suite automates
  the headless side: `maki -p` refuses `background = true` because the
  plugin gates on a live session, even with `--background-timeout`.
- **Nested delegation**: dispatch a task to an implementation specialist, and
  confirm that its local `delegate` tool offers only its enabled review
  targets (`delegate.reviews`) and that a nested task dispatch is refused by
  the harness. Nested dispatches currently cannot run headless: they fail
  with "attempt to yield across metamethod/C-call boundary", so verify this
  in the TUI until that host limitation is fixed.
- **Discovery read denial**: deny read on a `lua/specialists/` tree with
  `chmod 000`, and confirm the scan failure is reported as a discovery error,
  not "no specialists found". The suite automates the corrupted-tree variant,
  which does fail closed; the read-denial case currently degrades to "none
  discovered", so check it when fixing that gap.
- **Message fallback**: send `action = "message"` to a background specialist
  whose send fails, and confirm the row reports the task-notify fallback.
