<!--
SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>

SPDX-License-Identifier: MIT
-->

# Project style guide

This project's style guide applies to all files in this repository, excluding
`external/`.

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

## Lua coding style

This repository's Lua style applies to all Lua in the repo: `lua/**`, `spec/**`,
`plugin/*.lua`, the root `init.lua`, and `.maki/lua/**`.

[StyLua](https://github.com/JohnnyMorganz/StyLua) enforces formatting, using
[`.editorconfig`](./.editorconfig).

### Module structure

A module is a locals section, then `local M = {}`, `M.*` function
definitions, then `return M`. Pure-core modules (ledger.lua, report.lua,
spec.lua) define the whole contract on `M`.

The repo splits every module the same way: maki-independent logic in a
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
`pcall(require, "specialist_subagents.compat")` up top (see entry halves of
`dispatch.lua`) or reach the host through a lazy accessor like
`require_maki()` in git.lua, called inside functions. Load-time code cannot
yield, so nothing that touches `maki.fs.*` runs in the `local` section of a
module loaded at startup.

A module that must load both under the Maki host and under the plain-Lua
test harness gets a tolerant require helper: try the dotted name first, fall
back to a file-relative require.

```lua
-- Tolerant require: dotted in Maki, file-relative under the Lua CLI
-- interpreter.
local function req(dotted, sibling)
    local ok, mod = pcall(require, dotted)
    if ok and mod then
        return mod
    end
    return require(sibling)
end
```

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

### Tests

Specs are LuaUnit files in `spec/`, one per pure core: `spec/<module>_spec.lua`.
The suite runs on a plain Lua 5.x interpreter from the repo root; Luau's
require-by-string refuses this repo's layout, so no effort is made to run specs
there.

- A spec defines its `TestX` table with `test_*` methods and returns the
  table; `spec/run.lua` feeds every table to
  `runSuiteByInstances` explicitly, so new specs must be registered there.
- Require modules as `specialist_subagents.<module>`; alias LuaUnit as
  `local lu = require("luaunit")`. `spec/run.lua`'s `package.path` covers
  `spec/`, `lua/`, and `external/luaunit/`.
- Never reference the `maki` global from a spec. If a case needs host
  behaviour, assert the pure contract instead and note the limitation in a
  comment.
- Prefer regression fixtures over prose: when a parsing or formatting bug
  is fixed, check in the incident's raw input and assert on the parsed
  output (see the parse-gap fixture in `spec/report_spec.lua`).

Session-bound behaviour is not unit-tested; verify it manually against the
checklist in [`CONTRIBUTING.md`](./CONTRIBUTING.md#testing).
