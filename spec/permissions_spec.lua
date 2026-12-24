-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Permission relay pure core: scope signatures, session cache, decision
-- mapping, prompt rendering, and caller attribution. The layer body itself
-- (UI prompt, slot install) needs the maki host and is covered by the
-- permission relay entry in the docs/testing.md manual test list.

local lu = require("luaunit")

local TestPermissions = {}
local Config = require("specialist_subagents.config")
local Permissions = require("specialist_subagents.permissions")

-- Session keys these tests register. setUp and tearDown untrack every one so a
-- failing assertion cannot leak registry state into the methods that follow.
local TEST_SESSION_KEYS = {
    "fg-1",
    "bg-1",
    "sub-bg",
    "sub-adj",
    "sub-fg-race",
    "sub-bg-race",
    "sub-bg-fail",
    "sub-fg-nohost",
    "sub-1",
    "chat-7",
}

-- A stubbed maki host carrying only the documented task.list, agent.list, and
-- log shapes. Callbacks record their arguments for assertion.
local function stub_maki(opts)
    _G.maki = {
        task = {
            list = opts.task_list,
        },
        agent = opts.agent_list ~= nil and { list = opts.agent_list } or nil,
        log = {
            info = function() end,
            warn = function() end,
            error = function() end,
            debug = function() end,
        },
    }
end

function TestPermissions:setUp()
    _G.maki = nil
    Permissions._state.relay_logged = false
    for _, key in ipairs(TEST_SESSION_KEYS) do
        Permissions.untrack(key)
    end
end

function TestPermissions:tearDown()
    _G.maki = nil
    Permissions._state.relay_logged = false
    for _, key in ipairs(TEST_SESSION_KEYS) do
        Permissions.untrack(key)
    end
end

function TestPermissions:test_scope_signature_tool_sorted_scopes_nil_safe()
    lu.assertEquals(Permissions.scope_signature(nil), "?|")
    lu.assertEquals(Permissions.scope_signature({ tool = "bash" }), "bash|")
    lu.assertEquals(
        Permissions.scope_signature({ tool = "edit", scopes = { "b/**", "a/**" } }),
        "edit|a/**\nb/**",
        "scopes sorted so order of appearance cannot split the cache"
    )
    lu.assertEquals(Permissions.scope_signature({ tool = "edit", scopes = { "a/**", "b/**" } }), "edit|a/**\nb/**")
    lu.assertEquals(
        Permissions.scope_signature({ tool = "bash", scopes = { 42, "x", "" } }),
        "bash|x",
        "non-string and empty scopes ignored"
    )
end

function TestPermissions:test_session_cache_store_decision_for_per_sig_isolation()
    local cache = {}
    lu.assertEquals(Permissions.decision_for(cache, "bash|"), nil, "cold cache")
    Permissions.cache_store(cache, "bash|")
    lu.assertEquals(Permissions.decision_for(cache, "bash|"), { decision = "allow" })
    lu.assertEquals(Permissions.decision_for(cache, "bash|/tmp/**"), nil, "other scopes unaffected")
    lu.assertEquals(Permissions.decision_for(nil, "bash|"), nil, "nil cache")
    Permissions.cache_store(nil, "bash|x") -- must not raise
end

