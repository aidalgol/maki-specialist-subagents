-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Dispatch pure surface: input normalization, the policy engine (cycle
-- checks, review depth cap, main-only task/consult dispatches), the
-- running-dispatch registry, headless background refusal, and the action
-- handler (status, and the message -> maki.session.notify fallback).
-- The action tests stub _G.maki; setUp and tearDown clear it so the
-- hostless-guard test still sees no host.

local lu = require("luaunit")

local TestDispatch = {}
local Config = require("specialist_subagents.config")
local Dispatch = require("specialist_subagents.dispatch")

local function ok_policy(target, spec, invoker)
    local kind, err = Dispatch.check_policy(target, spec, invoker)
    return kind ~= nil, err
end

local review_spec = { name = "scss-reviewer", type = "review" }
local impl_spec = { name = "test-engineer", type = "implementation" }

-- Clean plugin-lifetime state before and after every method: the dispatch
-- tables (ledgers, iterations, claims, finished, running) and the
-- Registry's catalog cache. A method that fails mid-assert must not leave
-- residue behind for the methods that follow.
local function reset_dispatch_state()
    local Registry = require("specialist_subagents.registry")
    Dispatch._state.ledgers = {}
    Dispatch._state.iterations = {}
    Dispatch._state.claims = {}
    Dispatch._state.active = 0
    Dispatch._state.finished = {}
    Dispatch._state.running = {}
    Registry._cache = nil
end

-- A test that lowers a budget knob (review_files_cap) restores it here, so a
-- failing assertion cannot leak the change into the methods that follow.
local saved_review_files_cap

function TestDispatch:setUp()
    reset_dispatch_state()
    _G.maki = nil
    saved_review_files_cap = Config.review_files_cap
end

function TestDispatch:tearDown()
    Config.review_files_cap = saved_review_files_cap
    reset_dispatch_state()
    _G.maki = nil
end

