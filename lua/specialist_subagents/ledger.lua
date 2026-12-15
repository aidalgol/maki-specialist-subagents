-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Review ledger: in-flight registry, persisted review cache keyed by file
-- content AND review-time scope context, join keys, and fix<->re-review
-- iteration bookkeeping.
--
-- The pure core (everything above the maki-backed plumbing banner) is
-- unit-tested without the host. Persistence goes through one choke point
-- that validates the target subtree
-- (`state_dir()/specialists/<hash(project cwd)>/`) and writes with
-- maki.fs.atomic_write.

local M = {}

-- Tolerant require: dotted name first; the file-relative sibling covers
-- loaders that refuse dotted names (Luau-style require-by-string, maki's
-- per-config-dir sandbox).
local ok_compat, Compat = pcall(require, "specialist_subagents.compat")
if not ok_compat or type(Compat) ~= "table" then
    Compat = require("./compat")
end

local Git = Compat.require("specialist_subagents.git", "./git")
local fnv1a = Git.fnv1a

-- ---------------------------------------------------------------------------
-- Pure core
-- ---------------------------------------------------------------------------

-- Classify a host error text as "plain missing file" versus a real
-- failure. The host renders ENOENT as "No such file or directory"
-- (capitalised), so match case-insensitively; anything else is a real error
-- and must not be mistaken for a missing file. Shared by the persisted
-- ledger's read path (a missing ledger is the quiet first-run case) and by
-- the registry scan-failure branch (its missing-dir check); the two modules
-- are versioned together.
function M.read_error_is_missing(msg)
    local lowered = tostring(msg):lower()
    return lowered:find("not found", 1, true) ~= nil or lowered:find("no such", 1, true) ~= nil
end

