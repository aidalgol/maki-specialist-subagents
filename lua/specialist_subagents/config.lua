-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Knobs for the specialist-subagents plugin.
--
-- Plain table on purpose: maki rejects `register_options` from non-bundled
-- plugins. Override through `require("specialist_subagents.config").setup(opts)`
-- from init.lua, or edit the defaults here.
--
-- Every budget here is a security control, not a UX nicety: it is enforced in
-- dispatch handlers, never in prompt text.

local M = {
    -- Concurrent specialist sessions across one fan-out (semaphore bound on
    -- the gather fan-out; maki.async.join is unusable here, its workers die at
    -- maki.async.run's 60-second cap).
    max_active = 6,
    -- Specialist dispatches allowed per delegate tool call (every target in a
    -- `targets` list counts).
    per_turn_budget = 16,
    -- How deep a review invocation may nest (review chains terminate by
    -- construction: review-only types are leaves without a delegate tool).
    review_max_depth = 2,
    -- Default cap on fix<->re-review rounds per (implementer, reviewer, scope);
    -- a reviewer's own `max_iterations` overrides it.
    iteration_cap = 3,
    -- Reject task dispatches whose claims overlap an active sibling claim,
    -- instead of warning. Cross-dispatch conflicts only: same-dispatch
    -- self-overlap (one fan-out dispatching the same specialist twice with
    -- overlapping claims) is exempt.
    strict_claims = false,
    -- Max files one files-basis review may resolve (scope.basis = "files" is
    -- model-supplied explicit paths/globs). Sized so whole-tree scopes in
    -- large projects resolve: the last-resort bound on a runaway glob union
    -- (maki.fs.glob's default limit is no documented guarantee), and the
    -- bound on the coverage table, which renders one row per resolved file.
    -- The file-driven parts of a files-basis brief are bounded separately by
    -- the diff caps and the scope-list render bound (RENDER_SCOPE_LIMIT in
    -- report.lua); ledger growth by ledger_cap. Security control, like every
    -- budget here: enforced in the dispatch handler, never in prompt text.
    review_files_cap = 2000,
    -- Consult answers are the deliverable, so they get a wider cap than the
    -- 2000-char task summary.
    consult_summary_cap = 4000,
    -- Persisted review ledger LRU cap.
    ledger_cap = 500,
    -- Iteration-cap bookkeeping entries older than this many seconds expire.
    iteration_ttl = 3600,
    -- Relay permission prompts from specialist sub sessions to the user in the
    -- parent UI (permission.prompt layer). Off: sub prompts keep denying.
    permission_relay = true,
    -- Allow `background = true` dispatches: the delegate call returns a
    -- receipt immediately and the aggregated report is delivered as a message
    -- (maki.session.notify, wake = true) when the fan-out completes. The run
    -- lives in maki.async.spawn, which outlives the tool call — hence the
    -- kill switch.
    allow_background = true,
    -- agent.compact.before layer: defer an automatic compaction of the parent
    -- chat session once while specialist dispatches from that session are
    -- still running, so the model gets a turn to record in-flight dispatch
    -- state before the summary. Kill switch, like allow_background.
    defer_compact = true,
    -- Queue a compaction (reason "requested") on a specialist session after
    -- action = "message" delivers into it, so its continued run has context
    -- room. Never targets the parent chat session.
    compact_specialists = true,
}

-- Merge user overrides into the defaults. Only keys already present in
-- the defaults merge, and only when the value's type matches the
-- default's type: unknown keys and type mismatches are ignored, never
-- errors. `opts` nil (or not a table) keeps the defaults. Returns the
-- module table.
function M.setup(opts)
    if type(opts) ~= "table" then
        return M
    end
    for k, v in pairs(opts) do
        if M[k] ~= nil and type(v) == type(M[k]) then
            M[k] = v
        end
    end
    return M
end

return M
