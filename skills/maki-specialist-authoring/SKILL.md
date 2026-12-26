---
name: maki-specialist-authoring
description: >
  Author and maintain specialist definitions for the maki-specialist-subagents
  plugin. Use when the user asks to add or create a specialist, reviewer, or
  subagent; to fix a broken specialist definition; to change what tools or
  model a specialist uses; or asks how to write specialists for the delegate
  tool.
---

<!--
SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>

SPDX-License-Identifier: MIT
-->

# Authoring specialist subagents

This skill is for the maki-specialist-subagents plugin, which provides the
`delegate` tool. It teaches you how to define specialists and write their
instruction files; the harness supplies the dispatch mechanics.

## What specialists are

A specialist is a named subagent that the main agent dispatches through the
`delegate` tool. Specialists have two types:

- **review**: valid kinds are `review` (default) and `consult`; `task` is
  refused. A review invocation reviews changes and returns a verdict. It has
  no `delegate` tool and cannot dispatch work itself.
- **implementation**: valid kinds are `task` (default), `review`, and
  `consult`. A task invocation does the work and changes files. It never
  dispatches: it has no `delegate` tool.

A `consult` invocation answers a question directly, with no review contract
and no file changes.

Specialists are discovered from two places:

- Project-local: `<project>/.maki/lua/specialists/`
- Global: `~/.config/maki/lua/specialists/`

The same names are read from both. When a name is defined in both places, the
project-local definition wins and a discovery warning is emitted.

## File layout

Each specialist is two files. The directory is the same for both types.

| Files            | Location                           | Naming rule                                                                    |
| ---------------- | ---------------------------------- | ------------------------------------------------------------------------------ |
| Lua definition   | `.maki/lua/specialists/<stem>.lua` | The stem must be a valid require path: `^[A-Za-z_][A-Za-z0-9_]*$`              |
| Instruction file | `.maki/specialists/<name>.md`      | Required; the `instructions` field only chooses its name (default `<name>.md`) |

The instruction file defaults to `<name>.md`, the specialist's `name`, not
the module stem. For example, a module `test_engineer.lua` with
`name = "test-engineer"` defaults to `test-engineer.md`. Instruction files
resolve against the project `.maki/specialists/` directory first, then the
global one only when the project file is missing. Any other read error fails
the dispatch. The file is required: a dispatch that opens a session fails
when the file is missing or contains no non-whitespace text.

## Definition schema

The Lua file returns one table. Here is a complete annotated example:

```lua
-- .maki/lua/specialists/scss_reviewer.lua
-- The stem "scss_reviewer" is a valid require path.
return {
  -- Required. Must match ^[a-z0-9][a-z0-9%-]*$. Duplicates warn and the
  -- project-local definition wins.
  name = "scss-reviewer",

  -- Required. Either "review" or "implementation".
  type = "review",

  -- Required. Non-empty. This is what the main agent reads when choosing
  -- whom to dispatch, so describe the role and when to use it.
  description = "Reviews SCSS for selector hygiene, BEM compliance, and dead styles.",

  -- Optional. Instruction file name; defaults to "<name>.md".
  instructions = "scss-reviewer.md",

  -- Optional. Defaults to the parent model.
  model = {
    tier = "weak",      -- Clamped to the parent's tier at dispatch time.
    -- spec = "..."     -- Pins one model. If both are set, spec wins and
  },                    -- tier is ignored, with a warning.

  -- Optional. A level name (off, adaptive, minimal, low, medium, high,
  -- xhigh, max) or a token budget (number). Capped at the parent's level.
  thinking = "low",

  -- Optional. `only` and `except` are mutually exclusive. Defaults depend
  -- on the dispatch kind; see "Tool defaults" below.
  tools = {
    only = { "read", "index", "grep", "glob", "list", "bash" },
    -- except = { "webfetch", "websearch" },
  },

  -- Optional. Advisory globs shown to users, indicating which files this
  -- specialist applies to. Also supplies the reviewers suggested for
  -- UNCOVERED paths: every specialist with a matching review.files glob is
  -- listed.
  review = { files = { "**/*.scss" } },

  -- Optional. Caps the fix <-> re-review rounds for reviews by this
  -- specialist. Valid for both types. Positive integer. Overrides the
  -- configured iteration_cap.
  max_iterations = 3,

  -- Optional. Omit project instruction files (AGENTS.md and similar) from
  -- the specialist's base prompt.
  omit_agents_md = true,

  -- Optional. Give the specialist the parent chat's MCP servers' tools.
  -- Default false. Valid for both types. Maki injects their definitions
  -- each turn, so do not list MCP tools in `tools`. Cost caveat: on a chat
  -- with MCP servers, the session prices at every plugin permission except
  -- `agent` and `input`. The plugin holds grants for that; if it cannot
  -- pay, dispatch fails with the host error. On a chat without MCP servers
  -- it costs nothing. A non-boolean value is a fatal validation error,
  -- not a coercion.
  mcp = true,

  -- Optional. Skills for this specialist to always load. Valid for both
  -- types.
  skills = { "maki-plugin-dev" },
}
```

Unknown keys do not fail validation; they produce a discovery warning and are
ignored.