-- Canonical scope identity: the scope's file paths sorted and joined with
-- NUL separators, so any order of the same set yields the same key.
function M.scope_key(files)
    local sorted = {}
    for _, f in ipairs(files or {}) do
        sorted[#sorted + 1] = f
    end
    table.sort(sorted, function(a, b)
        return a < b
    end)
    return table.concat(sorted, "\0")
end

-- Review report-contract version folded into every context key. Bump it when
-- the parsed verdict or finding shape changes so entries cached under the old
-- contract are stale and re-reviewed. Old rows stay readable under their old
-- context key, new rows are recorded under the new key, and old rows remain
-- until LRU eviction.
local REPORT_CONTRACT_VERSION = "ranked-findings-v1"

-- Context key for a review: a verdict is changeset-level (the reviewer sees
-- the whole diff), so it is only valid against the exact combination of file
-- contents the reviewer saw and the report contract it was parsed under.
-- Hash over the report-contract version and the sorted (path \0 fingerprint)
-- pairs of the full scope. A lookup hits only when the file's fingerprint
-- AND this context match, so a sibling change invalidates sibling verdicts.
function M.context_key(files)
    local parts = { "report-contract:" .. REPORT_CONTRACT_VERSION }
    for _, f in ipairs(files or {}) do
        parts[#parts + 1] = tostring(f.path or "") .. "\0" .. tostring(f.fingerprint or "")
    end
    table.sort(parts)
    return fnv1a(table.concat(parts, "\0"))
end

-- Join key for an in-flight review: (specialist, file-set, fingerprint).
function M.join_key(specialist, files, fingerprint)
    return table.concat({ specialist, M.scope_key(files), fingerprint or "" }, "\0")
end

-- Entry key: (specialist, path, fingerprint, context). The context component
-- (M.context_key over the reviewed scope) lets two review contexts coexist
-- per (specialist, path). Legacy entries without a context key under "" and
-- can therefore never hit a context-bearing lookup.
function M.entry_key(specialist, path, fingerprint, context)
    return table.concat({ specialist, path, fingerprint, context or "" }, "\0")
end

-- Fresh ledger state: empty in-flight registry, entry table, LRU order,
-- and the default entry cap (overridable per load/record call).
function M.new_state()
    return {
        in_flight = {}, -- join_key -> { specialist, files, fingerprint, result }
        entries = {}, -- entry_key -> ledger entry
        order = {}, -- LRU order of entry keys
        cap = 500,
    }
end

-- The in-flight record under a join key, or nil when nothing is running.
function M.in_flight_get(state, key)
    return state.in_flight[key]
end

-- Store an in-flight record under a join key (dispatch builds the record).
function M.in_flight_put(state, key, rec)
    state.in_flight[key] = rec
end

-- Remove and return the in-flight record under a join key (on completion
-- or purge).
function M.in_flight_pop(state, key)
    local rec = state.in_flight[key]
    state.in_flight[key] = nil
    return rec
end

-- Look up a fresh cache entry for one file. A hit requires the file's own
-- fingerprint AND the exact review context the verdict was rendered under.
-- Entries without a context (legacy persisted rows) never hit, cold-starting
-- the cache once across the schema change: context == nil is refused outright,
-- and "" is refused because entry_key coerces a missing context to "" for the
-- legacy key, so a ""-context lookup must not collide with legacy rows.
-- (context_key never returns "".) Bumps LRU on hit.
function M.lookup(state, specialist, path, fingerprint, context)
    if context == nil or context == "" then
        return nil
    end
    local key = M.entry_key(specialist, path, fingerprint, context)
    local entry = state.entries[key]
    if not entry then
        return nil
    end
    for i, k in ipairs(state.order) do
        if k == key then
            table.remove(state.order, i)
            break
        end
    end
    state.order[#state.order + 1] = key
    return entry
end

-- Record a review outcome for one file. entry.context is the scope context
-- (M.context_key) the verdict was rendered under; nil stores a legacy row
-- that satisfies nothing. Only parsed, known verdicts are gate-satisfying;
-- unparsable reviews are stored verbatim with verdict=nil.
function M.record(state, entry, cap)
    local key = M.entry_key(entry.specialist, entry.path, entry.fingerprint, entry.context)
    if state.entries[key] == nil then
        state.order[#state.order + 1] = key
    end
    state.entries[key] = entry
    local limit = cap or state.cap
    while #state.order > limit do
        local oldest = table.remove(state.order, 1)
        state.entries[oldest] = nil
    end
    return key
end

-- Per-(implementer, reviewer, scope) iteration bookkeeping, shared across
-- turns for the plugin's lifetime with TTL expiry: this is what blocks an
-- infinite fix<->re-review ping-pong even though each round changes the
-- fingerprint.
function M.iteration_key(implementer, reviewer, scope)
    return table.concat({ implementer or "main", reviewer, M.scope_key(scope) }, "\0")
end

-- The recorded round count for an iteration key: 0 when absent, and 0
-- with the entry dropped once `now - rec.at` exceeds `ttl` (the cap
-- resets after the TTL).
function M.count_iterations(it, key, now, ttl)
    local rec = it[key]
    if not rec then
        return 0
    end
    if ttl and now and now - rec.at > ttl then
        it[key] = nil
        return 0
    end
    return rec.count
end

-- Increment (creating on first use) the round count for an iteration key
-- and stamp it with `now`. Returns the new count.
function M.bump_iterations(it, key, now)
    local rec = it[key]
    if not rec then
        rec = { count = 0, at = now or 0 }
        it[key] = rec
    end
    rec.count = rec.count + 1
    rec.at = now or 0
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
function M.claims_overlap(a, b)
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
function M.find_claim_conflicts(active, claims, skip)
    local conflicts = {}
    for _, sibling in ipairs(active or {}) do
        if not (skip and skip(sibling)) then
            for _, mine in ipairs(claims or {}) do
                for _, theirs in ipairs(sibling.claims or {}) do
                    if M.claims_overlap(mine, theirs) then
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

-- ---------------------------------------------------------------------------
-- maki-backed plumbing
-- ---------------------------------------------------------------------------

-- The ledger's subtree under the host state dir:
-- state_dir()/specialists/<hash(project cwd)>/. pcall'd: the host env and
-- path helpers are fallible, and both callers (read and write) turn a
-- failure into (nil, error) instead of a raise.
local function state_root(project_cwd)
    local ok, dir, err = pcall(function()
        local base = maki.env.state_dir()
        if not base then
            return nil, "state_dir unavailable"
        end
        return maki.fs.joinpath(base, "specialists", fnv1a(project_cwd or "")), nil
    end)
    if not ok then
        return nil, tostring(dir)
    end
    if not dir then
        return nil, err
    end
    return dir, nil
end

-- Read the persisted ledger. Returns (data, nil) when a readable ledger
-- exists, (nil, nil) when none is persisted yet (the normal first-run
-- case: no file, or an empty one), and (nil, error) when the ledger
-- exists but cannot be read or decoded -- the caller records that instead
-- of silently resetting the cache.
local function load_persisted(project_cwd)
    local dir, err = state_root(project_cwd)
    if not dir then
        return nil, err
    end
    local ok_read, text, rerr = pcall(function()
        return maki.fs.read(maki.fs.joinpath(dir, "ledger.json"))
    end)
    if not ok_read then
        -- the read raised: a plain missing file is the first-run case,
        -- anything else is a real error
        if M.read_error_is_missing(text) then
            return nil, nil
        end
        return nil, tostring(text)
    end
    if not text or text == "" then
        -- maki.fs.read reports a missing (or empty) file as (nil, err):
        -- not-found is the first run, anything else is a real error
        if rerr and not M.read_error_is_missing(rerr) then
            return nil, tostring(rerr)
        end
        return nil, nil
    end
    local ok_decode, data, derr = pcall(maki.json.decode, text, { luanil = { object = true, array = true } })
    if not ok_decode then
        return nil, "corrupt ledger: " .. tostring(data)
    end
    if not data then
        return nil, "corrupt ledger: " .. tostring(derr)
    end
    if type(data) ~= "table" or type(data.entries) ~= "table" then
        return nil, "corrupt ledger: unexpected shape"
    end
    return data, nil
end

-- fs_write choke point: every write goes through here and is confined to
-- state_dir()/specialists/<hash(project cwd)>/ledger.json; the subtree is
-- validated and the write is atomic.
local function persist(state, project_cwd)
    local dir, err = state_root(project_cwd)
    if not dir then
        return nil, err
    end
    local ok_norm, base_norm = pcall(function()
        return maki.fs.normalize(maki.env.state_dir())
    end)
    if not ok_norm or type(base_norm) ~= "string" or not dir:find(base_norm, 1, true) then
        return nil, "refusing to write outside the state dir"
    end
    -- The mkdir return is captured, so both the documented failure
    -- (nil, err) and the raise path (ok == false, the error text as the
    -- second return) are logged. Either way, the write is still attempted:
    -- the atomic write is the authoritative gate.
    local ok_mkdir, mk_result, mk_err = pcall(function()
        return maki.fs.mkdir(dir, { parents = true })
    end)
    if not ok_mkdir or mk_result == nil then
        local err_text = mk_err or mk_result
        pcall(function()
            maki.log.debug("specialist-subagents: mkdir ignored: " .. tostring(err_text))
        end)
    end
    local entries = {}
    for _, key in ipairs(state.order) do
        local e = state.entries[key]
        if e then
            entries[#entries + 1] = {
                specialist = e.specialist,
                path = e.path,
                fingerprint = e.fingerprint,
                context = e.context,
                verdict = e.verdict,
                findings = e.findings,
                summary = e.summary,
                raw = e.raw,
                ts = e.ts,
            }
        end
    end
    local encoded, enc_err = maki.json.encode({ version = 1, entries = entries })
    if not encoded then
        return nil, enc_err
    end
    local _, werr = maki.fs.atomic_write(maki.fs.joinpath(dir, "ledger.json"), encoded)
    if werr then
        return nil, werr
    end
    return true
end

-- Build the runtime state for one project: fresh tables plus whatever the
-- persisted ledger holds. A real load error (unreadable or corrupt
-- ledger) is recorded with a warning and the state starts empty -- never
-- a silent reset, and never a raise (the ledger is a cache; reviews fail
-- closed on discovery instead). Called lazily by dispatch.
function M.load_state(project_cwd, cap)
    local state = M.new_state()
    state.cap = cap or state.cap
    local data, err = load_persisted(project_cwd)
    if not data and err then
        pcall(function()
            maki.log.warn(
                "specialist-subagents: persisted ledger discarded for "
                    .. tostring(project_cwd)
                    .. " (starting empty): "
                    .. tostring(err)
            )
        end)
    end
    if data then
        for _, e in ipairs(data.entries or {}) do
            if type(e) == "table" and type(e.path) == "string" then
                M.record(state, e, cap)
            end
        end
    end
    return state
end

M.persist = persist

return M
