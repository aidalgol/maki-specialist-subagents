-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Knobs for the specialist-subagents plugin.
--
-- Plain table on purpose: `maki.api.register_options` and the `plugins.<name>`
-- config table are for plugins Maki ships; for any other plugin, Maki rejects
-- the table and startup fails. Overrides go through `setup()` instead. A
-- vendored or project .maki/ install calls
-- `require("specialist_subagents").setup(opts)` from its init.lua (require
-- only sees the calling config dir's lua/); a pack install passes
-- maki.pack.add a custom `load` function, which runs as the package owner and
-- can require this module.
--
-- Limits are enforced in code, never in prompt text. docs/security-model.md documents
-- each option's purpose, security role, and operational trade-offs.

local M = {
    -- Bound concurrent specialist sessions so a fan-out cannot create
    -- unbounded simultaneous model work.
    max_active = 6,

    -- Bound the specialists one tool call can start; every target that
    -- reaches the budget check counts once, so one delegate invocation
    -- cannot create unbounded work.
    per_turn_budget = 16,

    -- Bound fix-and-review rounds per reviewer and scope so a disagreement
    -- cannot loop forever. A specialist's max_iterations overrides.
    iteration_cap = 3,

    -- Reject task dispatches with overlapping claims instead of warning.
    -- Same-dispatch overlap for one specialist is exempt.
    strict_claims = false,

    -- Bound the files one files-basis review resolves, limiting content reads
    -- and coverage output. Scopes over 2000 files truncate with a warning.
    review_files_cap = 2000,

    -- Cap the consult answer rendered in the aggregate report's summary.
    -- Task summaries have a separate fixed 2000-character cap.
    consult_summary_cap = 4000,

    -- Reset a review loop's iteration count after this many seconds of
    -- inactivity, so old bookkeeping does not block later work indefinitely.
    iteration_ttl = 3600,

    -- Show background specialist permission prompts in the parent UI.
    -- Synchronous specialists use Maki's built-in prompt regardless of this
    -- setting; when it is disabled, Maki denies background prompts because
    -- background sessions have no answer channel.
    permission_relay = true,

    -- Allow long fan-outs to outlive the delegate call and deliver their report
    -- later. Disable this kill switch to require synchronous dispatches.
    allow_background = true,

    -- Defer automatic parent compaction by one turn while dispatches run, so
    -- the model can record in-flight ids before the summary replaces them.
    defer_compact = true,

    -- Queue specialist compaction after action = "message", giving the session
    -- room to continue. Never targets the parent chat session.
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
