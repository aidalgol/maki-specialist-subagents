---
name: specialist-subagents
description: >
  Author and maintain specialist definitions for the maki-specialist-subagents
  plugin. Use when the user asks to add or create a specialist, reviewer, or
  subagent; to fix a broken specialist definition; to change what tools or
  model a specialist uses; or asks how to write specialists for the delegate
  tool. Also covers a primer on how the delegate tool invokes specialists:
  dispatch forms, kinds, review scopes, and budget knobs.
---

<!--
SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>

SPDX-License-Identifier: MIT
-->

# Authoring specialist subagents

This skill is for the maki-specialist-subagents plugin, which provides the
`delegate` tool. It teaches you how to define new specialists, and how the
harness invokes them.

## What specialists are

A specialist is a named subagent that the main agent dispatches through the
`delegate` tool. There are two types:

- **review** — a leaf. It reviews changes and returns a verdict. It has no
  `delegate` tool and cannot dispatch work itself.
- **implementation** — a worker. It can change files but never dispatches: it
  has no delegate tool. Work it identifies as outside its brief is reported
  in its summary; the orchestrator dispatches any follow-up.

Specialists are discovered from two places:

- Project-local: `<project>/.maki/lua/specialists/`
- Global: `~/.config/maki/lua/specialists/`

The same names are read from both. When a name is defined in both places, the
project-local definition wins and Maki logs a discovery warning.

## File layout

Each specialist is two files. The directory is the same for both types.

| Files            | Location                           | Naming rule                                                                    |
| ---------------- | ---------------------------------- | ------------------------------------------------------------------------------ |
| Lua definition   | `.maki/lua/specialists/<stem>.lua` | The stem must be a valid require path: `^[A-Za-z_][A-Za-z0-9_]*$`              |
| Instruction file | `.maki/specialists/<name>.md`      | Required; the `instructions` field only chooses its name (default `<name>.md`) |

The instruction file defaults to `<name>.md` — the specialist's `name`, not
the module stem. For example, a module `test_engineer.lua` with
`name = "test-engineer"` defaults to `test-engineer.md`. Instruction files
resolve against the project `.maki/specialists/` directory first, then the
global one. The file is required: dispatch fails when it is missing or
empty.

## Definition schema

The Lua file returns one table. Here is a complete annotated example:

```lua
-- .maki/lua/specialists/scss_reviewer.lua
-- The stem "scss_reviewer" is a valid require path.
return {
  -- Required. Must match ^[a-z0-9][a-z0-9%-]*$ and be unique.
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
  -- on `type`; see "Tool defaults" below.
  tools = {
    only = { "read", "index", "grep", "glob", "list", "bash" },
    -- except = { "webfetch", "websearch" },
  },

  -- Optional. Advisory globs shown to users, indicating which files this
  -- specialist applies to.
  review = { files = { "**/*.scss" } },

  -- Optional. Caps the fix <-> re-review rounds for reviews by this
  -- specialist. Valid for both types. Positive integer.
  max_iterations = 3,

  -- Optional. Omit project instruction files (AGENTS.md and similar) from
  -- the specialist's base prompt.
  omit_agents_md = true,

  -- Optional. Give the specialist the parent chat's MCP servers' tools.
  -- Default false. Valid for both types. Maki injects their definitions
  -- each turn (deferred behind `tool_search`), so do not list MCP tools in
  -- `tools`. Cost caveat: on a chat with MCP servers, the session prices at
  -- every plugin permission except `agent` and `input`, so the plugin must
  -- hold them; on a chat without MCP servers it costs nothing. If the
  -- plugin cannot pay, dispatch fails with the host's permission error
  -- naming the shortfall. A non-boolean value is a fatal validation error,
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

Default tools depend on `type`:

- **review**: read tools (`read`, `index`, `grep`, `glob`, `list`) plus `bash`
  and the web tools. This is deliberately broad — it is impossible to predict
  what a reviewer needs, and Maki's permission system is the security
  mechanism. Narrow it with `tools.except` if a reviewer does not need web
  access.
- **implementation**: the full `general_sub` toolset, minus interactive tools.
  Three classes of tool are always excluded: over-cost
  containers (`batch`, `code_execution`, `task`); capability-less
  built-ins (`skill`, `todo_write`, `memory`, `view_image`, `task_stop`,
  `task_message`), which would price the session at
  permissions the plugin's narrow grants do not include; and the dispatch
  tool `delegate` — specialists never dispatch. If a session is
  still refused on a tool, the builder retries without it and logs what was
  dropped. `skills = { ... }` still works: bodies are injected at dispatch
  time.

## Failure modes

Problems surface at three different times, and knowing which one applies
saves debugging time:

1. **Validation error (fatal).** A definition that fails schema validation
   prevents the plugin from loading everywhere: `delegate` does not register,
   and Maki logs an error naming each broken file and reason. Because global
   definitions are always read, one broken _global_ definition disables the
   plugin in _every_ project.
2. **Discovery warnings (non-fatal).** Duplicate names, unknown keys, and
   ignored fields. These appear under "Discovery warnings" in the
   `/specialists` command output and in the delegation guidance shown to the
   main agent. Nothing is written to the log.
3. **Dispatch-time environment problems.** A missing or empty instruction
   file fails the dispatch: the target returns an error and no session opens.
   A skill that cannot be found is only logged, and the specialist runs
   without it.

After writing or changing a definition, verify it. See the checklist at the
end of this skill.

## Writing the instruction file

A specialist's prompt is built from the definition fields, the instruction
file, the project's AGENTS.md files (unless `omit_agents_md = true`), and any
skills named in the definition's `skills` field. Nothing else is injected.
The instruction file is required and defines the specialist's role and scope;
dispatch fails when it is missing or empty. A specialist has read tools and
can open the project's README or other docs, but nothing tells it they exist.
Spell out what the specialist must know by naming the project's documentation
and directing the specialist to the sections that govern its work. Cover the
following role-specific areas:

- **Role.** One short paragraph: what this specialist is and what it owns.
- **Scope.** What to check, and what is out of scope. For reviewers, keep the
  globs in `review.files` consistent with the scope you describe here.
- **Role-specific review guidance (optional).** What to flag or not flag, and
  how the generic severity anchors apply in this role, for example, which
  domain failures are blocking. This guidance refines the generic anchors; it
  does not replace them.
- **Style.** Imperative and concise. Specialists are workers, not conversationalists.

The dispatch contract already supplies the review method, including the
rule that findings cite their source location, the machine-readable report
tail, the severity anchors, and the verdict mapping.
Do not repeat them in the instruction file, and do not add a
`## How to review` section.

