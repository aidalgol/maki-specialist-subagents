<!--
SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>

SPDX-License-Identifier: MIT
-->

# Maki `specialist-subagents`

An opinionated Maki plugin for defining and running specialist subagents.
Rather than generic subagents with a prompt file as in OpenCode, this plugin
provides more structured harnessing for consistent behaviour and reporting from
subagents.

A specialist is defined by a Lua module and a markdown instruction file, which
defines the specialist's role. Both are located under either the project-local
`.maki/` directory or the user's global Maki config directory.

- **Project**
  - `<project>/.maki/lua/specialists/<module_name>.lua`
  - `<project>/.maki/specialists/<name>.md`
- **Global**
  - `~/.config/maki/lua/specialists/<module_name>.lua`
  - `~/.config/maki/specialists/<name>.md`

(The basename of the Lua module must be a valid require path, but
nothing restricts the markdown file. For example, `test_engineer.lua` +
`test-engineer.md` would be valid; `test-engineer.lua` + `test-engineer.md`
would not.)

A specialist has a `type` field, which makes the specialist either a reviewer or
an implementor. A reviewer is a specialised code-reviewer, while an implementor
writes code. The idea behind this approach is that you get better results by
delegating (some of) the coding agent's work to subagents with focused prompts
than you would from having the top-level agent do everything, or from delegating
tasks to generic subagents.

## Invoking

The plugin gives the main agent a `delegate` tool; specialists never dispatch.
No command dispatches specialists. You simply ask the top-level Maki agent to
hand off parts of the task to a specialist, for example:

> Have the technical-writer specialist review the uncommitted changes.

> Have the test-engineer specialist write a test plan for the uncommitted code
> changes.

> Write a plan to add a new section to the user preferences screen for theming
> options. Consult the ux-designer specialist when drafting your plan. Have the
> test-engineer specialist review your draft plan and propose a test plan.

The orchestrator may also decide to invoke a specialist based on the contents of
the specialist's `description`. Run `/specialists` to see the discovered catalog
and any live invocations.

## The `AGENTS.md` gate recipe

If you want some of your specialists to act as a final review gate, put the
following recipe in your project's `AGENTS.md`. The recipe schedules the gate
per substantial chunk of work; the harness verifies verdicts and coverage.

> Run the review gate when a substantial chunk of work is complete (the user's
> requested task or an approved plan), not after individual edits. Dispatch the
> relevant area specialists in one `delegate` `targets` call (your judgment).
> Completion requires the report's coverage table to show every changed file
> passing, with no `UNCOVERED` entries, and the verdict to satisfy the verdict
> condition. All three canonical verdicts count as parsed review coverage; a
> missing or unknown verdict counts as nothing. Only `approve` and
> `approve-with-suggestions` satisfy the completion gate (once coverage is
> complete); `request-changes` leaves blocking findings unresolved; fix the
> blocking findings and rerun the review to complete the same gate. Report
> remaining findings to the user instead of fixing them or rerunning the
> review. A satisfied gate ends automatic review for that chunk: after
> addressing findings from a review that satisfied the gate, report the fixes
> and do not dispatch another review unless the user asks for one or a new
> substantial chunk of work is complete. Every review dispatch runs a fresh
> session.

## Report format

The plugin instructs the main session to report each review specialist's
remaining findings under a verdict heading, grouped by severity (`BLOCKING`,
`HIGH`, `MEDIUM`, `LOW`, `NIT`) with per-severity IDs (`B1.`, `H1.`, and so on).
Each finding keeps its ID, cited `file:line` location, and text. The
orchestrator states separately which findings it fixed and omits empty severity
sections.

The heading and summary depend on the verdict:

| Verdict | Heading and summary |
| ------- | ------------------- |
| `request-changes` | **Request Changes** — "Blocking issues found!" followed by all non-empty severity sections. |
| `approve-with-suggestions` | **Approve with suggestions** — "N non-blocking findings." followed by the non-empty sections other than BLOCKING. `N` is the total number of findings across all severities. |
| `approve` | **Approve** — "No findings." and no severity sections. |

A missing or unknown verdict has no heading; the orchestrator reports it as an
unparsed verdict, which satisfies no gate.

## Specialist definition schema

Below is an example Lua table defining a specialist, showing all available
parameters. See this project's specialists for real-world examples of specialist
definitions and role instructions.

