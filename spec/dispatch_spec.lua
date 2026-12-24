-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Dispatch pure surface: input normalization, the policy engine (kind/type
-- consistency), iteration bookkeeping, claim overlap, the snapshot resolver,
-- the running-dispatch registry, headless background refusal, and the action
-- handler (status, and the message -> maki.session.notify fallback).
-- The action tests stub _G.maki; setUp and tearDown clear it so the
-- hostless-guard test still sees no host.

local lu = require("luaunit")

local TestDispatch = {}
local Config = require("specialist_subagents.config")
local Dispatch = require("specialist_subagents.dispatch")

local function ok_policy(target, spec)
    local kind, err = Dispatch.check_policy(target, spec)
    return kind ~= nil, err
end

local review_spec = { name = "scss-reviewer", type = "review" }
local impl_spec = { name = "test-engineer", type = "implementation" }

-- Clean plugin-lifetime state before and after every method: the dispatch
-- tables (iterations, claims, active, running, seq) and the Registry's
-- catalog cache. A method that fails mid-assert must not leave residue
-- behind for the methods that follow.
local function reset_dispatch_state()
    local Registry = require("specialist_subagents.registry")
    Dispatch._state.iterations = {}
    Dispatch._state.claims = {}
    Dispatch._state.active = 0
    Dispatch._state.running = {}
    Dispatch._state.seq = 0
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
    lu.assertNil(targets[1].force_review, "force_review is removed from the target shape")
end

