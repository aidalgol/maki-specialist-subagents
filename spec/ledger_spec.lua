-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Ledger pure core: cache, LRU, join keys, iteration caps, claim overlap.
-- Persistence (load_state / persist) needs the maki host, so it is not
-- tested here: its error contract (a missing ledger is the quiet first run;
-- an unreadable or corrupt one is surfaced, never silently reset) is
-- verified by the automated live E2E suite's ledger recovery tests
-- (e2e/test_live.py; see CONTRIBUTING.md's Testing section).

local lu = require("luaunit")

local TestLedger = {}
local Ledger = require("specialist_subagents.ledger")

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

-- Legacy rows (context == nil, e.g. persisted before the context-keyed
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

-- read_error_is_missing classifies maki.fs.read failures: a plain missing
-- file is the first-run case (quiet fresh ledger); the host renders ENOENT
-- capitalised ("No such file or directory"), so the match is
-- case-insensitive. Anything else is a real read failure.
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

return TestLedger