function TestDispatch:test_normalize_input_scalar_form_gets_defaults()
    local targets, err = Dispatch.normalize_input({ specialist = "r", brief = "do it" })
    lu.assertEquals(err, nil)
    lu.assertEquals(#targets, 1)
    lu.assertEquals(targets[1].specialist, "r")
    lu.assertEquals(targets[1].kind, nil, "kind inferred later from the specialist type")
    lu.assertEquals(targets[1].scope.basis, "changed")
    lu.assertEquals(targets[1].scope.files, {})
    lu.assertEquals(targets[1].claims, {})
    lu.assertEquals(targets[1].force_review, false)
end

function TestDispatch:test_normalize_input_targets_list_form()
    local targets = Dispatch.normalize_input({
        targets = {
            { specialist = "a", brief = "x" },
            {
                specialist = "b",
                brief = "y",
                kind = "review",
                force_review = true,
                scope = { files = { "**/*.lua" }, basis = "plan" },
                claims = { "src/**" },
            },
        },
    })
    lu.assertEquals(#targets, 2)
    lu.assertEquals(targets[2].kind, "review")
    lu.assertEquals(targets[2].scope.basis, "plan")
    lu.assertEquals(targets[2].claims, { "src/**" })
end

function TestDispatch:test_normalize_input_rejects_malformed_input()
    lu.assertEquals(Dispatch.normalize_input({ specialist = "r" }), nil, "brief required")
    lu.assertEquals(Dispatch.normalize_input({ brief = "x" }), nil, "specialist required")
    lu.assertEquals(Dispatch.normalize_input({ targets = {} }), nil, "empty fan-out")
    lu.assertEquals(Dispatch.normalize_input("nope"), nil)
    lu.assertEquals(Dispatch.normalize_input({ targets = { { specialist = "a" } } }), nil)
end

function TestDispatch:test_policy_main_can_dispatch_anything()
    local main = { name = "main", chain = {} }
    lu.assertTrue(ok_policy({ specialist = "scss-reviewer", brief = "b" }, review_spec, main))
    lu.assertTrue(ok_policy({ specialist = "test-engineer", brief = "b" }, impl_spec, main))
end

function TestDispatch:test_policy_cycle_through_the_chain_is_refused()
    local invoker = {
        name = "impl",
        chain = { { name = "test-engineer", kind = "task" } },
    }
    local ok, err = ok_policy({ specialist = "test-engineer", brief = "b" }, impl_spec, invoker)
    lu.assertEquals(ok, false)
    lu.assertStrContains(err, "cycle")
end

function TestDispatch:test_policy_self_delegation_is_refused()
    local ok, err = ok_policy(
        { specialist = "test-engineer", brief = "b" },
        impl_spec,
        { name = "test-engineer", chain = {} }
    )
    lu.assertEquals(ok, false)
    lu.assertStrContains(err, "cycle")
end

function TestDispatch:test_policy_review_depth_cap()
    local deep = {
        name = "reviewer",
        chain = { { name = "a", kind = "task" }, { name = "b", kind = "review" } },
    }
    local ok, err = ok_policy({ specialist = "scss-reviewer", brief = "b" }, review_spec, deep)
    lu.assertEquals(ok, false)
    lu.assertStrContains(err, "depth")
    -- depth 2 (one ancestor hop) is allowed
    local mid = { name = "impl", chain = { { name = "a", kind = "task" } } }
    lu.assertTrue(ok_policy({ specialist = "scss-reviewer", brief = "b" }, review_spec, mid))
end

function TestDispatch:test_policy_nested_task_dispatch_is_refused_main_only()
    -- Nested (non-main) invokers can no longer task-dispatch, allowlisted or
    -- not: kind = "task" dispatches are main-only.
    local invoker = { name = "test-engineer", chain = {} }
    local target = { specialist = "component-implementer", brief = "b" }
    local ok, err = ok_policy(target, impl_spec, invoker)
    lu.assertEquals(ok, false)
    lu.assertStrContains(err, "main-only")
    lu.assertStrContains(err, "task dispatches are main-only")
end

function TestDispatch:test_policy_nested_review_dispatch_still_passes_without_a_delegate_field()
    -- The same invoker shape can still dispatch a review-type specialist;
    -- the invoker carries no delegate field (nested delegation is review-only).
    local invoker = { name = "test-engineer", chain = {} }
    lu.assertTrue(ok_policy({ specialist = "scss-reviewer", brief = "b" }, review_spec, invoker))
    -- A nested implementer (itself task-delegated) can still request a review
    local nested = {
        name = "impl",
        chain = { { name = "test-engineer", kind = "task" } },
    }
    lu.assertTrue(ok_policy({ specialist = "scss-reviewer", brief = "b" }, review_spec, nested))
end

function TestDispatch:test_policy_kind_defaults_follow_the_specialist_type()
    local main = { name = "main", chain = {} }
    local kind = Dispatch.check_policy({ specialist = "x", brief = "b" }, review_spec, main)
    lu.assertEquals(kind, "review")
    kind = Dispatch.check_policy({ specialist = "x", brief = "b" }, impl_spec, main)
    lu.assertEquals(kind, "task")
    kind = Dispatch.check_policy({ specialist = "x", brief = "b", kind = "review" }, impl_spec, main)
    lu.assertEquals(kind, "review", "explicit kind overrides the type default")
end

function TestDispatch:test_policy_nested_kind_review_relabel_of_implementation_specialist_is_refused()
    -- A nested invoker cannot re-open nested task dispatch by dressing an
    -- implementation specialist up as kind = "review".
    local invoker = { name = "test-engineer", chain = {} }
    local ok, err =
        ok_policy({ specialist = "component-implementer", brief = "b", kind = "review" }, impl_spec, invoker)
    lu.assertEquals(ok, false)
    lu.assertStrContains(err, "review-type specialists")
end

function TestDispatch:test_policy_review_type_specialist_refuses_non_review_kind()
    -- Review-type specialists are leaves: only kind = "review" dispatches are
    -- valid for them, even from main.
    local main = { name = "main", chain = {} }
    local ok, err = ok_policy({ specialist = "scss-reviewer", brief = "b", kind = "task" }, review_spec, main)
    lu.assertEquals(ok, false)
    lu.assertStrContains(err, 'only kind = "review"')
end

function TestDispatch:test_policy_main_explicit_review_kind_on_implementation_specialist_still_passes()
    -- Main invoking an implementation specialist in review mode is legitimate
    -- (the kind default test pins the returned kind; this pins acceptance).
    local main = { name = "main", chain = {} }
    lu.assertTrue(ok_policy({ specialist = "component-implementer", brief = "b", kind = "review" }, impl_spec, main))
end

function TestDispatch:test_policy_nested_review_kind_on_review_type_specialist_still_passes()
    -- The nested review-only rule must not swallow legitimate nested reviews
    -- that name their kind explicitly.
    local invoker = {
        name = "impl",
        chain = { { name = "test-engineer", kind = "task" } },
    }
    lu.assertTrue(ok_policy({ specialist = "scss-reviewer", brief = "b", kind = "review" }, review_spec, invoker))
end

-- Regression: the recent-finished handoff lives on the plugin-lifetime
-- State, not on the per-project ledger state (which has no finished table).
-- The wrong-table version crashed every completing review with
-- "attempt to index nil with string" at store_finished.
function TestDispatch:test_finished_handoff_stored_on_state_bounded_at_max_finished()
    Dispatch._store_finished("handoff-regression", { status = "done", verdict = "approve" })
    local fin = Dispatch._state.finished["handoff-regression"]
    lu.assertTrue(fin ~= nil, "handoff stored on State.finished")
    lu.assertEquals(fin.result.verdict, "approve")
    lu.assertEquals(type(fin.at), "number")
    for i = 1, 60 do
        Dispatch._store_finished("bound-" .. i, { status = "done" })
    end
    local n = 0
    for _ in pairs(Dispatch._state.finished) do
        n = n + 1
    end
    lu.assertTrue(n <= 50, "handoff bounded (got " .. n .. ")")
    -- cleanup: leave no bound-* entries for later cases
    for k in pairs(Dispatch._state.finished) do
        Dispatch._state.finished[k] = nil
    end
end

-- Regression: an unparsable review satisfies nothing, the review cache
-- included. combined_verdict defaults to "approve", so a verdict-less
-- cached entry would approve unchanged files without any review running.
function TestDispatch:test_review_cache_verdict_less_ledger_entries_are_cache_misses()
    local Ledger = require("specialist_subagents.ledger")
    local state = Ledger.new_state()
    -- the review context the pipeline looks entries up under
    local snap = {
        files = {
            { path = "a.lua", fingerprint = "fp1" },
            { path = "b.lua", fingerprint = "fp2" },
        },
    }
    local ctx = Ledger.context_key(snap.files)
    Ledger.record(state, {
        specialist = "r",
        path = "a.lua",
        fingerprint = "fp1",
        context = ctx,
        verdict = nil,
        raw = "garbage without a verdict line",
    })
    Ledger.record(state, {
        specialist = "r",
        path = "b.lua",
        fingerprint = "fp2",
        context = ctx,
        verdict = "approve",
        raw = "SUMMARY: ok\nVERDICT: approve",
    })
    local target = { specialist = "r", kind = "review", scope = { files = {} } }
    local spec = { name = "r" }

    local files, cached = Dispatch._resolve_review_files(state, target, spec, snap, false)
    lu.assertEquals(#files, 2, "both scoped files resolved")
    lu.assertEquals(#cached, 1, "only the verdict-bearing entry is cached")
    for _, f in ipairs(files) do
        if f.path == "a.lua" then
            lu.assertEquals(f.cached, nil, "verdict-less entry is a cache miss")
        else
            lu.assertTrue(f.cached ~= nil, "b.lua carries its cached entry")
            lu.assertEquals(f.cached.verdict, "approve")
        end
    end

    -- positive case: a verdict-bearing entry is served from cache
    Ledger.record(state, {
        specialist = "r",
        path = "a.lua",
        fingerprint = "fp1",
        context = ctx,
        verdict = "request-changes",
        raw = "SUMMARY: needs work\nVERDICT: request-changes",
    })
    files, cached = Dispatch._resolve_review_files(state, target, spec, snap, false)
    lu.assertEquals(#cached, 2, "both verdict-bearing entries cached")
    for _, f in ipairs(files) do
        lu.assertTrue(f.cached ~= nil)
    end

    -- force_review bypasses even a good cache entry
    files, cached = Dispatch._resolve_review_files(state, target, spec, snap, true)
    lu.assertEquals(#cached, 0, "force_review re-reviews everything")
    for _, f in ipairs(files) do
        lu.assertEquals(f.cached, nil)
    end
end

-- Regression: only the three canonical verdict tokens satisfy the review
-- cache. A persisted non-canonical verdict or alias is a cache miss, while a
-- canonical verdict is a hit.
function TestDispatch:test_review_cache_non_canonical_verdicts_are_cache_misses()
    local Ledger = require("specialist_subagents.ledger")
    local state = Ledger.new_state()
    local snap = { files = { { path = "a.lua", fingerprint = "fp1" } } }
    local ctx = Ledger.context_key(snap.files)
    local target = { specialist = "r", kind = "review", scope = { files = {} } }
    local spec = { name = "r" }

    for _, verdict in ipairs({ "maybe", "approved", "approve with suggestions", "request changes" }) do
        Ledger.record(state, {
            specialist = "r",
            path = "a.lua",
            fingerprint = "fp1",
            context = ctx,
            verdict = verdict,
        })
        local files, cached = Dispatch._resolve_review_files(state, target, spec, snap, false)
        lu.assertEquals(#files, 1)
        lu.assertEquals(#cached, 0, verdict .. " is not a cache hit")
        lu.assertNil(files[1].cached, verdict .. " is a cache miss")
    end
    for _, verdict in ipairs({ "approve", "approve-with-suggestions", "request-changes" }) do
        Ledger.record(state, {
            specialist = "r",
            path = "a.lua",
            fingerprint = "fp1",
            context = ctx,
            verdict = verdict,
        })
        local files, cached = Dispatch._resolve_review_files(state, target, spec, snap, false)
        lu.assertEquals(#cached, 1, verdict .. " is a cache hit")
        lu.assertEquals(files[1].cached.verdict, verdict)
    end
end

function TestDispatch:test_normalize_input_files_basis_round_trips_with_files_intact()
    local targets, err = Dispatch.normalize_input({
        specialist = "r",
        brief = "review the readme",
        kind = "review",
        scope = { basis = "files", files = { "README.md", "lua/**/*.lua" } },
    })
    lu.assertEquals(err, nil)
    lu.assertEquals(targets[1].scope.basis, "files")
    lu.assertEquals(targets[1].scope.files, { "README.md", "lua/**/*.lua" })
    -- unknown basis still falls back to changed
    targets = Dispatch.normalize_input({
        specialist = "r",
        brief = "b",
        scope = { basis = "bogus" },
    })
    lu.assertEquals(targets[1].scope.basis, "changed")
end

-- A files-basis scope caps its resolved glob union at Config.review_files_cap
-- after resolution: the surplus is dropped with a warning, never silently.
-- reviews_lookup runs the same files_snapshot the review dispatch does, so it
-- carries the cap and the warning.
function TestDispatch:test_files_basis_scope_truncates_at_review_files_cap_and_warns()
    local FakeFs = require("fake_fs")
    Config.review_files_cap = 5
    local matched = {}
    for i = 1, 8 do
        matched[i] = string.format("f%02d.lua", i)
    end
    local warnings = {}
    local content_reads = 0
    _G.maki = {
        uv = {
            cwd = function()
                return "/tmp/proj"
            end,
        },
        env = {
            state_dir = function()
                return "/state"
            end,
        },
        log = {
            warn = function(msg)
                warnings[#warnings + 1] = msg
            end,
        },
        fs = {
            normalize = FakeFs.normalize,
            joinpath = FakeFs.joinpath,
            glob = function()
                return matched
            end,
            read = function(path)
                if path:match("ledger%.json$") then
                    return nil, "no such file"
                end
                content_reads = content_reads + 1
                return "content of " .. path
            end,
        },
    }

    local text, is_error = Dispatch.reviews_lookup({}, { basis = "files", files = { "*.lua" } })

    lu.assertEquals(is_error, nil)
    -- the resolved set stops at the cap: the three files past it never reach
    -- the coverage table, and the cap runs before the fingerprinting reads
    lu.assertStrContains(text, "0 of 5 file(s) have fresh ledger coverage")
    lu.assertStrContains(text, "f05.lua")
    lu.assertNotStrContains(text, "f06.lua")
    lu.assertEquals(content_reads, 5, "only the kept files are read")
    lu.assertEquals(#warnings, 1, "the cap is announced, not silent")
    lu.assertStrContains(warnings[1], "file cap (5) reached; 3 file(s) not included")

    -- negative case: a set exactly at the cap is not truncated and warns nothing
    Config.review_files_cap = 8
    warnings = {}
    content_reads = 0
    text = Dispatch.reviews_lookup({}, { basis = "files", files = { "*.lua" } })
    lu.assertStrContains(text, "0 of 8 file(s) have fresh ledger coverage")
    lu.assertEquals(content_reads, 8, "every file under the cap is read")
    lu.assertEquals(#warnings, 0, "no cap warning at the bound")
end

function TestDispatch:test_normalize_input_kind_consult_is_accepted()
    local targets, err = Dispatch.normalize_input({
        specialist = "x",
        brief = "b",
        kind = "consult",
    })
    lu.assertEquals(err, nil)
    lu.assertEquals(targets[1].kind, "consult")
end

function TestDispatch:test_review_path_in_root_containment_guard_on_normalized_absolute_paths()
    local root = "/tmp/proj"
    lu.assertEquals(Dispatch._review_path_in_root(root, "/tmp/proj/a.lua"), "a.lua")
    lu.assertEquals(Dispatch._review_path_in_root(root, "/tmp/proj/sub/b.lua"), "sub/b.lua")
    lu.assertEquals(
        Dispatch._review_path_in_root(root, "/tmp/proj/../etc/passwd"),
        nil,
        "traversal collapses outside the root"
    )
    lu.assertEquals(Dispatch._review_path_in_root(root, "/etc/passwd"), nil, "absolute-outside refused")
    lu.assertEquals(
        Dispatch._review_path_in_root(root, "/tmp/projx/a.lua"),
        nil,
        "a sibling directory sharing the prefix is not inside"
    )
    lu.assertEquals(
        Dispatch._review_path_in_root(root, "-leading-dash"),
        nil,
        "non-absolute (leading-dash) paths refused"
    )
    lu.assertEquals(Dispatch._review_path_in_root(root, "/tmp/proj"), nil, "the root itself is not a file")
    lu.assertEquals(Dispatch._review_path_in_root(root, nil), nil)
end

function TestDispatch:test_policy_consults_are_main_only_but_run_on_both_specialist_types()
    local main = { name = "main", chain = {} }
    lu.assertEquals(
        Dispatch.check_policy({ specialist = "x", brief = "b", kind = "consult" }, review_spec, main),
        "consult",
        "consult a review-type specialist"
    )
    lu.assertEquals(
        Dispatch.check_policy({ specialist = "x", brief = "b", kind = "consult" }, impl_spec, main),
        "consult",
        "consult an implementation-type specialist"
    )
    local nested = { name = "impl", chain = { { name = "a", kind = "task" } } }
    local ok, err = ok_policy({ specialist = "x", brief = "b", kind = "consult" }, impl_spec, nested)
    lu.assertEquals(ok, false)
    lu.assertStrContains(err, "main-only")
    -- even a main-chain implementer cannot consult
    local child = {
        name = "test-engineer",
        chain = { { name = "test-engineer", kind = "task" } },
    }
    ok, err = ok_policy({ specialist = "x", brief = "b", kind = "consult" }, impl_spec, child)
    lu.assertEquals(ok, false)
    lu.assertStrContains(err, "main-only")
end

-- ---------------------------------------------------------------------------
-- Cached-findings and coverage regressions (plan: comic-positive-buck)
-- ---------------------------------------------------------------------------

-- A partial cache hit must not replay cached findings: findings are
-- changeset-level free text stored on every per-file ledger entry, so a
-- cached finding's subject may be the one file that changed. The warning
-- must survive.
function TestDispatch:test_partial_cache_hit_suppresses_cached_findings_but_keeps_warning()
    local Ledger = require("specialist_subagents.ledger")
    local state = Ledger.new_state()
    local snap = {
        files = {
            { path = "a.lua", fingerprint = "fp-new" }, -- changed since the review
            { path = "b.lua", fingerprint = "fp-b" },
        },
    }
    -- the a.lua entry was reviewed under the OLD scope context (before a.lua
    -- changed); the b.lua entry under the current one
    local old_ctx = Ledger.context_key({
        { path = "a.lua", fingerprint = "fp-old" },
        { path = "b.lua", fingerprint = "fp-b" },
    })
    local ctx = Ledger.context_key(snap.files)
    Ledger.record(state, {
        specialist = "r",
        path = "a.lua",
        fingerprint = "fp-old",
        context = old_ctx,
        verdict = "request-changes",
        findings = { { text = "stale finding on a.lua" } },
        ts = 100,
    })
    Ledger.record(state, {
        specialist = "r",
        path = "b.lua",
        fingerprint = "fp-b",
        context = ctx,
        verdict = "approve",
        findings = {},
        ts = 100,
    })
    local target = { specialist = "r", kind = "review", scope = { files = {} } }
    local spec = { name = "r" }

    local files, cached = Dispatch._resolve_review_files(state, target, spec, snap, false)
    lu.assertEquals(#cached, 1, "the changed file cache-misses")
    lu.assertEquals(files[1].cached, nil)
    lu.assertEquals(files[1].path, "a.lua")

    local result = { warnings = {} }
    Dispatch._apply_partial_cache(result, files, cached)
    lu.assertEquals(result.findings, nil, "cached findings are not replayed on a partial hit")
    lu.assertEquals(#result.warnings, 1)
    lu.assertStrContains(result.warnings[1], "1 of 2 file(s) returned cached verdicts")
    lu.assertStrContains(result.warnings[1], "approve")
end

-- Full cache hit: every file is provably unchanged, so cached findings ARE
-- replayed (combined_verdict prefixes each finding with its entry's path).
function TestDispatch:test_full_cache_hit_replays_cached_findings()
    local verdict, findings = Dispatch._combined_verdict({
        { path = "a.lua", verdict = "request-changes", findings = { { text = "fix x" } } },
        { path = "b.lua", verdict = "approve", findings = {} },
    })
    lu.assertEquals(verdict, "request-changes")
    lu.assertEquals(#findings, 1)
    lu.assertStrContains(findings[1].text, "[a.lua] fix x")
end

-- combined_verdict merges per-file verdicts with worst-wins precedence:
-- request-changes > approve-with-suggestions > approve, independent of order.
function TestDispatch:test_combined_verdict_worst_verdict_wins_all_orderings()
    local cases = {
        { { "approve", "approve-with-suggestions", "request-changes" }, "request-changes" },
        { { "approve", "request-changes", "approve-with-suggestions" }, "request-changes" },
        { { "approve-with-suggestions", "approve", "request-changes" }, "request-changes" },
        { { "approve-with-suggestions", "request-changes", "approve" }, "request-changes" },
        { { "request-changes", "approve", "approve-with-suggestions" }, "request-changes" },
        { { "request-changes", "approve-with-suggestions", "approve" }, "request-changes" },
        { { "approve", "approve-with-suggestions" }, "approve-with-suggestions" },
        { { "approve-with-suggestions", "approve" }, "approve-with-suggestions" },
        { { "approve-with-suggestions", "approve-with-suggestions" }, "approve-with-suggestions" },
        { { "approve", "approve" }, "approve" },
        { { "approve", "request-changes" }, "request-changes" },
        { { "request-changes", "approve" }, "request-changes" },
        { { "approve-with-suggestions", "request-changes" }, "request-changes" },
        { { "request-changes", "approve-with-suggestions" }, "request-changes" },
    }
    for _, case in ipairs(cases) do
        local entries = {}
        for i, verdict in ipairs(case[1]) do
            entries[i] = { path = "p" .. i, verdict = verdict, findings = {} }
        end
        lu.assertEquals(Dispatch._combined_verdict(entries), case[2], table.concat(case[1], ", "))
    end
    lu.assertEquals(Dispatch._combined_verdict({}), "approve", "empty defaults to approve")
end

-- Cache replay preserves ranked finding identity (id and severity) while
-- prefixing text with the entry's path; legacy rows still produce { n, text }.
function TestDispatch:test_combined_verdict_replays_ranked_and_legacy_findings_with_path_prefix()
    local verdict, findings = Dispatch._combined_verdict({
        {
            path = "a.lua",
            verdict = "approve-with-suggestions",
            findings = {
                { id = "H2", severity = "high", text = "fix high" },
                { id = "N1", severity = "nit", text = "nit wording" },
            },
        },
        {
            path = "b.lua",
            verdict = "approve",
            findings = { { n = 5, text = "legacy item" } },
        },
    })
    lu.assertEquals(verdict, "approve-with-suggestions")
    lu.assertEquals(findings, {
        { id = "H2", severity = "high", text = "[a.lua] fix high" },
        { id = "N1", severity = "nit", text = "[a.lua] nit wording" },
        { n = 1, text = "[b.lua] legacy item" },
    })
end

-- reviews_lookup renders the longer approve-with-suggestions verdict in its
-- column without truncation or misalignment.
function TestDispatch:test_reviews_lookup_renders_approve_with_suggestions_without_truncation()
    local Ledger = require("specialist_subagents.ledger")
    local Git = require("specialist_subagents.git")
    local FakeFs = require("fake_fs")
    local content = "content of /tmp/proj/a.lua"
    local fingerprint = Git.fnv1a(content)
    local context = Ledger.context_key({ { path = "a.lua", fingerprint = fingerprint } })
    local state = Ledger.new_state()
    Ledger.record(state, {
        specialist = "lua-code-reviewer",
        path = "a.lua",
        fingerprint = fingerprint,
        context = context,
        verdict = "approve-with-suggestions",
    })
    Dispatch._state.ledgers["/tmp/proj"] = state
    _G.maki = {
        uv = {
            cwd = function()
                return "/tmp/proj"
            end,
        },
        env = {
            state_dir = function()
                return "/state"
            end,
        },
        log = {
            warn = function() end,
        },
        fs = {
            normalize = FakeFs.normalize,
            joinpath = FakeFs.joinpath,
            glob = function()
                return { "a.lua" }
            end,
            read = function(path)
                if path:match("ledger%.json$") then
                    return nil, "no such file"
                end
                return content
            end,
        },
    }

    local text, is_error = Dispatch.reviews_lookup({}, { basis = "files", files = { "*.lua" } })
    lu.assertEquals(is_error, nil)
    lu.assertStrContains(text, "1 of 1 file(s) have fresh ledger coverage")
    local row_prefix = string.format(" %-46s %-24s %-24s ", "a.lua", "lua-code-reviewer", "approve-with-suggestions")
    lu.assertTrue(text:find(row_prefix, 1, true) ~= nil, "verdict row keeps its column alignment")
    lu.assertStrContains(text, "(age unknown)")
end

-- Regression: a persisted non-canonical verdict is not fresh coverage and
-- renders as "unparsed" rather than echoing the unknown token.
function TestDispatch:test_reviews_lookup_non_canonical_verdict_is_unparsed_not_fresh()
    local Ledger = require("specialist_subagents.ledger")
    local Git = require("specialist_subagents.git")
    local FakeFs = require("fake_fs")
    local content = "content of /tmp/proj/a.lua"
    local fingerprint = Git.fnv1a(content)
    local context = Ledger.context_key({ { path = "a.lua", fingerprint = fingerprint } })
    local state = Ledger.new_state()
    Ledger.record(state, {
        specialist = "lua-code-reviewer",
        path = "a.lua",
        fingerprint = fingerprint,
        context = context,
        verdict = "maybe",
    })
    Dispatch._state.ledgers["/tmp/proj"] = state
    _G.maki = {
        uv = {
            cwd = function()
                return "/tmp/proj"
            end,
        },
        env = {
            state_dir = function()
                return "/state"
            end,
        },
        log = {
            warn = function() end,
        },
        fs = {
            normalize = FakeFs.normalize,
            joinpath = FakeFs.joinpath,
            glob = function()
                return { "a.lua" }
            end,
            read = function(path)
                if path:match("ledger%.json$") then
                    return nil, "no such file"
                end
                return content
            end,
        },
    }

    local text, is_error = Dispatch.reviews_lookup({}, { basis = "files", files = { "*.lua" } })
    lu.assertEquals(is_error, nil)
    lu.assertStrContains(text, "0 of 1 file(s) have fresh ledger coverage")
    lu.assertStrContains(text, "unparsed")
    lu.assertNotStrContains(text, "maybe")
    lu.assertStrContains(text, "stale context")
    local row_prefix = string.format(" %-46s %-24s %-24s ", "a.lua", "lua-code-reviewer", "unparsed")
    lu.assertTrue(text:find(row_prefix, 1, true) ~= nil, "unknown verdict renders as unparsed")
end

-- _resolve_review_files returns the review context as a third value: the
-- Ledger.context_key over the full scoped row set (fresh and cached files
-- alike). A full-scope cache hit requires every recorded entry to carry
-- exactly that context -- a mix of contexts never combines into a hit, and
-- any scoped change moves the context and empties the cache.
function TestDispatch:test_resolve_review_files_context_drives_full_cache_hit()
    local Ledger = require("specialist_subagents.ledger")
    local state = Ledger.new_state()
    local snap = {
        files = {
            { path = "a.lua", fingerprint = "fa" },
            { path = "b.lua", fingerprint = "fb" },
        },
    }
    local target = { specialist = "r", kind = "review", scope = { files = {} } }
    local spec = { name = "r" }

    local files, cached, context = Dispatch._resolve_review_files(state, target, spec, snap, false)
    lu.assertEquals(#files, 2)
    lu.assertEquals(
        context,
        Ledger.context_key(snap.files),
        "the third return value is context_key over the full scoped row set"
    )

    -- entries recorded under two different contexts (each fingerprint
    -- matching its file) never combine into a hit for this scope's context
    Ledger.record(state, {
        specialist = "r",
        path = "a.lua",
        fingerprint = "fa",
        context = "review-context-a",
        verdict = "approve",
        ts = 1,
    })
    Ledger.record(state, {
        specialist = "r",
        path = "b.lua",
        fingerprint = "fb",
        context = "review-context-b",
        verdict = "approve",
        ts = 1,
    })
    files, cached = Dispatch._resolve_review_files(state, target, spec, snap, false)
    lu.assertEquals(#cached, 0, "no single review saw this scope's context: nothing hits")

    -- recording under exactly the scope's context yields the full cache hit
    for _, row in ipairs(snap.files) do
        Ledger.record(state, {
            specialist = "r",
            path = row.path,
            fingerprint = row.fingerprint,
            context = context,
            verdict = "approve",
            ts = 2,
        })
    end
    files, cached = Dispatch._resolve_review_files(state, target, spec, snap, false)
    lu.assertEquals(#cached, 2, "entries carrying exactly the scope context all hit")
    for _, f in ipairs(files) do
        lu.assertTrue(f.cached ~= nil)
    end

    -- a sibling fingerprint change moves the context: the hit is gone
    snap.files[2].fingerprint = "fb-changed"
    files, cached = Dispatch._resolve_review_files(state, target, spec, snap, false)
    lu.assertEquals(#cached, 0, "a scoped change moves the context and empties the cache")
end

-- Regression: the active-claims registry drops rows by identity, not by
-- owner name. Two fan-out targets sharing one specialist name used to be
-- able to drop each other's still-active claims when one of them hit an
-- open failure: the name-matching drop removed the sibling's row too.
function TestDispatch:test_claim_registration_is_per_dispatch()
    Dispatch._state.claims = {}
    local row_a = Dispatch._register_claims({ claims = { "src/**" }, specialist = "test-engineer" })
    local row_b = Dispatch._register_claims({ claims = { "spec/**" }, specialist = "test-engineer" })
    lu.assertEquals(row_a.owner, "test-engineer")
    lu.assertEquals(row_a.claims, { "src/**" })
    lu.assertEquals(#Dispatch._state.claims, 2)

    -- dropping row A leaves row B intact, by identity
    Dispatch._drop_claims(row_a)
    lu.assertEquals(#Dispatch._state.claims, 1)
    lu.assertTrue(rawequal(Dispatch._state.claims[1], row_b), "the sibling row survives the drop")
    lu.assertEquals(Dispatch._state.claims[1].owner, "test-engineer")

    -- the open-failure path and the completion path can both fire for the
    -- same dispatch; the second drop is a no-op and cannot touch row B
    Dispatch._drop_claims(row_a)
    lu.assertEquals(#Dispatch._state.claims, 1)
    Dispatch._drop_claims(nil)
    lu.assertEquals(#Dispatch._state.claims, 1, "dropping nil is a no-op")

    Dispatch._drop_claims(row_b)
    lu.assertEquals(#Dispatch._state.claims, 0)
    Dispatch._state.claims = {}
end

-- Regression: the same-dispatch self-overlap exemption. register_claim tags
-- each row with id of the target's dispatch, which is what the
-- _self_overlap_skip predicate scopes on; a target without _dispatch gets a
-- nil (not false) dispatch_id.
function TestDispatch:test_register_claim_tags_dispatch_id_from_target_dispatch()
    Dispatch._state.claims = {}
    local row_a = Dispatch._register_claims({
        claims = { "src/**" },
        specialist = "test-engineer",
        _dispatch = { id = 7, idx = 1 },
    })
    lu.assertEquals(row_a.dispatch_id, 7, "the row carries target._dispatch.id")
    local row_b = Dispatch._register_claims({
        claims = { "spec/**" },
        specialist = "test-engineer",
    })
    lu.assertNil(row_b.dispatch_id, "no _dispatch means nil, not false")
    Dispatch._state.claims = {}
end

-- Regression: the _self_overlap_skip predicate scopes the exemption to rows
-- of the same owner inside the same dispatch. The `target._dispatch ~= nil`
-- guard keeps untagged legacy rows from matching a target without a
-- dispatch: nil dispatch_id must never "equal" a nil dispatch id, and
-- evaluating the predicate must not raise.
function TestDispatch:test_self_overlap_skip_predicate_scopes_to_same_dispatch_and_owner()
    local skip = Dispatch._self_overlap_skip({ specialist = "impl", _dispatch = { id = 7 } })
    lu.assertEquals(skip({ owner = "impl", dispatch_id = 7 }), true)
    lu.assertEquals(skip({ owner = "other", dispatch_id = 7 }), false, "same dispatch, other owner")
    lu.assertEquals(skip({ owner = "impl", dispatch_id = 9 }), false, "same owner, other dispatch")
    lu.assertEquals(skip({ owner = "impl" }), false, "untagged legacy row is never skipped")

    -- a target without _dispatch gets an always-false predicate; indexing a
    -- nil _dispatch used to be the nil==nil hazard here (would raise)
    local no_dispatch = Dispatch._self_overlap_skip({ specialist = "impl" })
    lu.assertEquals(no_dispatch({ owner = "impl", dispatch_id = 7 }), false)
    lu.assertEquals(
        no_dispatch({ owner = "impl" }),
        false,
        "nil dispatch_id never matches a nil dispatch id, without raising"
    )
end

-- ---------------------------------------------------------------------------
-- Background dispatch validation + running-dispatch registry
-- (plan: refined-casual-grouse)
-- ---------------------------------------------------------------------------

function TestDispatch:test_background_error_rules()
    local main = { name = "main", chain = {} }
    local nested = { name = "impl", chain = { { name = "a", kind = "task" } } }
    -- allowed shape
    lu.assertEquals(Dispatch.background_error(main, true, false), nil)
    -- kill switch
    lu.assertStrContains(Dispatch.background_error(main, false, false), "allow_background = false")
    -- nested delegates stay synchronous (user decision, delegated-reach pricing)
    lu.assertStrContains(Dispatch.background_error(nested, true, false), "main-only")
    -- headless: no task UI to wake/notify
    lu.assertStrContains(Dispatch.background_error(main, true, true), "task UI")
    lu.assertStrContains(Dispatch.background_error(main, true, true), "synchronously")
end

function TestDispatch:test_action_error_rules()
    local main = { name = "main", chain = {} }
    local nested = { name = "impl", chain = { { name = "a", kind = "task" } } }
    lu.assertEquals(Dispatch.action_error({ action = "status" }, main), nil)
    lu.assertEquals(
        Dispatch.action_error({ action = "status" }, nested),
        nil,
        "status is a read-only query, allowed from any invoker"
    )
    lu.assertEquals(Dispatch.action_error({ action = "message", text = "hi" }, main), nil)
    lu.assertEquals(Dispatch.action_error({ action = "stop" }, main), nil)
    lu.assertStrContains(Dispatch.action_error({ action = "message", text = "hi" }, nested), "main-only")
    lu.assertStrContains(Dispatch.action_error({ action = "stop" }, nested), "main-only")
    lu.assertStrContains(Dispatch.action_error({ action = "message" }, main), "needs text")
    lu.assertStrContains(Dispatch.action_error({ action = "message", text = "" }, main), "needs text")
    lu.assertStrContains(Dispatch.action_error({ action = "pause" }, main), "status")
    lu.assertStrContains(Dispatch.action_error({ action = "stop", dispatch = 7 }, main), "dispatch id")
    -- action must not be combined with dispatching fields
    lu.assertStrContains(
        Dispatch.action_error({ action = "status", specialist = "r", brief = "b" }, main),
        "remove specialist"
    )
    lu.assertStrContains(Dispatch.action_error({ action = "status", background = true }, main), "remove background")
    lu.assertStrContains(Dispatch.action_error({ action = "status", targets = {} }, main), "remove targets")
end

function TestDispatch:test_running_registry_lifecycle()
    local State = Dispatch._state
    local entry = Dispatch.running_register("bg-77", "sess-A", true, {
        { specialist = "r1", kind = "review" },
        { specialist = "t1", kind = "task" },
    })
    lu.assertEquals(entry.seq, 77)
    lu.assertEquals(entry.background, true)
    lu.assertEquals(#entry.targets, 2)
    lu.assertEquals(entry.targets[1].status, "running")
    lu.assertEquals(State.running["bg-77"], entry)

    -- attach a live session, then mark terminal: the session is detached and
    -- the entry survives while the sibling target is still running
    Dispatch.running_attach("bg-77", 1, { fake = "sess" })
    lu.assertEquals(entry.targets[1].sess.fake, "sess")
    Dispatch.running_mark("bg-77", 1, "done")
    lu.assertEquals(entry.targets[1].status, "done")
    lu.assertEquals(entry.targets[1].sess, nil, "terminal target detaches its session")
    lu.assertEquals(State.running["bg-77"], entry, "entry survives while a target is running")
    -- marking a finished target again is idempotent
    Dispatch.running_mark("bg-77", 1, "done")
    lu.assertEquals(State.running["bg-77"], entry)
    Dispatch.running_mark("bg-77", 2, "cancelled")
    lu.assertEquals(State.running["bg-77"], nil, "entry dropped when every target is done")

    -- matching: by parent session, filtered and oldest-first; or by id
    Dispatch.running_register("bg-80", "sess-B", true, { { specialist = "x", kind = "review" } })
    Dispatch.running_register("d-79", "sess-A", false, { { specialist = "y", kind = "task" } })
    Dispatch.running_register("bg-81", "sess-A", true, { { specialist = "z", kind = "review" } })
    local ids = {}
    for _, e in ipairs(Dispatch.match_dispatches("sess-A")) do
        ids[#ids + 1] = e.id
    end
    lu.assertEquals(ids, { "d-79", "bg-81" }, "own dispatches, oldest first, not other sessions'")
    ids = {}
    for _, e in ipairs(Dispatch.match_dispatches("sess-B")) do
        ids[#ids + 1] = e.id
    end
    lu.assertEquals(ids, { "bg-80" })
    lu.assertEquals(
        #Dispatch.match_dispatches("sess-A", "bg-80"),
        0,
        "an explicit id from another session is not matched"
    )
    lu.assertEquals(Dispatch.match_dispatches("sess-A", "bg-81")[1].id, "bg-81")
    lu.assertEquals(#Dispatch.match_dispatches("sess-A", "bg-999"), 0)
    Dispatch.running_pop("bg-80")
    Dispatch.running_pop("d-79")
    Dispatch.running_pop("bg-81")
    lu.assertEquals(#Dispatch.match_dispatches("sess-A"), 0)
end

function TestDispatch:test_validate_background_target_refusals()
    local Registry = require("specialist_subagents.registry")
    local saved_get = Registry.get
    local specs = {
        r = { name = "r", type = "review" },
        impl = { name = "impl", type = "implementation" },
    }
    Registry.get = function(_, name)
        return specs[name]
    end
    local ok1, err = pcall(function()
        local main = { name = "main", chain = {} }
        -- unknown specialist
        local e = Dispatch.validate_background_target(
            "/tmp/x",
            { specialist = "nobody", brief = "b", claims = {}, scope = { files = {} } },
            main,
            { used = 0 }
        )
        lu.assertStrContains(e, "unknown specialist")
        -- cycle refusal surfaces synchronously
        e = Dispatch.validate_background_target(
            "/tmp/x",
            { specialist = "r", brief = "b", claims = {}, scope = { files = {} } },
            { name = "r", chain = {} },
            { used = 0 }
        )
        lu.assertStrContains(e, "cycle")
        -- budget exhaustion via the throwaway counter
        local Config = require("specialist_subagents.config")
        local saved_budget = Config.per_turn_budget
        Config.per_turn_budget = 1
        e = Dispatch.validate_background_target(
            "/tmp/x",
            { specialist = "r", brief = "b", claims = {}, scope = { files = {} } },
            main,
            { used = 1 }
        )
        Config.per_turn_budget = saved_budget
        lu.assertStrContains(e, "budget exhausted")
        -- clean target passes
        e = Dispatch.validate_background_target(
            "/tmp/x",
            { specialist = "r", brief = "b", kind = "review", claims = {}, scope = { files = {} } },
            main,
            { used = 0 }
        )
        lu.assertEquals(e, nil)
        -- strict_claims conflict surfaces synchronously (task dispatch, strict on)
        local saved_strict = Config.strict_claims
        Config.strict_claims = true
        Dispatch._state.claims[1] = { claims = { "src/**" }, owner = "sibling" }
        e = Dispatch.validate_background_target(
            "/tmp/x",
            { specialist = "impl", brief = "b", kind = "task", claims = { "src/**" }, scope = { files = {} } },
            main,
            { used = 0 }
        )
        Config.strict_claims = saved_strict
        Dispatch._state.claims[1] = nil
        lu.assertStrContains(e, "strict_claims")
    end)
    Registry.get = saved_get
    lu.assertTrue(ok1, "validate_background_target runs: " .. tostring(err))
end

-- normalize_input must keep accepting dispatch inputs that also carry
-- background/action-style keys (they are handled by handle(), not targets).
function TestDispatch:test_normalize_input_ignores_background_and_action_keys()
    local targets, err = Dispatch.normalize_input({
        specialist = "r",
        brief = "b",
        background = true,
    })
    lu.assertEquals(err, nil)
    lu.assertEquals(#targets, 1)
    lu.assertEquals(targets[1].background, nil, "background is not a per-target field")
end

function TestDispatch:test_running_attach_stores_only_a_nonempty_string_task_id()
    -- row.task_id drives the action = "message" notify fallback and the
    -- requested compaction; a value that is not a non-empty string must never
    -- pose as one, or it would become a bogus host task lookup key.
    local entry = Dispatch.running_register("d-900", "sess-TID", false, {
        { specialist = "r1", kind = "review" },
    })
    Dispatch.running_attach("d-900", 1, { fake = "sess" }, "task-42")
    lu.assertEquals(entry.targets[1].sess.fake, "sess")
    lu.assertEquals(entry.targets[1].task_id, "task-42")

    for _, bad in ipairs({ 42, "", nil, { "task-42" } }) do
        Dispatch.running_attach("d-900", 1, { fake = "sess" }, bad)
        lu.assertEquals(entry.targets[1].task_id, nil, "task_id " .. tostring(bad) .. " is dropped, not stored")
    end

    -- the resolved kind (the kind the session actually opened under, defaulted
    -- from the specialist type) replaces the row's raw input kind, which is
    -- nil for kind-omitting dispatches; a non-string never overwrites
    local entry2 = Dispatch.running_register("d-901", "sess-TID", false, {
        { specialist = "r2", kind = nil },
    })
    lu.assertEquals(entry2.targets[1].kind, nil, "raw kind starts nil")
    Dispatch.running_attach("d-901", 1, { fake = "sess" }, "task-43", "review")
    lu.assertEquals(entry2.targets[1].kind, "review", "attach records the resolved kind for ownership checks")
    Dispatch.running_attach("d-901", 1, { fake = "sess" }, nil, 42)
    lu.assertEquals(entry2.targets[1].kind, "review", "non-string kind is ignored")
    Dispatch.running_pop("d-901")

    -- attaching to an unknown dispatch or index is a no-op, never a raise
    Dispatch.running_attach("d-999", 1, { fake = "x" }, "task-42")
    Dispatch.running_attach("d-900", 9, { fake = "x" }, "task-42")
    Dispatch.running_pop("d-900")
end

function TestDispatch:test_running_for_session_counts_running_targets_and_collects_sorted_ids()
    -- The agent.compact.before defer layer's input: (count, ids) for one
    -- parent chat session. Counts live targets, not entries — a dispatch
    -- with two specialists still running contributes 2.
    Dispatch.running_register("bg-31", "sess-D1", true, {
        { specialist = "r", kind = "review" },
        { specialist = "t", kind = "task" },
    })
    Dispatch.running_register("d-12", "sess-D1", false, { { specialist = "x", kind = "review" } })
    Dispatch.running_register("bg-30", "sess-D2", true, { { specialist = "y", kind = "review" } })

    local count, ids = Dispatch.running_for_session("sess-D1")
    lu.assertEquals(count, 3, "two targets of bg-31 plus one of d-12")
    lu.assertEquals(ids, { "bg-31", "d-12" }, "ids sorted, other sessions excluded")
    count, ids = Dispatch.running_for_session("sess-D2")
    lu.assertEquals(count, 1)
    lu.assertEquals(ids, { "bg-30" })

    -- non-string session ids (headless host, unknown session): nothing to
    -- defer for, and never an error
    for _, sid in ipairs({ nil, 42, {}, true }) do
        count, ids = Dispatch.running_for_session(sid)
        lu.assertEquals(count, 0, "session id " .. tostring(sid) .. " counts nothing")
        lu.assertEquals(ids, {})
    end

    -- marking one target of bg-31 done: one live target still counts
    Dispatch.running_mark("bg-31", 1, "done")
    count, ids = Dispatch.running_for_session("sess-D1")
    lu.assertEquals(count, 2)
    lu.assertEquals(ids, { "bg-31", "d-12" }, "the entry survives while a target runs")
    -- last target done: the entry is dropped and contributes nothing
    Dispatch.running_mark("bg-31", 2, "done")
    count, ids = Dispatch.running_for_session("sess-D1")
    lu.assertEquals(count, 1)
    lu.assertEquals(ids, { "d-12" })
    -- an entry whose every target is terminal (injected directly, as
    -- running_mark would have dropped it) contributes nothing either
    Dispatch._state.running["d-13"] = {
        id = "d-13",
        parent_session = "sess-D1",
        targets = { { status = "done" } },
    }
    count, ids = Dispatch.running_for_session("sess-D1")
    lu.assertEquals(count, 1, "a finished entry adds no live targets")
    lu.assertEquals(ids, { "d-12" }, "a finished entry contributes no id")
    Dispatch._state.running["d-13"] = nil
    -- and popping the live dispatch empties the result
    Dispatch.running_pop("d-12")
    count, ids = Dispatch.running_for_session("sess-D1")
    lu.assertEquals(count, 0)
    lu.assertEquals(ids, {})
    Dispatch.running_pop("bg-30")
end

-- The host-bound helpers (owned_task, message_task, request_compact) must
-- degrade to "delivered nothing", never raise, on a hostless (spec)
-- environment or a pre-0.7.3 host lacking the APIs.
function TestDispatch:test_host_helper_guards_are_all_false_without_a_host()
    lu.assertEquals(_G.maki, nil, "precondition: no host global is set")
    local ok, err = pcall(function()
        lu.assertEquals(Dispatch.owned_task("t-1", "r", "review"), false)
        lu.assertEquals(Dispatch.owned_task(nil, "r", "review"), false)
        lu.assertEquals(Dispatch.owned_task(42, "r", "review"), false)
        lu.assertEquals(Dispatch.owned_task("t-1", nil, "review"), false)
        lu.assertEquals(Dispatch.message_task("sess", "t-1", "hi"), false)
        lu.assertEquals(Dispatch.message_task(nil, "t-1", "hi"), false)
        lu.assertEquals(Dispatch.message_task("sess", nil, "hi"), false)
        lu.assertEquals(Dispatch.message_task("sess", "t-1", ""), false, "empty text refused")
        lu.assertEquals(Dispatch.message_task("sess", "t-1", nil), false)
        lu.assertEquals(Dispatch.request_compact("sess", "t-1"), false)
        lu.assertEquals(Dispatch.request_compact(nil, "t-1"), false)
        lu.assertEquals(Dispatch.request_compact("sess", nil), false)
    end)
    lu.assertTrue(ok, "guards never raise: " .. tostring(err))
end

-- Negative case (the failed-discovery contract): a catalog whose
-- discovery failed must fail closed through Registry.get -- never look
-- like a healthy catalog that happens to miss the name. The registry
-- returns the discovery errors in place of the spec (an unknown name in a
-- healthy catalog is (nil, nil, warnings); discovery errors make it
-- (nil, errors, warnings)).
function TestDispatch:test_broken_catalog_fails_closed_through_registry()
    local Registry = require("specialist_subagents.registry")
    local cwd = "/fake/proj"
    Registry._cache = {
        [cwd] = {
            at = math.huge, -- always fresher than the TTL: no wall clock
            catalog = {},
            warnings = { "w" },
            errors = { "boom: bad definition" },
        },
    }

    local spec, gerr, gwarnings = Registry.get(cwd, "anything")
    lu.assertTrue(spec == nil, "a catalog with discovery errors resolves no specialist")
    lu.assertStrContains(gerr, "boom: bad definition", "the discovery error surfaces through Registry.get")
    lu.assertEquals(gwarnings, { "w" }, "the catalog's warnings ride along with the error")
end

-- The per-run `call` tables. Pure. `background_call` seeds the background
-- budget with the validation pass's refusal count (a target is never
-- counted twice) and carries the parent chat session id; `inherited_call`
-- propagates only `bg_session` from the parent call -- the nested budget
-- restarts at 0.
function TestDispatch:test_background_call_carries_used_verbatim_and_the_bg_session()
    local refused = { { specialist = "a" }, { specialist = "b" }, { specialist = "c" } }
    local call = Dispatch.background_call("/proj", #refused, "sess-D9")
    lu.assertEquals(call, { cwd = "/proj", used = 3, bg_session = "sess-D9" })
end

function TestDispatch:test_background_call_allows_a_nil_bg_session()
    -- headless host: no chat session to pin, and `used = 0` opens the full budget
    local call = Dispatch.background_call("/proj", 0, nil)
    lu.assertEquals(call.cwd, "/proj")
    lu.assertEquals(call.used, 0)
    lu.assertEquals(call.bg_session, nil)
end

function TestDispatch:test_inherited_call_inherits_bg_session_and_resets_the_budget()
    local parent = Dispatch.background_call("/proj", 7, "sess-D1")
    local call = Dispatch.inherited_call("/proj", parent)
    lu.assertEquals(call, { cwd = "/proj", used = 0, bg_session = "sess-D1" })
end

function TestDispatch:test_inherited_call_without_a_parent_call_yields_no_bg_session()
    local call = Dispatch.inherited_call("/proj", nil)
    lu.assertEquals(call, { cwd = "/proj", used = 0 }, "no parent: nothing inherits, budget restarts")
    -- a parent call without a bg_session contributes nothing either
    local groundless = Dispatch.inherited_call("/proj", { cwd = "/proj", used = 9 })
    lu.assertEquals(groundless, { cwd = "/proj", used = 0 })
    -- malformed input, negative case: a non-table parent must not smuggle a
    -- session id into the nested call
    lu.assertEquals(Dispatch.inherited_call("/proj", "sess-D1"), { cwd = "/proj", used = 0 })
end

-- Headless refusal: no ctx session id, so there is no task UI to wake.
function TestDispatch:test_handle_background_refuses_headless()
    local Config = require("specialist_subagents.config")
    lu.assertEquals(Config.allow_background, true, "precondition: the default kill switch allows background")
    local ctx = {}
    local invoker = { name = "main", chain = {} }
    local target = { specialist = "r", brief = "b", claims = {}, scope = { files = {} } }
    local text, is_error = Dispatch.handle_background(ctx, { target }, invoker, "/fake")
    lu.assertEquals(is_error, true)
    lu.assertStrContains(text, "background dispatches need the task UI")
    lu.assertEquals(Config.allow_background, true, "handle_background leaves the option alone")
end

-- action = "status" with no dispatch in flight is a plain "none" report.
function TestDispatch:test_handle_action_status_with_no_dispatch_in_flight()
    local ctx = {
        session_id = function(self)
            return "sess-no-match"
        end,
    }
    local text, is_error = Dispatch.handle_action(ctx, { action = "status" }, { name = "main", chain = {} })
    lu.assertEquals(is_error, false)
    lu.assertStrContains(text, "No running specialist dispatches")
end

-- action = "message" falls back to maki.session.notify when the live
-- session's send fails but the owned task entry is still present.
function TestDispatch:test_handle_action_message_falls_back_to_task_notify()
    local id = "d-4242"
    Dispatch.running_register(id, "sess-fallback", false, { { specialist = "r1", kind = "review" } })
    Dispatch.running_attach(id, 1, {
        send = function(self, text)
            return false
        end,
    }, "task-42", "review")

    local notify_calls = {}
    _G.maki = {
        task = {
            list = function()
                return {
                    { id = "task-42", name = "r1:review", plugin = "project/init.lua" },
                }
            end,
        },
        session = {
            notify = function(text, opts)
                notify_calls[#notify_calls + 1] = { text = text, opts = opts }
                return true
            end,
        },
    }
    local ctx = {
        session_id = function(self)
            return "sess-fallback"
        end,
    }
    local text, is_error = Dispatch.handle_action(
        ctx,
        { action = "message", dispatch = id, text = "ping" },
        { name = "main", chain = {} }
    )

    lu.assertEquals(is_error, false)
    lu.assertStrContains(text, "send failed; queued via task notify")
    lu.assertEquals(#notify_calls, 1)
    lu.assertEquals(notify_calls[1].text, "ping")
    lu.assertEquals(notify_calls[1].opts.session, "sess-fallback")
    lu.assertEquals(notify_calls[1].opts.task, "task-42")
    lu.assertEquals(notify_calls[1].opts.wake, true)

    Dispatch.running_pop(id)
    _G.maki = nil
end

-- Negative case (ownership guard): a task entry that does not describe a
-- session this plugin opened must never receive the text through the notify
-- fallback; the row reports the plain send failure.
function TestDispatch:test_handle_action_message_fallback_refuses_a_foreign_task_entry()
    local id = "d-4243"
    Dispatch.running_register(id, "sess-foreign", false, { { specialist = "r1", kind = "review" } })
    Dispatch.running_attach(id, 1, {
        send = function(self, text)
            return false
        end,
    }, "task-42", "review")

    local notify_calls = {}
    _G.maki = {
        task = {
            list = function()
                return {
                    { id = "task-42", name = "r1:review", plugin = "foreign/init.lua" },
                }
            end,
        },
        session = {
            notify = function(text, opts)
                notify_calls[#notify_calls + 1] = { text = text, opts = opts }
                return true
            end,
        },
    }
    local ctx = {
        session_id = function(self)
            return "sess-foreign"
        end,
    }
    local text, is_error = Dispatch.handle_action(
        ctx,
        { action = "message", dispatch = id, text = "ping" },
        { name = "main", chain = {} }
    )

    lu.assertEquals(is_error, false)
    lu.assertStrContains(text, "refused")
    lu.assertNotStrContains(text, "queued via task notify")
    lu.assertEquals(#notify_calls, 0, "a foreign task entry never receives the text")

    Dispatch.running_pop(id)
    _G.maki = nil
end

return TestDispatch