## Tool defaults

Default tools depend on the dispatch kind, not the specialist type. `type`
selects the default kind and constrains the valid kinds; see above.

- **Review and consult invocations** get `read`, `index`, `grep`, `glob`,
  `list`, `bash`, `webfetch`, and `websearch`. Review tools are broad because
  you cannot predict what a review will need; Maki's permission system is the
  security boundary. Narrow them with `tools.except` when a reviewer does not
  need web access or command execution.
- **Task invocations** get the `general_sub` toolset minus `question`,
  `delegate`, the over-cost containers (`batch`, `code_execution`, `task`),
  and the capability-less built-ins (`skill`, `todo_write`, `memory`,
  `view_image`, `task_stop`, `task_message`). `question` needs an answerer,
  which sub-sessions do not have. Specialists never dispatch, so `delegate`
  is excluded. Excluding `skill` is safe: `skills = { ... }` bodies are
  injected into the system prompt at dispatch time.

`tools.only` and `tools.except` only narrow the kind's envelope; neither can
re-admit an excluded tool.

## Failure modes

Problems fall into three classes, and knowing which one applies saves
debugging time:

1. **Definition errors (fatal to dispatch).** The plugin loads and registers
   `delegate`, but Maki logs the definition errors, `/specialists` lists them
   under "Definition errors", and every dispatch is refused until the
   definitions are fixed. This class includes schema validation failures,
   invalid module stems, unreadable or syntactically invalid modules,
   unresolved config roots, and directory scan failures other than a plainly
   missing directory. Because global definitions are always read, one broken
   _global_ definition blocks specialist dispatch in _every_ project.
2. **Discovery warnings (non-fatal).** Duplicate names, unknown keys, and
   ignored fields such as `model.tier` when `model.spec` wins emit a
   discovery warning. These appear under "Discovery warnings" in the
   `/specialists` command output and as "Definition warnings" in the
   delegation guidance shown to the main agent. Nothing is written to the
   log.
3. **Dispatch-time environment problems.** A missing or empty instruction
   file, or one that cannot be read, fails the dispatch: the target returns
   an error and no session opens. A skill that cannot be found is only
   logged, and the specialist runs without it.

After writing or changing a definition, verify it. See the checklist at the
end of this skill.

## Writing the instruction file

A specialist's system prompt contains the host instructions, optional skill
bodies, the instruction file as `<role>`, and the generated dispatch
contract. The host instructions include project instruction files unless
`omit_agents_md = true`. The dispatch prompt carries the brief, plus the
scope file list and diff for reviews. The instruction file is required and
defines the specialist's role and scope. A specialist with read tools can open
the project's README or other docs, but the dispatch contract does not tell
it
which documents exist. Spell out what the specialist must know by naming the
project's documentation and
directing the specialist to the sections that govern its work. Cover the
following role-specific areas:

- **Role.** One short paragraph: what this specialist is and what it owns.
- **Scope.** What to check, and what is out of scope. For reviewers, keep the
  globs in `review.files` consistent with the scope you describe here.
- **Role-specific review guidance (optional).** What to flag or not flag, and
  how the generic severity anchors apply in this role, for example, which
  domain failures are blocking. This guidance refines the generic anchors; it
  does not replace them.
- **Style.** Imperative and concise.

The dispatch contract already supplies the mechanics: the review method,
including the rule that findings cite their source location, the
machine-readable report tail, the severity anchors, the verdict mapping, the
task summary format, the out-of-scope reporting rule, and the consult
instructions. Do not repeat them in the instruction file, and do not add a
`## How to review` section.

Project rules stay in project documentation. Define the agent-specific
behaviour, role, scope, what to flag, and any role-specific report content,
but do not duplicate the project's rules and conventions from its README,
CONTRIBUTING, or style guide into the instruction file. Name where they
live and let the specialist read them. When a specialist needs information
the project documents nowhere, put that information into the project's
documentation, so human contributors get it too, and reference it from
the instructions. Restating documented information is valid when it must
be upfront in the agent's context: weigh how vital that is against the
risk of the restatement drifting from the source of truth. Prefer a brief
reference to the rule over restating its content.

Never write delegation routing into an instruction file: do not say when to
dispatch to which other specialist. Specialists never dispatch. Define the
role's scope boundary, but do not add an out-of-scope reporting clause: the
dispatch contract already tells the specialist to report gaps in its summary
(what needs doing, where, and why) and that the orchestrator routes
follow-ups.

## Verification checklist

After writing or changing a specialist definition:

1. `/reload`: pick up the new files.
2. `/specialists`: confirm the specialist appears in the catalog and that
   no discovery warnings name it.
3. Run one real dispatch and read the report: does the specialist behave as
   its instruction file describes?
4. Confirm the instruction file defines the role, scope, and any role-specific
   guidance, and does not repeat dispatch-contract boilerplate: the review
   method, report tail, severity anchors, verdict mapping, task summary format,
   out-of-scope reporting rule, or consult instructions.
5. Check the Maki log for dispatch-time warnings about missing skills. A
   missing or empty instruction file is not a log warning: the dispatch fails
   with an error naming the file.
