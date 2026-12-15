-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Ledger pure core: cache, LRU, join keys, iteration bookkeeping, claim overlap,
-- plus persistence (load_state / persist). Persistence runs here against a
-- documented maki stub with an in-memory state dir: its error contract (a
-- missing ledger is the quiet first run; an unreadable or corrupt one is
-- surfaced, never silently reset) is unit-tested.

local lu = require("luaunit")

local TestLedger = {}
local Ledger = require("specialist_subagents.ledger")
local Git = require("specialist_subagents.git")
local FakeFs = require("fake_fs")
local normalize, joinpath = FakeFs.normalize, FakeFs.joinpath

-- Fake host layout for the persistence choke point. The state root is
-- state_dir()/specialists/<fnv1a(project cwd)> (the pure Git hash), and the
-- ledger file sits under it.
local STATE_DIR = "/home/tester/.local/state/maki"
local CWD = "/work/proj"
local STATE_ROOT = STATE_DIR .. "/specialists/" .. Git.fnv1a(CWD)
local LEDGER_PATH = STATE_ROOT .. "/ledger.json"

-- A minimal JSON codec for the stub: encode a Lua table, decode it back.
-- Only what the ledger writes is needed, so the array/object split is the
-- obvious one: integer-keyed 1..n tables are arrays, everything else is an
-- object. The helpers raise on internal failure; the wrappers at the stub's
-- boundary return (nil, err) instead, matching the documented contract.
local function is_array(value)
    local count, max = 0, 0
    for key in pairs(value) do
        if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
            return false
        end
        count = count + 1
        if key > max then
            max = key
        end
    end
    return count > 0 and count == max
end

local function json_escape(text)
    return '"'
        .. text:gsub('[%c\\"]', function(c)
            if c == '"' then
                return '\\"'
            elseif c == "\\" then
                return "\\\\"
            elseif c == "\n" then
                return "\\n"
            elseif c == "\r" then
                return "\\r"
            elseif c == "\t" then
                return "\\t"
            end
            return string.format("\\u%04x", c:byte())
        end)
        .. '"'
end

