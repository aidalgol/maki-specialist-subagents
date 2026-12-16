-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Specialist discovery: glob the two config roots, pcall(require) each
-- definition module, validate, merge (project overrides global by name), and
-- resolve instruction bodies.
--
-- Trust stance: specialist definition modules are config code, the same
-- trust class as any plugin maki loads. Loading goes through require from
-- the config-dir `lua/specialists/` trees; maki sandboxes require per config
-- dir, so when this plugin does not live in the same config dir as the
-- definitions, loading falls back to reading those same two documented roots
-- with maki.fs.read and compiling them with loadstring. Nothing is ever
-- loaded from a path outside `lua/specialists/` in either config root, and
-- no model-controlled input ever reaches the loader.

local M = {}

-- Tolerant require: dotted name first; the file-relative sibling covers
-- loaders that refuse dotted names (Luau-style require-by-string, maki's
-- per-config-dir sandbox).
local ok_compat, Compat = pcall(require, "specialist_subagents.compat")
if not ok_compat or type(Compat) ~= "table" then
    Compat = require("./compat")
end

local Spec = Compat.require("specialist_subagents.spec", "./spec")

local CATALOG_TTL = 5 -- seconds

-- Host presence: discovery is host-bound end to end (paths, fs, env), so
-- every entry point asserts before touching the maki global.
local function require_maki()
    if type(maki) ~= "table" or type(maki.fs) ~= "table" then
        error("specialist discovery requires the maki host", 2)
    end
end

-- pcall(require) a definition module and classify the failure:
-- "not_found" when the host reports a missing module (the caller then
-- re-reads the file directly), else the error text verbatim.
local function try_require(module_name)
    local ok, result = pcall(require, module_name)
    if ok then
        return result, nil
    end
    local msg = tostring(result)
    -- Lua 5.1-5.5 say `module 'x' not found:`; maki's sandboxed require may
    -- phrase it without the quotes. A false match is harmless: the caller
    -- re-reads the file and reports the real error.
    if msg:find("module not found", 1, true) or msg:match("module '[^']*' not found") then
        return nil, "not_found"
    end
    return nil, msg
end

-- Classify a host error text as "plain missing file" versus a real
-- failure. The host renders ENOENT as "No such file or directory"
-- (capitalised), so match case-insensitively; anything else is a real error
-- and must not be mistaken for a missing file. Used by the registry
-- scan-failure branch's missing-dir check.
function M.read_error_is_missing(msg)
    local lowered = tostring(msg):lower()
    return lowered:find("not found", 1, true) ~= nil or lowered:find("no such", 1, true) ~= nil
end

-- ---------------------------------------------------------------------------
-- maki-backed plumbing
-- ---------------------------------------------------------------------------

-- Load a definition file without require: read it with maki.fs.read,
-- compile it with loadstring, and run it. Returns (result, nil), or
-- (nil, error) when the file is unreadable, syntactically invalid, or
-- raises while running.
local function load_module_file(path)
    local ok, text = pcall(function()
        return maki.fs.read(path)
    end)
    if not ok or type(text) ~= "string" then
        return nil, "unreadable: " .. path
    end
    local chunk, err = loadstring(text, "@" .. path)
    if not chunk then
        return nil, "syntax error in " .. path .. ": " .. tostring(err)
    end
    local ok_run, result = pcall(chunk)
    if not ok_run then
        return nil, "error in " .. path .. ": " .. tostring(result)
    end
    return result, nil
end

-- The two specialist config roots for a project cwd: `.maki` in the
-- project and the user's config dir globally. Each root carries `lua`
-- (definition modules) and `bodies` (instruction files) paths. Returns
-- (roots, nil), or (nil, error) when the host path helpers fail.
function M.roots(cwd)
    require_maki()
    local ok, roots_or_err = pcall(function()
        local project_cfg = maki.fs.joinpath(maki.fs.normalize(cwd), ".maki")
        local global_cfg = maki.env.config_dir() or maki.fs.joinpath(maki.uv.os_homedir(), ".config", "maki")
        return {
            project = {
                lua = maki.fs.joinpath(project_cfg, "lua", "specialists"),
                bodies = maki.fs.joinpath(project_cfg, "specialists"),
            },
            global = {
                lua = maki.fs.joinpath(global_cfg, "lua", "specialists"),
                bodies = maki.fs.joinpath(global_cfg, "specialists"),
            },
        }
    end)
    if not ok or type(roots_or_err) ~= "table" then
        return nil, "cannot resolve the specialist config roots: " .. tostring(roots_or_err)
    end
    return roots_or_err, nil
end

local function valid_stem(stem)
    return type(stem) == "string" and stem:match("^[A-Za-z_][A-Za-z0-9_]*$") ~= nil
end

-- True when the error text is a Lua "attempt to yield" failure: the maki
-- host stopped the handler mid-call because the context cannot yield
-- (local tool handlers), not because a definition is broken. The match is
-- intentionally case-insensitive: the documented failure text is a plain
-- substring match, and lowercasing widens the acceptance without changing
-- the outcome on the documented lowercase text.
function M.is_host_yield_error(msg)
    return type(msg) == "string" and msg:lower():find("attempt to yield", 1, true) ~= nil
end