```lua
-- .maki/lua/specialists/scss_reviewer.lua
-- "scss_reviewer" is the stem.
return {
  -- Required. Must be unique and contain only lower alphanumeric characters and dashes.
  name = "scss-reviewer",

  -- Required. May be "review" or "implementation".
  type = "review",

  -- Required. Brief description of the specialist's role.
  -- Gives the orchestrator hints on when to invoke the specialist, similar to
  -- the description of an agent skill.
  description = "Reviews SCSS for selector hygiene, BEM compliance, and dead styles.",

  -- Optional. Name of the instruction file. The name is optional; the file
  -- is required. Defaults to "<name>.md" if not specified.
  instructions = "scss-reviewer.md",

  -- Optional. Specifies a model tier or exact model. Defaults to the parent
  -- model if unspecified.
  model = {
    tier = "weak", -- Clamped to the parent's tier.
    -- spec = "..."  -- Pins one model; wins if both tier and spec are set.
  },

  -- Optional. Inherits the parent setting if omitted, and is capped at it if
  -- specified.
  thinking = "low",

  -- Optional.
  -- `only` and `except` are mutually exclusive.
  -- Defaults depend on the dispatch kind. See below.
  tools = {
    -- Explicitly specify tools available to this specialist.
    only = { "read", "index", "grep", "glob", "list", "bash" }
    -- Exclude certain tools from the defaults.
    -- except = { "..." }
  },

  -- Optional. Advisory only. Indicates to the user which files this specialist
  -- applies to.
  review = { files = { "**/*.scss" } },

  -- Optional. Caps the fix<->re-review iterations on this specialist's
  -- reviews. Valid for both types.
  max_iterations = 3,

  -- Optional. Omit project instruction files (AGENTS.md etc.) from the base
  -- prompt.
  omit_agents_md = true,

  -- Optional. Give the specialist the parent chat's MCP servers' tools.
  -- Default false; valid for both types.
  -- Maki injects their definitions each turn, so do not list MCP tools in `tools`.
  mcp = true,

  -- Optional. Skills for this specialist to always load. Valid for both
  -- types.
  skills = { "maki-plugin-dev" },
}
```

Duplicate specialist names and invalid keys emit warnings, listed in the output
of the `/specialists` command. A requested skill that cannot be found is only
logged, and the specialist runs without it.

An invalid or unloadable definition does not stop the plugin from loading.
Instead, Maki logs an error naming each broken file with a reason,
`/specialists` lists it under "Definition errors", and `delegate` refuses every
dispatch until the definitions are fixed. This happens before any specialist
runs, rather than leaving you to discover mid-session that specialists you
expected to use were never invoked.

Because global definitions are always read, a broken global specialist breaks
specialist dispatch in every project.

### Tool defaults

The default tool set depends on the dispatch kind. A specialist's `type`
selects the default kind and constrains the valid kinds: `type = "review"`
accepts `review` (default) and `consult`, never `task`;
`type = "implementation"` accepts `task` (default), `review`, and `consult`.

- **Review and consult invocations** get `read`, `index`, `grep`, `glob`, `list`,
  `bash`, `webfetch`, and `websearch`. Review tools are broad because a
  definition cannot know ahead of time what the job needs; Maki's permission
  system is the security boundary.
- **Task invocations** get the `general_sub` toolset minus `question`,
  `delegate`, the over-cost containers (`batch`, `code_execution`, `task`), and
  capability-less built-ins (`skill`, `todo_write`, `memory`, `view_image`,
  `task_stop`, `task_message`).

`tools.only` and `tools.except` narrow the applicable set; neither can re-admit
an excluded tool. A `skills = { ... }` list still works even though `skill` is
excluded: skill bodies are injected into the system prompt at dispatch.

## Permissions

Synchronous specialist sub-sessions use Maki's built-in permission prompt.
Maki routes their prompts and answers between the parent UI and the sub-session.

Background specialists (`background = true`) have no Maki answer channel, so a
call that would prompt is denied unless the plugin relays it. The background
relay is on by default. A window next to the chat input shows the specialist,
tool, command or input, and requested scopes:

- `y` allows the call once.
- `s` allows the same tool and scopes for that specialist until the session
  closes.
- `n` or `Esc` denies the call; the specialist receives guidance and can adapt.

The window waits 55 seconds. An unanswered prompt, or one that cannot open (for
example under `maki -p`), is denied rather than left hanging. Relay verdicts are
not persisted. To avoid repeated prompts, pre-allow recurring commands in
`.maki/permissions.toml`, for example `ruff *`, `npm run lint*`, or
`cargo check *`. File writes by implementation specialists inside the project
are pre-allowed by Maki's builtin `<cwd>/**` rule; web tools follow the
project's normal permission rules.

Set `permission_relay = false` in `setup()` to remove the background relay.
Synchronous specialists still use Maki's built-in prompt; background specialist
prompts are denied. See [security-model.md](./docs/security-model.md) for the full security and
permission model.

## Installing the plugin