local function json_encode(value)
    local kind = type(value)
    if kind == "nil" then
        return "null"
    elseif kind == "boolean" then
        return value and "true" or "false"
    elseif kind == "number" then
        return tostring(value)
    elseif kind == "string" then
        return json_escape(value)
    elseif kind == "table" then
        if is_array(value) then
            local parts = {}
            for i = 1, #value do
                parts[i] = json_encode(value[i])
            end
            return "[" .. table.concat(parts, ",") .. "]"
        end
        local keys = {}
        for key in pairs(value) do
            keys[#keys + 1] = key
        end
        table.sort(keys)
        local parts = {}
        for _, key in ipairs(keys) do
            parts[#parts + 1] = json_escape(tostring(key)) .. ":" .. json_encode(value[key])
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    error("cannot encode a " .. kind .. " as JSON")
end

local function json_decode(text)
    if type(text) ~= "string" then
        error("expected a JSON string")
    end
    local pos = 1
    local function skip()
        while true do
            local c = text:sub(pos, pos)
            if c == " " or c == "\t" or c == "\r" or c == "\n" then
                pos = pos + 1
            else
                return
            end
        end
    end
    local parse_value
    local function parse_string()
        pos = pos + 1 -- opening quote
        local out = {}
        while true do
            local c = text:sub(pos, pos)
            if c == "" then
                error("unterminated JSON string")
            elseif c == '"' then
                pos = pos + 1
                break
            elseif c == "\\" then
                local esc = text:sub(pos + 1, pos + 1)
                if esc == '"' then
                    out[#out + 1] = '"'
                elseif esc == "\\" then
                    out[#out + 1] = "\\"
                elseif esc == "/" then
                    out[#out + 1] = "/"
                elseif esc == "n" then
                    out[#out + 1] = "\n"
                elseif esc == "r" then
                    out[#out + 1] = "\r"
                elseif esc == "t" then
                    out[#out + 1] = "\t"
                elseif esc == "b" then
                    out[#out + 1] = "\b"
                elseif esc == "f" then
                    out[#out + 1] = "\f"
                elseif esc == "u" then
                    local hex = text:sub(pos + 2, pos + 5)
                    out[#out + 1] = string.char(tonumber(hex, 16) % 256)
                    pos = pos + 4
                else
                    error("bad JSON escape")
                end
                pos = pos + 2
            else
                out[#out + 1] = c
                pos = pos + 1
            end
        end
        return table.concat(out)
    end
    parse_value = function()
        skip()
        local c = text:sub(pos, pos)
        if c == '"' then
            return parse_string()
        elseif c == "{" then
            pos = pos + 1
            local obj = {}
            skip()
            if text:sub(pos, pos) == "}" then
                pos = pos + 1
                return obj
            end
            while true do
                skip()
                if text:sub(pos, pos) ~= '"' then
                    error("expected a JSON object key")
                end
                local key = parse_string()
                skip()
                if text:sub(pos, pos) ~= ":" then
                    error("expected ':' after a JSON key")
                end
                pos = pos + 1
                obj[key] = parse_value()
                skip()
                local sep = text:sub(pos, pos)
                if sep == "," then
                    pos = pos + 1
                elseif sep == "}" then
                    pos = pos + 1
                    break
                else
                    error("expected ',' or '}' in a JSON object")
                end
            end
            return obj
        elseif c == "[" then
            pos = pos + 1
            local arr = {}
            skip()
            if text:sub(pos, pos) == "]" then
                pos = pos + 1
                return arr
            end
            while true do
                arr[#arr + 1] = parse_value()
                skip()
                local sep = text:sub(pos, pos)
                if sep == "," then
                    pos = pos + 1
                elseif sep == "]" then
                    pos = pos + 1
                    break
                else
                    error("expected ',' or ']' in a JSON array")
                end
            end
            return arr
        elseif text:sub(pos, pos + 3) == "true" then
            pos = pos + 4
            return true
        elseif text:sub(pos, pos + 4) == "false" then
            pos = pos + 5
            return false
        elseif text:sub(pos, pos + 3) == "null" then
            pos = pos + 4
            return nil
        end
        local rest = text:sub(pos)
        local num = rest:match("^-?%d+%.?%d*[eE]?[-+]?%d*")
        if not num then
            error("invalid JSON at byte " .. pos)
        end
        pos = pos + #num
        return tonumber(num)
    end
    local value = parse_value()
    skip()
    if pos <= #text then
        error("trailing data after JSON value")
    end
    return value
end

-- Documented contract: encode/decode return (value, err) pairs and never
-- raise, so the raising helpers above are wrapped at the stub's boundary.
local function encode(env, value)
    local ok, out = pcall(json_encode, value)
    if not ok then
        return nil, tostring(out)
    end
    if env.encode_error then
        return nil, env.encode_error
    end
    return out, nil
end

local function decode(text)
    if type(text) ~= "string" then
        return nil, "expected a JSON string"
    end
    local ok, value = pcall(json_decode, text)
    if not ok then
        return nil, tostring(value)
    end
    return value, nil
end

-- One test's in-memory state dir. `files` maps absolute path -> text;
-- `writes` records successful atomic writes, `mkdirs` records successful
-- mkdirs, `warnings` and `debug_logs` record the log lines, and `write_error`
-- turns the write into a documented (nil, err) failure. `read_error` makes
-- maki.fs.read return (nil, err) for a non-missing read failure. `mkdir_error`
-- and `encode_error` fail the same way; `state_dir_unavailable` returns nil
-- from maki.env.state_dir (the load_state/persist "state_dir unavailable"
-- branch).
local function new_env(files)
    return {
        files = files or {},
        writes = {},
        mkdirs = {},
        warnings = {},
        debug_logs = {},
        read_error = nil,
        write_error = nil,
        encode_error = nil,
        mkdir_error = nil,
        state_dir_unavailable = false,
    }
end

local function install_maki(env)
    return {
        env = {
            state_dir = function()
                if env.state_dir_unavailable then
                    return nil
                end
                return STATE_DIR
            end,
        },
        fs = {
            joinpath = joinpath,
            normalize = normalize,
            read = function(path)
                if env.read_error then
                    return nil, env.read_error
                end
                local text = env.files[path]
                if text ~= nil then
                    return text, nil
                end
                return nil, "No such file or directory (os error 2)"
            end,
            atomic_write = function(path, content)
                if env.write_error then
                    return nil, env.write_error
                end
                env.writes[#env.writes + 1] = { path = path, content = content }
                env.files[path] = content
                return true, nil
            end,
            mkdir = function(path)
                if env.mkdir_error then
                    return nil, env.mkdir_error
                end
                env.mkdirs[#env.mkdirs + 1] = path
                return true, nil
            end,
        },
        json = {
            encode = function(value)
                return encode(env, value)
            end,
            decode = decode,
        },
        log = {
            warn = function(msg)
                env.warnings[#env.warnings + 1] = msg
            end,
            debug = function(msg)
                env.debug_logs[#env.debug_logs + 1] = msg
            end,
        },
    }
end

-- Run fn with the stub host installed, then restore the hostless global.
local function with_maki(env, fn)
    local saved = _G.maki
    _G.maki = install_maki(env)
    local ok, err = pcall(fn)
    _G.maki = saved
    if not ok then
        error(err, 0)
    end
end

function TestLedger:setUp()
    _G.maki = nil
end

function TestLedger:tearDown()
    _G.maki = nil
end

function TestLedger:test_scope_key_order_independent()
    lu.assertEquals(Ledger.scope_key({ "b.lua", "a.lua" }), Ledger.scope_key({ "a.lua", "b.lua" }))
    lu.assertEquals(Ledger.scope_key({}), Ledger.scope_key(nil))
end

function TestLedger:test_join_key_specialist_file_set_and_fingerprint_all_matter()
    local base = Ledger.join_key("r", { "a" }, "fp1")
    lu.assertEquals(base, Ledger.join_key("r", { "a" }, "fp1"))
    lu.assertTrue(base ~= Ledger.join_key("r", { "a" }, "fp2"))
    lu.assertTrue(base ~= Ledger.join_key("other", { "a" }, "fp1"))
    lu.assertTrue(base ~= Ledger.join_key("r", { "a", "b" }, "fp1"))
end

function TestLedger:test_record_and_lookup_fresh_fingerprint_hits_stale_misses()
    local st = Ledger.new_state()
    local ctx = Ledger.context_key({ { path = "a.lua", fingerprint = "fp1" } })
    Ledger.record(st, {
        specialist = "r",
        path = "a.lua",
        fingerprint = "fp1",
        context = ctx,
        verdict = "approve",
        findings = {},
        summary = "ok",
        ts = 1,
    })
    local hit = Ledger.lookup(st, "r", "a.lua", "fp1", ctx)
    lu.assertTrue(hit ~= nil)
    lu.assertEquals(hit.verdict, "approve")
    lu.assertEquals(Ledger.lookup(st, "r", "a.lua", "fp2", ctx), nil)
    lu.assertEquals(Ledger.lookup(st, "other", "a.lua", "fp1", ctx), nil)
    lu.assertEquals(Ledger.lookup(st, "r", "a.lua", "fp1", "different-context"), nil, "a context mismatch is a miss")
    lu.assertEquals(Ledger.lookup(st, "r", "a.lua", "fp1", nil), nil, "a context-less (legacy-mode) lookup never hits")
end

function TestLedger:test_record_unparsable_reviews_store_verbatim_and_satisfy_nothing()
    local st = Ledger.new_state()
    local ctx = Ledger.context_key({ { path = "a.lua", fingerprint = "fp" } })
    Ledger.record(st, {
        specialist = "r",
        path = "a.lua",
        fingerprint = "fp",
        context = ctx,
        verdict = nil,
        raw = "unparsable tail",
        ts = 1,
    })
    local hit = Ledger.lookup(st, "r", "a.lua", "fp", ctx)
    lu.assertTrue(hit ~= nil)
    lu.assertEquals(hit.verdict, nil)
    lu.assertEquals(hit.raw, "unparsable tail")
end

function TestLedger:test_lru_cap_evicts_the_oldest_entries()
    local st = Ledger.new_state()
    st.cap = 3
    local ctx = "ctx"
    for i = 1, 4 do
        Ledger.record(st, {
            specialist = "r",
            path = "p" .. i,
            fingerprint = "fp",
            context = ctx,
            verdict = "approve",
            ts = i,
        })
    end
    lu.assertEquals(Ledger.lookup(st, "r", "p1", "fp", ctx), nil, "oldest evicted")
    lu.assertTrue(Ledger.lookup(st, "r", "p4", "fp", ctx) ~= nil)
    lu.assertTrue(#st.order <= 3)
end

function TestLedger:test_lookup_bumps_recency()
    local st = Ledger.new_state()
    st.cap = 2
    local ctx = "ctx"
    for i = 1, 2 do
        Ledger.record(st, {
            specialist = "r",
            path = "p" .. i,
            fingerprint = "fp",
            context = ctx,
            verdict = "approve",
            ts = i,
        })
    end
    Ledger.lookup(st, "r", "p1", "fp", ctx) -- p1 becomes newest
    Ledger.record(st, {
        specialist = "r",
        path = "p3",
        fingerprint = "fp",
        context = ctx,
        verdict = "approve",
        ts = 9,
    })
    lu.assertTrue(Ledger.lookup(st, "r", "p1", "fp", ctx) ~= nil, "recently used p1 survives")
    lu.assertEquals(Ledger.lookup(st, "r", "p2", "fp", ctx), nil, "p2 was oldest and evicted")
end

-- context_key: order-independent over the row list, sensitive to any path
-- or fingerprint change, and total on nil/empty input (empty-scope reviews
-- are refused upstream, but the pure core must stay total).
function TestLedger:test_context_key_order_independent_and_scope_sensitive()
    local ab = {
        { path = "a.lua", fingerprint = "fp1" },
        { path = "b.lua", fingerprint = "fp2" },
    }
    local ba = {
        { path = "b.lua", fingerprint = "fp2" },
        { path = "a.lua", fingerprint = "fp1" },
    }
    lu.assertEquals(Ledger.context_key(ab), Ledger.context_key(ba), "row order does not matter")
    lu.assertEquals(Ledger.context_key(nil), Ledger.context_key({}), "nil and empty are both total")
    lu.assertTrue(Ledger.context_key(ab) ~= Ledger.context_key({
        { path = "a.lua", fingerprint = "fp1" },
        { path = "b.lua", fingerprint = "changed" },
    }), "a sibling fingerprint change changes the context")
    lu.assertTrue(Ledger.context_key(ab) ~= Ledger.context_key({
        { path = "a.lua", fingerprint = "fp1" },
        { path = "c.lua", fingerprint = "fp2" },
    }), "a path change changes the context")
    lu.assertTrue(Ledger.context_key(ab) ~= Ledger.context_key({
        { path = "a.lua", fingerprint = "fp1" },
    }), "removing a scope member changes the context")
end

-- context_key carries the report-contract version, so entries cached under
-- the legacy unversioned hash (sorted path\0fingerprint pairs) are stale.
function TestLedger:test_context_key_includes_report_contract_version()
    local fixture = {
        { path = "a.lua", fingerprint = "fp1" },
        { path = "b.lua", fingerprint = "fp2" },
    }
    local legacy_parts = {}
    for _, f in ipairs(fixture) do
        legacy_parts[#legacy_parts + 1] = f.path .. "\0" .. f.fingerprint
    end
    table.sort(legacy_parts)
    local legacy = Git.fnv1a(table.concat(legacy_parts, "\0"))
    lu.assertNotEquals(Ledger.context_key(fixture), legacy, "report-contract version salts the context key")
    lu.assertNotEquals(Ledger.context_key({}), Git.fnv1a(""), "the empty-scope context is versioned too")
end

-- A hit requires the file's own fingerprint AND the review context: a
-- sibling change (with the file unchanged) and the file's own change both
-- miss, even though the entry itself is intact.
function TestLedger:test_lookup_requires_context_and_fingerprint_match()
    local st = Ledger.new_state()
    local ctx = Ledger.context_key({
        { path = "a.lua", fingerprint = "fa" },
        { path = "b.lua", fingerprint = "fb" },
    })
    Ledger.record(st, {
        specialist = "r",
        path = "a.lua",
        fingerprint = "fa",
        context = ctx,
        verdict = "approve",
        ts = 1,
    })
    lu.assertTrue(Ledger.lookup(st, "r", "a.lua", "fa", ctx) ~= nil, "context match hits")
    lu.assertEquals(
        Ledger.lookup(
            st,
            "r",
            "a.lua",
            "fa",
            Ledger.context_key({
                { path = "a.lua", fingerprint = "fa" },
                { path = "b.lua", fingerprint = "fb2" },
            })
        ),
        nil,
        "a sibling change invalidates the sibling verdict"
    )
    lu.assertEquals(
        Ledger.lookup(
            st,
            "r",
            "a.lua",
            "fa-changed",
            Ledger.context_key({
                { path = "a.lua", fingerprint = "fa-changed" },
                { path = "b.lua", fingerprint = "fb" },
            })
        ),
        nil,
        "the file's own fingerprint change misses"
    )
    lu.assertEquals(
        Ledger.lookup(st, "r", "a.lua", "fa", ""),
        nil,
        "an empty-string context lookup misses even with the matching fingerprint: "
            .. 'entry_key coerces a missing context to "", so "" must not collide '
            .. "with any recorded context"
    )
end

-- Legacy rows (context == nil, for example rows persisted before the context-keyed
-- schema) never satisfy a context-bearing lookup and never raise: the cache
-- cold-starts once across the schema change.
function TestLedger:test_legacy_entries_never_hit_context_lookups()
    local st = Ledger.new_state()
    Ledger.record(st, {
        specialist = "r",
        path = "a.lua",
        fingerprint = "fp1",
        verdict = "approve",
        ts = 1,
    }) -- no context: legacy row
    local ctx = Ledger.context_key({ { path = "a.lua", fingerprint = "fp1" } })
    lu.assertEquals(
        Ledger.lookup(st, "r", "a.lua", "fp1", ctx),
        nil,
        "a legacy row never satisfies a context-bearing lookup"
    )
    lu.assertEquals(Ledger.lookup(st, "r", "a.lua", "fp1", nil), nil, "a context-less lookup never hits")
    lu.assertEquals(
        Ledger.lookup(st, "r", "a.lua", "fp1", ""),
        nil,
        "an empty-string lookup never hits a legacy row: the legacy key collapses "
            .. 'to context "", but a ""-context lookup is refused outright'
    )
end

-- Two review contexts coexist for the same (specialist, path): each hits
-- with its own context, neither hits with the other's, and LRU eviction
-- spans the combined keyspace (a context-A slot and its context-B sibling
-- are separate entries).
function TestLedger:test_two_contexts_coexist_per_specialist_path()
    local st = Ledger.new_state()
    st.cap = 3
    local ctx_a, ctx_b = "ctx-a", "ctx-b"
    Ledger.record(st, {
        specialist = "r",
        path = "p1",
        fingerprint = "fp",
        context = ctx_a,
        verdict = "approve",
        ts = 1,
    })
    Ledger.record(st, {
        specialist = "r",
        path = "p1",
        fingerprint = "fp",
        context = ctx_b,
        verdict = "approve",
        ts = 2,
    })
    lu.assertTrue(Ledger.lookup(st, "r", "p1", "fp", ctx_a) ~= nil, "the context-A entry hits")
    lu.assertTrue(
        Ledger.lookup(st, "r", "p1", "fp", ctx_b) ~= nil,
        "the context-B entry coexists instead of overwriting it"
    )
    -- each lookup bumped its own LRU slot; filling the cap evicts only the
    -- context-A slot, proving the two contexts occupy separate slots
    Ledger.record(st, {
        specialist = "r",
        path = "p2",
        fingerprint = "fp",
        context = ctx_a,
        verdict = "approve",
        ts = 3,
    })
    Ledger.record(st, {
        specialist = "r",
        path = "p3",
        fingerprint = "fp",
        context = ctx_a,
        verdict = "approve",
        ts = 4,
    })
    lu.assertEquals(Ledger.lookup(st, "r", "p1", "fp", ctx_a), nil, "the (no longer recent) context-A slot was evicted")
    lu.assertTrue(
        Ledger.lookup(st, "r", "p1", "fp", ctx_b) ~= nil,
        "the recently used context-B slot survives the same eviction"
    )
end

-- Soundness of full-cache-hit replay: entries recorded under context A
-- and context B must never combine into a cache hit for a third context C,
-- even when every file fingerprint matches. No single review saw C's
-- combination of file contents, so no lookup under C may hit.
function TestLedger:test_full_cache_hit_never_combines_verdicts_across_contexts()
    local st = Ledger.new_state()
    local r_a = { path = "a.lua", fingerprint = "fa" }
    local r_b = { path = "b.lua", fingerprint = "fb" }
    Ledger.record(st, {
        specialist = "r",
        path = "a.lua",
        fingerprint = "fa",
        context = Ledger.context_key({ r_a }),
        verdict = "approve",
        ts = 1,
    })
    Ledger.record(st, {
        specialist = "r",
        path = "b.lua",
        fingerprint = "fb",
        context = Ledger.context_key({ r_b }),
        verdict = "approve",
        ts = 1,
    })
    local ctx_c = Ledger.context_key({ r_a, r_b })
    lu.assertEquals(
        Ledger.lookup(st, "r", "a.lua", "fa", ctx_c),
        nil,
        "a lookup under a context no single review saw must miss"
    )
    lu.assertEquals(
        Ledger.lookup(st, "r", "b.lua", "fb", ctx_c),
        nil,
        "the sibling file misses under the combined context too"
    )
end

function TestLedger:test_in_flight_registry_put_get_pop()
    local st = Ledger.new_state()
    lu.assertEquals(Ledger.in_flight_get(st, "k"), nil)
    Ledger.in_flight_put(st, "k", { specialist = "r" })
    lu.assertEquals(Ledger.in_flight_get(st, "k").specialist, "r")
    local rec = Ledger.in_flight_pop(st, "k")
    lu.assertEquals(rec.specialist, "r")
    lu.assertEquals(Ledger.in_flight_get(st, "k"), nil)
end

function TestLedger:test_iteration_counting_with_ttl()
    local it = {}
    local key = Ledger.iteration_key("main", "reviewer", { "a.lua" })
    lu.assertEquals(Ledger.count_iterations(it, key, 100, 3600), 0)
    Ledger.bump_iterations(it, key, 100)
    Ledger.bump_iterations(it, key, 101)
    lu.assertEquals(Ledger.count_iterations(it, key, 101, 3600), 2)
    lu.assertEquals(
        Ledger.count_iterations(it, Ledger.iteration_key("impl", "reviewer", { "a.lua" }), 101, 3600),
        0,
        "other implementers count separately"
    )
    lu.assertEquals(Ledger.count_iterations(it, key, 101 + 3601, 3600), 0, "expired entries reset")
end

function TestLedger:test_iteration_key_is_scope_sensitive()
    local a = Ledger.iteration_key("main", "r", { "a.lua" })
    local b = Ledger.iteration_key("main", "r", { "b.lua" })
    lu.assertTrue(a ~= b)
end

function TestLedger:test_claims_overlap_prefixes_and_suffixes()
    lu.assertTrue(Ledger.claims_overlap("src/*.lua", "src/**"), "prefix subset overlaps")
    lu.assertTrue(Ledger.claims_overlap("docs/**", "docs/guide.md"), "glob overlaps literal inside it")
    lu.assertTrue(Ledger.claims_overlap("a.md", "a.md"), "identical literals overlap")
    lu.assertTrue(Ledger.claims_overlap("**/*.scss", "styles/x.scss"))
    lu.assertEquals(Ledger.claims_overlap("src/*.lua", "src/*.rs"), false, "differing suffixes do not overlap")
    lu.assertEquals(Ledger.claims_overlap("src/*.lua", "lib/*.lua"), false, "differing prefixes do not overlap")
end

function TestLedger:test_find_claim_conflicts_names_the_owner()
    local active = {
        { owner = "test-engineer", claims = { "spec/**" } },
        { owner = "other", claims = { "README.md" } },
    }
    local conflicts = Ledger.find_claim_conflicts(active, { "spec/new_test.lua", "lua/x.lua" })
    lu.assertEquals(#conflicts, 1)
    lu.assertStrContains(conflicts[1], "spec/**")
    lu.assertStrContains(conflicts[1], "test-engineer")
    lu.assertEquals(#Ledger.find_claim_conflicts(active, { "lua/x.lua" }), 0)
end

-- Regression: the same-dispatch self-overlap exemption. The optional third
-- parameter, a skip predicate, must drop exactly the rows it accepts -- here
-- the same-dispatch impl row -- while rows of other owners and other
-- dispatch ids still conflict. The untagged legacy row runs against the
-- predicate too (nil dispatch_id) without raising; its claims do not
-- overlap, so it yields no conflict either way.
function TestLedger:test_find_claim_conflicts_skip_predicate_honors_row()
    local active = {
        { owner = "impl", dispatch_id = 7, claims = { "src/**" } },
        { owner = "other", dispatch_id = 7, claims = { "src/**" } },
        { owner = "impl", dispatch_id = 9, claims = { "src/**" } },
        { owner = "impl", claims = { "docs/**" } }, -- untagged legacy row
    }
    local skip = function(row)
        return row.owner == "impl" and row.dispatch_id == 7
    end
    local conflicts = Ledger.find_claim_conflicts(active, { "src/x.lua" }, skip)
    lu.assertEquals(#conflicts, 2, "the skipped impl/7 row dropped, the rest survive")
    local impl_named = 0
    for _, c in ipairs(conflicts) do
        if string.find(c, "already claimed by impl", 1, true) then
            impl_named = impl_named + 1
        end
    end
    lu.assertEquals(impl_named, 1, "the same-owner rows were dropped by the predicate, not by dedup")
end

-- The skip parameter is optional: a nil skip must behave exactly like the
-- two-argument call (backward compatibility for every pre-existing caller).
function TestLedger:test_find_claim_conflicts_nil_skip_is_backward_compatible()
    local active = {
        { owner = "test-engineer", claims = { "spec/**" } },
        { owner = "other", claims = { "README.md" } },
    }
    local claims = { "spec/new_test.lua", "lua/x.lua" }
    local two_arg = Ledger.find_claim_conflicts(active, claims)
    local nil_skip = Ledger.find_claim_conflicts(active, claims, nil)

    lu.assertEquals(#nil_skip, #two_arg, "same length as the two-argument call")
    for i, c in ipairs(two_arg) do
        lu.assertEquals(nil_skip[i], c, "element " .. i .. " matches")
    end
end

-- read_error_is_missing classifies a host error text as "plain missing
-- file" versus a real failure (shared by the persisted ledger's read path and
-- the registry scan-failure branch): a plain missing file is the first-run
-- case (quiet fresh ledger); the host renders ENOENT capitalised
-- ("No such file or directory"), so the match is case-insensitive. Anything
-- else is a real failure.
function TestLedger:test_read_error_is_missing_matches_host_enoent_casing()
    lu.assertIsTrue(Ledger.read_error_is_missing("No such file or directory (os error 2)"))
    lu.assertIsTrue(Ledger.read_error_is_missing("no such file or directory"))
    lu.assertIsTrue(Ledger.read_error_is_missing("file not found: /x/ledger.json"))
    lu.assertIsTrue(Ledger.read_error_is_missing("Not Found"))
end

function TestLedger:test_read_error_is_missing_rejects_real_read_failures()
    lu.assertIsFalse(Ledger.read_error_is_missing("Permission denied (os error 13)"))
    lu.assertIsFalse(Ledger.read_error_is_missing("is a directory"))
    lu.assertIsFalse(Ledger.read_error_is_missing("file exceeds the 1048576-byte read limit"))
    lu.assertIsFalse(Ledger.read_error_is_missing(""))
    lu.assertIsFalse(Ledger.read_error_is_missing(nil))
end

-- ---------------------------------------------------------------------------
-- Persistence (load_state / persist), against a documented maki stub
-- ---------------------------------------------------------------------------

-- Garbage JSON is a real load failure: warn, never silently reset.
function TestLedger:test_load_state_discards_garbage_json_with_a_warning()
    local env = new_env({ [LEDGER_PATH] = "{ this is not json" })
    with_maki(env, function()
        local state = Ledger.load_state(CWD)
        lu.assertEquals(#state.order, 0)
        lu.assertNil(next(state.entries))
        lu.assertEquals(#env.warnings, 1)
        lu.assertStrContains(env.warnings[1], "persisted ledger discarded")
        lu.assertStrContains(env.warnings[1], CWD)
    end)
end

-- Decodable JSON with no entries table is the same unexpected-shape failure.
function TestLedger:test_load_state_discards_an_unexpected_shape_with_a_warning()
    local env = new_env({ [LEDGER_PATH] = '{"version":1}' })
    with_maki(env, function()
        local state = Ledger.load_state(CWD)
        lu.assertEquals(#state.order, 0)
        lu.assertEquals(#env.warnings, 1)
        lu.assertStrContains(env.warnings[1], "persisted ledger discarded")
        lu.assertStrContains(env.warnings[1], "unexpected shape")
    end)
end

-- No ledger file yet is the quiet first run.
function TestLedger:test_load_state_missing_file_is_quiet()
    local env = new_env()
    with_maki(env, function()
        local state = Ledger.load_state(CWD)
        lu.assertEquals(#state.order, 0)
        lu.assertEquals(#env.warnings, 0, "a first run is not a warning")
    end)
end

-- A real read failure is surfaced with a warning, never mistaken for a fresh
-- ledger.
function TestLedger:test_load_state_unreadable_file_is_surfaced()
    local env = new_env()
    env.read_error = "Permission denied (os error 13)"
    with_maki(env, function()
        local state = Ledger.load_state(CWD)
        lu.assertEquals(#state.order, 0)
        lu.assertEquals(#env.warnings, 1)
        lu.assertStrContains(env.warnings[1], "persisted ledger discarded")
        lu.assertStrContains(env.warnings[1], "Permission denied")
    end)
end

-- A failed atomic_write returns (nil, err) from persist; the ledger cache is
-- not a hard failure, so it must never raise.
function TestLedger:test_persist_unwritable_target_returns_an_error_without_raising()
    local env = new_env()
    env.write_error = "No space left on device"
    with_maki(env, function()
        local state = Ledger.new_state()
        Ledger.record(state, {
            specialist = "r",
            path = "a.lua",
            fingerprint = "fp",
            context = "ctx",
            verdict = "approve",
            ts = 1,
        })
        local ok, result, err = pcall(Ledger.persist, state, CWD)
        lu.assertTrue(ok, "persist never raises")
        lu.assertNil(result, "a failed write is reported as (nil, err)")
        lu.assertStrContains(err, "No space left on device")
        lu.assertEquals(#env.writes, 0)
    end)
end

-- An encode failure is surfaced, never raised: persist reports it the same
-- way it reports a write failure.
function TestLedger:test_persist_encode_failure_returns_an_error_without_raising()
    local env = new_env()
    env.encode_error = "cannot encode"
    with_maki(env, function()
        local state = Ledger.new_state()
        Ledger.record(state, {
            specialist = "r",
            path = "a.lua",
            fingerprint = "fp",
            context = "ctx",
            verdict = "approve",
            ts = 1,
        })
        local ok_call, result, err = pcall(Ledger.persist, state, CWD)
        lu.assertTrue(ok_call, "persist never raises")
        lu.assertNil(result)
        lu.assertStrContains(err, "cannot encode")
        lu.assertEquals(#env.writes, 0)
    end)
end

-- A mkdir failure (a documented (nil, err) return, never a raise) is
-- non-fatal: persist still writes, and the ignored failure is diagnosed
-- through a debug log naming the error.
function TestLedger:test_persist_tolerates_a_mkdir_failure()
    local env = new_env()
    env.mkdir_error = "read-only filesystem"
    with_maki(env, function()
        local state = Ledger.new_state()
        Ledger.record(state, {
            specialist = "r",
            path = "a.lua",
            fingerprint = "fp",
            context = "ctx",
            verdict = "approve",
            ts = 1,
        })
        local ok, err = Ledger.persist(state, CWD)
        lu.assertTrue(ok)
        lu.assertNil(err)
        lu.assertEquals(#env.mkdirs, 0, "the failed mkdir never appended")
        lu.assertEquals(#env.writes, 1, "the write still happens")
        lu.assertEquals(#env.debug_logs, 1, "the ignored mkdir failure is logged")
        lu.assertStrContains(env.debug_logs[1], "mkdir ignored")
        lu.assertStrContains(env.debug_logs[1], "read-only filesystem")
    end)
end

-- A successful mkdir logs nothing: the debug line is a failure diagnostic,
-- not a per-persist noise line.
function TestLedger:test_persist_successful_mkdir_logs_nothing()
    local env = new_env()
    with_maki(env, function()
        local state = Ledger.new_state()
        Ledger.record(state, {
            specialist = "r",
            path = "a.lua",
            fingerprint = "fp",
            context = "ctx",
            verdict = "approve",
            ts = 1,
        })
        local ok, err = Ledger.persist(state, CWD)
        lu.assertTrue(ok)
        lu.assertNil(err)
        lu.assertEquals(#env.mkdirs, 1, "the mkdir succeeded")
        lu.assertEquals(#env.writes, 1, "the write still happens")
        lu.assertEquals(#env.debug_logs, 0, "a successful mkdir does not log")
    end)
end

-- An unavailable state dir: persist refuses cleanly (never raises, never
-- writes) and load_state degrades to a quiet fresh state with a warning.
function TestLedger:test_state_dir_unavailable_refuses_persist_and_degrades_load()
    local env = new_env()
    env.state_dir_unavailable = true
    with_maki(env, function()
        local state = Ledger.new_state()
        Ledger.record(state, {
            specialist = "r",
            path = "a.lua",
            fingerprint = "fp",
            context = "ctx",
            verdict = "approve",
            ts = 1,
        })
        local ok_call, result, err = pcall(Ledger.persist, state, CWD)
        lu.assertTrue(ok_call, "persist never raises")
        lu.assertNil(result)
        lu.assertStrContains(err, "state_dir unavailable")
        lu.assertEquals(#env.writes, 0, "nothing is written without a state dir")

        local loaded = Ledger.load_state(CWD)
        lu.assertEquals(#loaded.order, 0)
        lu.assertEquals(#env.warnings, 1)
        lu.assertStrContains(env.warnings[1], "persisted ledger discarded")
        lu.assertStrContains(env.warnings[1], "state_dir unavailable")
    end)
end

-- Persist after record writes JSON that a fresh load_state decodes back into
-- the same entries.
function TestLedger:test_persist_then_load_state_round_trips_entries()
    local env = new_env()
    with_maki(env, function()
        local state = Ledger.new_state()
        Ledger.record(state, {
            specialist = "r",
            path = "a.lua",
            fingerprint = "fp1",
            context = "ctx-1",
            verdict = "request-changes",
            findings = { { text = "fix x" } },
            summary = "needs work",
            raw = "RAW VALID",
            ts = 42,
        })

        local ok, err = Ledger.persist(state, CWD)
        lu.assertTrue(ok)
        lu.assertNil(err)
        lu.assertEquals(#env.writes, 1)
        lu.assertEquals(env.writes[1].path, LEDGER_PATH)
        lu.assertEquals(#env.mkdirs, 1)
        lu.assertEquals(env.mkdirs[1], STATE_ROOT)

        local loaded = Ledger.load_state(CWD)
        lu.assertEquals(#env.warnings, 0)
        lu.assertEquals(#loaded.order, 1)
        local hit = Ledger.lookup(loaded, "r", "a.lua", "fp1", "ctx-1")
        lu.assertNotNil(hit)
        lu.assertEquals(hit.verdict, "request-changes")
        lu.assertEquals(hit.summary, "needs work")
        lu.assertEquals(hit.raw, "RAW VALID")
        lu.assertEquals(hit.ts, 42)
        lu.assertEquals(hit.findings[1].text, "fix x")
    end)
end

-- Persist/load round trip preserves ranked finding rows (id, severity, text)
-- alongside legacy { n, text } rows.
function TestLedger:test_persist_then_load_state_round_trips_ranked_and_legacy_findings()
    local env = new_env()
    with_maki(env, function()
        local state = Ledger.new_state()
        local findings = {
            { id = "H1", severity = "high", text = "high issue" },
            { id = "N2", severity = "nit", text = "nit issue" },
            { n = 1, text = "legacy issue" },
        }
        Ledger.record(state, {
            specialist = "r",
            path = "a.lua",
            fingerprint = "fp1",
            context = "ctx-ranked",
            verdict = "approve-with-suggestions",
            findings = findings,
            summary = "needs polish",
            raw = "RAW RANKED",
            ts = 42,
        })

        local ok, err = Ledger.persist(state, CWD)
        lu.assertTrue(ok)
        lu.assertNil(err)

        local loaded = Ledger.load_state(CWD)
        lu.assertEquals(#env.warnings, 0)
        local hit = Ledger.lookup(loaded, "r", "a.lua", "fp1", "ctx-ranked")
        lu.assertNotNil(hit)
        lu.assertEquals(hit.verdict, "approve-with-suggestions")
        lu.assertEquals(hit.findings, findings)
    end)
end

return TestLedger
