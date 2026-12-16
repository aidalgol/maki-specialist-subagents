-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Registry pure core: discovery. discover() is host-bound at runtime; here
-- it runs against a documented maki stub (in-memory fs, env, uv, log) so its
-- documented contract is unit-tested: healthy merges and project-wins
-- duplicates, broken and warn-only definitions, the scan-failure branches
-- (fail closed, missing root, yield limitation), plus Registry.get,
-- read_body and summarize. The yield-failure and missing-file classifiers are
-- covered too. The CONTRIBUTING.md manual checklists cover the yield
-- limitation and the read-denial case; the rest is unit-tested here.

local lu = require("luaunit")

local TestRegistry = {}
local Registry = require("specialist_subagents.registry")
local FakeFs = require("fake_fs")
local normalize, joinpath = FakeFs.normalize, FakeFs.joinpath

-- A fake host layout. The stub provides only documented maki behavior:
-- ordinary fallible calls return (nil, err) pairs ("Fallible operations
-- return (value, err) pairs and never throw"); fs.glob returns absolute
-- paths under opts.path. The yield-limitation case is the documented
-- exception: the host raises mid-call (see the CONTRIBUTING.md root-cause
-- note), so the stub raises for that text only.
local HOME = "/home/tester"
local GLOBAL_CFG = HOME .. "/.config/maki"
local CWD = "/work/proj"
local PROJECT_CFG = CWD .. "/.maki"

local GLOBAL_LUA = GLOBAL_CFG .. "/lua/specialists"
local GLOBAL_BODIES = GLOBAL_CFG .. "/specialists"
local PROJECT_LUA = PROJECT_CFG .. "/lua/specialists"
local PROJECT_BODIES = PROJECT_CFG .. "/specialists"

-- Build the stub host. `files` maps absolute path -> text; `glob_fail` maps
-- a scan root -> the error text maki.fs.glob reports for that root. The
-- yield-limitation text raises (the documented host behavior); every other
-- failure returns (nil, err). Discovery pcalls each scan, so a raise is how
-- the yield case reaches it.
local function make_maki(files, glob_fail)
    glob_fail = glob_fail or {}
    return {
        fs = {
            read = function(path)
                local text = files[path]
                if text ~= nil then
                    return text, nil
                end
                return nil, "No such file or directory (os error 2)"
            end,
            glob = function(_, opts)
                local root = opts and opts.path
                if glob_fail[root] then
                    local err = glob_fail[root]
                    if err:find("attempt to yield", 1, true) then
                        error(err, 0)
                    end
                    return nil, err
                end
                local out = {}
                local prefix = root .. "/"
                for path in pairs(files) do
                    if path:sub(1, #prefix) == prefix then
                        local base = path:sub(#prefix + 1)
                        if not base:find("/", 1, true) and base:match("%.lua$") then
                            out[#out + 1] = path
                        end
                    end
                end
                return out, nil
            end,
            joinpath = joinpath,
            normalize = normalize,
        },
        env = {
            config_dir = function()
                return GLOBAL_CFG
            end,
        },
        uv = {
            os_homedir = function()
                return HOME
            end,
        },
        log = {
            warn = function(msg) end,
            debug = function(msg) end,
        },
        -- Discovery never touches maki.json; the empty table keeps the stub
        -- shaped like the documented host surface.
        json = {},
    }
end

-- Run fn with the stub host installed, then restore the hostless globals.
-- `loadstring` is a Lua 5.1-era global the plugin's file loader relies on;
-- the host (Luau) provides it, so the plain-Lua test shims it from `load`.
local function with_host(files, glob_fail, fn)
    local saved_maki = _G.maki
    local saved_loadstring = _G.loadstring
    _G.maki = make_maki(files, glob_fail)
    if _G.loadstring == nil then
        _G.loadstring = load
    end
    local ok, err = pcall(fn)
    _G.maki = saved_maki
    _G.loadstring = saved_loadstring
    if not ok then
        error(err, 0)
    end
end

-- A healthy definition module's source, as `load_module_file` reads it.
local function def(name, type_, description, extra)
    local fields = {
        string.format("name = %q", name),
        string.format("type = %q", type_),
        string.format("description = %q", description),
    }
    for _, line in ipairs(extra or {}) do
        fields[#fields + 1] = line
    end
    return "return { " .. table.concat(fields, ", ") .. " }\n"
end

function TestRegistry:setUp()
    Registry._cache = nil
    _G.maki = nil
end

function TestRegistry:tearDown()
    Registry._cache = nil
    _G.maki = nil
end

function TestRegistry:test_is_host_yield_error_accepts_both_boundary_texts()
    -- mlua/Luau's wording, the one maki's host actually raises.
    lu.assertTrue(Registry.is_host_yield_error("attempt to yield across metamethod/C-call boundary"))
    -- Plain Lua 5.2+ spells the same failure without the metamethod.
    lu.assertTrue(Registry.is_host_yield_error("attempt to yield across a C-call boundary"))
end

-- The documented yield failure text is a plain substring match; the
-- classifier lowercases, so a capitalised rendering is accepted too.
function TestRegistry:test_is_host_yield_error_accepts_capitalised_boundary_text()
    lu.assertTrue(Registry.is_host_yield_error("Attempt to yield across metamethod/C-call boundary"))
end

-- Negative case: the classifier must not over-match. A nil or a plain
-- denial is a real scan error, and treating it as a host limitation would
-- mask a genuine failure behind "not a broken definition".
function TestRegistry:test_is_host_yield_error_rejects_nil_empty_and_unrelated_texts()
    lu.assertFalse(Registry.is_host_yield_error(nil))
    lu.assertFalse(Registry.is_host_yield_error(""))
    lu.assertFalse(Registry.is_host_yield_error("permission denied"))
end

-- read_error_is_missing classifies a host error text as "plain missing
-- file" versus a real failure for the scan-failure branch: a plain missing
-- directory is the quiet empty-root case, while anything else is a real
-- failure. The host renders ENOENT capitalised ("No such file or
-- directory"), so the match is case-insensitive.
function TestRegistry:test_read_error_is_missing_matches_host_enoent_casing()
    lu.assertIsTrue(Registry.read_error_is_missing("No such file or directory (os error 2)"))
    lu.assertIsTrue(Registry.read_error_is_missing("no such file or directory"))
    lu.assertIsTrue(Registry.read_error_is_missing("file not found: /x/specialists"))
    lu.assertIsTrue(Registry.read_error_is_missing("Not Found"))
end

-- Negative case: a real read failure must not be mistaken for a missing
-- directory, or the scan-failure branch would hide it behind an empty root.
function TestRegistry:test_read_error_is_missing_rejects_real_read_failures()
    lu.assertIsFalse(Registry.read_error_is_missing("Permission denied (os error 13)"))
    lu.assertIsFalse(Registry.read_error_is_missing("is a directory"))
    lu.assertIsFalse(Registry.read_error_is_missing("file exceeds the 1048576-byte read limit"))
    lu.assertIsFalse(Registry.read_error_is_missing(""))
    lu.assertIsFalse(Registry.read_error_is_missing(nil))
end

-- Healthy global + project roots are both discovered, and a name defined in
-- both resolves to the project definition with a duplicate warning.
function TestRegistry:test_discover_healthy_roots_merge_and_project_wins_duplicate()
    local files = {
        [GLOBAL_LUA .. "/shared.lua"] = def("shared", "review", "Global shared"),
        [GLOBAL_LUA .. "/global_only.lua"] = def("global-only", "implementation", "Global only"),
        [PROJECT_LUA .. "/shared.lua"] = def("shared", "implementation", "Project shared"),
        [PROJECT_LUA .. "/proj_only.lua"] = def("proj-only", "review", "Project only"),
    }
    with_host(files, nil, function()
        local catalog, warnings, errors = Registry.discover(CWD)
        lu.assertEquals(#errors, 0, "both healthy roots discover without errors")
        lu.assertNotNil(catalog["shared"])
        lu.assertNotNil(catalog["global-only"])
        lu.assertNotNil(catalog["proj-only"])
        lu.assertEquals(catalog["shared"].description, "Project shared", "the project definition wins the name")
        lu.assertEquals(catalog["shared"].source.root, "project")
        lu.assertEquals(catalog["global-only"].source.root, "global")

        local dupe
        for _, warning in ipairs(warnings) do
            if warning:find("defined more than once", 1, true) then
                dupe = warning
            end
        end
        lu.assertNotNil(dupe, "the duplicate name is surfaced as a warning")
        lu.assertStrContains(dupe, 'specialist "shared"')
        lu.assertStrContains(dupe, PROJECT_LUA .. "/shared.lua wins")
    end)
end

-- A syntax-broken definition is a fatal error naming the file and the reason.
function TestRegistry:test_discover_syntax_error_names_file_and_reason()
    local path = PROJECT_LUA .. "/broken.lua"
    local files = { [path] = "return {\n" }
    with_host(files, nil, function()
        local _, _, errors = Registry.discover(CWD)
        lu.assertEquals(#errors, 1)
        lu.assertStrContains(errors[1], "syntax error in " .. path)
    end)
end

-- An invalid `type` is fatal and names both the file and the rule.
function TestRegistry:test_discover_invalid_type_names_file_and_rule()
    local path = PROJECT_LUA .. "/bogus.lua"
    local files = { [path] = def("bogus", "bogus", "Bad type") }
    with_host(files, nil, function()
        local _, _, errors = Registry.discover(CWD)
        lu.assertEquals(#errors, 1)
        lu.assertStrContains(errors[1], path)
        lu.assertStrContains(errors[1], 'type must be "review" or "implementation"')
    end)
end

-- Warn-only definition: an ignored model.tier is surfaced, and the
-- definition still loads.
function TestRegistry:test_discover_warn_only_definition_still_loads()
    local path = PROJECT_LUA .. "/warn_only.lua"
    local files = {
        [path] = def("warn-only", "review", "Warn only", {
            'model = { tier = "strong", spec = "synthetic/x" }',
        }),
    }
    with_host(files, nil, function()
        local catalog, warnings, errors = Registry.discover(CWD)
        lu.assertEquals(#errors, 0)
        lu.assertNotNil(catalog["warn-only"], "a warning does not block the load")
        local found = false
        for _, warning in ipairs(warnings) do
            if warning:find("model.tier", 1, true) and warning:find("ignored", 1, true) then
                found = true
            end
        end
        lu.assertTrue(found, "the ignored model.tier warning is surfaced")
    end)
end

-- An unsupported file stem (hyphen) is a fatal error naming the path and the
-- stem rule.
function TestRegistry:test_discover_unsupported_glob_stem_names_path_and_rule()
    local path = PROJECT_LUA .. "/my-reviewer.lua"
    local files = { [path] = def("my-reviewer", "review", "Hyphen stem") }
    with_host(files, nil, function()
        local _, _, errors = Registry.discover(CWD)
        lu.assertEquals(#errors, 1)
        lu.assertStrContains(errors[1], path)
        lu.assertStrContains(errors[1], "module stem must be a valid require path")
    end)
end

-- A scan failure that is not a missing directory is fatal and names the root.
function TestRegistry:test_discover_glob_failure_is_fatal_and_names_the_root()
    local files = { [GLOBAL_LUA .. "/global_only.lua"] = def("global-only", "review", "Global") }
    with_host(files, { [PROJECT_LUA] = "Permission denied (os error 13)" }, function()
        local catalog, _, errors = Registry.discover(CWD)
        lu.assertEquals(#errors, 1)
        lu.assertEquals(errors[1], "project specialists scan failed: Permission denied (os error 13)")
        lu.assertNotNil(catalog["global-only"], "the healthy root still contributes its catalog")
    end)
end

-- A plainly missing global directory is the quiet, empty-root case.
function TestRegistry:test_discover_missing_global_root_stays_quiet()
    local files = { [PROJECT_LUA .. "/proj_only.lua"] = def("proj-only", "review", "Project") }
    with_host(files, { [GLOBAL_LUA] = "no such file or directory (os error 2)" }, function()
        local catalog, _, errors = Registry.discover(CWD)
        lu.assertEquals(#errors, 0, "a missing root is not an error")
        lu.assertNotNil(catalog["proj-only"], "the project root still loads")
    end)
end

-- The host can render ENOENT capitalised; the missing-dir classifier is
-- case-insensitive, so this is the same quiet, empty-root case.
function TestRegistry:test_discover_missing_global_root_stays_quiet_capitalised()
    local files = { [PROJECT_LUA .. "/proj_only.lua"] = def("proj-only", "review", "Project") }
    with_host(files, { [GLOBAL_LUA] = "No such file or directory (os error 2)" }, function()
        local catalog, _, errors = Registry.discover(CWD)
        lu.assertEquals(#errors, 0, "a missing root is not an error")
        lu.assertNotNil(catalog["proj-only"], "the project root still loads")
    end)
end

-- The shared classifier also matches "not found"; a missing root rendered
-- that way stays the quiet, empty-root case.
function TestRegistry:test_discover_missing_global_root_stays_quiet_not_found_variant()
    local files = { [PROJECT_LUA .. "/proj_only.lua"] = def("proj-only", "review", "Project") }
    with_host(files, { [GLOBAL_LUA] = "Directory not found (os error 2)" }, function()
        local catalog, _, errors = Registry.discover(CWD)
        lu.assertEquals(#errors, 0, "a missing root is not an error")
        lu.assertNotNil(catalog["proj-only"], "the project root still loads")
    end)
end

-- A yield failure is reported through the host-limitation branch, not as a
-- broken definition.
function TestRegistry:test_discover_yield_error_reports_the_host_limitation_branch()
    local files = { [GLOBAL_LUA .. "/global_only.lua"] = def("global-only", "review", "Global") }
    with_host(files, { [PROJECT_LUA] = "attempt to yield across metamethod/C-call boundary" }, function()
        local _, _, errors = Registry.discover(CWD)
        lu.assertEquals(#errors, 1)
        lu.assertStrContains(errors[1], "project specialists scan failed: maki host limitation (")
        lu.assertStrContains(errors[1], "attempt to yield")
    end)
end

-- Global scan fails but the project scan is fine: the error still surfaces
-- through Registry.get, so the healthy-looking catalog is not treated as
-- complete.
function TestRegistry:test_get_surfaces_discovery_errors_even_when_project_loaded()
    local files = { [PROJECT_LUA .. "/proj_only.lua"] = def("proj-only", "review", "Project") }
    with_host(files, { [GLOBAL_LUA] = "Permission denied (os error 13)" }, function()
        local catalog, _, errors = Registry.discover(CWD)
        lu.assertEquals(#errors, 1)
        lu.assertNotNil(catalog["proj-only"], "the project root still loads")

        local spec, gerr = Registry.get(CWD, "proj-only")
        lu.assertNil(spec)
        lu.assertStrContains(gerr, "global specialists scan failed: Permission denied")
        lu.assertNotStrContains(gerr, "unknown specialist")
    end)
end

-- A healthy catalog with an unknown name is (nil spec, nil error): it is not
-- a discovery failure.
function TestRegistry:test_get_unknown_name_in_a_healthy_catalog_is_nil_spec()
    local files = { [PROJECT_LUA .. "/proj_only.lua"] = def("proj-only", "review", "Project") }
    with_host(files, nil, function()
        local spec, err, warnings = Registry.get(CWD, "no_such")
        lu.assertNil(spec)
        lu.assertNil(err, "an unknown name in a healthy catalog is not a discovery error")
        lu.assertEquals(type(warnings), "table")
    end)
end

-- Body resolution: the project root wins, the global root is the fallback,
-- and a missing file names both roots.
function TestRegistry:test_read_body_project_wins_then_global_falls_back_then_missing()
    local fname = "shared.md"
    local project_body = PROJECT_BODIES .. "/" .. fname
    local global_body = GLOBAL_BODIES .. "/" .. fname
    local files = {
        [project_body] = "PROJECT BODY",
        [global_body] = "GLOBAL BODY",
    }
    with_host(files, nil, function()
        local spec = { name = "shared" }
        local text, err, path = Registry.read_body(CWD, spec)
        lu.assertEquals(text, "PROJECT BODY")
        lu.assertNil(err)
        lu.assertEquals(path, project_body)

        files[project_body] = nil
        text, err, path = Registry.read_body(CWD, spec)
        lu.assertEquals(text, "GLOBAL BODY", "the global root is the fallback")
        lu.assertNil(err)
        lu.assertEquals(path, global_body)

        files[global_body] = nil
        local missing, merr = Registry.read_body(CWD, spec)
        lu.assertNil(missing)
        lu.assertStrContains(merr, "not found")
        lu.assertStrContains(merr, PROJECT_BODIES)
        lu.assertStrContains(merr, GLOBAL_BODIES)
    end)
end

-- An explicit instructions file name overrides the default-looking file.
function TestRegistry:test_read_body_honors_an_explicit_instructions_name()
    local global_body = GLOBAL_BODIES .. "/custom.md"
    local files = { [global_body] = "CUSTOM BODY" }
    with_host(files, nil, function()
        local text, err, path = Registry.read_body(CWD, { name = "anything", instructions = "custom.md" })
        lu.assertEquals(text, "CUSTOM BODY")
        lu.assertNil(err)
        lu.assertEquals(path, global_body)
    end)
end

-- Summarize: names sorted, one `- name (type): description` line each.
function TestRegistry:test_summarize_sorted_one_line_per_specialist()
    local catalog = {
        zeta = { name = "zeta", type = "review", description = "Zed" },
        alpha = { name = "alpha", type = "implementation", description = "First" },
    }
    local text = Registry.summarize(catalog)
    lu.assertEquals(text, "- alpha (implementation): First\n- zeta (review): Zed")
end

return TestRegistry