Project rules stay in project documentation. Define the agent-specific
behaviour — role, scope, what to flag, and any role-specific report content —
but do not duplicate the project's rules and conventions from its README,
CONTRIBUTING, or style guide into the instruction file. Name where they
live and let the specialist read them. When a specialist needs information
the project documents nowhere, put that information into the project's
documentation — so human contributors get it too — and reference it from
the instructions. Restating documented information is valid when it must
be upfront in the agent's context: weigh how vital that is against the
risk of the restatement drifting from the source of truth, and prefer a
brief idiom over the rule's content.

Never write delegation routing into an instruction file: do not say when to
dispatch to which other specialist. Specialists never dispatch. Define the
scope boundary, and require out-of-scope findings in the summary — what
needs doing, where (files or paths), and why it is outside the brief. The
orchestrator routes the follow-ups.

## Delegate primer

Knowing how the harness invokes a specialist helps you write a definition it
can live within:

- **Dispatch forms.** A scalar dispatch sends one brief to one specialist. A
  `targets` list fans out in parallel and returns one aggregated report. Use
  one `targets` call instead of several sequential calls when several
  independent specialists apply.
- **Kinds.** `kind = "review"` runs an implementation specialist in review
  mode; `kind = "task"` delegates implementation work; `kind = "consult"`
  asks for judgement, with no review contract and nothing recorded.
- **Review scopes.** `scope.basis` is `changed` (the changed files, the
  default), `plan` (the plan file), or `files` (explicit paths or globs,
  capped at 2000 files per review).
- **Path claims.** Task dispatches can declare the path globs they will
  touch. Overlapping claims from active siblings warn, or are rejected when
  `strict_claims` is on. Overlap within the same dispatch to the same
  specialist is exempt: one fan-out dispatching the same specialist twice
  with overlapping claims is a deliberate routing decision, not a conflict.
- **Reporting.** The plugin owns the orchestrator's user-facing reporting
  format for review findings: the `tool_usage` prompt hint and the footer on
  completed review aggregates supply it. Do not duplicate that format in a
  specialist instruction file; define only role-specific report content.
- **Budgets.** Defaults: `max_active` 6 concurrent sessions per fan-out,
  `per_turn_budget` 16 dispatches per call, and a
  fix-to-re-review iteration cap of 3 (per reviewer and scope). Every budget
  is enforced in the dispatch handler, never in prompt text.
- **Specialists never dispatch.** No specialist has a delegate tool. A
  specialist that finds work outside its brief reports the gap in its
  summary (what needs doing, where, and why it is outside the brief); the
  orchestrator routes the follow-up, fanning out over `targets`.
- **Background dispatches.** `background = true` returns a receipt
  immediately; the aggregated report arrives as a message when the fan-out
  completes. Main-only.
- **In-flight actions.** While a dispatch runs, `action` operates on its specialists instead of
  dispatching new work. `action = "status"` lists the in-flight dispatches from this session
  (read-only). `action = "message"` queues text to each matched specialist's live session; a
  compaction is queued on the specialist session so its continued run has context room.
  `action = "stop"` closes matched live sessions so their blocked prompts return as cancelled.
  The `dispatch` option targets one dispatch id from a background receipt; without it,
  the action applies to every in-flight dispatch opened from this session.
- **Fresh reviews, no cache.** Every review dispatch runs a fresh
  specialist session; the plugin persists no review results. A repeated
  review of unchanged files spends another session and is subject to the
  fix-to-re-review iteration cap. Completion is judged from the report the
  dispatch returns: its coverage table, `UNCOVERED` lines, and parsed
  verdicts.

## Verification checklist

After writing or changing a specialist definition:

1. `/reload` — pick up the new files.
2. `/specialists` — confirm the specialist appears in the catalog and that
   no discovery warnings name it.
3. Check the Maki log for dispatch-time warnings about missing skills. A
   missing or empty instruction file is not a log warning: the dispatch fails
   with an error naming the file.
4. Run one real dispatch and read the report: does the specialist behave as
   its instruction file describes?
