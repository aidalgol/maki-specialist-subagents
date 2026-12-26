-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- specialist-subagents: specialist subagents with harness-enforced
-- delegation workflows (budgets).
--
-- Registers:
--   delegate           (tool, main audience only) the delegation pipeline
--   /specialists       (command) catalog + live invocations
--   tool_usage hint    (prompt hint) catalog + delegation guidance
--   permission.prompt  (slot layer) relays background specialist permission
--                      prompts to the user (see lua/specialist_subagents/permissions.lua)
--   agent.compact.before (slot layer) defers an automatic compaction once
--                      while the session's specialist dispatches are running
--                      (see lua/specialist_subagents/compact.lua)

local Compact = require("specialist_subagents.compact")
local Config = require("specialist_subagents.config")
local Dispatch = require("specialist_subagents.dispatch")
local Permissions = require("specialist_subagents.permissions")
local Registry = require("specialist_subagents.registry")
local Report = require("specialist_subagents.report")
local UI = require("specialist_subagents.ui")

local M = {}

-- Configure the plugin and (re-)install its slot layers. `opts` is a table
-- of config overrides merged by config.setup's rules; nil keeps the
-- defaults. Idempotent: calling it again after enabling permission_relay
-- re-installs the permission layer (the compact-defer layer installs at
-- load time only). Returns the module table.
function M.setup(opts)
    Config.setup(opts)
    -- Idempotent; also re-run so enabling the relay in setup (after this file
    -- loaded with it disabled) still installs the layer.
    Permissions.install()
    return M
end

-- Eager discovery: a specialist definition that fails to load or validate
-- must fail specialist work before anything is dispatched. The check itself
-- runs deferred: it walks the config dirs with maki.fs.*, which yields, and
-- init.lua loading cannot yield across the C-call boundary. Failing closed
-- does not depend on this gate — the delegate handler and the prompt hint
-- re-run discovery on every use and refuse to dispatch on errors.
do
    local function eager_check()
        local ok_cwd, cwd_or_err = pcall(maki.uv.cwd)
        if not ok_cwd or type(cwd_or_err) ~= "string" then
            pcall(function()
                maki.log.error(
                    "specialist-subagents: cannot determine the project directory for the discovery check: "
                        .. tostring(cwd_or_err)
                )
            end)
            return
        end
        local _, _, discovery_errors = Registry.catalog(cwd_or_err)
        if #discovery_errors > 0 then
            pcall(function()
                maki.log.error(
                    "specialist-subagents: broken specialist definitions:\n  - "
                        .. table.concat(discovery_errors, "\n  - ")
                )
            end)
        end
    end
    -- Host presence: the entry file only ever loads under maki (vendored
    -- init.lua merge or pack install), so a missing host is a hard,
    -- clearly-named load failure, not a silent no-op discovery.
    if type(maki) ~= "table" then
        error("specialist-subagents requires the maki host: no `maki` global at load", 0)
    end
    -- Contain a raise so a broken check degrades to a logged error
    -- instead of escaping into the host's deferred-task machinery.
    maki.defer_fn(function()
        local ok, err = pcall(eager_check)
        if not ok then
            pcall(function()
                maki.log.error("specialist-subagents: eager discovery check failed: " .. tostring(err))
            end)
        end
    end, 0)
end

