<!--
SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>

SPDX-License-Identifier: MIT
-->

# Project style guide

This project's style guide applies to all files in this repository, excluding
`external/`.

## Commits

Make commits atomic, and follow [How to Write a Git Commit
Message](https://cbea.ms/git-commit/) for writing commit messages. If you're
unsure how to group and describe your changes, follow the existing commit
history as an example.

## Copyright headers

All files in this repository *must* be [REUSE](https://reuse.software/)
compliant.

Annotate new files with `reuse annotate`, rather than by hand:

```sh
reuse annotate --license=XYZ --copyright='Your Name <you@example.com>'
```

Where `XYZ` is the SPDX License Identifier `0BSD` for project configuration
files, or `MIT` for code and documentation files.

## Technical writing

All prose, in Markdown and in code comments and strings, follows the [Red Hat
Technical Writing Style Guide](https://github.com/StyleGuides/WritingStyleGuide)
version 7.1.

Markdown files must be `rumdl` clean, which uses the configuration file
[`.rumdl.toml`](./.rumdl.toml).

Prose claims are backed by the repository: no marketing adjectives, and no
capability the code does not have. Non-goals and limitations are
documented, not left implicit.

"Maki" is a proper noun, and should be capitialised as such. It is only all
lowercase when referring to the global Lua table `maki` in code.

## Lua coding style

This repository's Lua style applies to all Lua in the repo: `lua/**`, `spec/**`,
`plugin/*.lua`, the root `init.lua`, and `.maki/lua/**`.

[StyLua](https://github.com/JohnnyMorganz/StyLua) enforces formatting, using
[`.editorconfig`](./.editorconfig).

The host runs Luau with Maki's Neovim-flavoured API, while the unit-test
suite loads the pure cores on a plain Lua 5.x interpreter
([see Tests](#tests)); code that runs in both stays compatible with both.

Do not leave dead code in place, and do not add options, parameters, or
branches for needs the repository does not have.

### Module structure

A module is a locals section, then `local M = {}`, `M.*` function
definitions, then `return M`. Pure-core modules (ledger.lua, report.lua,
spec.lua) define the whole contract on `M`.

The repo splits every module the same way: Maki-independent logic in a
**pure core** above a marked host section, host plumbing below it. The host
never leaks across the line:

```lua
-- ---------------------------------------------------------------------------
-- maki-backed plumbing
-- ---------------------------------------------------------------------------

local function require_maki()
    if not maki or not maki.fn or not maki.fn.jobstart then
        error("git plumbing requires the maki host", 2)
    end
end
```

Host-facing modules do not read the `maki` global at load time. They either
`pcall(require, "specialist_subagents.compat")` up top (see the load-time
block in `dispatch.lua`) or reach the host through a lazy accessor like
`require_maki()` in git.lua, called inside functions. Load-time code cannot
yield, so nothing that touches `maki.fs.*` runs in the `local` section of a
module loaded at startup.

A load-time sibling load in a module that runs under both the Maki host
and the plain-Lua test harness goes through the shared compat shim. Try the
dotted name first; fall back to the file-relative sibling verbatim.

```lua
-- Tolerant require: dotted name first; the file-relative sibling covers
-- loaders that refuse dotted names (Luau-style require-by-string, maki's
-- per-config-dir sandbox).
local ok_compat, Compat = pcall(require, "specialist_subagents.compat")
if not ok_compat or type(Compat) ~= "table" then
    Compat = require("./compat")
end

local Spec = Compat.require("specialist_subagents.spec", "./spec")
```

`Compat.require` is the tested seam: it takes an injectable `reqfn`, so
specs can drive both paths without a real host. Sibling paths reach `reqfn`
verbatim — never a composition of the two, which can never be a module name
that resolves. This covers the load-time sibling loads in the shared modules
under `lua/specialist_subagents/`, and the lazy sibling load in `compact.lua`
(`install()`). The entry module (`lua/specialist_subagents.lua`) loads its
siblings with plain dotted requires, host-only by design, and `ui.lua` is the
one shared module that keeps its lazy sibling requires inside functions as
plain dotted requires.

The two entry points stay separate: the root `init.lua` serves the
vendored-config flow (`require("specialist_subagents")` merged into a
user's `init.lua`), and `plugin/*.lua` serves pack installs. Keep that split
intact when adding load-time code: Maki never runs a package's root
`init.lua`.

### Naming

- `M` for the module's exported table. Every module uses it.
- Modules required into a scope get PascalCase singular names. For example,
  the `entry` module requires `Compact`, `Config`, `Dispatch`, `Permissions`,
  `Registry`, `Report`, and `UI`.
- Functions, variables, and table fields are `snake_case`.
- Local constants are `UPPER_CASE` tables or strings: `KNOWN_VERDICTS`
  (report.lua), `TOOLS_KEYS` (spec.lua), `GIT_SUBCOMMANDS` (git.lua).
- In specs, one `TestX` table per module under test (`TestReport`),
  holding `test_*` methods; the LuaUnit module is aliased `local lu =
require("luaunit")` and assertions read `lu.assertEquals`.

### Strings and quoting

Prefer double quotes. Use single quotes only when the literal itself contains
double quotes, so neither side needs escaping:

```lua
'delegate { action = "status", dispatch = "'
    .. '" } checks progress; '
    .. 'action = "message" / "stop" reach the running specialists.'
```

### Comments

Prefer Lua's single-line comment syntax over the block-comment syntax. Place a
single space between the `--` and the start of the comment text, and indent the
comment to align with the code it documents.

```lua
-- This is an example of a comment wrapped over
-- multiple lines.
```

```lua
--[[
This is a Lua block comment. Avoid this syntax.
--]]
```

#### Module-level comments

Every file starts with an SPDX banner, then a purpose comment. For Lua the
banner uses `--` comments:

```lua
-- SPDX-FileCopyrightText: 20xx Pat Smith <psmith@example.com>
--
-- SPDX-License-Identifier: MIT

-- Verdict/finding parsing and caller-facing report text.
--
-- Pure Lua: no maki global, loadable and testable outside the host.
```

The purpose comment below the banner is a few lines: what the module is, its
role in the plugin, and the constraints that matter to a reader (the `Pure
Lua:` line above, or ledger.lua's note that its pure core sits above a single
persistence choke point). Write it as prose, and keep it true when behaviour
changes.

#### Function-level comments

Every public function in a module *must* have a documentation comment explaining
what it does, the arguments it takes, and what it returns. If the function is
trivial, a brief one-sentence comment is sufficient.

Every private function in a module *should* have a brief comment explaining its
purpose for developers working within the module. If the function is trivial,
this may be omitted.

#### Fine-grained comments

Comments below this level *should* be used when the code is non-obvious. If a
reader unfamiliar with the code would need to spend several minutes reading a
piece of code to understand what it is doing and why it exists, add comments
along the way explaining what the code is trying to achieve.

These should be brief, and at most a few lines long. If you find yourself
writing a paragraph-long comment inside a function, then either your comment is
verbose, or the code should be split out into its own function.

### Error handling

Host calls are fallible, so wrap them in `pcall` and handle both results:

```lua
local ok_run, r_or_err, e2 = pcall(function()
    ...
end)
```

Apply the following rules to error-handling code:

- Errors surface to the caller verbatim. A tool handler does not swallow a
  failure it cannot fix; record the context if useful, then let the error
  propagate.
- Host presence is asserted with a clear message (`require_maki()` above), not
  by assuming `maki` exists.
- Failure states fail closed. When discovery or a lookup fails, refuse the
  dispatch rather than proceeding on partial state (dispatch.lua's eager check
  re-runs discovery per use for exactly this reason).
- Fallible `maki` calls return `(value, err)` pairs. Check `err` before using
  `value`: an error discarded on a code path that continues is a bug.
- A tool handler reports a failure it cannot fix to the caller as
  `{ llm_output = "error: ...", is_error = true }`, never by raising across
  the handler boundary.
- A handler that opens a specialist session closes it on every path —
  success, error, cancel. A dispatch that fails purges its in-flight
  bookkeeping (sessions, claims, ledger in-flight keys).

### Tests

Specs are LuaUnit files in `spec/`, one per pure core: `spec/<module>_spec.lua`.
The suite runs on a plain Lua 5.x interpreter from the repo root; Luau's
require-by-string refuses this repo's layout, so no effort is made to run
specs there.

The pure cores under test are deliberately maki-independent. Each exposes a
host-free surface:

- `spec.lua` — definition validation.
- `ledger.lua` — the review cache, join keys, iteration counters, claim
  overlap, in-flight registry.
- `report.lua` — verdict and finding parsing, caller-facing report text.
- `git.lua` — the pure half: hashing, porcelain parsing, glob matching,
  path validation.
- `permissions.lua` — scope signatures, the per-session relay cache,
  decision mapping, prompt-line rendering, and the registry and attribution
  helpers; `identify` accepts a plain ctx table with `task_id`/`session_id`
  functions, so caller attribution is testable without the host.
- `compact.lua` — the compaction-defer decision.
- `compat.lua` — tolerant module loading: dotted name with a file-relative
  fallback.
- `config.lua` — defaults and `setup()` merge rules.
- `dispatch.lua` — input normalization, invoker policy, review-cache replay,
  claim registration.
- `session_builder.lua` — preamble framing, per-type tool-set selection,
  the local-delegate adapter.
- `ui.lua` — view rendering helpers (win opts).

The suite itself:

- A spec defines its `TestX` table with `test_*` methods and returns the
  table; `spec/run.lua` feeds every table to `runSuiteByInstances`
  explicitly, so new specs must be registered there.
- Require modules as `specialist_subagents.<module>`; alias LuaUnit as
  `local lu = require("luaunit")`. `spec/run.lua`'s `package.path` covers
  `spec/`, `lua/`, and `external/luaunit/`.
- Test the documented contract, not the implementation. Each public
  function gets its documented behaviour, boundary values, and one
  malformed input; lenient parsers also get fuzz-ish garbage that must
  never raise.
- Every bug fixed in this repository gains a failing-first case, written
  before the fix lands, when the fixed behaviour does not need the Maki
  API. Host-dependent fixes are additionally verified against the
  checklist in [`TESTING.md`](./TESTING.md#manual-test-list). Prefer
  regression fixtures over prose: when a parsing or formatting bug is
  fixed, check in the incident's raw input and assert on the parsed output
  (see the parse-gap fixture in `spec/report_spec.lua`).
- Specs stay deterministic and Maki-independent: no sleeps, no network, no
  filesystem writes outside a temp dir; iteration-count tests use injected
  clocks. Specs never touch a real `maki` host. A spec may stub `maki`
  functions, but a stub must only ever be based on documented behaviour for
  the version of Maki corresponding with `min_maki_version` in
  `plugin.toml`. When the documentation does not cover the behaviour a test
  needs, leave that behaviour unstubbed and verify it against the checklist in
  [`TESTING.md`](./TESTING.md#manual-test-list) instead. Bumping
  `min_maki_version` invalidates the basis of every existing stub, so
  re-check them against the new version's documentation. The no-host guard
  test in `spec/dispatch_spec.lua` is the pattern for a spec that runs
  without a stub.
- The security controls — `..` path rejection, leading-dash argv
  rejection, claim-overlap detection, unparsable-verdict handling — carry
  their negative cases. A control without its negative case is a bug.

Session-bound behaviour is not unit-tested; verify it manually against the
checklist in [`TESTING.md`](./TESTING.md#manual-test-list).

## Permissions

Every gated `maki` call the plugin makes must be covered by a grant in
`plugin.toml`, and every grant must be justified. Adding a gated call
without its grant fails against the host; adding a grant nothing justifies
widens the plugin's privileged surface. When the last call a grant covered
goes away, remove the grant.

The plugin's grants are exactly `agent`, `fs_read`, `fs_write`, `run`,
`net`, `session_read`, `session_write`, `env`, and `session_settings`;
`input` stays denied. Widening the list is a policy change: amend this
section and the rationale comments in `plugin.toml` first.

A few grants are justified by reachability rather than by calls the plugin
makes itself: the `permission.prompt` slot layer in `permissions.lua` sees
every relayed call, so it costs `session_read` and `session_write` plus the
wrapped tool's own capability. `net`, `env`, and `session_settings` exist
so Maki can price specialist sessions handed the native web and MCP tools.
The `plugin.toml` comments document the reachability-justified grants, and
`README.md` documents the user-facing policy.

## Security model

Trust boundaries:

- **Trusted:** the user, the Maki host, this plugin's code, and everything
  under the config dirs (`~/.config/maki/`, `<project>/.maki/`);
  specialist definition modules are config code.
- **Accepted risk:** a hostile project repository. Maki already auto-loads
  a repo's AGENTS.md, skills, and plugins, so the repo under review is
  not a boundary, and injection through reviewed content gets
  prompt-level guidance only.
- **Untrusted, enforced by this plugin:** model-controlled tool input at
  the plugin's own privileged boundaries (argv, paths, globs), and
  sub-session report text (strictly parsed).

Invariants that hold the privileged surface:

- `fs_write` is confined to `state_dir()/specialists/**` through a single
  choke point in `ledger.lua` (subtree validation plus
  `maki.fs.atomic_write`).
- Model-supplied paths and globs (scope, claims, explicit review paths)
  are normalized, rooted against the project root, and `..`-rejected
  before any git, fs, or glob use; explicit review sets are also contained
  inside the project root and capped (`review_files_cap`) before use. The
  cap's default is deliberately high (2000) so whole-tree scopes in large
  projects resolve, making it a last-resort bound on a runaway glob union
  and on the coverage table, which renders one row per resolved file; the
  brief's file list is bounded separately (RENDER_SCOPE_LIMIT in
  report.lua), the diff by the diff caps, and ledger growth by
  `ledger_cap`.
- Registry discovery loads only from the two config-dir `lua/specialists/`
  trees; tool input is never evaluated.
- The review gate trusts only parsed, known verdict tokens (`approve`,
  `request-changes`); unparsable report text is stored verbatim and
  satisfies nothing.
- Specialist sessions are opened spec-driven: `mcp` only when the
  specialist's spec sets it, with the spec's model and thinking clamps
  passed through.
- Every budget (dispatch count, concurrency, review depth,
  fix-to-re-review rounds) is enforced in a dispatch handler, never only
  in prompt text.
- The plugin never widens anyone's authority (no permission rules, no set
  prompts, one wrapped permission slot): `README.md`'s "Permissions
  guidance" section is that policy.