function TestDispatch:test_normalize_input_targets_list_form()
    local targets = Dispatch.normalize_input({
        targets = {
            { specialist = "a", brief = "x" },
            {
                specialist = "b",
                brief = "y",
                kind = "review",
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

function TestDispatch:test_policy_dispatches_both_specialist_types_with_the_type_default_kind()
    lu.assertTrue(ok_policy({ specialist = "scss-reviewer", brief = "b" }, review_spec))
    lu.assertTrue(ok_policy({ specialist = "test-engineer", brief = "b" }, impl_spec))
end

function TestDispatch:test_policy_kind_defaults_follow_the_specialist_type()
    local kind = Dispatch.check_policy({ specialist = "x", brief = "b" }, review_spec)
    lu.assertEquals(kind, "review")
    kind = Dispatch.check_policy({ specialist = "x", brief = "b" }, impl_spec)
    lu.assertEquals(kind, "task")
    kind = Dispatch.check_policy({ specialist = "x", brief = "b", kind = "review" }, impl_spec)
    lu.assertEquals(kind, "review", "explicit kind overrides the type default")
end

function TestDispatch:test_policy_review_type_specialist_refuses_task_kind()
    -- Review-type specialists are leaves: a task dispatch is refused for them
    -- whatever the caller. kind = "consult" is exempt (see the consult test).
    local ok, err = ok_policy({ specialist = "scss-reviewer", brief = "b", kind = "task" }, review_spec)
    lu.assertEquals(ok, false, "kind = task is refused for a review-type specialist")
    lu.assertStrContains(err, 'is a review-type specialist; only kind = "review" or a consult dispatch is valid')
end

-- The kind/type rule runs one way: a review-kind dispatch of an implementation
-- specialist is legitimate, and a review-type specialist names its allowed
-- kind explicitly.
function TestDispatch:test_policy_review_kind_on_an_implementation_specialist_is_allowed()
    lu.assertTrue(ok_policy({ specialist = "component-implementer", brief = "b", kind = "review" }, impl_spec))
end

function TestDispatch:test_policy_explicit_review_kind_on_a_review_type_specialist_passes()
    lu.assertTrue(ok_policy({ specialist = "scss-reviewer", brief = "b", kind = "review" }, review_spec))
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

-- A files-basis scope resolves its glob union through maki.fs.glob and caps it
-- at Config.review_files_cap after resolution, before the content reads: the
-- surplus is dropped with a warning, never silently.
function TestDispatch:test_files_basis_scope_truncates_at_review_files_cap_and_warns()
    Config.review_files_cap = 5
    local matched = {}
    for i = 1, 8 do
        matched[i] = string.format("/tmp/proj/f%02d.lua", i)
    end
    local warnings = {}
    local content_reads = 0
    _G.maki = {
        log = {
            warn = function(msg)
                warnings[#warnings + 1] = msg
            end,
        },
        fs = {
            glob = function()
                return matched
            end,
            read = function(path)
                content_reads = content_reads + 1
                return "content of " .. path
            end,
        },
    }

    local snap, err = Dispatch._files_snapshot("/tmp/proj", { basis = "files", files = { "*.lua" } })

    lu.assertNil(err)
    lu.assertEquals(#snap.files, 5, "the resolved set stops at the cap")
    lu.assertEquals(snap.files[1].path, "f01.lua")
    lu.assertEquals(snap.files[5].path, "f05.lua")
    lu.assertEquals(content_reads, 5, "only the kept files are read")
    lu.assertEquals(#snap.warnings, 1, "the cap is announced, not silent")
    lu.assertStrContains(snap.warnings[1], "file cap (5) reached; 3 file(s) not included")
    lu.assertEquals(#warnings, 1, "the cap is also logged")
    lu.assertStrContains(warnings[1], "file cap (5) reached; 3 file(s) not included")

    -- negative case: a set exactly at the cap is not truncated and warns nothing
    Config.review_files_cap = 8
    warnings = {}
    content_reads = 0
    snap, err = Dispatch._files_snapshot("/tmp/proj", { basis = "files", files = { "*.lua" } })
    lu.assertNil(err)
    lu.assertEquals(#snap.files, 8, "every file under the cap is kept")
    lu.assertEquals(content_reads, 8, "every file under the cap is read")
    lu.assertEquals(#snap.warnings, 0, "no cap warning at the bound")
    lu.assertEquals(#warnings, 0, "nothing is logged at the bound")
end

-- Negative case: maki.fs.glob is documented to return absolute paths, and
-- one that does not resolve inside the project root is refused and never
-- read. An out-of-root absolute path is refused by the containment check; a
-- traversal segment is refused by Git.validate_relpath even when its
-- normalized form would land inside the root, so only that check can catch
-- it. A leading-dash path cannot reach this guard: maki.fs.glob returns
-- absolute paths, which never start with a dash. spec/git_spec.lua pins the
-- leading-dash refusal.
function TestDispatch:test_files_basis_scope_refuses_out_of_root_paths()
    local reads = {}
    _G.maki = {
        log = {
            warn = function() end,
        },
        fs = {
            glob = function()
                return { "/tmp/escape.lua", "/tmp/proj/sub/../escape.lua", "/tmp/proj/a.lua" }
            end,
            read = function(path)
                reads[#reads + 1] = path
                return "content"
            end,
        },
    }

    local snap, err = Dispatch._files_snapshot("/tmp/proj", { basis = "files", files = { "*.lua" } })

    lu.assertNil(err)
    lu.assertEquals(#snap.files, 1, "only the safe path is kept")
    lu.assertEquals(snap.files[1].path, "a.lua")
    lu.assertEquals(#reads, 1, "refused paths are never read")
    lu.assertEquals(#snap.warnings, 2, "each refused path is announced")
    lu.assertStrContains(snap.warnings[1], "refused out-of-root path: /tmp/escape.lua")
    lu.assertStrContains(snap.warnings[2], "refused out-of-root path: /tmp/proj/sub/../escape.lua")
end

-- Negative case: an empty files list and a glob that matches nothing refuse
-- the snapshot with the documented error instead of an empty scope.
function TestDispatch:test_files_basis_scope_refuses_empty_and_unmatched_scopes()
    local snap, err = Dispatch._files_snapshot("/tmp/proj", { basis = "files", files = {} })
    lu.assertNil(snap)
    lu.assertEquals(err, 'basis = "files" needs scope.files')

    _G.maki = {
        log = {
            warn = function() end,
        },
        fs = {
            glob = function()
                return {}
            end,
            read = function()
                error("an unmatched scope must not read files")
            end,
        },
    }
    snap, err = Dispatch._files_snapshot("/tmp/proj", { basis = "files", files = { "*.lua" } })
    lu.assertNil(snap)
    lu.assertEquals(err, "no files matched scope.files")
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

function TestDispatch:test_policy_consults_are_accepted_on_both_specialist_types()
    -- A consult runs on either type: the kind selects the advisory read-only
    -- envelope, so it is exempt from the review-type rule.
    lu.assertEquals(
        Dispatch.check_policy({ specialist = "x", brief = "b", kind = "consult" }, impl_spec),
        "consult",
        "consult an implementation-type specialist"
    )
    local kind, err = Dispatch.check_policy({ specialist = "x", brief = "b", kind = "consult" }, review_spec)
    lu.assertEquals(kind, "consult", "consult a review-type specialist")
    lu.assertNil(err, "a consult of a review-type specialist is valid")
end

-- ---------------------------------------------------------------------------
-- Iteration bookkeeping and claim overlap (pure helpers)
-- ---------------------------------------------------------------------------

-- Per-(reviewer, scope) iteration counters shared across turns with TTL
-- expiry: this bounds re-review thrash on a scope, blocking an infinite
-- fix-and-re-review loop.
function TestDispatch:test_iteration_counting_with_ttl()
    local it = {}
    local key = Dispatch.iteration_key("reviewer", { "a.lua" })
    lu.assertEquals(Dispatch.count_iterations(it, key, 100, 3600), 0)
    lu.assertEquals(Dispatch.bump_iterations(it, key, 100), 1, "bump creates and counts the first round")
    lu.assertEquals(Dispatch.bump_iterations(it, key, 101), 2, "bump returns the new count")
    lu.assertEquals(Dispatch.count_iterations(it, key, 101, 3600), 2)
    lu.assertEquals(
        Dispatch.count_iterations(it, Dispatch.iteration_key("other-reviewer", { "a.lua" }), 101, 3600),
        0,
        "a different reviewer counts separately"
    )
    lu.assertEquals(
        Dispatch.count_iterations(it, Dispatch.iteration_key("reviewer", { "b.lua" }), 101, 3600),
        0,
        "a different scope counts separately"
    )
    lu.assertEquals(Dispatch.count_iterations(it, key, 101 + 3601, 3600), 0, "expired entries reset")
end

function TestDispatch:test_iteration_key_is_scope_order_independent_and_sensitive()
    lu.assertEquals(
        Dispatch.iteration_key("r", { "b.lua", "a.lua" }),
        Dispatch.iteration_key("r", { "a.lua", "b.lua" }),
        "scope order does not matter"
    )
    lu.assertEquals(
        Dispatch.iteration_key("r", {}),
        Dispatch.iteration_key("r", nil),
        "a nil scope is the same as an empty scope"
    )
    lu.assertTrue(
        Dispatch.iteration_key("r", { "a.lua" }) ~= Dispatch.iteration_key("r", { "b.lua" }),
        "a scope change keys separately"
    )
    lu.assertTrue(
        Dispatch.iteration_key("other", { "a.lua" }) ~= Dispatch.iteration_key("r", { "a.lua" }),
        "a different reviewer keys separately"
    )
end

-- Claims: glob overlap detection for path claims. It over-approximates on
-- purpose but compares literal prefix and suffix around wildcards so
-- `src/*.lua` and `src/*.rs` do not collide.
function TestDispatch:test_claims_overlap_prefixes_and_suffixes()
    lu.assertTrue(Dispatch.claims_overlap("src/*.lua", "src/**"), "prefix subset overlaps")
    lu.assertTrue(Dispatch.claims_overlap("docs/**", "docs/guide.md"), "glob overlaps literal inside it")
    lu.assertTrue(Dispatch.claims_overlap("a.md", "a.md"), "identical literals overlap")
    lu.assertTrue(Dispatch.claims_overlap("**/*.scss", "styles/x.scss"))
    lu.assertEquals(Dispatch.claims_overlap("src/*.lua", "src/*.rs"), false, "differing suffixes do not overlap")
    lu.assertEquals(Dispatch.claims_overlap("src/*.lua", "lib/*.lua"), false, "differing prefixes do not overlap")
end

function TestDispatch:test_find_claim_conflicts_names_the_owner()
    local active = {
        { owner = "test-engineer", claims = { "spec/**" } },
        { owner = "other", claims = { "README.md" } },
    }
    local conflicts = Dispatch.find_claim_conflicts(active, { "spec/new_test.lua", "lua/x.lua" })
    lu.assertEquals(#conflicts, 1)
    lu.assertStrContains(conflicts[1], "spec/**")
    lu.assertStrContains(conflicts[1], "test-engineer")
    lu.assertEquals(#Dispatch.find_claim_conflicts(active, { "lua/x.lua" }), 0)
end

-- Regression: the same-dispatch self-overlap exemption. The optional third
-- parameter, a skip predicate, must drop exactly the rows it accepts -- here
-- the same-dispatch impl row -- while rows of other owners and other
-- dispatch ids still conflict. The untagged legacy row runs against the
-- predicate too (nil dispatch_id) without raising; its claims do not
-- overlap, so it yields no conflict either way.
function TestDispatch:test_find_claim_conflicts_skip_predicate_honors_row()
    local active = {
        { owner = "impl", dispatch_id = 7, claims = { "src/**" } },
        { owner = "other", dispatch_id = 7, claims = { "src/**" } },
        { owner = "impl", dispatch_id = 9, claims = { "src/**" } },
        { owner = "impl", claims = { "docs/**" } }, -- untagged legacy row
    }
    local skip = function(row)
        return row.owner == "impl" and row.dispatch_id == 7
    end
    local conflicts = Dispatch.find_claim_conflicts(active, { "src/x.lua" }, skip)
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
-- two-argument call.
function TestDispatch:test_find_claim_conflicts_nil_skip_is_backward_compatible()
    local active = {
        { owner = "test-engineer", claims = { "spec/**" } },
        { owner = "other", claims = { "README.md" } },
    }
    local claims = { "spec/new_test.lua", "lua/x.lua" }
    local two_arg = Dispatch.find_claim_conflicts(active, claims)
    local nil_skip = Dispatch.find_claim_conflicts(active, claims, nil)

    lu.assertEquals(#nil_skip, #two_arg, "same length as the two-argument call")
    for i, c in ipairs(two_arg) do
        lu.assertEquals(nil_skip[i], c, "element " .. i .. " matches")
    end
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
    -- allowed shape
    lu.assertEquals(Dispatch.background_error(true, false), nil)
    -- kill switch
    lu.assertStrContains(Dispatch.background_error(false, false), "allow_background = false")
    -- headless: no task UI to wake/notify
    lu.assertStrContains(Dispatch.background_error(true, true), "task UI")
    lu.assertStrContains(Dispatch.background_error(true, true), "synchronously")
    -- only an explicit false disables background
    lu.assertEquals(Dispatch.background_error(nil, false), nil)
end

function TestDispatch:test_action_error_rules()
    lu.assertEquals(Dispatch.action_error({ action = "status" }), nil)
    lu.assertEquals(Dispatch.action_error({ action = "message", text = "hi" }), nil)
    lu.assertEquals(Dispatch.action_error({ action = "stop" }), nil)
    lu.assertEquals(
        Dispatch.action_error({ action = "stop", dispatch = "d-7" }),
        nil,
        "a dispatch id string is accepted"
    )
    lu.assertStrContains(Dispatch.action_error({ action = "message" }), "needs text")
    lu.assertStrContains(Dispatch.action_error({ action = "message", text = "" }), "needs text")
    lu.assertStrContains(Dispatch.action_error({ action = "pause" }), "status")
    lu.assertStrContains(Dispatch.action_error(nil), "status")
    lu.assertStrContains(Dispatch.action_error({ action = "stop", dispatch = 7 }), "dispatch id")
    -- action must not be combined with dispatching fields
    lu.assertStrContains(
        Dispatch.action_error({ action = "status", specialist = "r", brief = "b" }),
        "remove specialist"
    )
    lu.assertStrContains(Dispatch.action_error({ action = "status", background = true }), "remove background")
    lu.assertStrContains(Dispatch.action_error({ action = "status", targets = {} }), "remove targets")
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
        -- unknown specialist
        local e = Dispatch.validate_background_target(
            "/tmp/x",
            { specialist = "nobody", brief = "b", claims = {}, scope = { files = {} } },
            { used = 0 }
        )
        lu.assertStrContains(e, "unknown specialist")
        -- review-type specialist with a non-review kind surfaces synchronously
        e = Dispatch.validate_background_target(
            "/tmp/x",
            { specialist = "r", brief = "b", kind = "task", claims = {}, scope = { files = {} } },
            { used = 0 }
        )
        lu.assertStrContains(e, 'is a review-type specialist; only kind = "review" or a consult dispatch is valid')
        -- budget exhaustion via the throwaway counter
        local Config = require("specialist_subagents.config")
        local saved_budget = Config.per_turn_budget
        Config.per_turn_budget = 1
        e = Dispatch.validate_background_target(
            "/tmp/x",
            { specialist = "r", brief = "b", claims = {}, scope = { files = {} } },
            { used = 1 }
        )
        Config.per_turn_budget = saved_budget
        lu.assertStrContains(e, "budget exhausted")
        -- clean target passes
        e = Dispatch.validate_background_target(
            "/tmp/x",
            { specialist = "r", brief = "b", kind = "review", claims = {}, scope = { files = {} } },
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
-- degrade to "delivered nothing", never raise, when no host global is set.
-- TestDispatch:test_host_helper_guards_degrade_on_a_partial_host covers a
-- partial host.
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

-- The same helpers run against a partial host: some APIs are present but
-- broken or missing. Each guard must fail closed (return false), never
-- raise. The pcall catches anything the helpers raise; a guard that passes
-- on the partial host must still return false.
function TestDispatch:test_host_helper_guards_degrade_on_a_partial_host()
    lu.assertEquals(Config.compact_specialists, true, "precondition: compact_specialists is on")
    local ok, err = pcall(function()
        -- guard rejects: no session table at all
        _G.maki = { task = {
            list = function()
                return {}
            end,
        } }
        lu.assertEquals(Dispatch.message_task("sess", "t-1", "hi"), false, "no session table")
        lu.assertEquals(Dispatch.request_compact("sess", "t-1"), false, "no session table")

        -- owned_task with a healthy empty list: a false result, no crash
        lu.assertEquals(Dispatch.owned_task("t-1", "r", "review"), false, "empty task list")
        -- a non-table list fails the type check; a raising list is contained
        -- by the pcall
        _G.maki = { task = {
            list = function()
                return 42
            end,
        } }
        lu.assertEquals(Dispatch.owned_task("t-1", "r", "review"), false, "task list is not a table")
        _G.maki = { task = {
            list = function()
                error("boom")
            end,
        } }
        lu.assertEquals(Dispatch.owned_task("t-1", "r", "review"), false, "task list raises")
        _G.maki = {
            task = {
                list = function()
                    return { { id = "t-1" } }
                end,
            },
        }
        lu.assertEquals(Dispatch.owned_task("t-1", "r", "review"), false, "the listed task is not ours")

        -- guard passes: a present session whose helpers answer false must
        -- not crash
        _G.maki = {
            task = {
                list = function()
                    return {}
                end,
            },
            session = {
                notify = function()
                    return false
                end,
                request_compact = function()
                    return false
                end,
            },
        }
        lu.assertEquals(Dispatch.message_task("sess", "t-1", "hi"), false, "notify answers false")
        lu.assertEquals(Dispatch.request_compact("sess", "t-1"), false, "request_compact answers false")

        -- guard passes: a raising session helper is contained by the pcall
        _G.maki = {
            task = {
                list = function()
                    return {}
                end,
            },
            session = {
                notify = function()
                    error("boom")
                end,
                request_compact = function()
                    error("boom")
                end,
            },
        }
        lu.assertEquals(Dispatch.message_task("sess", "t-1", "hi"), false, "notify raises")
        lu.assertEquals(Dispatch.request_compact("sess", "t-1"), false, "request_compact raises")
    end)
    _G.maki = nil
    lu.assertTrue(ok, "guards never raise on a partial host: " .. tostring(err))
end

-- The same helpers on a healthy host-shaped stub: the positive paths must
-- return true (the message is delivered, the compaction is queued, the task
-- is owned by this plugin), never a false result.
function TestDispatch:test_host_helper_positive_paths_return_true()
    local ok, err = pcall(function()
        _G.maki = {
            task = {
                list = function()
                    return { { id = "t-1", name = "r:review", plugin = "project/init.lua" } }
                end,
            },
            session = {
                notify = function()
                    return true
                end,
                request_compact = function()
                    return true
                end,
            },
        }
        lu.assertEquals(Dispatch.owned_task("t-1", "r", "review"), true, "task listed as ours")
        lu.assertEquals(Dispatch.message_task("sess", "t-1", "hi"), true, "host reports delivered")
        lu.assertEquals(Dispatch.request_compact("sess", "t-1"), true, "host reports queued")
    end)
    _G.maki = nil
    lu.assertTrue(ok, "positive paths never raise: " .. tostring(err))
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

-- The per-run `call` table. Pure. `background_call` is a plain constructor:
-- it carries `used` verbatim (whatever the caller passes -- the background
-- path passes the `background_plan` start of 0) plus the parent chat session
-- id.
function TestDispatch:test_background_call_carries_used_verbatim_and_the_bg_session()
    local call = Dispatch.background_call("/proj", 3, "sess-D9")
    lu.assertEquals(call, { cwd = "/proj", used = 3, bg_session = "sess-D9" })
end

function TestDispatch:test_background_call_allows_a_nil_bg_session()
    -- headless host: no chat session to pin, and `used = 0` opens the full budget
    local call = Dispatch.background_call("/proj", 0, nil)
    lu.assertEquals(call.cwd, "/proj")
    lu.assertEquals(call.used, 0)
    lu.assertEquals(call.bg_session, nil)
end

function TestDispatch:test_background_plan_keeps_validation_refusals_out_of_the_run_budget()
    -- Regression for the bug where the spawned run's budget was seeded with
    -- the validation pass's refusal count. `background_plan` pre-filters a
    -- background fan-out: a validation refusal never reached the run, so it
    -- must not narrow the run's budget, and the run starts its own count at 0
    -- with each pending target counting once, fresh, there.
    local Registry = require("specialist_subagents.registry")
    local Config = require("specialist_subagents.config")
    local saved_get = Registry.get
    local saved_budget = Config.per_turn_budget
    local saved_strict = Config.strict_claims
    local specs = {
        v1 = { name = "v1", type = "review" },
        v2 = { name = "v2", type = "review" },
        v3 = { name = "v3", type = "review" },
        v4 = { name = "v4", type = "review" },
        v5 = { name = "v5", type = "review" },
        v6 = { name = "v6", type = "review" },
        v7 = { name = "v7", type = "review" },
        v8 = { name = "v8", type = "review" },
        impl = { name = "impl", type = "implementation" },
    }
    Registry.get = function(_, name)
        return specs[name]
    end
    local ok, err = pcall(function()
        local function target(name, extra)
            local t = { specialist = name, brief = "b", claims = {}, scope = { files = {} } }
            for k, v in pairs(extra or {}) do
                t[k] = v
            end
            return t
        end

        -- The bug's exact example: 10 unknown specialists plus 8 valid
        -- targets under a budget of 16. Unknown names are refused for their
        -- own reason; the 8 valid targets all clear validation and the run
        -- starts at 0.
        Config.per_turn_budget = 16
        Config.strict_claims = false
        local targets = {}
        for i = 1, 10 do
            targets[#targets + 1] = target("ghost" .. i)
        end
        local valid = {}
        for i = 1, 8 do
            valid[i] = target("v" .. i)
            targets[#targets + 1] = valid[i]
        end
        local pending, refused, start = Dispatch.background_plan("/tmp/x", targets)
        lu.assertEquals(start, 0, "the run starts at 0, never the validation refusal count")
        lu.assertEquals(pending, valid, "every valid target clears validation, in order")
        for _, p in ipairs(pending) do
            lu.assertEquals(p._dispatch, nil, "pending targets carry no _dispatch tag")
        end
        lu.assertEquals(#refused, 10, "one refusal row per unknown specialist")
        for i, row in ipairs(refused) do
            lu.assertEquals(row.specialist, "ghost" .. i)
            lu.assertEquals(row.kind, nil)
            lu.assertEquals(row.status, "refused")
            lu.assertStrContains(row.error, "unknown specialist")
            lu.assertEquals(row.warnings, {})
        end

        -- Budget exhaustion interleave: budget 2, five valid targets. The
        -- first two clear validation and are pending, in order; the last
        -- three are refused at validation and never re-refused by the run
        -- (which starts at 0 and counts those two once, fresh).
        Config.per_turn_budget = 2
        local five = {}
        for i = 1, 5 do
            five[i] = target("v" .. i)
        end
        pending, refused, start = Dispatch.background_plan("/tmp/x", five)
        lu.assertEquals(start, 0)
        lu.assertEquals(pending, { five[1], five[2] }, "the first two targets, in order")
        for _, p in ipairs(pending) do
            lu.assertEquals(p._dispatch, nil, "pending targets carry no _dispatch tag")
        end
        lu.assertEquals(#refused, 3)
        for i, row in ipairs(refused) do
            lu.assertEquals(row.specialist, "v" .. (i + 2))
            lu.assertEquals(row.kind, nil)
            lu.assertEquals(row.status, "refused")
            lu.assertStrContains(row.error, "budget exhausted")
            lu.assertEquals(row.warnings, {})
        end

        -- Policy-refusal interleave: a review-type specialist dispatched as
        -- kind = "task" is refused by check_policy without consuming the
        -- validation budget either. Under budget 2, that refusal leaves both
        -- remaining targets room to clear the budget check.
        Config.per_turn_budget = 2
        local invalid_policy = target("v1", { kind = "task" })
        local budget_targets = { invalid_policy, target("v2"), target("v3") }
        pending, refused, start = Dispatch.background_plan("/tmp/x", budget_targets)
        lu.assertEquals(start, 0)
        lu.assertEquals(#pending, 2)
        lu.assertEquals(pending, { budget_targets[2], budget_targets[3] })
        lu.assertEquals(#refused, 1)
        lu.assertEquals(refused[1].specialist, "v1")
        lu.assertEquals(refused[1].kind, "task")
        lu.assertEquals(refused[1].status, "refused")
        lu.assertStrContains(refused[1].error, "review-type specialist")
        lu.assertEquals(refused[1].warnings, {})

        -- The peek.used-seeding variant: three valid targets under a budget of 4
        -- are all pending and the run starts at 0, guarding against the
        -- literal fix that would seed the run with the validation pass's
        -- used count (3).
        Config.per_turn_budget = 4
        local three = { target("v1"), target("v2"), target("v3") }
        pending, refused, start = Dispatch.background_plan("/tmp/x", three)
        lu.assertEquals(#pending, 3)
        lu.assertEquals(#refused, 0)
        lu.assertEquals(start, 0, "start is 0, not the validation pass's used count")

        -- Strict-claims interleave: the strict check runs before the peek
        -- increment, so a strict-conflicting task target lands in refused
        -- without consuming the validation budget. With budget 3 and three
        -- valid targets around it, all three still clear validation.
        Config.per_turn_budget = 3
        Config.strict_claims = true
        Dispatch._state.claims[1] = { claims = { "src/**" }, owner = "sibling" }
        local mixed = {
            target("v1"),
            target("impl", { kind = "task", claims = { "src/**" } }),
            target("v3"),
            target("v4"),
        }
        pending, refused, start = Dispatch.background_plan("/tmp/x", mixed)
        Dispatch._state.claims[1] = nil
        lu.assertEquals(start, 0)
        lu.assertEquals(#pending, 3, "three valid targets clear the budget of 3")
        lu.assertEquals(pending, { mixed[1], mixed[3], mixed[4] }, "the strict refusal consumes no budget")
        for _, p in ipairs(pending) do
            lu.assertEquals(p._dispatch, nil, "pending targets carry no _dispatch tag")
        end
        lu.assertEquals(#refused, 1)
        lu.assertEquals(refused[1].specialist, "impl")
        lu.assertEquals(refused[1].kind, "task")
        lu.assertEquals(refused[1].status, "refused")
        lu.assertStrContains(refused[1].error, "strict_claims")
        lu.assertEquals(refused[1].warnings, {})

        -- Boundary: an empty target list clears nothing and starts at 0.
        local pending0, refused0, start0 = Dispatch.background_plan("/tmp/x", {})
        lu.assertEquals(pending0, {})
        lu.assertEquals(refused0, {})
        lu.assertEquals(start0, 0)
    end)
    Registry.get = saved_get
    Config.per_turn_budget = saved_budget
    Config.strict_claims = saved_strict
    Dispatch._state.claims[1] = nil
    lu.assertTrue(ok, "background_plan runs: " .. tostring(err))
end
-- Headless refusal: no ctx session id, so there is no task UI to wake.
function TestDispatch:test_handle_background_refuses_headless()
    local Config = require("specialist_subagents.config")
    lu.assertEquals(Config.allow_background, true, "precondition: the default kill switch allows background")
    local ctx = {}
    local target = { specialist = "r", brief = "b", claims = {}, scope = { files = {} } }
    local text, is_error = Dispatch.handle_background(ctx, { target }, "/fake")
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
    local text, is_error = Dispatch.handle_action(ctx, { action = "status" })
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
    local text, is_error = Dispatch.handle_action(ctx, { action = "message", dispatch = id, text = "ping" })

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
    local text, is_error = Dispatch.handle_action(ctx, { action = "message", dispatch = id, text = "ping" })

    lu.assertEquals(is_error, false)
    lu.assertStrContains(text, "refused")
    lu.assertNotStrContains(text, "queued via task notify")
    lu.assertEquals(#notify_calls, 0, "a foreign task entry never receives the text")

    Dispatch.running_pop(id)
    _G.maki = nil
end

-- ---------------------------------------------------------------------------
-- Aggregate composition: aggregate, review coverage, validation refusals,
-- and the review reporting footer, driven through the real dispatch tail.
-- ---------------------------------------------------------------------------

-- A minimal stub of the documented Maki contract for a files-basis review
-- snapshot: glob returns the matched paths as absolute paths and read returns
-- file contents.
local function stub_files_review_maki(files)
    return {
        log = {
            warn = function() end,
        },
        fs = {
            glob = function()
                return files
            end,
            read = function(path)
                return "content of " .. path
            end,
        },
    }
end

local function prefill_catalog(cwd, catalog)
    local Registry = require("specialist_subagents.registry")
    Registry._cache = {
        [cwd] = {
            at = math.huge, -- always fresher than the TTL: no wall clock
            catalog = catalog or {},
            warnings = {},
            errors = {},
        },
    }
end

local function completed_review_result(specialist, files)
    return {
        specialist = specialist,
        kind = "review",
        status = "done",
        verdict = "approve-with-suggestions",
        findings = { { id = "N1", severity = "nit", text = "a nit" } },
        summary = "looks good",
        raw = "SUMMARY: looks good\nFINDINGS:\nNIT:\nN1. a nit\nVERDICT: approve-with-suggestions",
        scope_files = files,
        warnings = {},
        tokens = { input = 100, output = 50 },
        duration_ms = 1000,
    }
end

-- A completed files-basis review gets the aggregate, the coverage block, and
-- the reporting footer after the coverage block.
function TestDispatch:test_aggregate_text_completed_review_appends_coverage_then_footer()
    local cwd = "/tmp/proj"
    local Report = require("specialist_subagents.report")
    prefill_catalog(cwd, {})
    _G.maki = stub_files_review_maki({ "/tmp/proj/a.lua" })
    local targets = {
        {
            specialist = "lua-code-reviewer",
            kind = "review",
            brief = "review a.lua",
            scope = { basis = "files", files = { "*.lua" } },
            claims = {},
        },
    }
    local results = { completed_review_result("lua-code-reviewer", { "a.lua" }) }

    local text = Dispatch._aggregate_text(cwd, targets, results)

    lu.assertStrContains(text, "Specialist delegation: 1 target(s), 1 completed, 0 not completed")
    lu.assertStrContains(text, "Review coverage:")
    lu.assertStrContains(text, "a.lua")
    lu.assertStrContains(text, "Reporting review findings to the user:")
    lu.assertStrContains(text, Report.reporting_guidance())
    local coverage_pos = text:find("Review coverage:", 1, true)
    local footer_pos = text:find("Reporting review findings to the user:", 1, true)
    lu.assertNotNil(coverage_pos)
    lu.assertNotNil(footer_pos)
    lu.assertTrue(footer_pos > coverage_pos, "footer follows the Review coverage block")
end

-- Task and consult aggregates carry no review reporting footer.
function TestDispatch:test_aggregate_text_task_and_consult_carry_no_reporting_footer()
    lu.assertEquals(_G.maki, nil, "precondition: no host global is set")
    local targets = {
        {
            specialist = "test-engineer",
            kind = "task",
            brief = "do it",
            scope = { basis = "changed", files = {} },
            claims = {},
        },
        {
            specialist = "technical-writer",
            kind = "consult",
            brief = "advise",
            scope = { basis = "changed", files = {} },
            claims = {},
        },
    }
    local results = {
        {
            specialist = "test-engineer",
            kind = "task",
            status = "done",
            summary = "done",
            scope_files = {},
            warnings = {},
        },
        {
            specialist = "technical-writer",
            kind = "consult",
            status = "done",
            summary = "advice",
            scope_files = {},
            warnings = {},
        },
    }

    local text = Dispatch._aggregate_text("/tmp/proj", targets, results)

    lu.assertStrContains(text, "test-engineer (task) -- done")
    lu.assertStrContains(text, "technical-writer (consult) -- done")
    lu.assertNotStrContains(text, "Reporting review findings to the user:")
    lu.assertNotStrContains(text, "Report review findings per specialist")
end

-- Refused validation targets are listed before the reporting footer, and
-- after the coverage block.
function TestDispatch:test_aggregate_text_refused_list_precedes_reporting_footer()
    local cwd = "/tmp/proj"
    local Report = require("specialist_subagents.report")
    prefill_catalog(cwd, {})
    _G.maki = stub_files_review_maki({ "/tmp/proj/a.lua" })
    local targets = {
        {
            specialist = "lua-code-reviewer",
            kind = "review",
            brief = "review a.lua",
            scope = { basis = "files", files = { "*.lua" } },
            claims = {},
        },
    }
    local results = { completed_review_result("lua-code-reviewer", { "a.lua" }) }
    local refused = {
        {
            specialist = "ghost",
            kind = "review",
            status = "refused",
            error = "unknown specialist: ghost",
            warnings = {},
        },
    }

    local text = Dispatch._aggregate_text(cwd, targets, results, refused)

    lu.assertStrContains(text, "Refused at validation (no session opened):")
    lu.assertStrContains(text, "unknown specialist: ghost")
    lu.assertStrContains(text, "Reporting review findings to the user:")
    lu.assertStrContains(text, Report.reporting_guidance())
    local coverage_pos = text:find("Review coverage:", 1, true)
    local refused_pos = text:find("Refused at validation (no session opened):", 1, true)
    local footer_pos = text:find("Reporting review findings to the user:", 1, true)
    lu.assertNotNil(coverage_pos)
    lu.assertNotNil(refused_pos)
    lu.assertNotNil(footer_pos)
    lu.assertTrue(refused_pos > coverage_pos, "refused block follows the coverage block")
    lu.assertTrue(footer_pos > refused_pos, "footer follows the refused block")
end

-- The coverage audit passes suggested reviewers to the report renderer under
-- the `suggestions` field, so an uncovered path with a catalog match renders
-- its bracket in the aggregate.
function TestDispatch:test_aggregate_text_uncovered_path_renders_catalog_suggestions()
    local cwd = "/tmp/proj"
    prefill_catalog(cwd, {
        ["technical-writer"] = {
            name = "technical-writer",
            review = { files = { "**/*.md" } },
        },
    })
    _G.maki = stub_files_review_maki({ "/tmp/proj/a.lua", "/tmp/proj/notes.md" })
    local targets = {
        {
            specialist = "lua-code-reviewer",
            kind = "review",
            brief = "review a.lua",
            scope = { basis = "files", files = { "*" } },
            claims = {},
        },
    }
    local results = { completed_review_result("lua-code-reviewer", { "a.lua" }) }

    local text = Dispatch._aggregate_text(cwd, targets, results)

    lu.assertStrContains(text, "notes.md")
    lu.assertStrContains(text, "UNCOVERED")
    lu.assertStrContains(text, "[suggested: technical-writer matches **/*.md]")
end

return TestDispatch