function TestPermissions:test_guidance_strings_non_empty_deny_guidance_on_every_terminal_path()
    for name, g in pairs({
        deny = Permissions.GUIDANCE_DENY,
        timeout = Permissions.GUIDANCE_TIMEOUT,
        open_failed = Permissions.GUIDANCE_OPEN_FAILED,
        closed = Permissions.GUIDANCE_CLOSED,
    }) do
        lu.assertEquals(type(g), "string", name .. " guidance is a string")
        lu.assertEquals(#g > 0, true, name .. " guidance is non-empty")
    end
end

function TestPermissions:test_describe_input_first_known_field_flattened_truncated()
    lu.assertEquals(Permissions.describe_input({ tool = "bash", input = { command = "ruff check ." } }), "ruff check .")
    lu.assertEquals(
        Permissions.describe_input({ tool = "write", input = { file_path = "/x/y", content = "z" } }),
        "/x/y"
    )
    lu.assertEquals(Permissions.describe_input({ tool = "bash", input = "raw string" }), "raw string")
    lu.assertEquals(Permissions.describe_input({ tool = "bash", input = { command = "a\nb\tc" } }), "a b c")
    lu.assertEquals(Permissions.describe_input({ tool = "bash", input = {} }), "")
    lu.assertEquals(Permissions.describe_input(nil), "")
    local long = string.rep("x", 300)
    local truncated = Permissions.describe_input({ tool = "bash", input = { command = long } })
    lu.assertEquals(#truncated <= 163, true, "long input truncated")
    lu.assertEquals(truncated:sub(-3), "\xe2\x80\xa6", "truncation marked with an ellipsis")
end

function TestPermissions:test_prompt_spans_specialist_kind_tool_input_scopes()
    local req = { tool = "bash", input = { command = "cargo clippy" }, scopes = { "src/**" } }
    local lines = Permissions.prompt_spans({ name = "rust-reviewer", kind = "review" }, req)
    lu.assertEquals(#lines, 4)
    local flat = {}
    for i, line in ipairs(lines) do
        local parts = {}
        for _, span in ipairs(line) do
            parts[#parts + 1] = span[1]
        end
        flat[i] = table.concat(parts, "")
    end
    lu.assertEquals(flat[1], "specialist  rust-reviewer (review)")
    lu.assertEquals(flat[2], "tool        bash")
    lu.assertEquals(flat[3], "input       cargo clippy")
    lu.assertEquals(flat[4], "scopes      src/**")
    -- no input and no scopes: those lines are omitted
    local bare = Permissions.prompt_spans({ name = "s", kind = "task" }, { tool = "grep" })
    lu.assertEquals(#bare, 2)
end

function TestPermissions:test_split_name_kind_is_the_last_segment_names_may_contain()
    lu.assertEquals(Permissions.split_name("rust-reviewer:review"), "rust-reviewer")
    local spec, kind = Permissions.split_name("a:b:task")
    lu.assertEquals(spec, "a:b")
    lu.assertEquals(kind, "task")
    lu.assertEquals(Permissions.split_name("no-kind"), nil)
    lu.assertEquals(Permissions.split_name(":review"), nil)
    lu.assertEquals(Permissions.split_name(nil), nil)
    lu.assertEquals(Permissions.split_name(42), nil)
end

function TestPermissions:test_ours_entry_id_and_exact_plugin_identity_required_name_must_parse()
    lu.assertEquals(
        Permissions.ours_entry({ id = "t1", plugin = "project/init.lua", name = "rust-reviewer:review" }),
        true
    )
    lu.assertEquals(
        Permissions.ours_entry({ id = "t1", plugin = "user/init.lua", name = "rust-reviewer:review" }),
        true
    )
    lu.assertEquals(
        Permissions.ours_entry({ id = "t1", plugin = "specialist-subagents", name = "rust-reviewer:review" }),
        true
    )
    lu.assertEquals(
        Permissions.ours_entry({ id = "t1", plugin = "not-specialist-subagents-x", name = "rust-reviewer:review" }),
        false,
        "substring plugin names refused"
    )
    lu.assertEquals(
        Permissions.ours_entry({ id = "t1", plugin = "other-plugin", name = "rust-reviewer:review" }),
        false
    )
    lu.assertEquals(
        Permissions.ours_entry({ id = "t1", name = "rust-reviewer:review" }),
        false,
        "missing plugin field refused"
    )
    lu.assertEquals(Permissions.ours_entry({ id = "t1", plugin = "project/init.lua", name = "chat-helper" }), false)
    lu.assertEquals(Permissions.ours_entry({ name = "rust-reviewer:review" }), false, "no id")
    lu.assertEquals(
        Permissions.ours_entry({ id = "", plugin = "project/init.lua", name = "rust-reviewer:review" }),
        false
    )
    lu.assertEquals(Permissions.ours_entry(nil), false)
end

function TestPermissions:test_track_untrack_registry_holds_meta_fresh_cache_idempotent_untrack()
    lu.assertEquals(Permissions.track("t1", { name = "rust-reviewer", kind = "review" }), true)
    local entry = Permissions.tracked("t1")
    lu.assertEquals(entry.name, "rust-reviewer")
    lu.assertEquals(entry.kind, "review")
    Permissions.cache_store(entry.cache, "bash|")
    lu.assertEquals(Permissions.decision_for(Permissions.tracked("t1").cache, "bash|"), { decision = "allow" })

    lu.assertEquals(Permissions.untrack("t1"), true)
    lu.assertEquals(Permissions.tracked("t1"), nil)
    lu.assertEquals(Permissions.untrack("t1"), false, "second untrack is a no-op")
    lu.assertEquals(Permissions.untrack(nil), false)

    lu.assertEquals(Permissions.track(nil, { name = "x", kind = "review" }), false, "bad key refused")
    lu.assertEquals(Permissions.track("", { name = "x", kind = "review" }), false)
    lu.assertEquals(Permissions.track("t2", nil), false, "bad meta refused")
    lu.assertEquals(Permissions.tracked_count(), 0)
end

function TestPermissions:test_identify_tracked_callers_map_to_their_entry_main_session_calls_pass()
    Permissions.track("sub-1", { name = "rust-reviewer", kind = "review" })
    local entry, key, via, session_id = Permissions.identify({
        task_id = function()
            return "sub-1"
        end,
        session_id = function()
            return "chat-7"
        end,
    })
    lu.assertEquals(entry ~= nil, true)
    lu.assertEquals(entry.name, "rust-reviewer")
    lu.assertEquals(key, "sub-1", "task id is the tracked table key")
    lu.assertEquals(via, "task_id", "matched via task id")
    lu.assertEquals(session_id, "chat-7", "caller session id returned")
    -- no subagent id (main session call): never identified
    local rejected, rkey, rvia, rsid = Permissions.identify({
        task_id = function()
            return nil
        end,
        session_id = function()
            return "chat-7"
        end,
    })
    lu.assertEquals(rejected, nil)
    lu.assertEquals(rkey, nil)
    lu.assertEquals(rvia, nil)
    lu.assertEquals(rsid, nil)
    -- untracked subagent id with no list to adopt from (no maki host here): pass
    lu.assertEquals(
        Permissions.identify({
            task_id = function()
                return "sub-unknown"
            end,
            session_id = function()
                return "chat-7"
            end,
        }),
        nil
    )
    lu.assertEquals(Permissions.identify(nil), nil)
    Permissions.untrack("sub-1")
end

function TestPermissions:test_identify_tracked_session_id_matches_by_session_id()
    Permissions.track("chat-7", { name = "rust-reviewer", kind = "review" })
    local entry, key, via, session_id = Permissions.identify({
        task_id = function()
            return "sub-other"
        end,
        session_id = function()
            return "chat-7"
        end,
    })
    lu.assertEquals(entry ~= nil, true)
    lu.assertEquals(entry.name, "rust-reviewer")
    lu.assertEquals(key, "chat-7", "session id is the tracked table key")
    lu.assertEquals(via, "session_id", "matched via session id")
    lu.assertEquals(session_id, "chat-7", "caller session id returned")
end

function TestPermissions:test_session_id_of_returns_string_session_id_and_rejects_unusable_ctx()
    lu.assertEquals(
        Permissions.session_id_of({
            session_id = function()
                return "chat-7"
            end,
        }),
        "chat-7"
    )
    lu.assertEquals(Permissions.session_id_of(nil), nil, "nil ctx")
    lu.assertEquals(Permissions.session_id_of(42), nil, "number ctx")
    lu.assertEquals(Permissions.session_id_of("ctx"), nil, "string ctx")
    lu.assertEquals(Permissions.session_id_of({}), nil, "missing session_id")
    lu.assertEquals(Permissions.session_id_of({ session_id = "not a function" }), nil, "non-function session_id")
    lu.assertEquals(
        Permissions.session_id_of({
            session_id = function()
                error("host raised")
            end,
        }),
        nil,
        "raising session_id refused"
    )
    for _, bad in ipairs({ 42, true, {}, function() end }) do
        lu.assertEquals(
            Permissions.session_id_of({
                session_id = function()
                    return bad
                end,
            }),
            nil,
            "non-string session id refused"
        )
    end
end

function TestPermissions:test_relay_layer_shape_pass_through_contract_honoured()
    -- The relay must hand non-specialist calls to prev untouched. Simulate with
    -- the config off, which forces the pass-through path without any ctx.
    -- The restore is guarded so a failing assert cannot leave the relay
    -- disabled for the rest of the suite.
    local Config = require("specialist_subagents.config")
    local was = Config.permission_relay
    local ok, err = pcall(function()
        Config.permission_relay = false
        local passed = false
        local out = Permissions.relay(function(rq, c)
            passed = true
            return { decision = "deny", guidance = "prompt" }
        end, { tool = "bash" }, nil)
        lu.assertEquals(passed, true, "disabled relay passes the call down")
        lu.assertEquals(out, { decision = "deny", guidance = "prompt" })
    end)
    Config.permission_relay = was
    if not ok then
        error(err)
    end
end

function TestPermissions:test_diff_new_task_attributes_the_fresh_ours_entry()
    -- The list snapshot taken before opening the session rules out everything
    -- that was already there; only a new, ours-plugin, "name:kind" entry
    -- counts. Entries may share the display name with other specialists.
    local tasks = {
        { id = "sub-old", plugin = "project/init.lua", name = "rust-reviewer:review" },
        { id = "sub-foreign", plugin = "other-plugin", name = "rust-reviewer:review" },
        { id = "sub-new", plugin = "specialist-subagents", name = "rust-reviewer:review" },
    }
    lu.assertEquals(
        Permissions.diff_new_task(tasks, { ["sub-old"] = true, ["sub-foreign"] = true }, "rust-reviewer", "review"),
        "sub-new"
    )
    -- a nil before-set is tolerated (fresh session list): read as empty
    lu.assertEquals(
        Permissions.diff_new_task(
            { { id = "sub-7", plugin = "project/init.lua", name = "r:review" } },
            nil,
            "r",
            "review"
        ),
        "sub-7"
    )
end

function TestPermissions:test_diff_new_task_misses_wrong_kind_name_known_or_foreign_ids()
    local tasks = { { id = "sub-1", plugin = "project/init.lua", name = "rust-reviewer:review" } }
    -- wrong specialist name / wrong kind: the session we opened is not this
    -- entry, so answering with its id would mis-attribute the session.
    lu.assertEquals(Permissions.diff_new_task(tasks, {}, "other", "review"), nil)
    lu.assertEquals(Permissions.diff_new_task(tasks, {}, "rust-reviewer", "task"), nil)
    -- the id predates this opening: it is in the before-snapshot
    lu.assertEquals(Permissions.diff_new_task(tasks, { ["sub-1"] = true }, "rust-reviewer", "review"), nil)
    -- the id is already attributed to a tracked session: never handed out twice
    Permissions.track("sub-1", { name = "rust-reviewer", kind = "review" })
    lu.assertEquals(Permissions.diff_new_task(tasks, {}, "rust-reviewer", "review"), nil)
    Permissions.untrack("sub-1")
    -- not one of our plugins: the entry belongs to another plugin's subagent
    lu.assertEquals(
        Permissions.diff_new_task(
            { { id = "sub-2", plugin = "not-specialist-subagents-x", name = "rust-reviewer:review" } },
            {},
            "rust-reviewer",
            "review"
        ),
        nil
    )
    lu.assertEquals(
        Permissions.diff_new_task(
            { { id = "sub-2", plugin = "specialist-subagents", name = "no-kind" } },
            {},
            "rust-reviewer",
            "review"
        ),
        nil
    )
end

function TestPermissions:test_diff_new_task_skips_malformed_entries_and_bad_args()
    -- maki.task.list output is host-shaped data: garbage entries must never
    -- raise, and none may be mistaken for a fresh session of ours.
    local bad = {
        42,
        "a string",
        {},
        { id = 42, plugin = "project/init.lua", name = "x:review" },
        { id = "", plugin = "project/init.lua", name = "x:review" },
        { plugin = "project/init.lua", name = "x:review" },
        { id = "k1", name = "x:review" },
        { id = "k2", plugin = "project/init.lua", name = "x:garbage" },
    }
    lu.assertEquals(Permissions.diff_new_task(bad, {}, "x", "review"), nil)
    -- a non-table tasks argument is refused outright
    lu.assertEquals(Permissions.diff_new_task(nil, {}, "x", "review"), nil)
    lu.assertEquals(Permissions.diff_new_task("tasks", nil, "x", "review"), nil)
    lu.assertEquals(Permissions.diff_new_task(42, {}, "x", "review"), nil)
end

function TestPermissions:test_diff_new_task_accept_predicate_filters_candidates()
    local tasks = {
        { id = "sub-a", plugin = "project/init.lua", name = "rust-reviewer:review" },
        { id = "sub-b", plugin = "project/init.lua", name = "rust-reviewer:review" },
    }
    -- A nil predicate accepts every matching candidate: the first one wins.
    lu.assertEquals(Permissions.diff_new_task(tasks, {}, "rust-reviewer", "review", nil), "sub-a")
    -- A rejecting predicate skips the first candidate and picks the next match.
    local seen = {}
    local id = Permissions.diff_new_task(tasks, {}, "rust-reviewer", "review", function(candidate_id)
        seen[#seen + 1] = candidate_id
        return candidate_id ~= "sub-a"
    end)
    lu.assertEquals(id, "sub-b")
    lu.assertEquals(seen, { "sub-a", "sub-b" }, "predicate sees each candidate in list order")
    -- Rejecting every candidate yields nil.
    lu.assertEquals(
        Permissions.diff_new_task(tasks, {}, "rust-reviewer", "review", function()
            return false
        end),
        nil
    )
end

function TestPermissions:test_task_id_for_returns_nil_without_a_host()
    -- Host-bound wrapper around diff_new_task (no track side effect); without
    -- a host, task_id_for reports no id rather than raising.
    lu.assertEquals(Permissions.task_id_for(nil, {}, "r", "review"), nil, "no host: nil")
end

function TestPermissions:test_task_id_for_foreground_rejects_background_listed_candidate()
    stub_maki({
        task_list = function()
            return {
                {
                    id = "sub-bg-race",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 1,
                },
                {
                    id = "sub-fg-race",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 1,
                },
            }
        end,
        agent_list = function()
            return {
                {
                    id = "sub-bg-race",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 1,
                },
            }
        end,
    })
    local ctx = {
        session_id = function()
            return "chat-7"
        end,
    }
    local id = Permissions.task_id_for(ctx, {}, "rust-reviewer", "review", false)
    lu.assertEquals(id, "sub-fg-race", "background-listed candidate rejected for foreground")
    lu.assertEquals(Permissions.tracked("sub-fg-race"), nil, "task_id_for does not track")
    lu.assertEquals(Permissions.tracked("sub-bg-race"), nil, "task_id_for does not track")
end

function TestPermissions:test_task_id_for_background_true_selects_background_listed_candidate()
    stub_maki({
        task_list = function()
            return {
                {
                    id = "sub-fg-race",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 1,
                },
                {
                    id = "sub-bg-race",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 1,
                },
            }
        end,
        agent_list = function()
            return {
                {
                    id = "sub-bg-race",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 1,
                },
            }
        end,
    })
    local ctx = {
        session_id = function()
            return "chat-7"
        end,
    }
    local id = Permissions.task_id_for(ctx, {}, "rust-reviewer", "review", true)
    lu.assertEquals(id, "sub-bg-race", "background-listed candidate chosen")
    lu.assertEquals(Permissions.tracked("sub-bg-race"), nil, "task_id_for does not track")
end

function TestPermissions:test_task_id_for_background_true_fails_closed_without_usable_agent_list()
    local function task_entry()
        return {
            {
                id = "sub-bg-fail",
                session = "chat-7",
                plugin = "project/init.lua",
                name = "rust-reviewer:review",
                status = "idle",
                started_at = 1,
            },
        }
    end
    local ctx = {
        session_id = function()
            return "chat-7"
        end,
    }

    -- maki.agent absent.
    stub_maki({ task_list = task_entry, agent_list = nil })
    lu.assertEquals(Permissions.task_id_for(ctx, {}, "rust-reviewer", "review", true), nil, "missing agent.list")

    -- Documented failure return: (nil, err).
    stub_maki({
        task_list = task_entry,
        agent_list = function()
            return nil, "no interactive UI attached"
        end,
    })
    lu.assertEquals(Permissions.task_id_for(ctx, {}, "rust-reviewer", "review", true), nil, "error return refused")

    -- A raise from the host call is contained and refused.
    stub_maki({
        task_list = task_entry,
        agent_list = function()
            error("host raised")
        end,
    })
    lu.assertEquals(
        Permissions.task_id_for(ctx, {}, "rust-reviewer", "review", true),
        nil,
        "raising agent.list refused"
    )

    -- Candidate absent from the background list.
    stub_maki({
        task_list = task_entry,
        agent_list = function()
            return {
                {
                    id = "some-other-session",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 2,
                },
            }
        end,
    })
    lu.assertEquals(Permissions.task_id_for(ctx, {}, "rust-reviewer", "review", true), nil, "omitted candidate refused")
end

function TestPermissions:test_task_id_for_foreground_returns_candidate_without_agent_list()
    stub_maki({
        task_list = function()
            return {
                {
                    id = "sub-fg-nohost",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 1,
                },
            }
        end,
        agent_list = nil,
    })
    local ctx = {
        session_id = function()
            return "chat-7"
        end,
    }
    local id = Permissions.task_id_for(ctx, {}, "rust-reviewer", "review", false)
    lu.assertEquals(id, "sub-fg-nohost")
    lu.assertEquals(Permissions.tracked("sub-fg-nohost"), nil, "task_id_for does not track")
end

function TestPermissions:test_should_relay_true_only_for_background_entries()
    lu.assertEquals(Permissions.should_relay({ background = true }), true, "background entry is relayed")
    -- Negative cases: absent, foreground, and malformed values pass through.
    lu.assertEquals(Permissions.should_relay(nil), false, "nil entry")
    lu.assertEquals(Permissions.should_relay({ name = "r", kind = "review" }), false, "foreground entry")
    lu.assertEquals(Permissions.should_relay({ background = false }), false, "explicit foreground flag")
    lu.assertEquals(Permissions.should_relay({ background = "true" }), false, "string flag refused")
    lu.assertEquals(Permissions.should_relay({ background = 1 }), false, "numeric flag refused")
    lu.assertEquals(Permissions.should_relay("background"), false, "non-table entry")
    lu.assertEquals(Permissions.should_relay(42), false, "numeric entry")
end

function TestPermissions:test_track_stores_background_flag_and_defaults_to_false()
    lu.assertEquals(Permissions.track("fg-1", { name = "r", kind = "review" }), true)
    lu.assertEquals(Permissions.tracked("fg-1").background, false, "default is foreground")
    lu.assertEquals(Permissions.track("bg-1", { name = "r", kind = "review", background = true }), true)
    lu.assertEquals(Permissions.tracked("bg-1").background, true, "background flag stored")
    -- Non-boolean truthy values and explicit false are not background.
    lu.assertEquals(Permissions.track("fg-1", { name = "r", kind = "review", background = "yes" }), true)
    lu.assertEquals(Permissions.tracked("fg-1").background, false, "string flag is not background")
    lu.assertEquals(Permissions.track("fg-1", { name = "r", kind = "review", background = 1 }), true)
    lu.assertEquals(Permissions.tracked("fg-1").background, false, "numeric flag is not background")
end

function TestPermissions:test_track_new_foreground_picks_non_background_candidate_and_passes_session_id()
    local seen_session = nil
    local function entries()
        return {
            {
                id = "sub-bg-race",
                session = "chat-7",
                plugin = "project/init.lua",
                name = "rust-reviewer:review",
                status = "idle",
                started_at = 1,
            },
            {
                id = "sub-fg-race",
                session = "chat-7",
                plugin = "project/init.lua",
                name = "rust-reviewer:review",
                status = "idle",
                started_at = 1,
            },
        }
    end
    stub_maki({
        task_list = entries,
        agent_list = function(opts)
            seen_session = opts.session
            return {
                {
                    id = "sub-bg-race",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 1,
                },
            }
        end,
    })
    local ctx = {
        session_id = function()
            return "chat-7"
        end,
    }
    -- Background candidate is listed first; the foreground diff must reject it
    -- and pick the foreground task.
    local id = Permissions.track_new(ctx, {}, "rust-reviewer", "review", false)
    lu.assertEquals(seen_session, "chat-7", "ctx session id passed to maki.agent.list")
    lu.assertEquals(id, "sub-fg-race", "foreground candidate chosen over background one")
    local entry = Permissions.tracked("sub-fg-race")
    lu.assertEquals(entry ~= nil, true)
    lu.assertEquals(entry.background, false, "foreground entry stored with background = false")
    lu.assertEquals(Permissions.tracked("sub-bg-race"), nil, "background candidate not tracked")
end

function TestPermissions:test_track_new_background_true_selects_background_listed_candidate()
    local entries = {
        {
            id = "sub-fg-race",
            session = "chat-7",
            plugin = "project/init.lua",
            name = "rust-reviewer:review",
            status = "idle",
            started_at = 1,
        },
        {
            id = "sub-bg-race",
            session = "chat-7",
            plugin = "project/init.lua",
            name = "rust-reviewer:review",
            status = "idle",
            started_at = 1,
        },
    }
    stub_maki({
        task_list = function()
            return entries
        end,
        agent_list = function()
            return {
                {
                    id = "sub-bg-race",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 1,
                },
            }
        end,
    })
    local ctx = {
        session_id = function()
            return "chat-7"
        end,
    }
    local id = Permissions.track_new(ctx, {}, "rust-reviewer", "review", true)
    lu.assertEquals(id, "sub-bg-race", "background-listed candidate chosen")
    local entry = Permissions.tracked("sub-bg-race")
    lu.assertEquals(entry ~= nil, true)
    lu.assertEquals(entry.background, true, "background entry stored with background = true")
    lu.assertEquals(Permissions.tracked("sub-fg-race"), nil, "foreground candidate not tracked")
end

function TestPermissions:test_track_new_background_true_fails_closed_without_usable_agent_list()
    local function task_entry()
        return {
            {
                id = "sub-bg-fail",
                session = "chat-7",
                plugin = "project/init.lua",
                name = "rust-reviewer:review",
                status = "idle",
                started_at = 1,
            },
        }
    end
    local ctx = {
        session_id = function()
            return "chat-7"
        end,
    }

    -- maki.agent absent.
    stub_maki({ task_list = task_entry, agent_list = nil })
    lu.assertEquals(Permissions.track_new(ctx, {}, "rust-reviewer", "review", true), nil, "missing agent.list")
    lu.assertEquals(Permissions.tracked("sub-bg-fail"), nil)

    -- Documented failure return: (nil, err).
    stub_maki({
        task_list = task_entry,
        agent_list = function()
            return nil, "no interactive UI attached"
        end,
    })
    lu.assertEquals(Permissions.track_new(ctx, {}, "rust-reviewer", "review", true), nil, "error return refused")
    lu.assertEquals(Permissions.tracked("sub-bg-fail"), nil)

    -- A raise from the host call is contained and refused.
    stub_maki({
        task_list = task_entry,
        agent_list = function()
            error("host raised")
        end,
    })
    lu.assertEquals(Permissions.track_new(ctx, {}, "rust-reviewer", "review", true), nil, "raising agent.list refused")
    lu.assertEquals(Permissions.tracked("sub-bg-fail"), nil)

    -- Candidate absent from the background list.
    stub_maki({
        task_list = task_entry,
        agent_list = function()
            return {
                {
                    id = "some-other-session",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 2,
                },
            }
        end,
    })
    lu.assertEquals(Permissions.track_new(ctx, {}, "rust-reviewer", "review", true), nil, "omitted candidate refused")
    lu.assertEquals(Permissions.tracked("sub-bg-fail"), nil)
end

function TestPermissions:test_track_new_foreground_tracks_when_agent_list_unavailable()
    stub_maki({
        task_list = function()
            return {
                {
                    id = "sub-fg-nohost",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 1,
                },
            }
        end,
        agent_list = nil,
    })
    local ctx = {
        session_id = function()
            return "chat-7"
        end,
    }
    local id = Permissions.track_new(ctx, {}, "rust-reviewer", "review", false)
    lu.assertEquals(id, "sub-fg-nohost")
    local entry = Permissions.tracked("sub-fg-nohost")
    lu.assertEquals(entry ~= nil, true)
    lu.assertEquals(entry.background, false, "foreground tracked with background = false")
end

function TestPermissions:test_relay_foreground_session_passes_through_to_prev()
    Permissions.track("fg-1", { name = "r", kind = "review" })
    local ctx = {
        task_id = function()
            return "fg-1"
        end,
        session_id = function()
            return "chat-7"
        end,
    }
    local prev_calls = 0
    local prev_out = { decision = "deny", guidance = "builtin" }
    local ask_calls = 0
    local was_relay = Config.permission_relay
    local was_ask = Permissions.ask_user
    local ok, err = pcall(function()
        Config.permission_relay = true
        Permissions.ask_user = function()
            ask_calls = ask_calls + 1
            return { decision = "allow" }
        end
        local out = Permissions.relay(function(rq, c)
            prev_calls = prev_calls + 1
            lu.assertEquals(rq, { tool = "bash" })
            lu.assertEquals(c, ctx)
            return prev_out
        end, { tool = "bash" }, ctx)
        lu.assertEquals(prev_calls, 1, "foreground session reaches the built-in prompt")
        lu.assertEquals(ask_calls, 0, "foreground session never opens the relay window")
        lu.assertEquals(out, prev_out)
    end)
    Config.permission_relay = was_relay
    Permissions.ask_user = was_ask
    if not ok then
        error(err)
    end
end

function TestPermissions:test_relay_background_session_skips_prev_and_reaches_ask_user()
    Permissions.track("bg-1", { name = "r", kind = "review", background = true })
    local ctx = {
        task_id = function()
            return "bg-1"
        end,
        session_id = function()
            return "chat-7"
        end,
    }
    local prev_calls = 0
    local ask_calls = 0
    local ask_guidance = Permissions.GUIDANCE_DENY
    local was_relay = Config.permission_relay
    local was_ask = Permissions.ask_user
    local ok, err = pcall(function()
        Config.permission_relay = true
        Permissions.ask_user = function(entry, req, sig)
            ask_calls = ask_calls + 1
            lu.assertEquals(entry.name, "r")
            lu.assertEquals(req, { tool = "bash", input = { command = "ls" } })
            lu.assertEquals(sig, "bash|")
            return nil, ask_guidance
        end
        local out = Permissions.relay(function()
            prev_calls = prev_calls + 1
            return { decision = "allow" }
        end, { tool = "bash", input = { command = "ls" } }, ctx)
        lu.assertEquals(prev_calls, 0, "background session never reaches the built-in prompt")
        lu.assertEquals(ask_calls, 1, "background session reaches the relay decision path")
        lu.assertEquals(out, { decision = "deny", guidance = ask_guidance })

        -- An "allow for this specialist session" cache entry short-circuits
        -- the window without consulting prev.
        Permissions.cache_store(Permissions.tracked("bg-1").cache, "bash|")
        local cached = Permissions.relay(function()
            prev_calls = prev_calls + 1
            return { decision = "deny" }
        end, { tool = "bash" }, ctx)
        lu.assertEquals(cached, { decision = "allow" }, "cached background call is allowed")
        lu.assertEquals(ask_calls, 1, "cache hit skips the prompt window")
        lu.assertEquals(prev_calls, 0)
    end)
    Config.permission_relay = was_relay
    Permissions.ask_user = was_ask
    if not ok then
        error(err)
    end
end

function TestPermissions:test_relay_foreground_pass_through_does_not_consume_log_once()
    Permissions.track("fg-1", { name = "r", kind = "review" })
    Permissions.track("bg-1", { name = "r", kind = "review", background = true })
    local logs = {}
    local function tasks()
        return {
            {
                id = "fg-1",
                session = "chat-7",
                plugin = "project/init.lua",
                name = "r:review",
                status = "idle",
                started_at = 1,
            },
            {
                id = "bg-1",
                session = "chat-7",
                plugin = "project/init.lua",
                name = "r:review",
                status = "idle",
                started_at = 1,
            },
        }
    end
    stub_maki({ task_list = tasks })
    _G.maki.log.info = function(msg)
        logs[#logs + 1] = msg
    end
    local ctx = {
        task_id = function()
            return "fg-1"
        end,
        session_id = function()
            return "chat-7"
        end,
    }
    local prev_calls = 0
    local ask_calls = 0
    local was_relay = Config.permission_relay
    local was_ask = Permissions.ask_user
    local ok, err = pcall(function()
        Config.permission_relay = true
        Permissions.ask_user = function()
            ask_calls = ask_calls + 1
            return { decision = "allow" }
        end
        local out = Permissions.relay(function()
            prev_calls = prev_calls + 1
            return { decision = "deny", guidance = "builtin" }
        end, { tool = "bash" }, ctx)
        lu.assertEquals(prev_calls, 1, "foreground pass-through calls prev")
        lu.assertEquals(ask_calls, 0, "foreground pass-through never opens the relay window")
        lu.assertEquals(out, { decision = "deny", guidance = "builtin" })
        lu.assertEquals(#logs, 0, "foreground pass-through emits no relay log")
        lu.assertEquals(
            Permissions._state.relay_logged,
            false,
            "foreground pass-through does not consume the one-time diagnostic"
        )
    end)
    Config.permission_relay = was_relay
    Permissions.ask_user = was_ask
    _G.maki = nil
    if not ok then
        error(err)
    end
end

function TestPermissions:test_relay_background_logs_once_across_relay_calls()
    Permissions.track("fg-1", { name = "r", kind = "review" })
    Permissions.track("bg-1", { name = "r", kind = "review", background = true })
    local logs = {}
    local function tasks()
        return {
            {
                id = "fg-1",
                session = "chat-7",
                plugin = "project/init.lua",
                name = "r:review",
                status = "idle",
                started_at = 1,
            },
            {
                id = "bg-1",
                session = "chat-7",
                plugin = "project/init.lua",
                name = "r:review",
                status = "idle",
                started_at = 1,
            },
        }
    end
    stub_maki({ task_list = tasks })
    _G.maki.log.info = function(msg)
        logs[#logs + 1] = msg
    end
    local ctx = {
        task_id = function()
            return "bg-1"
        end,
        session_id = function()
            return "chat-7"
        end,
    }
    local prev_calls = 0
    local ask_calls = 0
    local was_relay = Config.permission_relay
    local was_ask = Permissions.ask_user
    local ok, err = pcall(function()
        Config.permission_relay = true
        Permissions.ask_user = function()
            ask_calls = ask_calls + 1
            return nil, Permissions.GUIDANCE_DENY
        end
        local prev = function()
            prev_calls = prev_calls + 1
            return { decision = "allow" }
        end
        local req = { tool = "bash", input = { command = "ls" } }
        local out = Permissions.relay(prev, req, ctx)
        lu.assertEquals(prev_calls, 0, "background call never reaches the built-in prompt")
        lu.assertEquals(ask_calls, 1, "background call reaches the relay window")
        lu.assertEquals(out, { decision = "deny", guidance = Permissions.GUIDANCE_DENY })
        lu.assertEquals(#logs, 1, "first background relay emits one log")
        lu.assertStrContains(logs[1], "permission relay engaged")
        lu.assertStrContains(logs[1], "bg-1")
        lu.assertEquals(Permissions._state.relay_logged, true, "relay log latch set")

        local second_out = Permissions.relay(prev, req, ctx)
        lu.assertEquals(second_out, { decision = "deny", guidance = Permissions.GUIDANCE_DENY })
        lu.assertEquals(prev_calls, 0)
        lu.assertEquals(ask_calls, 2, "second background call still prompts")
        lu.assertEquals(#logs, 1, "second background relay emits no further log")
    end)
    Config.permission_relay = was_relay
    Permissions.ask_user = was_ask
    _G.maki = nil
    if not ok then
        error(err)
    end
end

function TestPermissions:test_adopt_tracks_task_listed_as_background_session()
    local seen_session = nil
    stub_maki({
        task_list = function()
            return {
                { id = "main", name = "main", session = "chat-7", focused = true },
                {
                    id = "sub-bg",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 1,
                },
            }
        end,
        agent_list = function(opts)
            seen_session = opts.session
            return {
                {
                    id = "sub-bg",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 1,
                },
            }
        end,
    })
    local entry = Permissions.adopt("sub-bg", "chat-7")
    lu.assertEquals(seen_session, "chat-7", "caller's session id passed to maki.agent.list")
    lu.assertEquals(entry ~= nil, true, "listed background task is adopted")
    lu.assertEquals(entry.name, "rust-reviewer")
    lu.assertEquals(entry.kind, "review")
    lu.assertEquals(entry.background, true, "adopted entry is marked background")
    lu.assertEquals(Permissions.tracked("sub-bg").background, true)
end

function TestPermissions:test_adopt_refuses_task_absent_from_background_list()
    stub_maki({
        task_list = function()
            return {
                {
                    id = "sub-bg",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 1,
                },
            }
        end,
        agent_list = function()
            return {
                {
                    id = "some-other-session",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "working",
                    started_at = 2,
                },
            }
        end,
    })
    lu.assertEquals(Permissions.adopt("sub-bg", "chat-7"), nil, "task absent from agent.list refused")
    lu.assertEquals(Permissions.tracked("sub-bg"), nil, "refused caller is not tracked")

    -- Empty background list is refused too.
    stub_maki({
        task_list = function()
            return {
                {
                    id = "sub-bg",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 1,
                },
            }
        end,
        agent_list = function()
            return {}
        end,
    })
    lu.assertEquals(Permissions.adopt("sub-bg", "chat-7"), nil)
    lu.assertEquals(Permissions.tracked("sub-bg"), nil)
end

function TestPermissions:test_adopt_fails_closed_when_agent_list_errors_or_is_unavailable()
    local function task_entry()
        return {
            {
                id = "sub-bg",
                session = "chat-7",
                plugin = "project/init.lua",
                name = "rust-reviewer:review",
                status = "idle",
                started_at = 1,
            },
        }
    end

    -- Documented failure return: (nil, err).
    stub_maki({
        task_list = task_entry,
        agent_list = function()
            return nil, "no interactive UI attached"
        end,
    })
    lu.assertEquals(Permissions.adopt("sub-bg", "chat-7"), nil, "error return refused")
    lu.assertEquals(Permissions.tracked("sub-bg"), nil)

    -- A raise from the host call is contained and refused.
    stub_maki({
        task_list = task_entry,
        agent_list = function()
            error("host raised")
        end,
    })
    lu.assertEquals(Permissions.adopt("sub-bg", "chat-7"), nil, "raising agent.list refused")
    lu.assertEquals(Permissions.tracked("sub-bg"), nil)

    -- Malformed response (non-table) is refused.
    stub_maki({
        task_list = task_entry,
        agent_list = function()
            return "not a list"
        end,
    })
    lu.assertEquals(Permissions.adopt("sub-bg", "chat-7"), nil, "non-table response refused")

    -- maki.agent absent.
    stub_maki({
        task_list = task_entry,
        agent_list = nil,
    })
    lu.assertEquals(Permissions.adopt("sub-bg", "chat-7"), nil, "missing maki.agent refused")

    -- No host at all.
    _G.maki = nil
    lu.assertEquals(Permissions.adopt("sub-bg", "chat-7"), nil, "no host refused")
    lu.assertEquals(Permissions.tracked("sub-bg"), nil)
end

function TestPermissions:test_adopt_fails_closed_on_unusable_session_id()
    local agent_calls = 0
    stub_maki({
        task_list = function()
            return {
                {
                    id = "sub-bg",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 1,
                },
            }
        end,
        agent_list = function()
            agent_calls = agent_calls + 1
            return {
                {
                    id = "sub-bg",
                    session = "chat-7",
                    plugin = "project/init.lua",
                    name = "rust-reviewer:review",
                    status = "idle",
                    started_at = 1,
                },
            }
        end,
    })
    for _, bad in ipairs({ "nil", "empty", "number", "table" }) do
        local session_id
        if bad == "empty" then
            session_id = ""
        elseif bad == "number" then
            session_id = 42
        elseif bad == "table" then
            session_id = {}
        end
        lu.assertEquals(Permissions.adopt("sub-bg", session_id), nil, "session_id " .. bad .. " refused")
        lu.assertEquals(Permissions.tracked("sub-bg"), nil)
    end
    lu.assertEquals(agent_calls, 0, "unusable session ids never reach maki.agent.list")
end

function TestPermissions:test_identify_passes_session_id_to_adoption()
    local seen_session = nil
    stub_maki({
        task_list = function()
            return {
                {
                    id = "sub-adj",
                    session = "chat-9",
                    plugin = "specialist-subagents",
                    name = "test-engineer:task",
                    status = "idle",
                    started_at = 3,
                },
            }
        end,
        agent_list = function(opts)
            seen_session = opts.session
            return {
                {
                    id = "sub-adj",
                    session = "chat-9",
                    plugin = "specialist-subagents",
                    name = "test-engineer:task",
                    status = "idle",
                    started_at = 3,
                },
            }
        end,
    })
    local entry, key, via, session_id = Permissions.identify({
        task_id = function()
            return "sub-adj"
        end,
        session_id = function()
            return "chat-9"
        end,
    })
    lu.assertEquals(seen_session, "chat-9", "identify forwards the caller's session id")
    lu.assertEquals(entry ~= nil, true)
    lu.assertEquals(entry.name, "test-engineer")
    lu.assertEquals(entry.kind, "task")
    lu.assertEquals(entry.background, true)
    lu.assertEquals(key, "sub-adj", "adopted task id is the tracked table key")
    lu.assertEquals(via, "adopt", "matched via adopt fallback")
    lu.assertEquals(session_id, "chat-9", "caller session id returned")
end

function TestPermissions:test_identify_rejects_main_foreign_and_untracked_callers()
    local agent_calls = 0
    stub_maki({
        task_list = function()
            return {
                { id = "main", name = "main", session = "chat-7", focused = true },
                {
                    id = "sub-foreign",
                    session = "chat-7",
                    plugin = "other-plugin",
                    name = "agent:review",
                    status = "idle",
                    started_at = 1,
                },
            }
        end,
        agent_list = function()
            agent_calls = agent_calls + 1
            return {
                {
                    id = "sub-foreign",
                    session = "chat-7",
                    plugin = "other-plugin",
                    name = "agent:review",
                    status = "idle",
                    started_at = 1,
                },
            }
        end,
    })
    -- Main-session caller: no subagent id.
    local entry, key, via, session_id = Permissions.identify({
        task_id = function()
            return "main"
        end,
        session_id = function()
            return "chat-7"
        end,
    })
    lu.assertEquals(entry, nil, "main-session caller rejected")
    lu.assertEquals(key, nil)
    lu.assertEquals(via, nil)
    lu.assertEquals(session_id, nil)
    lu.assertEquals(
        Permissions.identify({
            task_id = function()
                return nil
            end,
            session_id = function()
                return "chat-7"
            end,
        }),
        nil,
        "caller without a task id rejected"
    )
    -- Foreign plugin's subagent task.
    lu.assertEquals(
        Permissions.identify({
            task_id = function()
                return "sub-foreign"
            end,
            session_id = function()
                return "chat-7"
            end,
        }),
        nil,
        "foreign plugin's subagent rejected"
    )
    -- Untracked caller whose task id is absent from maki.task.list.
    lu.assertEquals(
        Permissions.identify({
            task_id = function()
                return "sub-untracked"
            end,
            session_id = function()
                return "chat-7"
            end,
        }),
        nil,
        "untracked caller rejected"
    )
    lu.assertEquals(agent_calls, 0, "rejected callers never reach maki.agent.list")
end

return TestPermissions
