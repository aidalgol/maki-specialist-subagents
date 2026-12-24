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
`delegate` tool. Specialists have two types:

- **review**: reviews changes and returns a verdict by default. It has no
  `delegate` tool and cannot dispatch work itself.
- **implementation**: changes files by default. It never dispatches: it has
  no delegate tool. Work it identifies as outside its brief is reported in
  its summary; the orchestrator dispatches any follow-up.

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
only selects the default kind: `review` for `review`, `task` for
`implementation`.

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
re-admit an excluded tool. If Maki refuses to open a session because a
handed-over tool costs more permissions than the plugin holds, the builder
drops the tool named in the refusal, or an over-cost container when the
refusal names no droppable tool, and retries. When the session opens, the
plugin logs a warning naming every dropped tool. A session that still cannot
open fails with the host's error.

## Permissions

Specialist tool calls are ordinary Maki tool calls, governed by Maki
permission rules and prompts. The plugin does not vet `bash` commands.

Synchronous specialists use Maki's built-in permission prompt. The plugin
relay applies only to background specialists and is on by default. Its window
shows the specialist, tool, and requested scopes, with an input summary for
common tool inputs:

- `y` allows the call once.
- `s` allows the same tool and scopes until the session closes.
- `n` or `Esc` denies the call, and the specialist receives guidance.

The prompt waits 55 seconds. An unanswered prompt, or a window that cannot
open, denies the call. Relay decisions are not persisted. Pre-allow recurring
commands in
`.maki/permissions.toml`. Maki's builtin `<cwd>/**` write rule pre-allows
writes inside the project, and web tools follow the project's normal
permission rules.

Set `permission_relay = false` in `setup()` to remove the background relay.
Synchronous specialists still use Maki's built-in prompt; background
specialist prompts are denied.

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
task summary format, and the consult instructions. Do not repeat them in the
instruction file, and do not add a `## How to review` section.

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
scope boundary, and require out-of-scope findings in the summary: what
needs doing, where (files or paths), and why it is outside the brief. The
orchestrator routes the follow-ups.

## Delegate primer

Use this primer to choose valid dispatch kinds, scopes, claims, and budgets:

- **Dispatch forms.** A scalar dispatch sends one brief to one specialist. A
  `targets` list fans out in parallel and returns one aggregated report. Use
  one `targets` call instead of several sequential calls when several
  independent specialists apply.
- **Kinds.** `kind` selects the dispatch envelope; `type` only selects the
  default kind. A review-type specialist can be `review` or `consult`, never
  `task`. An implementation specialist can be `task`, `review`, or `consult`.
  `kind = "review"` runs the review contract, `kind = "task"` delegates
  implementation work, and `kind = "consult"` asks for judgement with no
  snapshot, review contract, coverage, or iteration bookkeeping. Its answer
  is returned in the aggregate report.
- **Review scopes.** `scope.basis` selects the snapshot:
  - `changed` (the default): the changed-file set. `scope.files` filters that
    already computed set; it does not select arbitrary filesystem paths.
  - `plan`: the ready plan file. It requires a ready plan.
  - `files`: explicit `scope.files` paths or globs, resolved against the
    working tree with gitignore handling. Git status is ignored, so this
    reviews on-disk state. Every path is lexically containment-checked, which
    is not symlink resolution or a filesystem sandbox. The resolved union is
    capped by `review_files_cap` (default 2000).
- **Path claims.** Task dispatches can declare the path globs they intend to
  touch. Overlapping claims from active siblings warn, or are rejected when
  `strict_claims` is on. Overlap within the same dispatch to the same
  specialist is exempt: one fan-out dispatching the same specialist twice
  with overlapping claims is a deliberate routing decision, not a conflict.
- **Reporting.** The plugin owns the orchestrator's user-facing reporting
  format for review findings: the `tool_usage` prompt hint and the footer on
  completed review aggregates supply it. Do not duplicate that format in a
  specialist instruction file; define only role-specific report content.
- **Coverage audit.** A fan-out with review targets ends with one
  fan-out-level table listing each snapshot path, the reviewers that covered
  it, and their verdicts. A path no completed review covered is UNCOVERED,
  with reviewers suggested from `review.files`: every specialist with a
  matching glob is listed. A completed review covers its paths even when its
  verdict is unparsed; an unparsed verdict still satisfies no completion gate.
  Coverage and verdicts guide completion; they are not a hard block.
- **Budgets.** Defaults: `max_active` 6 concurrent sessions shared across
  dispatches, with a same-sized semaphore per fan-out;
  `per_turn_budget` up to 16 targets passing the budget check per `delegate`
  call; and a fix-to-re-review iteration cap of 3 per reviewer and sorted
  `scope.files`. Iteration state expires after `iteration_ttl` (default
  3600 seconds) and resets on plugin reload. Override these through `setup()`:
  a vendored install calls
  `require("specialist_subagents").setup({ ... })` from `init.lua`, and a pack
  install passes a custom `load` function to `maki.pack.add` (see the plugin's
  README, Configuration). Every budget is enforced in the dispatch handler,
  never in prompt text. A target that refuses at spec resolution or policy
  check never consumes a count; every target that reaches the budget check
  consumes one.
- **Background dispatches.** `background = true` returns a receipt
  immediately; the aggregated report arrives as a message when the fan-out
  completes. Main-only and refused without a task UI (no session to wake, for
  example under `maki -p`) or when `allow_background` is false; dispatch
  synchronously instead. Targets refused at validation never open a session
  and never count toward the run's budget; when the fan-out starts, the
  receipt lists them as refusal rows (if every target is refused, the call
  returns an error and the aggregate instead).
- **In-flight actions.** While a dispatch runs, `action` operates on its
  specialists instead of dispatching new work. An action cannot be combined
  with `specialist`, `brief`, `targets`, or `background`, and
  `action = "message"` needs non-empty `text`. `action = "status"` lists the
  in-flight dispatches from this session (read-only). `action = "message"`
  queues text to each matched specialist's live session; when the target has
  a task id, a compaction is then queued on a best-effort basis, gated by
  `compact_specialists`. `action = "stop"` closes matched live sessions so
  their blocked prompts return as cancelled. The `dispatch` option targets
  one dispatch id from a background receipt; without it, the action applies
  to every in-flight dispatch opened from this session.
- **Fresh reviews, no cache.** Reviews that open a session never reuse one,
  and the plugin persists no review results. A changed-scope review with no
  matching files can complete without opening a session. A repeated review
  of unchanged files spends another session and is subject to the
  fix-to-re-review iteration cap. Completion is judged from the report the
  dispatch returns: its coverage table, `UNCOVERED` lines, and parsed
  verdicts.

## Verification checklist

After writing or changing a specialist definition:

1. `/reload`: pick up the new files.
2. `/specialists`: confirm the specialist appears in the catalog and that
   no discovery warnings name it.
3. Run one real dispatch and read the report: does the specialist behave as
   its instruction file describes?
4. Check the Maki log for dispatch-time warnings about missing skills. A
   missing or empty instruction file is not a log warning: the dispatch fails
   with an error naming the file.
