<!--
SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>

SPDX-License-Identifier: 0BSD
-->

# Contributing

Thank you for your interest in contributing to this Maki plugin. At this early stage, the focus is
on bugs and workflow issues, but any type of contribution is welcome.

## Development setup

1. Fork and clone the repo.
2. Install dev dependencies:
   - Lua 5.5
   - [StyLua](https://github.com/JohnnyMorganz/StyLua)
   - [rumdl](https://github.com/rvben/rumdl)
   - [reuse](https://codeberg.org/fsfe/reuse-tool)
   - [just](https://just.systems/)
3. Ensure your editor loads [`.editorconfig`](./.editorconfig)
4. Run `just` to see available tasks
5. Read and follow [`STYLE.md`](./STYLE.md)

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

Live-session behaviour (dispatch, cache hits, joins, nested delegation) requires
manual testing.

1. `/reload` in a project with specialists; check `/specialists` for
   definition warnings.
2. Ask the agent to run `delegate` with `specialist_reviews` first, then a
   review fan-out; confirm parsed verdicts, token costs, and the coverage
   table.
3. Repeat the same review; expect `CACHED REVIEW` with zero session spend.
4. Dispatch an implementation task to `test-engineer`; confirm it lands a
   passing spec in `spec/` and confirm its local `delegate` tool offers only
   its enabled review targets (`delegate.reviews`).
5. Ask a delegated specialist to dispatch a task; expect a refusal from the
   harness, not from a prompt; work outside its brief comes back as a flagged
   gap in its report.
6. Run two identical reviews concurrently from two calls; expect one
   `JOINED IN-FLIGHT SESSION` result.
7. Ask for a background review fan-out (`background = true`); confirm the
   receipt names a `bg-<n>` id and arrives immediately, the aggregate report
   lands as a message, the ledger records the verdicts, and a repeat review
   is a cache hit. Check `/tasks` shows the backgrounded specialists and
   that permission-relay attribution still works.
8. While it runs: `action = "status"` lists the dispatch with per-specialist
   state; `action = "message"` with `text` queues to a running specialist
   (visible in its transcript); `action = "stop"` closes the live sessions
   and the original receipt's dispatch finishes with `cancelled` results,
   claims released. Confirm `maki -p` refuses `background = true` with a
   clear error, and that a nested or implementation delegate sending
   `background = true` is refused.
9. Break a definition (introduce a syntax error, for example), `/reload`, and
   confirm maki logs a plugin-load error that names the file and the reason
   while `delegate` is absent; fix the definition, `/reload`, and confirm the
   tool registers again. A definition that only warns (a `model.tier` next to
   a `model.spec`, or an unknown key) still loads the plugin.
10. With a background dispatch running, force an automatic compaction of the
    parent chat session (for example by padding the context past its
    threshold). Expect the compaction to be deferred once, with a save-turn
    message naming the running dispatch ids, and the compaction to resume on
    the next turn. With `defer_compact = false`, expect no defer.
11. Use `action = "message"` on a running specialist whose context is large;
    confirm the specialist compacts (reason `requested`) before its continued
    run, and that the parent chat session is never compacted this way.
12. In a non-YOLO session, trigger a specialist permission relay window;
    confirm the status bar shows the y/s/n hints, and that they clear on
    both an answer and the 55 s timeout.
13. With `strict_claims = true`, dispatch two same-specialist task targets
    with overlapping claims in one fan-out; expect neither a warning nor a
    refusal. Confirm a foreground task still refuses against a
    still-running background dispatch with overlapping claims.
14. Corrupt `ledger.json`: write garbage to the state file, `/reload`, and
    run a review; expect one warning, no error, and cache-miss behaviour
    (a fresh ledger).
15. Unreadable `ledger.json`: make the state file unreadable, `/reload`,
    and run a review; expect one warning, no error, and a fresh ledger.
16. Wrong-shaped `ledger.json`: write valid JSON without an `entries`
    table, `/reload`, and run a review; expect one warning, no error, and a
    fresh ledger.
17. Missing `ledger.json` (first run): remove the state file, `/reload`,
    and run a review; expect a fresh ledger and no warning.
18. Persist failure: make the state directory unwritable and run a review;
    expect one warning and a report that still succeeds.
19. Discovery failure: deny read on a `lua/specialists/` tree; expect the
    scan failure reported as a discovery error, not "no specialists
    found". A missing global config directory stays quiet.
20. Broken specialist definition: add a definition that fails validation
    (for example, `type = "bogus"`), `/reload`, and run `delegate`; expect
    a refusal naming the definition error, not "unknown specialist".
21. Message fallback: send `action = "message"` to a background specialist
    whose send fails; expect the row to report the task-notify fallback.
22. Purge on raise: break a specialist so its pipeline raises mid-dispatch
    (for example, a skill the host cannot load), then immediately
    re-dispatch; expect the claim row, concurrency slot, and in-flight
    entry released, with no duplicate refusal.
