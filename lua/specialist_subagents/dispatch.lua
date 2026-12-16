-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- The delegate pipeline, shared by the orchestrator tool and every nested
-- local delegate tool: resolve -> policy -> budgets -> claims -> snapshot ->
-- spawn -> report.
--
-- Single-threaded coroutines keep the bookkeeping race-free; every review
-- dispatch runs a fresh session.

-- Tolerant require: dotted name first; the file-relative sibling covers
-- loaders that refuse dotted names (Luau-style require-by-string, maki's
-- per-config-dir sandbox).
-- compat.require is the shared core; it cannot load itself, so load it with
-- the same tolerant pattern inline and route the rest through it.
local ok_compat, Compat = pcall(require, "specialist_subagents.compat")
if not ok_compat or type(Compat) ~= "table" then
    Compat = require("./compat")
end

local Config = Compat.require("specialist_subagents.config", "./config")
local Git = Compat.require("specialist_subagents.git", "./git")
local Report = Compat.require("specialist_subagents.report", "./report")
local Registry = Compat.require("specialist_subagents.registry", "./registry")
local SB = Compat.require("specialist_subagents.session_builder", "./session_builder")
local Permissions = Compat.require("specialist_subagents.permissions", "./permissions")

local M = {}

-- Plugin-lifetime state. maki runs plugin Lua in one VM with cooperative
-- coroutines, so plain tables are race-free for this bookkeeping.
local State = {
    iterations = {}, -- iteration key -> { count, at }
    claims = {}, -- active task claims: { claims = {...}, owner = "..." }
    active = 0, -- concurrent specialist sessions
    running = {}, -- dispatch id -> in-flight dispatch (see running_register)
    seq = 0, -- dispatch id counter (sync d-<n>, background bg-<n>)
}

local function now()
    return os.time()
end