local DELEGATE_SCHEMA = {
    type = "object",
    properties = {
        specialist = {
            type = "string",
            description = "Specialist name (scalar form).",
        },
        brief = {
            type = "string",
            description = "Self-contained brief: task, relevant context, expectations. Reviews get the changed-file list and diff automatically.",
        },
        kind = {
            type = "string",
            enum = { "review", "task", "consult" },
            description = 'Dispatch envelope. Defaults to "review" for review-type specialists and "task" for implementation-type specialists. Review-type accepts only kind = "review" or "consult"; implementation-type accepts "task", "review", or "consult". kind = "review" invokes an implementation specialist in review mode. kind = "consult" asks a specialist for advice/judgement: no review contract, nothing recorded, the answer comes back as the report (main-only).',
        },
        scope = {
            type = "object",
            description = 'Review scope. files: glob filters over changed files; basis: "changed" (default), "plan" (review the plan file), or "files" (explicit paths/globs resolved against the working tree; review on-disk state, git status ignored).',
            properties = {
                files = { type = "array", items = { type = "string" } },
                basis = { type = "string", enum = { "changed", "plan", "files" } },
            },
        },
        claims = {
            type = "array",
            items = { type = "string" },
            description = "Task dispatches only: path globs this work will touch. Overlap with active sibling claims warns (or refuses under strict_claims); overlap within the same dispatch to the same specialist is exempt (you routed it deliberately).",
        },
        background = {
            type = "boolean",
            description = "Run this dispatch in the background: the tool call returns a receipt immediately and the aggregated report arrives as a message when the fan-out completes (main-only; refused without a task UI, e.g. under `maki -p`).",
        },
        action = {
            type = "string",
            enum = { "status", "message", "stop" },
            description = 'Operate on in-flight dispatches instead of dispatching: "status" lists them with per-specialist state; "message" queues text to each matched specialist\'s live session (needs text); "stop" closes the matched live sessions so their prompts return as cancelled.',
        },
        dispatch = {
            type = "string",
            description = "With action: target one dispatch id (from a background receipt). Default: all in-flight dispatches from this session.",
        },
        text = {
            type = "string",
            description = 'With action = "message": the message delivered to each matched specialist session.',
        },
        targets = {
            type = "array",
            description = "Parallel fan-out form: one pipeline run per entry, bounded by max_active, one aggregated report.",
            items = {
                type = "object",
                properties = {
                    specialist = { type = "string" },
                    brief = { type = "string" },
                    kind = { type = "string", enum = { "review", "task", "consult" } },
                    scope = {
                        type = "object",
                        properties = {
                            files = { type = "array", items = { type = "string" } },
                            basis = { type = "string", enum = { "changed", "plan", "files" } },
                        },
                    },
                    claims = { type = "array", items = { type = "string" } },
                },
                required = { "specialist", "brief" },
            },
        },
    },
}