-- Discover specialists for a project cwd. Returns (catalog, warnings, errors)
-- where catalog maps name -> normalized spec with `.source` (root kind +
-- path). `errors` are fatal: the plugin refuses to dispatch while any
-- exist (invalid or unloadable definitions, and any scan failure other
-- than a plainly missing directory). `warnings` stay non-fatal
-- (definition warnings, duplicate names).
function M.discover(cwd)
    local roots, roots_err = M.roots(cwd)
    if not roots then
        -- fail closed: unresolved roots mean no specialist can be trusted
        -- to load, so discovery reports a fatal error
        return {}, {}, { tostring(roots_err) }
    end
    local catalog = {}
    local warnings = {}
    local errors = {}

    local function scan(root_kind, root, module_prefix)
        -- maki 0.7.4 invokes local_tools handlers with a synchronous
        -- Function::call (maki-lua/src/api/agent.rs, call_local_tool, 2217-2226;
        -- registered tools use call_async, api/tool.rs:1471), so the yielding
        -- maki.fs.glob below raises when the handler runs in a nested-delegation
        -- context. The classifier in the error branch below tells that host
        -- limitation apart from a real scan failure.
        -- See CONTRIBUTING.md's "Nested delegation" section for the host context.
        local ok_glob, files, gerr = pcall(maki.fs.glob, "*.lua", { path = root, gitignore = false })
        if not ok_glob then
            files, gerr = nil, files
        end
        if not files then
            -- A missing directory is a normal, empty root, so the shared,
            -- case-insensitive classifier decides instead of matching the
            -- host's error text inline.
            if gerr and M.read_error_is_missing(gerr) then
                return
            end
            if M.is_host_yield_error(gerr) then
                errors[#errors + 1] = root_kind
                    .. " specialists scan failed: maki host limitation ("
                    .. tostring(gerr)
                    .. '): the handler running this scan cannot yield (maki local_tools handlers are invoked without a resumable coroutine), so nested dispatch cannot run here — this is not a broken definition; see CONTRIBUTING.md "Nested delegation".'
            else
                -- fail closed: a scan that failed for any other reason must
                -- not look like "no specialists found"
                errors[#errors + 1] = root_kind .. " specialists scan failed: " .. tostring(gerr)
            end
            return
        end
        table.sort(files)
        for _, path in ipairs(files) do
            local stem = path:match("([^/]+)%.lua$")
            if not valid_stem(stem) then
                errors[#errors + 1] =
                    string.format("%s: module stem must be a valid require path (letters, digits, underscores)", path)
            else
                local def, load_err
                if module_prefix then
                    def, load_err = try_require(module_prefix .. stem)
                    if load_err == "not_found" then
                        -- plugin lives in a different config dir than this root
                        def, load_err = load_module_file(path)
                    end
                else
                    def, load_err = load_module_file(path)
                end
                if not def then
                    errors[#errors + 1] = string.format("%s: %s", path, tostring(load_err))
                else
                    local norm, verr, vwarns = Spec.validate(def)
                    for _, w in ipairs(vwarns or {}) do
                        warnings[#warnings + 1] = path .. ": " .. w
                    end
                    if not norm then
                        errors[#errors + 1] = string.format("%s: %s", path, verr)
                    else
                        if catalog[norm.name] then
                            warnings[#warnings + 1] =
                                string.format("specialist %q defined more than once; %s wins", norm.name, path)
                        end
                        norm.source = { root = root_kind, path = path }
                        catalog[norm.name] = norm
                    end
                end
            end
        end
    end

    scan("global", roots.global.lua, "specialists.")
    scan("project", roots.project.lua, "specialists.")

    return catalog, warnings, errors
end

-- Cached catalog; the prompt hint rebuilds it when older than the TTL.
-- Returns (catalog, warnings, errors); see discover().
function M.catalog(cwd, force_refresh)
    M._cache = M._cache or {}
    local cached = M._cache[cwd]
    local now = os.time()
    if force_refresh or not cached or now - cached.at > CATALOG_TTL then
        local cat, warns, errs = M.discover(cwd)
        M._cache[cwd] = { at = now, catalog = cat, warnings = warns, errors = errs }
        cached = M._cache[cwd]
    end
    return cached.catalog, cached.warnings, cached.errors
end

-- One specialist's normalized spec from the cached catalog, together
-- with the discovery diagnostics that produced it. Returns
-- (spec, nil, warnings) on success, (nil, nil, warnings) when the
-- catalog is healthy but the name is unknown, and (nil, errors,
-- warnings) when discovery failed -- a broken definition must not look
-- like an unknown name. `errors` is one joined error string, not a list.
function M.get(cwd, name)
    local catalog, warnings, errors = M.catalog(cwd)
    if errors and #errors > 0 then
        -- discovery failed: the name must not silently read as "unknown
        -- specialist"
        return nil, table.concat(errors, "\n  - "), warnings
    end
    return catalog[name], nil, warnings
end

-- Read a specialist's instruction body file: `spec.instructions` (default
-- "<name>.md") looked up in the project root first, then the global
-- root. Returns (body, nil, path), or (nil, error) when neither root
-- has the file.
function M.read_body(cwd, spec)
    local roots, roots_err = M.roots(cwd)
    if not roots then
        return nil, tostring(roots_err)
    end
    local fname = spec.instructions or (spec.name .. ".md")
    for _, root in ipairs({ roots.project.bodies, roots.global.bodies }) do
        local path = maki.fs.joinpath(root, fname)
        local ok, text = pcall(function()
            return maki.fs.read(path)
        end)
        if ok and type(text) == "string" then
            return text, nil, path
        end
    end
    return nil,
        string.format(
            "instruction body %q not found (looked in %s and %s)",
            fname,
            roots.project.bodies,
            roots.global.bodies
        )
end

-- One-line catalog summary for prompts and /specialists.
function M.summarize(catalog)
    local names = {}
    for name in pairs(catalog) do
        names[#names + 1] = name
    end
    table.sort(names)
    local out = {}
    for _, name in ipairs(names) do
        local s = catalog[name]
        out[#out + 1] = string.format("- %s (%s): %s", s.name, s.type, s.description)
    end
    return table.concat(out, "\n")
end

return M