-- Canonical scope identity: the scope's file paths sorted and joined with
-- NUL separators, so any order of the same set yields the same key.
local function scope_key(files)
    local sorted = {}
    for _, f in ipairs(files or {}) do
        sorted[#sorted + 1] = f
    end
    table.sort(sorted, function(a, b)
        return a < b
    end)
    return table.concat(sorted, "\0")
end

-- Per-(implementer, reviewer, scope) iteration bookkeeping, shared across
-- turns for the plugin's lifetime with TTL expiry: this blocks an infinite
-- fix<->re-review ping-pong.
local function iteration_key(implementer, reviewer, scope)
    return table.concat({ implementer or "main", reviewer, scope_key(scope) }, "\0")
end

-- The recorded round count for an iteration key: 0 when absent, and 0
-- with the entry dropped once `now - rec.at` exceeds `ttl` (the cap
-- resets after the TTL).
local function count_iterations(it, key, now_t, ttl)
    local rec = it[key]
    if not rec then
        return 0
    end
    if ttl and now_t and now_t - rec.at > ttl then
        it[key] = nil
        return 0
    end
    return rec.count
end

-- Increment (creating on first use) the round count for an iteration key
-- and stamp it with `now_t`. Returns the new count.
local function bump_iterations(it, key, now_t)
    local rec = it[key]
    if not rec then
        rec = { count = 0, at = now_t or 0 }
        it[key] = rec
    end
    rec.count = rec.count + 1
    rec.at = now_t or 0
    return rec.count
end

-- Claims: glob overlap detection for path claims. Over-approximates on
-- purpose (warn-by-default), but compares literal prefix and suffix around
-- wildcards so `src/*.lua` and `src/*.rs` do not collide.
local function claim_parts(pattern)
    local p = tostring(pattern)
    local wildcard = p:find("[%*%?%[]")
    local prefix, suffix
    if wildcard then
        prefix = p:sub(1, wildcard - 1)
        local tail = p:sub(wildcard):gsub("%*", ""):gsub("%?", ""):gsub("%[.-%]", "")
        suffix = tail
    else
        prefix = p
        suffix = ""
    end
    return prefix, suffix
end

-- Whether two glob claims can match a common path: their literal
-- prefixes must be prefix-compatible and their suffixes
-- suffix-compatible (wildcard characters stripped). Deliberately
-- over-approximates.
local function claims_overlap(a, b)
    local pa, sa = claim_parts(a)
    local pb, sb = claim_parts(b)
    local prefix_ok = pa:sub(1, #pb) == pb or pb:sub(1, #pa) == pa
    local suffix_ok = #sa == 0 or #sb == 0 or sa:sub(-#sb) == sb or sb:sub(-#sa) == sa
    return prefix_ok and suffix_ok
end

-- Find active sibling claims intersecting `claims`; `active` is a list of
-- { claims = {...}, owner = "..." }. `skip`, when given, is a predicate
-- `skip(sibling) -> boolean`; rows it accepts are ignored (used to exempt
-- same-dispatch self-overlap).
local function find_claim_conflicts(active, claims, skip)
    local conflicts = {}
    for _, sibling in ipairs(active or {}) do
        if not (skip and skip(sibling)) then
            for _, mine in ipairs(claims or {}) do
                for _, theirs in ipairs(sibling.claims or {}) do
                    if claims_overlap(mine, theirs) then
                        conflicts[#conflicts + 1] = string.format(
                            "path claim %q overlaps %q already claimed by %s",
                            mine,
                            theirs,
                            sibling.owner or "another task"
                        )
                    end
                end
            end
        end
    end
    return conflicts
end

M.iteration_key = iteration_key
M.count_iterations = count_iterations
M.bump_iterations = bump_iterations
M.claims_overlap = claims_overlap
M.find_claim_conflicts = find_claim_conflicts

-- ---------------------------------------------------------------------------
-- maki-backed plumbing
-- ---------------------------------------------------------------------------

local function warn_log(msg)
    pcall(function()
        maki.log.warn("specialist-subagents: " .. msg)
    end)
end

-- The parent chat session id, for the running-dispatch registry and the
-- background completion notify. Nil when the host does not expose one
-- (headless runs): background then refuses earlier, and action matching
-- falls back to an explicit `dispatch` id.
local function session_id_of(ctx)
    if type(ctx) ~= "table" and type(ctx) ~= "userdata" then
        return nil
    end
    local ok, sid = pcall(function()
        return ctx:session_id()
    end)
    return ok and type(sid) == "string" and sid or nil
end

-- ---------------------------------------------------------------------------
-- Input normalization
-- ---------------------------------------------------------------------------

local function normalize_scope(scope)
    scope = scope or {}
    local files = {}
    if type(scope.files) == "table" then
        for _, f in ipairs(scope.files) do
            if type(f) == "string" then
                files[#files + 1] = f
            end
        end
    end
    local basis = scope.basis
    if basis ~= "plan" and basis ~= "files" then
        basis = "changed"
    end
    return { files = files, basis = basis }
end

-- Validate and normalize one raw target table into the pipeline's shape
-- (specialist, brief, validated kind, normalized scope, string-only
-- claims). Returns (target, nil), or (nil, error); the kind defaults from
-- the spec's type later, in the pipeline.
local function normalize_target(raw)
    if type(raw) ~= "table" or type(raw.specialist) ~= "string" then
        return nil, "each target needs a specialist name"
    end
    if type(raw.brief) ~= "string" or #raw.brief == 0 then
        return nil, "target " .. raw.specialist .. " needs a brief"
    end
    return {
        specialist = raw.specialist,
        brief = raw.brief,
        kind = (raw.kind == "review" or raw.kind == "task" or raw.kind == "consult") and raw.kind or nil,
        scope = normalize_scope(raw.scope),
        claims = (function()
            local c = {}
            if type(raw.claims) == "table" then
                for _, v in ipairs(raw.claims) do
                    if type(v) == "string" then
                        c[#c + 1] = v
                    end
                end
            end
            return c
        end)(),
    },
        nil
end

-- Normalize delegate input into the ordered target list the pipeline
-- runs. Accepts the scalar form (one target) and the `targets` list
-- form (non-empty). Returns (targets, nil), or (nil, error) naming the
-- first invalid target's list index.
function M.normalize_input(input)
    if type(input) ~= "table" then
        return nil, "delegate input must be a table"
    end
    if type(input.targets) == "table" then
        local targets = {}
        for i, raw in ipairs(input.targets) do
            local t, err = normalize_target(raw)
            if not t then
                return nil, "targets[" .. i .. "]: " .. err
            end
            targets[#targets + 1] = t
        end
        if #targets == 0 then
            return nil, "targets list is empty"
        end
        return targets, nil
    end
    local t, err = normalize_target(input)
    if not t then
        return nil, err
    end
    return { t }, nil
end

-- Validate a `background = true` request. Pure: `headless` (no task UI to
-- wake or notify, e.g. under `maki -p`) is computed by the caller. Returns
-- the rejection reason, or nil when background is allowed.
function M.background_error(invoker, allow_background, headless)
    if allow_background == false then
        return "background dispatches are disabled (allow_background = false)"
    end
    if invoker.name ~= "main" then
        return "background dispatches are main-only: a nested delegate's tool call "
            .. "must stay synchronous so its result reaches the specialist's own report"
    end
    if headless then
        return "background dispatches need the task UI (none here, e.g. under `maki -p`): "
            .. "there is no session to wake with the results. Dispatch synchronously."
    end
    return nil
end

-- Validate an `action` request. Pure. `status` is a read-only query and is
-- allowed from any invoker; `message`/`stop` act on live sessions and are
-- main-only, like task dispatches.
function M.action_error(input, invoker)
    local action = type(input) == "table" and input.action or nil
    if action ~= "status" and action ~= "message" and action ~= "stop" then
        return 'action must be "status", "message", or "stop"'
    end
    if action ~= "status" and invoker.name ~= "main" then
        return 'action = "' .. action .. '" is main-only'
    end
    if action == "message" and (type(input.text) ~= "string" or input.text == "") then
        return 'action = "message" needs text'
    end
    for _, field in ipairs({ "specialist", "brief", "targets", "background" }) do
        if input[field] ~= nil then
            return 'action = "' .. action .. '" does not dispatch: remove ' .. field .. " (or drop action to dispatch)"
        end
    end
    if input.dispatch ~= nil and type(input.dispatch) ~= "string" then
        return "dispatch must be a dispatch id string"
    end
    return nil
end

-- Synchronous pre-validation for one background target: the refusals that
-- must come back as immediate tool errors, not in a later message. Pure
-- enough for unit tests given a cwd. `peek` is a throwaway budget counter
-- ({ used = n }); the real per-call budget is counted again inside the
-- spawned run, starting from the number of targets this pass refused, so a
-- target is never counted twice.
function M.validate_background_target(cwd, target, invoker, peek)
    local spec, gerr = Registry.get(cwd, target.specialist)
    if not spec then
        return gerr or ("unknown specialist: " .. target.specialist)
    end
    local _, perr = M.check_policy(target, spec, invoker)
    if perr then
        return perr
    end
    peek.used = peek.used + 1
    if peek.used > Config.per_turn_budget then
        return string.format("per-turn delegation budget exhausted (%d)", Config.per_turn_budget)
    end
    local kind = target.kind or (spec.type == "review" and "review" or "task")
    if kind == "task" and #target.claims > 0 and Config.strict_claims then
        local conflicts = find_claim_conflicts(State.claims, target.claims, M._self_overlap_skip(target))
        if #conflicts > 0 then
            return "strict_claims: " .. conflicts[1]
        end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Running-dispatch registry (action = status / message / stop)
-- ---------------------------------------------------------------------------

-- One in-flight dispatch: id "d-<n>" (synchronous) or "bg-<n>" (background).
-- Each target row carries the live session while its `sess:prompt` runs, so
-- `action = "message"` / `"stop"` can reach it; the row is detached the
-- moment the target reaches a terminal status. The whole entry is removed
-- when every target is done (or the dispatch is cancelled).
function M.running_register(id, parent_session, background, targets)
    -- Bound leaked entries: a dispatch cancelled without its on_cancel hook
    -- firing (the hook is pcall'd, the API may be absent) ages out after an
    -- hour instead of showing in `action = "status"` forever.
    local stale_before = now() - 3600
    for stale_id, e in pairs(State.running) do
        if (e.started_at or 0) < stale_before then
            State.running[stale_id] = nil
        end
    end
    local entry = {
        id = id,
        seq = tonumber(tostring(id):match("%d+$")) or 0,
        parent_session = parent_session,
        background = background == true,
        started_at = now(),
        targets = {},
    }
    for _, t in ipairs(targets or {}) do
        entry.targets[#entry.targets + 1] = {
            specialist = t.specialist,
            kind = t.kind,
            status = "running",
        }
    end
    State.running[id] = entry
    return entry
end

local function running_row(id, idx)
    local entry = State.running[id]
    return entry and entry.targets[idx] or nil
end

-- Publish the live session on a target row while its prompt runs, so
-- action = "message" / "stop" can reach it. `task_id` (nil when the host
-- exposes no task list or attribution failed) drives the notify fallback
-- and the requested compaction; `kind` is the defaulted kind the session
-- actually opened under.
function M.running_attach(id, idx, sess, task_id, kind)
    local row = running_row(id, idx)
    if row then
        row.sess = sess
        -- The subagent task id maki.task.list reported for this session, so
        -- `action = "message"` can fall back to maki.session.notify({task = ...})
        -- and the session can be compacted (reason "requested"). Nil when the
        -- host exposes no task list (headless) or attribution failed.
        row.task_id = type(task_id) == "string" and task_id ~= "" and task_id or nil
        -- The kind the session actually opened under: the registry row carries
        -- the raw input kind (nil when the dispatch omitted it), but ownership
        -- checks against the live task list must compare the defaulted kind the
        -- session was attributed under ("<specialist>:<kind>").
        if type(kind) == "string" then
            row.kind = kind
        end
    end
end

-- Terminal status for one target; detaches its session (a closed session
-- must not be messaged or stopped) and drops the entry once every target is
-- done. Idempotent.
function M.running_mark(id, idx, status)
    local entry = State.running[id]
    local row = running_row(id, idx)
    if not row then
        return
    end
    row.status = status
    row.sess = nil
    for _, t in ipairs(entry.targets) do
        if t.status == "running" then
            return
        end
    end
    State.running[id] = nil
end

-- Drop a dispatch's registry entry entirely (completion, cancellation,
-- failed spawn or fan-out). Idempotent.
function M.running_pop(id)
    State.running[id] = nil
end

-- Dispatches visible to one action call: the named dispatch when given,
-- else every running dispatch opened from `parent_session`. Sorted oldest
-- first (by numeric sequence).
function M.match_dispatches(parent_session, dispatch_id)
    local out = {}
    if type(dispatch_id) == "string" then
        -- An explicit id still has to belong to the caller's session: one
        -- maki instance can run several chats, and message/stop must not
        -- reach another chat's specialists.
        local e = State.running[dispatch_id]
        if e and e.parent_session == parent_session then
            out[#out + 1] = e
        end
        return out
    end
    for _, e in pairs(State.running) do
        if e.parent_session == parent_session then
            out[#out + 1] = e
        end
    end
    table.sort(out, function(a, b)
        return (a.seq or 0) < (b.seq or 0)
    end)
    return out
end

-- Dispatches of one parent chat session with at least one target still
-- running, for the agent.compact.before defer layer. Returns (count, ids):
-- the target count and the dispatch ids carrying them. Nil/absent session id
-- (headless, unknown session) yields (0, {}): nothing to defer for.
function M.running_for_session(session_id)
    local count, ids = 0, {}
    if type(session_id) ~= "string" then
        return count, ids
    end
    for _, e in pairs(State.running) do
        if e.parent_session == session_id then
            local live = 0
            for _, t in ipairs(e.targets) do
                if t.status == "running" then
                    live = live + 1
                end
            end
            if live > 0 then
                count = count + live
                ids[#ids + 1] = e.id
            end
        end
    end
    table.sort(ids)
    return count, ids
end

local function next_dispatch_id(background)
    State.seq = State.seq + 1
    return (background and "bg-" or "d-") .. State.seq
end

-- ---------------------------------------------------------------------------
-- Policy engine
-- ---------------------------------------------------------------------------

local function chain_names(chain)
    local set = {}
    for _, hop in ipairs(chain or {}) do
        set[hop.name] = true
    end
    return set
end

-- Validate one target against the invoker's policy. Returns (kind, error).
function M.check_policy(target, spec, invoker)
    local names = chain_names(invoker.chain)
    if names[target.specialist] then
        return nil, "delegation cycle: " .. target.specialist .. " is already in the invocation chain"
    end
    if invoker.name == target.specialist then
        return nil, "delegation cycle: " .. target.specialist .. " cannot delegate to itself"
    end

    local kind = target.kind or (spec.type == "review" and "review" or "task")
    local depth = #invoker.chain + 1

    if kind == "consult" then
        -- Consults are main-only in v1: nested delegate schemas never offer the
        -- kind, and check_policy refuses it from any non-main invoker. No depth
        -- cap is needed (consults cannot nest and build no delegate tool).
        if invoker.name ~= "main" then
            return nil, "consultations are main-only"
        end
        return kind, nil
    end

    -- Kind/type consistency. Review-type specialists are leaves and can only
    -- run as reviews; and from a nested session, only review-type targets are
    -- on offer, so kind relabelling cannot re-open nested task dispatch by
    -- dressing an implementation specialist up as kind = "review".
    if spec.type == "review" and kind ~= "review" then
        return nil, target.specialist .. ' is a review-type specialist; only kind = "review" dispatches are valid'
    end
    if invoker.name ~= "main" and kind == "review" and spec.type ~= "review" then
        return nil,
            "nested dispatches may only target review-type specialists: route implementation work through the orchestrator"
    end

    if kind == "review" then
        if depth > Config.review_max_depth then
            return nil, string.format("review depth %d exceeds review_max_depth %d", depth, Config.review_max_depth)
        end
    else
        -- task requests are main-only: cross-discipline routing is the
        -- orchestrator's job (fan-out); a specialist only ever reports gaps back.
        if invoker.name ~= "main" then
            return nil,
                "task dispatches are main-only: route cross-discipline work through the orchestrator, not a nested dispatch"
        end
    end
    return kind, nil
end

-- ---------------------------------------------------------------------------
-- Scope snapshots
-- ---------------------------------------------------------------------------

-- Snapshot for basis = "plan": the ready plan file's content as a
-- single-file scope (with the content as diff text). Returns
-- (snapshot, nil), or (nil, error) when no ready plan exists.
local function plan_snapshot(cwd)
    local ok, plan = pcall(function()
        return maki.plan.read({})
    end)
    if not ok or type(plan) ~= "table" or not plan.ready or not plan.content then
        return nil, 'no ready plan (basis = "plan" needs a written plan file)'
    end
    local rel = plan.path and Git.validate_relpath(plan.path) or "plan.md"
    return {
        base_oid = nil,
        git = false,
        plan = true,
        files = { { path = rel, untracked = true } },
        diff_text = plan.content,
    },
        nil
end

-- Lexical path normalization: collapse `.` and `..` segments and
-- backslashes into a clean slash-separated path, no fs involvement.
local function norm_abs(p)
    local s = p:gsub("\\", "/")
    local root_prefix = s:sub(1, 1) == "/" and "/" or ""
    local segs = {}
    for seg in s:gmatch("[^/]+") do
        if seg == ".." then
            segs[#segs] = nil
        elseif seg ~= "." then
            segs[#segs + 1] = seg
        end
    end
    return root_prefix .. table.concat(segs, "/")
end

-- Pure containment guard on a normalized absolute path (exported for
-- tests). Belt-and-braces on top of
-- Git.validate_relpath (which already rejects `..` and leading dashes):
-- re-checks that the lexically-normalized absolute path really sits
-- inside the project root, so absolute or symlinked-out paths cannot
-- slip through. Returns the relpath, nil when outside the root.
function M._review_path_in_root(cwd, abs)
    if type(cwd) ~= "string" or type(abs) ~= "string" then
        return nil
    end
    if abs:sub(1, 1) ~= "/" then
        return nil, "path must be absolute"
    end
    local root = norm_abs(cwd)
    local norm = norm_abs(abs)
    local prefix = root .. "/"
    if root == "" or norm:sub(1, #prefix) ~= prefix then
        return nil
    end
    local rel = norm:sub(#prefix + 1)
    if rel == "" then
        return nil
    end
    return rel
end

-- Shared diff-section assembly for the snapshots: caps each file's diff at
-- 20000 bytes (with a trailing notice when it was truncated), emits a
-- `--- <path> ---` section while the running total stays within 60000 bytes,
-- and appends the truncation notice when the total exceeded it. `records` is
-- a list of { path = <rel path>, diff = <text> }; an unreadable file's record
-- is simply omitted by the caller.
local function compose_diff_text(records)
    local diff_parts = {}
    local total = 0
    for _, r in ipairs(records) do
        local diff = r.diff or ""
        if #diff > 20000 then
            diff = diff:sub(1, 20000) .. "\n... (truncated)"
        end
        total = total + #diff
        if total <= 60000 then
            diff_parts[#diff_parts + 1] = "--- " .. r.path .. " ---\n" .. diff
        end
    end
    local diff_text = table.concat(diff_parts, "\n")
    if total > 60000 then
        diff_text = diff_text .. "\n... (diff truncated at 60000 bytes)"
    end
    return diff_text, total
end

-- Snapshot for basis = "files": explicit model-supplied paths/globs resolved
-- against the working tree via maki.fs.glob (gitignore-respecting), not a
-- filter over the git-changed set. Every path is containment-checked and the
-- glob union is capped at Config.review_files_cap after resolution, before
-- the content reads.
local function files_snapshot(cwd, scope)
    if not scope.files or #scope.files == 0 then
        return nil, 'basis = "files" needs scope.files'
    end
    local warnings = {}
    local seen = {}
    local files = {}
    for _, pattern in ipairs(scope.files) do
        local ok_glob, globbed = pcall(function()
            return maki.fs.glob(tostring(pattern), { path = cwd, gitignore = true })
        end)
        if not ok_glob or type(globbed) ~= "table" or #globbed == 0 then
            warnings[#warnings + 1] = string.format("scope.files pattern %q matched nothing", tostring(pattern))
        else
            for _, raw in ipairs(globbed) do
                local rel = Git.validate_relpath(raw)
                local abs = raw
                if rel and not abs:find("^/") then
                    local ok_norm, joined = pcall(function()
                        return maki.fs.normalize(maki.fs.joinpath(cwd, raw))
                    end)
                    if ok_norm and type(joined) == "string" then
                        abs = joined
                    end
                end
                local in_root = rel and M._review_path_in_root(cwd, abs)
                if not rel or not in_root then
                    warnings[#warnings + 1] = "refused out-of-root path: " .. tostring(raw)
                    warn_log("files-basis scope refused path " .. tostring(raw))
                elseif not seen[in_root] then
                    seen[in_root] = true
                    files[#files + 1] = { path = in_root, abs = abs }
                end
            end
        end
    end
    if #files == 0 then
        return nil, "no files matched scope.files"
    end
    if #files > Config.review_files_cap then
        local excluded = #files - Config.review_files_cap
        for i = #files, Config.review_files_cap + 1, -1 do
            files[i] = nil
        end
        local msg = string.format("file cap (%d) reached; %d file(s) not included", Config.review_files_cap, excluded)
        warn_log(msg)
        warnings[#warnings + 1] = msg
    end

    -- The diff text is assembled through the shared snapshot cap (per-file
    -- 20000, total 60000).
    local kept = {}
    local records = {}
    for _, f in ipairs(files) do
        local ok_read, content = pcall(function()
            return maki.fs.read(f.abs)
        end)
        if not ok_read or type(content) ~= "string" then
            warnings[#warnings + 1] = "unreadable file skipped: " .. f.path
        else
            kept[#kept + 1] = { path = f.path, untracked = true }
            records[#records + 1] = { path = f.path, diff = content }
        end
    end
    local diff_text = compose_diff_text(records)
    return {
        base_oid = nil,
        git = false,
        files = kept,
        diff_text = diff_text,
        warnings = warnings,
    },
        nil
end

-- Snapshot for a dispatch target: plan, explicit-files, or git-changed
-- scope (see plan_snapshot / files_snapshot / Git.changed_snapshot), with
-- per-file diff text capped for the brief (per-file 20000, total 60000
-- bytes).
local function changed_snapshot(cwd, scope)
    if scope.basis == "plan" then
        return plan_snapshot(cwd)
    end
    if scope.basis == "files" then
        return files_snapshot(cwd, scope)
    end
    local snap = Git.changed_snapshot(cwd)
    local records = {}
    for _, f in ipairs(snap.files) do
        local diff
        if snap.git and snap.base_oid and not f.untracked then
            local d, derr = Git.file_diff(cwd, f.path)
            if not d then
                -- the review set was already fixed by the snapshot; record
                -- the read failure and continue with an empty section
                warn_log("file diff failed for " .. tostring(f.path) .. ": " .. tostring(derr))
                diff = ""
            else
                diff = d
            end
        else
            local ok_path, abs = pcall(function()
                return maki.fs.normalize(maki.fs.joinpath(cwd, f.path))
            end)
            local content
            if ok_path and type(abs) == "string" then
                local ok_read, text = pcall(maki.fs.read, abs)
                content = ok_read and text or nil
            end
            diff = content and content:sub(1, 8000) or "(unreadable)"
        end
        records[#records + 1] = { path = f.path, diff = diff }
    end
    snap.diff_text = compose_diff_text(records)
    return snap, nil
end

-- Filter a snapshot to one target's review scope, returning the scoped file
-- records. files-basis snapshots are already resolved to the explicit path
-- set by maki.fs.glob, so re-filtering through the plugin's glob matcher
-- would only risk a semantic mismatch.
local function scope_snapshot_files(target, snap)
    if target.scope.basis == "files" then
        local out = {}
        for _, f in ipairs(snap.files) do
            out[#out + 1] = f
        end
        return out
    end
    local by_path = {}
    local paths = {}
    for _, f in ipairs(snap.files) do
        by_path[f.path] = f
        paths[#paths + 1] = f.path
    end
    local out = {}
    for _, path in ipairs(Git.filter_by_globs(paths, target.scope.files)) do
        local f = by_path[path]
        if f then
            out[#out + 1] = f
        end
    end
    return out
end

-- ---------------------------------------------------------------------------
-- Per-target pipeline
-- ---------------------------------------------------------------------------

local function spec_cap(spec)
    return spec.max_iterations or Config.iteration_cap
end

-- Identity-scoped removal: drop only the row whose identity equals `row`,
-- so two fan-out targets sharing one specialist name cannot drop each
-- other's still-active claims. No-op on nil.
local function drop_claim(row)
    if not row then
        return
    end
    for i = #State.claims, 1, -1 do
        if rawequal(State.claims[i], row) then
            table.remove(State.claims, i)
        end
    end
end

-- Add a task target's glob claims to the active-sibling registry.
-- Returns the row, for identity-scoped removal by drop_claim.
local function register_claim(target)
    local row = {
        claims = target.claims,
        owner = target.specialist,
        dispatch_id = target._dispatch and target._dispatch.id or nil,
    }
    State.claims[#State.claims + 1] = row
    return row
end

-- Skip predicate for find_claim_conflicts: ignores sibling claim rows
-- registered by the same dispatch id for the same specialist (one fan-out
-- dispatching the same specialist twice with overlapping claims is a
-- deliberate routing decision, not a conflict). The `target._dispatch ~= nil`
-- guard keeps untagged/legacy rows (dispatch_id == nil) from matching a
-- target without `_dispatch`.
M._self_overlap_skip = function(target)
    return function(row)
        return target._dispatch ~= nil and row.dispatch_id == target._dispatch.id and row.owner == target.specialist
    end
end

-- Review-type targets a nested delegate tool may call, offered only when
-- the invoker sets `delegate = { reviews = true }`. The generated
-- description enumerates exactly these.
local function nested_allowed_targets(cwd, spec)
    local catalog = Registry.catalog(cwd)
    local allowed = {}
    if spec.delegate and spec.delegate.reviews then
        for name, s in pairs(catalog) do
            if s.type == "review" then
                allowed[#allowed + 1] = {
                    name = name,
                    kind = "review",
                    default_kind = "review",
                    description = s.description,
                }
            end
        end
    end
    table.sort(allowed, function(a, b)
        if a.name ~= b.name then
            return a.name < b.name
        end
        return a.kind < b.kind
    end)
    return allowed
end

-- The per-target pipeline: resolve spec -> policy -> budgets -> snapshot ->
-- claims -> open session -> prompt. Fills in and returns the caller-owned
-- `result` table as it goes; policy refusals set status "refused" with an
-- error, transport failures set "failed" or "cancelled". Raises propagate
-- to run_target, which owns the result table and can therefore purge
-- whatever bookkeeping the body registered before dying.
local function run_target_body(ctx, target, invoker, call, result)
    local cwd = call.cwd
    local spec, gerr, gwarnings = Registry.get(cwd, target.specialist)
    if not spec then
        result.status = "refused"
        result.error = gerr or ("unknown specialist: " .. target.specialist)
        return result
    end
    for _, w in ipairs(gwarnings or {}) do
        result.warnings[#result.warnings + 1] = w
    end
    result.kind = target.kind or (spec.type == "review" and "review" or "task")

    local kind, perr = M.check_policy(target, spec, invoker)
    if not kind then
        result.status = "refused"
        result.error = perr
        return result
    end
    result.kind = kind

    -- per-call budget: every target counts
    call.used = call.used + 1
    if call.used > Config.per_turn_budget then
        result.status = "refused"
        result.error = string.format("per-turn delegation budget exhausted (%d)", Config.per_turn_budget)
        return result
    end

    -- concurrency cap
    if State.active >= Config.max_active then
        result.status = "refused"
        result.error = string.format("concurrent specialist session cap reached (%d)", Config.max_active)
        return result
    end

    -- iteration cap (fix<->re-review ping-pong guard)
    if kind == "review" then
        local it_key = iteration_key(invoker.name, spec.name, target.scope.files)
        local count = count_iterations(State.iterations, it_key, now(), Config.iteration_ttl)
        local cap = spec_cap(spec)
        if count >= cap then
            result.status = "refused"
            result.error = string.format(
                "iteration cap reached: %s has reviewed this scope %d time(s) (cap %d) without scope-changing resolution",
                spec.name,
                count,
                cap
            )
            return result
        end
    end

    -- snapshot (consults have no review contract: no snapshot)
    local snap, snap_err
    if kind ~= "consult" then
        snap, snap_err = changed_snapshot(cwd, target.scope)
        if not snap then
            result.status = "refused"
            result.error = snap_err
            return result
        end
        for _, w in ipairs(snap.warnings or {}) do
            result.warnings[#result.warnings + 1] = w
        end
    end
    if kind == "review" then
        local files = scope_snapshot_files(target, snap)
        for _, f in ipairs(files) do
            result.scope_files[#result.scope_files + 1] = f.path
        end
        if #files == 0 then
            result.status = "done"
            result.verdict = "approve"
            result.summary = "nothing to review: no changed files matched the scope"
            return result
        end
    end

    -- claims: task requests record glob claims and check active siblings
    if kind == "task" and #target.claims > 0 then
        local conflicts = find_claim_conflicts(State.claims, target.claims, M._self_overlap_skip(target))
        for _, c in ipairs(conflicts) do
            if Config.strict_claims then
                result.status = "refused"
                result.error = "strict_claims: " .. c
                return result
            end
            result.warnings[#result.warnings + 1] = c
        end
        local row = register_claim(target)
        result._claim_row = row
        result._claim_registered = true
    end

    -- spawn
    local invocation = {
        chain = invoker.chain,
        depth = #invoker.chain + 1,
        brief = target.brief,
    }
    local local_tools
    if kind == "task" and spec.delegate and spec.delegate.reviews then
        local allowed = nested_allowed_targets(cwd, spec)
        local child_invoker = {
            name = spec.name,
            chain = (function()
                local c = {}
                for _, hop in ipairs(invoker.chain) do
                    c[#c + 1] = hop
                end
                c[#c + 1] = { name = spec.name, kind = kind }
                return c
            end)(),
        }
        local_tools = SB.build_local_delegate(ctx, child_invoker, allowed, function(input, inner_invoker)
            return M.handle(ctx, input, inner_invoker or child_invoker, call)
        end)
    end

    -- hold the concurrency slot across open + prompt; released on every
    -- path, a raise included (_slot_held tells run_target's purge)
    State.active = State.active + 1
    result._slot_held = true
    -- Snapshot the chat's subagent tasks before opening, so the new session
    -- can be attributed for the permission relay. Exact when differently named
    -- specialists open concurrently; two sessions with the SAME name + kind
    -- opening between one snapshot and the next can pick up each other's id
    -- (same meta either way, and adopt()/identify re-verify against the live
    -- task list before any relay).
    local listed_before = Permissions.snapshot_ids(ctx)
    local sess, oerr = SB.open_session(ctx, spec, kind, invocation, cwd, local_tools, call.bg_session)
    if not sess then
        State.active = math.max(0, State.active - 1)
        result._slot_held = nil
        result.status = "failed"
        result.error = "session open failed: " .. tostring(oerr)
        if result._claim_registered then
            drop_claim(result._claim_row)
        end
        return result
    end

    -- Attribute the live session so its permission prompts can be relayed to
    -- the user; untracked on every close path below.
    local session_key = Permissions.track_new(ctx, listed_before, spec.name, kind)
    -- The same attribution, ungated by permission_relay: the task id drives
    -- the `action = "message"` notify fallback and the requested compaction,
    -- both of which work with the relay off.
    local task_id = session_key or Permissions.task_id_for(ctx, listed_before, spec.name, kind)

    -- Publish the live session on the dispatch's registry row so a
    -- `delegate { action = "message" | "stop" }` call can reach it while
    -- `sess:prompt` below is blocked on it. Detached by running_mark on every
    -- terminal status.
    if target._dispatch then
        M.running_attach(target._dispatch.id, target._dispatch.idx, sess, task_id, kind)
    end

    -- brief: self-contained task + identity + (reviews) changed files + diff
    local brief = table.concat({
        string.format("Task from %s (%s dispatch):", invoker.name, kind),
        target.brief,
    }, "\n\n")
    if kind == "review" then
        local paths, more = Report.render_scope_files(result.scope_files)
        local lines = {}
        for _, p in ipairs(paths) do
            lines[#lines + 1] = "- " .. p
        end
        if more ~= "" then
            lines[#lines + 1] = more
        end
        brief = brief .. "\n\nFiles in review scope:\n" .. table.concat(lines, "\n")
        if snap.diff_text and #snap.diff_text > 0 then
            brief = brief .. "\n\nCurrent diff:\n" .. snap.diff_text
        end
    end

    -- prompt: close on every path; the slot is held for the session lifetime
    local res, prompt_err
    do
        local ok_run, r_or_err, e2 = pcall(function()
            return sess:prompt(brief)
        end)
        if not ok_run then
            prompt_err = tostring(r_or_err)
        else
            res, prompt_err = r_or_err, e2
        end
        pcall(function()
            sess:close()
        end)
        Permissions.untrack(session_key)
        State.active = math.max(0, State.active - 1)
        result._slot_held = nil
    end

    if result._claim_registered then
        drop_claim(result._claim_row)
        result._claim_row = nil
        result._claim_registered = nil
    end

    -- A cut-short prompt can return partial text AND an error (Esc / stop);
    -- abort rather than record the partial as a completed review.
    if not res or prompt_err then
        result.status = (prompt_err == "cancelled" or prompt_err == "stopped by user") and "cancelled" or "failed"
        result.error = "prompt failed: " .. tostring(prompt_err)
        return result
    end

    result.tokens = { input = res.input_tokens, output = res.output_tokens }
    result.duration_ms = res.duration_ms

    if kind == "review" then
        local parsed = Report.parse_review(res.text)
        result.status = "done"
        result.verdict = parsed.verdict
        result.findings = result.findings or {}
        for _, f in ipairs(parsed.findings) do
            result.findings[#result.findings + 1] = f
        end
        result.summary = parsed.summary
        result.raw = res.text
    elseif kind == "consult" then
        -- no snapshot, no iteration bump: the answer is the deliverable and
        -- comes back as the report
        result.status = "done"
        result.summary = res.text and res.text:sub(1, Config.consult_summary_cap) or nil
        result.raw = res.text
    else
        result.status = "done"
        result.summary = res.text and res.text:sub(1, 2000) or nil
        result.raw = res.text
    end

    if kind == "review" then
        local it_key = iteration_key(invoker.name, spec.name, target.scope.files)
        bump_iterations(State.iterations, it_key, now())
    end

    return result
end

-- Contain a pipeline raise: whatever bookkeeping the body registered before
-- dying (concurrency slot, claim row) is purged, so the claim row cannot
-- outlive the dispatch. The error then propagates to the fan-out's pcall,
-- which reports the target as a pipeline failure.
local function run_target(ctx, target, invoker, call)
    local result = {
        specialist = target.specialist,
        kind = target.kind,
        brief = target.brief,
        chain = invoker.chain,
        warnings = {},
        scope_files = {},
        claims = target.claims,
        status = "failed",
    }
    local ok, body_result = pcall(run_target_body, ctx, target, invoker, call, result)
    if not ok then
        if result._slot_held then
            result._slot_held = nil
            State.active = math.max(0, State.active - 1)
        end
        if result._claim_registered then
            drop_claim(result._claim_row)
            result._claim_registered = nil
        end
        error(body_result, 0)
    end
    return body_result or result
end

-- ---------------------------------------------------------------------------
-- Coverage audit (review-kind reports)
-- ---------------------------------------------------------------------------

-- Which changed paths have review coverage after a fan-out, and which
-- are UNCOVERED (with a suggested reviewer from the catalog's
-- review.files hints). Returns (coverage rows, uncovered rows).
local function coverage_audit(cwd, snap, results)
    -- One path can be covered by several specialists in a single fan-out;
    -- collect them per path instead of last-writer-wins. Iterating in reverse
    -- puts later-dispatched targets first.
    local covered = {}
    for i = #results, 1, -1 do
        local r = results[i]
        if r.kind == "review" and r.status == "done" then
            for _, p in ipairs(r.scope_files) do
                local list = covered[p]
                if not list then
                    list = {}
                    covered[p] = list
                end
                list[#list + 1] = { specialist = r.specialist, verdict = r.verdict }
            end
        end
    end
    local catalog = Registry.catalog(cwd)
    local rows, uncovered = {}, {}
    local seen = {}
    for _, f in ipairs(snap.files) do
        if not seen[f.path] then
            seen[f.path] = true
            local c = covered[f.path]
            rows[#rows + 1] = {
                path = f.path,
                reviewers = c, -- nil when uncovered: a path is uncovered only when no specialist covered it
            }
            if not c then
                uncovered[#uncovered + 1] = {
                    path = f.path,
                    suggestion = Git.suggest_for_path(catalog, f.path),
                }
            end
        end
    end
    return rows, uncovered
end

-- ---------------------------------------------------------------------------
-- Entry point
-- ---------------------------------------------------------------------------

-- Shared post-gather tail: compact per-target results into input order,
-- format the aggregate, and run the review coverage audit. The synchronous
-- and background completion paths both call this so they cannot drift.
-- Returns (text, ordered).
local function aggregate_text(cwd, targets, results)
    -- compact results into input order
    local ordered = {}
    for i in ipairs(targets) do
        ordered[i] = results[i]
            or {
                specialist = targets[i].specialist,
                kind = targets[i].kind,
                status = "failed",
                error = "target produced no result",
                warnings = {},
            }
    end

    local text = Report.format_aggregate(ordered)

    -- review coverage audit on any fan-out containing review targets
    local has_review = false
    for _, r in ipairs(ordered) do
        if r.kind == "review" then
            has_review = true
        end
    end
    if has_review then
        local plan_scope, files_scope = nil, nil
        for _, t in ipairs(targets) do
            if t.scope.basis == "plan" then
                plan_scope = t.scope
            elseif t.scope.basis == "files" then
                files_scope = t.scope
            end
        end
        local snap, snap_err
        if plan_scope then
            snap, snap_err = plan_snapshot(cwd)
        elseif files_scope then
            snap, snap_err = files_snapshot(cwd, files_scope)
        else
            snap = changed_snapshot(cwd, { files = {}, basis = "changed" })
        end
        if not snap then
            -- Surface the snapshot failure reason instead of silently skipping
            -- the coverage audit.
            text = text .. "\n\nerror: " .. tostring(snap_err)
        else
            local rows, uncovered = coverage_audit(cwd, snap, ordered)
            local cov = Report.format_coverage(rows, uncovered)
            if cov and #cov > 0 then
                text = text .. "\n\n" .. cov
            end
        end
    end

    return text, ordered
end

-- ---------------------------------------------------------------------------
-- Host helpers for live specialist sessions (all pcall-guarded, best effort:
-- a hostile or pre-0.7.3 host that lacks the API degrades to "delivered
-- nothing", never to an error escaping the tool handler)
-- ---------------------------------------------------------------------------

-- Is this task id a live task entry of OURS, i.e. a sub session this plugin
-- opened under the expected "<specialist>:<kind>" name? Liveness alone is
-- not enough: the documented same-name attribution race (two identically
-- named specialists opening between snapshots) can put a wrong-but-live id
-- on a registry row, and the fallback must not deliver into another
-- session. Mirrors the permission relay's ownership re-verification
-- (Permissions.ours_entry).
function M.owned_task(task_id, specialist, kind)
    if
        type(task_id) ~= "string"
        or type(specialist) ~= "string"
        or type(kind) ~= "string"
        or type(maki) ~= "table"
        or type(maki.task) ~= "table"
    then
        return false
    end
    local ok, tasks = pcall(function()
        return maki.task.list()
    end)
    if not ok or type(tasks) ~= "table" then
        return false
    end
    local want = specialist .. ":" .. kind
    for _, t in ipairs(tasks) do
        if type(t) == "table" and t.id == task_id then
            return t.name == want and Permissions.ours_entry(t)
        end
    end
    return false
end

-- Deliver text to one live specialist subagent via maki.session.notify's
-- `task` option (wake = true, so the specialist's next run reads it).
-- input.text has already been validated by action_error; the parent session
-- id scopes the task lookup to this chat's subagents. notify reports
-- failure by return value (nil, err), not by raising, so both are checked.
function M.message_task(parent_session, task_id, text)
    if
        type(parent_session) ~= "string"
        or type(task_id) ~= "string"
        or type(text) ~= "string"
        or text == ""
        or type(maki) ~= "table"
        or type(maki.session) ~= "table"
        or type(maki.session.notify) ~= "function"
    then
        return false
    end
    local ok, sent = pcall(maki.session.notify, text, {
        session = parent_session,
        task = task_id,
        wake = true,
    })
    return ok and sent == true
end

-- Queue a compaction (reason "requested") on one live specialist subagent,
-- so its continued run has context room. Specialist sessions only: the
-- parent chat session is never a target here — compacting it is the user's
-- business (maki grants at most one requested compaction at a time; a
-- second call fails until the first is taken, which pcall absorbs).
--
-- This is the only request point: specialist sessions are one-shot here
-- (run_target prompts once and closes), so the fan-out has no internal step
-- boundary a compaction could be queued at — the session's continued run
-- after `action = "message"` is the one place it outlives a single prompt.
function M.request_compact(parent_session, task_id)
    if not Config.compact_specialists then
        return false
    end
    if
        type(parent_session) ~= "string"
        or type(task_id) ~= "string"
        or type(maki) ~= "table"
        or type(maki.session) ~= "table"
        or type(maki.session.request_compact) ~= "function"
    then
        return false
    end
    local ok, queued = pcall(maki.session.request_compact, {
        session = parent_session,
        task = task_id,
    })
    return ok and queued == true
end

-- The action = "status" | "message" | "stop" handler: query or reach the
-- specialists of in-flight dispatches opened by the caller's session
-- (message/stop are main-only, enforced by action_error). Returns
-- (text, is_error).
function M.handle_action(ctx, input, invoker)
    local aerr = M.action_error(input, invoker)
    if aerr then
        return "error: " .. aerr, true
    end
    local parent_session = session_id_of(ctx)
    local entries = M.match_dispatches(parent_session, input.dispatch)
    if #entries == 0 then
        local which = type(input.dispatch) == "string" and input.dispatch or "from this session"
        return "No running specialist dispatches " .. which .. ".", false
    end
    local action = input.action
    if action == "status" then
        return Report.format_status(entries, now()), false
    end

    local rows = {}
    for _, e in ipairs(entries) do
        for idx, tgt in ipairs(e.targets) do
            local row = { dispatch = e.id, specialist = tgt.specialist, kind = tgt.kind }
            if not tgt.sess then
                row.ok = false
                row.detail = "no live session (not started yet, or already finished)"
            elseif action == "message" then
                local ok_call, sent, serr = pcall(tgt.sess.send, tgt.sess, input.text)
                row.ok = ok_call and sent == true
                if row.ok then
                    row.detail = "queued"
                elseif
                    tgt.task_id
                    and M.owned_task(tgt.task_id, tgt.specialist, tgt.kind)
                    and M.message_task(parent_session, tgt.task_id, input.text)
                then
                    -- sess:send failed but the specialist's task is still live and
                    -- verifiably ours: deliver through maki.session.notify's task
                    -- path instead, so the text is not silently dropped.
                    -- input.text is already validated by action_error; ownership is
                    -- re-verified against the live task list, so the documented
                    -- same-name attribution race cannot deliver into another session.
                    row.ok = true
                    row.detail = "send failed; queued via task notify"
                else
                    row.detail = tostring(serr or "send failed")
                end
                if row.ok and tgt.task_id then
                    -- the specialist's continued run has more to read: give it
                    -- context room (best effort; a second queued request is absorbed)
                    M.request_compact(parent_session, tgt.task_id)
                end
            else -- stop
                local ok_call = pcall(tgt.sess.close, tgt.sess)
                row.ok = ok_call
                row.detail = ok_call and "closing (its prompt returns as cancelled)" or "close failed"
                if ok_call then
                    tgt.status = "stopping"
                end
            end
            rows[#rows + 1] = row
        end
    end
    return Report.format_action_result(action, rows), false
end

-- The per-run `call` table for a background fan-out. Pure. The background
-- run starts its budget count from the number of targets the validation pass
-- refused (so a target is never counted twice), and carries the chat session
-- id captured before spawning: presence of `bg_session` switches open_session
-- to the ctx-less form, since the tool call's cancel token is dead by the
-- time the spawned task runs.
function M.background_call(cwd, used, bg_session)
    return { cwd = cwd, used = used, bg_session = bg_session }
end

-- One fan-out worker: bounded by the shared semaphore, runs one target, and
-- records the outcome in `results[idx]`. A target whose worker raises is
-- recorded as a failed result (the fan-out must not abort the siblings).
-- Shared by the background and synchronous dispatch paths so a fix to the
-- worker's failure handling cannot drift between the two.
local function fan_out_worker(sem, ctx, invoker, call, disp_id, idx, target, results)
    local permit = sem:acquire()
    local ok, res = pcall(run_target, ctx, target, invoker, call)
    permit:release()
    if not ok then
        res = {
            specialist = tostring(target.specialist),
            kind = target.kind,
            status = "failed",
            error = "pipeline error: " .. tostring(res),
            warnings = {},
        }
        warn_log("pipeline error for " .. tostring(target.specialist) .. ": " .. tostring(res.error))
    end
    M.running_mark(disp_id, idx, res and res.status or "failed")
    results[idx] = res
end

-- `background = true`: validate synchronously (violations come back as
-- immediate tool errors), then move the fan-out plus the aggregation into a
-- single maki.async.spawn and return a receipt. The spawned task delivers
-- the aggregate report via maki.session.notify (wake = true).
function M.handle_background(ctx, targets, invoker, cwd)
    local parent_session = session_id_of(ctx)
    -- Headless: no session id to wake with the results (e.g. under `maki -p`),
    -- or no task UI at all. Checked here, not just via maki.task.list, so an
    -- empty task list can never route results into a notify that cannot land.
    local headless = parent_session == nil
    if not headless and type(maki) == "table" and type(maki.task) == "table" then
        local ok, tasks = pcall(function()
            return maki.task.list()
        end)
        headless = not (ok and type(tasks) == "table")
    end
    local berr = M.background_error(invoker, Config.allow_background, headless)
    if berr then
        return "error: " .. berr, true
    end

    -- synchronous validation pass; refusals never reach the spawned run
    local peek = { used = 0 }
    local pending = {}
    local refused = {}
    for _, target in ipairs(targets) do
        local verr = M.validate_background_target(cwd, target, invoker, peek)
        if verr then
            refused[#refused + 1] = {
                specialist = target.specialist,
                kind = target.kind,
                status = "refused",
                error = verr,
                warnings = {},
            }
        else
            pending[#pending + 1] = target
        end
    end
    if #pending == 0 then
        local text = Report.format_aggregate(refused)
        return "error: no dispatchable targets in the background request\n" .. text, true
    end

    local disp_id = next_dispatch_id(true)
    -- Only dispatchable targets get registry rows: a validation-refused
    -- target never opens a session, and a stuck "running" row would misstate
    -- both `action = "status"` and the completion count.
    M.running_register(disp_id, parent_session, true, pending)
    for idx, target in ipairs(pending) do
        target._dispatch = { id = disp_id, idx = idx }
    end

    -- The spawned run starts its real budget count from the number of targets
    -- the validation pass refused, so every target counts exactly once across
    -- both passes (validate_background_target documents the deal).
    local run_call = M.background_call(cwd, #refused, parent_session)
    local spawned_ok = pcall(function()
        maki.async.spawn(function()
            -- Cancellation (plugin unload, stopped task) must not leave the
            -- registry entry behind: the aggregate would never be delivered, and
            -- `action = "status"` would list this dispatch forever.
            pcall(function()
                maki.async.on_cancel(function()
                    M.running_pop(disp_id)
                    warn_log("background dispatch " .. disp_id .. " cancelled; its results were lost")
                end)
            end)
            local ok, task_err = pcall(function()
                local sem = maki.async.semaphore(Config.max_active)
                local results = {}
                local fns = {}
                for idx, target in ipairs(pending) do
                    fns[#fns + 1] = function()
                        fan_out_worker(sem, ctx, invoker, run_call, disp_id, idx, target, results)
                    end
                end
                maki.async.gather(fns)

                -- Aggregate over the dispatchable targets only; synchronous
                -- refusals are appended below, they never ran a session.
                local text = aggregate_text(cwd, pending, results)
                if #refused > 0 then
                    local ref = Report.format_aggregate(refused)
                    text = text .. "\n\nRefused at validation (no session opened):\n" .. ref
                end

                local done = 0
                for _, r in ipairs(results) do
                    if r and r.status == "done" then
                        done = done + 1
                    end
                end
                local _, nerr = maki.session.notify(text, {
                    session = parent_session,
                    wake = true,
                    display = "specialist-subagents: "
                        .. disp_id
                        .. " finished ("
                        .. done
                        .. "/"
                        .. #pending
                        .. " completed)",
                })
                if nerr then
                    -- the session may have closed mid-run: one retry, then the report
                    -- is lost (warn at error level so it is findable in the log)
                    maki.async.sleep(1000)
                    local _, nerr2 = maki.session.notify(text, {
                        session = parent_session,
                        wake = true,
                        display = "specialist-subagents: " .. disp_id .. " finished",
                    })
                    if nerr2 then
                        pcall(function()
                            maki.log.error(
                                "specialist-subagents: background dispatch "
                                    .. disp_id
                                    .. " completed but its aggregate report could not be delivered ("
                                    .. tostring(nerr2)
                                    .. ")"
                            )
                        end)
                    end
                end
            end)
            M.running_pop(disp_id)
            if not ok then
                warn_log("background dispatch " .. disp_id .. " failed: " .. tostring(task_err))
            end
        end)
    end)
    if not spawned_ok then
        M.running_pop(disp_id)
        return "error: could not start the background dispatch task; dispatch synchronously", true
    end

    return Report.format_receipt(disp_id, targets, refused), false
end

-- The per-run `call` table for a nested (inherited) dispatch. Pure. Only
-- `bg_session` propagates from the parent call: the nested budget restarts
-- at 0, keeping a nested fan-out's full per-turn budget.
function M.inherited_call(cwd, inherited_call)
    return {
        cwd = cwd,
        used = 0,
        bg_session = inherited_call and inherited_call.bg_session or nil,
    }
end

-- Shared pipeline for the registered tool and nested local tools.
-- Returns (llm_output_string, is_error).
function M.handle(ctx, input, invoker, inherited_call)
    invoker = invoker or { name = "main", chain = {} }
    if type(input) == "table" and input.action ~= nil then
        return M.handle_action(ctx, input, invoker)
    end

    local targets, err = M.normalize_input(input)
    if not targets then
        return "error: " .. err, true
    end

    local ok_cwd, cwd = pcall(maki.uv.cwd)
    if not ok_cwd or type(cwd) ~= "string" then
        return "error: cannot determine the project directory: " .. tostring(cwd), true
    end
    -- Unreachable while the load-time check runs first; defense in depth
    -- against any future rescan path.
    local _, _, discovery_errors = Registry.catalog(cwd)
    if #discovery_errors > 0 then
        pcall(function()
            maki.log.error(
                "specialist-subagents: broken specialist definitions:\n  - " .. table.concat(discovery_errors, "\n  - ")
            )
        end)
        return "error: broken specialist definitions:\n  - " .. table.concat(discovery_errors, "\n  - "), true
    end

    if input.background == true then
        return M.handle_background(ctx, targets, invoker, cwd)
    end

    local call = M.inherited_call(cwd, inherited_call)
    local results = {}

    -- the dispatch is addressable by `action` calls while it runs
    local disp_id = next_dispatch_id(false)
    M.running_register(disp_id, session_id_of(ctx), false, targets)
    for i, target in ipairs(targets) do
        target._dispatch = { id = disp_id, idx = i }
    end
    pcall(function()
        maki.async.on_cancel(function()
            M.running_pop(disp_id)
        end)
    end)

    -- fan-out across targets, bounded by max_active.
    --
    -- NOT maki.async.join: join runs every worker through maki.async.run,
    -- whose tasks are stopped after 60 seconds. Each specialist killed there
    -- never fires join's completion callback, so the dispatch hangs forever —
    -- every review longer than a minute died mid-stream and wedged the tool
    -- call (observed live: async.run: task failed x3 at +59.9s). gather runs
    -- the fns as children of this call (cancelled with it, no time cap); the
    -- semaphore keeps the concurrency bound.
    local ok_sem, sem_or_err = pcall(maki.async.semaphore, Config.max_active)
    if not ok_sem then
        M.running_pop(disp_id)
        return "error: cannot start the dispatch fan-out: " .. tostring(sem_or_err), true
    end
    local sem = sem_or_err
    local fns = {}
    for i, target in ipairs(targets) do
        fns[#fns + 1] = function()
            fan_out_worker(sem, ctx, invoker, call, disp_id, i, target, results)
        end
    end
    local ok_gather, gather_err = pcall(maki.async.gather, fns)
    if not ok_gather then
        -- the fan-out machinery itself failed; each worker's pcall already
        -- contained its target's bookkeeping. Drop the registry entry so
        -- action = "status" does not list a dead dispatch.
        M.running_pop(disp_id)
        return "error: dispatch fan-out failed: " .. tostring(gather_err), true
    end

    local ok_agg, text_or_err = pcall(aggregate_text, cwd, targets, results)
    M.running_pop(disp_id)
    if not ok_agg then
        return "error: " .. tostring(text_or_err), true
    end
    local text = text_or_err

    local any_done = false
    for i in ipairs(targets) do
        local r = results[i]
        if r and r.status == "done" then
            any_done = true
        end
    end
    return text, not any_done and #targets > 0 and true or false
end

M._state = State -- exposed for /specialists and tests
M._files_snapshot = files_snapshot -- exposed for tests (scope resolution cap)
M._coverage_audit = coverage_audit -- exposed for tests (multi-specialist coverage)
M._register_claims = register_claim -- exposed for tests (identity-scoped claims)
M._drop_claims = drop_claim -- exposed for tests (identity-scoped claims)

return M