This plugin requires Maki 0.8.2 or later.

Global config:

```lua
-- ~/.config/maki/init.lua
maki.pack.add({
  {
    src = "https://github.com/aidalgol/maki-specialist-subagents",
    -- Optionally specify a release.
    -- version = "v0.1.0",
  },
})
```

To pass options to the plugin, extend this call with a custom `load`
function; see [Configuration](#configuration).

This repository itself also uses the plugin: five specialists under `.maki/`.

- `lua-code-reviewer`
- `technical-writer`
- `security-engineer`
- `ci-security-engineer`
- `test-engineer`

## Bundled skill

This plugin pack includes a `specialist-subagents` skill that documents how
to author specialist definitions: the file layout, the complete definition
schema, per-kind tool defaults, the failure modes, how to write instruction
files, and a verification checklist.

Maki has no mechanism for a plugin to provide a skill, so you must install it
manually.

Either copy the skill from the installed pack, or check out the source
repository and symlink the skill from your checkout.

```sh
# Copy from an installed pack (the rev directory changes on update):
mkdir -p ~/.config/maki/skills
# Replace abcd... with the revision hash of the installed pack.
cp -r \
  ~/.local/share/maki/site/pack/core/maki-specialist-subagents/abcd.../skills/specialist-subagents \
  ~/.config/maki/skills/
```

Re-run the `cp` after a pack update, otherwise the loaded skill will be out of
sync with the loaded plugin.

```sh
mkdir -p ~/.config/maki/skills
ln -s ~/src/path/to/maki-specialist-subagents/skills/specialist-subagents \
  ~/.config/maki/skills/specialist-subagents
```

Maki discovers the skill on the next start or `/reload`.

Whichever method you choose, keep the skill in sync with the installed version
of the plugin, otherwise the skill will give the main agent incorrect guidance.

Because a project-local `.maki/skills/specialist-subagents/` directory overrides the
global copy, project-local installs are not recommended unless the project
vendors a matching version of the plugin.

## Configuration

Every option has a working default, so configuration is optional. How you
reach `setup()` depends on the install method: Maki scopes `require` to the
config directory of the calling file. The global `~/.config/maki/init.lua`
can require modules from `~/.config/maki/lua/`, but not from an installed
pack. The plugin also skips `maki.api.register_options`: that API and the
`plugins.<name>` config table are for bundled plugins, and Maki rejects the
table for any other plugin, failing startup.

See [Configuration parameters](./docs/security-model.md#configuration-parameters) for every
option, its default, and its enforcement behaviour.

### Pack install

Give `maki.pack.add` a custom `load` function. It runs as the pack owner, so
the require inside it resolves the pack's own modules:

```lua
-- ~/.config/maki/init.lua
maki.pack.add({
  {
    src = "https://github.com/aidalgol/maki-specialist-subagents",
    -- Optionally specify a release.
    -- version = "v0.1.0",
  },
}, {
  load = function()
    require("specialist_subagents").setup({
      strict_claims = true, -- reject overlapping path claims instead of warning
    })
  end,
})
```

The table you pass to `setup()` takes the same options as the vendored
install below. Without options, install the plugin as shown in
[Installing the plugin](#installing-the-plugin) and leave `load` unset.

### Vendored install

When the plugin's `lua/` tree lives in the config directory that loads it (a
copy under `~/.config/maki/lua/`, or a project checkout with a `.maki/`
config directory), `require` reaches the module, and `setup()` takes the
options directly:

```lua
-- ~/.config/maki/init.lua, or <project>/.maki/init.lua
require("specialist_subagents").setup({
  max_active = 6,          -- concurrent specialist sessions
  per_turn_budget = 16,    -- delegations per tool call
  iteration_cap = 3,       -- fix<->re-review rounds per reviewer and scope
  strict_claims = false,   -- reject overlapping path claims instead of warning
                           -- (cross-dispatch and cross-specialist; overlap within
                           -- the same dispatch to the same specialist is exempt)
  review_files_cap = 2000, -- max files one files-basis review resolves
  consult_summary_cap = 4000, -- cap on the consult answer in the aggregate report
  iteration_ttl = 3600,    -- seconds before iteration bookkeeping expires
  permission_relay = true, -- show background specialist prompts in the parent UI
  allow_background = true, -- allow background delegate calls (receipt now, report as a message)
  defer_compact = true,    -- defer an automatic compaction once while this session's
                           -- specialist dispatches are running (agent.compact.before layer)
  compact_specialists = true, -- queue a compaction on a specialist session after
                              -- action = "message" delivers into it
})
```

`setup()` merges only the keys you pass, ignoring unknown keys and mismatched
types; the example lists every default.