maki.api.register_tool({
    name = "delegate",
    description = [[Dispatch work to specialist subagents (defined in .maki/lua/specialists/ and ~/.config/maki/lua/specialists/). Scalar form: one specialist; list form: `targets` fans out in parallel and returns one aggregated report.

Use it to delegate reviews of a change set (every review dispatch runs a fresh session), to delegate implementation tasks to implementation-type specialists, and — with kind = "consult" — to ask a specialist a question (main-only; no review contract, nothing recorded). Every dispatch runs a harness pipeline: policy, budgets, path claims, and a per-fan-out coverage audit.

Specialists never dispatch: they have no delegate tool. Cross-discipline routing, follow-up implementation, and review dispatches are your job; a specialist reports out-of-scope gaps in its summary.

Prefer one `targets` call over several sequential ones when several independent specialists apply. For long fan-outs, `background = true` returns a receipt immediately and delivers the aggregate report as a message when done — do not re-dispatch in the meantime; `action` ("status"/"message"/"stop") queries or reaches the specialists of in-flight dispatches.]],
    schema = DELEGATE_SCHEMA,
    audiences = { "main" },
    permission = "agent",
    kind = "agent",
    annotation = "specialists",
    header = function(input)
        local names = {}
        if type(input) == "table" and input.action then
            names[1] = "action="
                .. tostring(input.action)
                .. (type(input.dispatch) == "string" and (" " .. input.dispatch) or "")
        elseif type(input) == "table" and type(input.targets) == "table" then
            for _, t in ipairs(input.targets) do
                names[#names + 1] = tostring(t.specialist or "?")
            end
        elseif type(input) == "table" and input.specialist then
            names[1] = tostring(input.specialist)
        end
        if type(input) == "table" and input.background == true then
            names[#names + 1] = "background"
        end
        local ok_buf, buf = pcall(maki.ui.buf)
        if not ok_buf or not buf then
            -- no buffer, no header line: the tool call itself proceeds
            return nil
        end
        buf:line({ { "delegate ", "tool" }, { table.concat(names, ", "), "dim" } })
        return buf
    end,
    handler = function(input, ctx)
        local out, is_err = Dispatch.handle(ctx, input)
        return { llm_output = out, is_error = is_err, format = "plain" }
    end,
})

maki.api.register_command({
    name = "/specialists",
    description = "Specialist catalog and live invocations",
    handler = function()
        UI.show()
    end,
})

maki.api.register_prompt_hint({
    slot = "tool_usage",
    prompt = "system",
    content = function()
        local cwd = maki.uv.cwd()
        local catalog, warnings, errors = Registry.catalog(cwd)
        local lines = {}
        lines[#lines + 1] = "<specialist_delegation>"
        if errors and #errors > 0 then
            -- Unreachable while the load-time check runs first; defense in depth
            -- against any future rescan path.
            maki.log.error(
                "specialist-subagents: broken specialist definitions:\n  - " .. table.concat(errors, "\n  - ")
            )
            lines[#lines + 1] = "Specialist discovery FAILED; do not dispatch specialist work:"
            lines[#lines + 1] = "  - " .. table.concat(errors, "\n  - ")
            lines[#lines + 1] = "</specialist_delegation>"
            return table.concat(lines, "\n")
        end
        lines[#lines + 1] = "Specialists available via the delegate tool:"
        local summary = Registry.summarize(catalog)
        if summary ~= "" then
            lines[#lines + 1] = summary
        else
            lines[#lines + 1] = "- (none discovered; check .maki/lua/specialists/)"
        end
        lines[#lines + 1] = table.concat({
            "Guidance:",
            "- Run the review gate when a substantial chunk of work is complete (the user's requested task or an approved plan), not after individual edits; run independent specialists in one `targets` call.",
            "- Resolve a report's UNCOVERED lines (changed files no dispatched scope covered) before declaring a review pass.",
            "- Review verdicts: all three canonical verdicts count as parsed review coverage; a missing or unknown verdict counts as nothing. Completion requires complete coverage and a verdict that satisfies the verdict condition: only `approve` and `approve-with-suggestions` satisfy the completion gate (once coverage is complete). `request-changes` leaves blocking findings unresolved; fix the blocking findings and rerun the review to complete the same gate. Report remaining findings to the user instead of fixing them or rerunning the review.",
            "- " .. Report.reporting_guidance(),
            "- Fix<->re-review rounds are capped per reviewer and scope as a backstop; do not re-review just because the cap allows it.",
            "- Task dispatches to implementation specialists record path claims; overlapping claims warn (or refuse under strict_claims). Overlap within the same dispatch to the same specialist is exempt — the caller routed it deliberately.",
            "- Specialists never dispatch: they have no delegate tool. A specialist that finds work outside its brief reports the gap in its summary (what needs doing, where, and why it is outside the brief); you route the follow-up.",
            '- Long fan-outs can run in the background: background = true returns a receipt immediately and the aggregate report arrives as a message — do not re-dispatch. action = "status"/"message"/"stop" operates on in-flight dispatches.',
            '- To review explicit working-tree content (e.g. a clean tree), use scope.basis = "files" with explicit paths/globs instead of filtering changed files.',
            '- When you need judgement rather than a diff review, consult instead of dispatching a review: kind = "consult" asks a specialist a question (main-only; no review contract, nothing recorded).',
        }, "\n")
        if warnings and #warnings > 0 then
            lines[#lines + 1] = "Definition warnings: " .. table.concat(warnings, "; ")
        end
        lines[#lines + 1] = "</specialist_delegation>"
        return table.concat(lines, "\n")
    end,
})

-- The permission relay layer: after the tools above register, per the slot
-- contract set_slot may also be called before the host slot fires. install()
-- is idempotent and a no-op when permission_relay is disabled. The layer
-- relays background specialist sessions only; synchronous specialists use
-- Maki's built-in prompt.
Permissions.install()

-- The compact-defer layer: same idempotent pattern, no-op when defer_compact
-- is disabled (Compact.install re-checks the config on every call too).
Compact.install()

return M
