-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Git plumbing for review snapshots. All process execution goes through
-- maki.fn.jobstart with fixed argv arrays (never shell strings) and a git
-- subcommand allowlist; derived paths are always passed after `--` and
-- rejected when they start with a dash or contain `..` segments. This channel
-- runs unprompted on the plugin's own `run` grant, so it stays git-only,
-- permanently.

local M = {}

-- ---------------------------------------------------------------------------
-- Pure helpers (unit-tested without maki)
-- ---------------------------------------------------------------------------

-- Parse `git status --porcelain -z --untracked-files=all` output. Returns
-- entries { path, untracked } sorted by path (both sides of renames included).
function M.parse_porcelain(ztext)
    local entries = {}
    if not ztext or ztext == "" then
        return entries
    end
    local fields = {}
    local pos = 1
    while pos <= #ztext do
        local nul = ztext:find("\0", pos, true)
        if not nul then
            fields[#fields + 1] = ztext:sub(pos)
            break
        end
        fields[#fields + 1] = ztext:sub(pos, nul - 1)
        pos = nul + 1
    end
    for _, field in ipairs(fields) do
        if #field > 3 and field:byte(3) == 32 then
            local status = field:sub(1, 2)
            local path = field:sub(4)
            local untracked = status:sub(1, 1) == "?"
            entries[#entries + 1] = { path = path, untracked = untracked }
            if status:find("[RC]") then
                -- rename/copy pairs continue with the original path in the next field
                entries[#entries].paired = true
            end
        elseif #field > 0 then
            -- the rename/copy source belongs to the previous entry
            entries[#entries + 1] = { path = field, untracked = false }
        end
    end
    table.sort(entries, function(a, b)
        return a.path < b.path
    end)
    return entries
end

-- Pure validation of a model-supplied relative path: dash rejection and
-- `..`-segment rejection before any git or fs use. Returns (relpath, error).
function M.validate_relpath(raw)
    if type(raw) ~= "string" or raw == "" then
        return nil, "path must be a non-empty string"
    end
    if raw:sub(1, 1) == "-" then
        return nil, "path must not start with a dash: " .. raw
    end
    local rel = raw:gsub("\\", "/")
    rel = rel:gsub("^%./", "")
    for seg in rel:gmatch("[^/]+") do
        if seg == ".." then
            return nil, "path escapes the project root: " .. raw
        end
    end
    if rel == "" then
        return nil, "path is empty after normalization: " .. raw
    end
    return rel, nil
end

-- Glob matching for scope filters, claims, and review.files hints.
-- `**` crosses directory separators, `*` and `?` do not. All characters
-- except `*`, `?`, and `**` match literally.
function M.glob_match(pattern, path)
    if type(pattern) ~= "string" or type(path) ~= "string" then
        return false
    end
    local out = {}
    local i = 1
    while i <= #pattern do
        local c = pattern:sub(i, i)
        if pattern:sub(i, i + 1) == "**" then
            out[#out + 1] = ".*"
            i = i + 2
            if pattern:sub(i, i) == "/" then
                i = i + 1
            end
        elseif c == "*" then
            out[#out + 1] = "[^/]*"
            i = i + 1
        elseif c == "?" then
            out[#out + 1] = "[^/]"
            i = i + 1
        else
            out[#out + 1] = c:match("^[%w_ ]$") and c or ("%" .. c)
            i = i + 1
        end
    end
    local ok, matched = pcall(function()
        return path:match("^" .. table.concat(out) .. "$") ~= nil
    end)
    return ok and matched or false
end

-- Filter a list of paths by glob patterns (nil or empty keeps everything).
function M.filter_by_globs(paths, globs)
    if not globs or #globs == 0 then
        return paths
    end
    local out = {}
    for _, path in ipairs(paths) do
        for _, g in ipairs(globs) do
            if M.glob_match(g, path) then
                out[#out + 1] = path
                break
            end
        end
    end
    return out
end

-- Every catalog specialist whose `review.files` hints match `path`, as a
-- list of { specialist, glob } entries sorted by specialist name; each
-- specialist contributes its first matching glob at most once. Returns an
-- empty list when no hint matches. Catalog entries are validated registry
-- definitions, so `name` and `review.files` are present.
function M.suggest_for_path(catalog, path)
    local matches = {}
    for key, spec in pairs(catalog or {}) do
        for _, g in ipairs(spec.review.files or {}) do
            if M.glob_match(g, path) then
                matches[#matches + 1] = { key = key, specialist = spec.name, glob = g }
                break
            end
        end
    end
    table.sort(matches, function(a, b)
        if a.specialist ~= b.specialist then
            return a.specialist < b.specialist
        end
        return a.key < b.key
    end)
    local out = {}
    for _, m in ipairs(matches) do
        out[#out + 1] = { specialist = m.specialist, glob = m.glob }
    end
    return out
end

-- ---------------------------------------------------------------------------
-- maki-backed plumbing
-- ---------------------------------------------------------------------------

-- Normalize a model-supplied path against the project root and reject
-- traversal. Returns (absolute path, error, project-relative path).
function M.sanitize_path(project_root, raw)
    local rel, err = M.validate_relpath(raw)
    if not rel then
        return nil, err
    end
    local root = maki.fs.normalize(project_root)
    local abs = maki.fs.normalize(maki.fs.joinpath(root, rel))
    return abs, nil, rel
end

local GIT_SUBCOMMANDS = {
    status = true,
    diff = true,
    ["rev-parse"] = true,
}

local function require_maki()
    if not maki or not maki.fn or not maki.fn.jobstart then
        error("git plumbing requires the maki host", 2)
    end
end

-- Fixed argv, git subcommand allowlist, `--` before derived paths.
function M.run_git(cwd, args, timeout_ms)
    require_maki()
    if type(args) ~= "table" or #args == 0 then
        return nil, "git args must be a non-empty array"
    end
    if not GIT_SUBCOMMANDS[args[1]] then
        return nil, "git subcommand not allowed: " .. tostring(args[1])
    end
    local argv = { "git", "-C", cwd }
    for _, a in ipairs(args) do
        argv[#argv + 1] = a
    end
    local id, err = maki.fn.jobstart(argv, { cwd = cwd, tail = 0 })
    if not id then
        return nil, err
    end
    local res, wait_err = maki.fn.jobwait(id, timeout_ms or 30000)
    maki.fn.jobforget(id)
    if not res then
        return nil, wait_err
    end
    if res.exit_code ~= 0 then
        local msg = (res.stderr or ""):gsub("%s+$", "")
        if msg == "" then
            msg = "exit code " .. tostring(res.exit_code)
        end
        return nil, msg
    end
    return res.stdout or "", nil
end

-- Whether `cwd` sits inside a git work tree. Returns (bool, err): err is
-- set when the rev-parse itself failed (including the plain not-a-repo
-- case, which also reports false).
function M.is_git_repo(cwd)
    local out, err = M.run_git(cwd, { "rev-parse", "--is-inside-work-tree" })
    return out ~= nil and out:find("true", 1, true) ~= nil, err
end

-- The HEAD commit id of `cwd`, whitespace-trimmed; (nil, err) when HEAD
-- is unavailable (empty repo, not a repo).
function M.base_oid(cwd)
    local out, err = M.run_git(cwd, { "rev-parse", "HEAD" })
    if not out then
        return nil, err
    end
    return (out:gsub("%s+$", ""))
end

-- The changed files of `cwd` as parse_porcelain entries (both sides of
-- renames included); (nil, err) when the status call fails.
function M.changed_files(cwd)
    local out, err = M.run_git(cwd, {
        "status",
        "--porcelain",
        "-z",
        "--untracked-files=all",
    })
    if not out then
        return nil, err
    end
    return M.parse_porcelain(out)
end

-- The `git diff HEAD -- <relpath>` text for one file. Returns
-- (diff, nil), or (nil, error) when the path is rejected or the diff
-- call fails.
function M.file_diff(cwd, relpath)
    local rel, err = M.validate_relpath(relpath)
    if not rel then
        return nil, err
    end
    return M.run_git(cwd, { "diff", "HEAD", "--", rel })
end

-- Full snapshot for a review scope: the changed files in `cwd`, or every
-- globbed file in a non-git directory. Returns
-- { base_oid, files = { { path, untracked } }, git = bool }.
function M.changed_snapshot(cwd)
    local snap = { base_oid = nil, files = {}, git = false }
    local is_git, repo_err = M.is_git_repo(cwd)
    snap.git = is_git == true
    if not is_git and repo_err and not tostring(repo_err):find("not a git repository", 1, true) then
        -- a repo check that fails for a reason other than the plain
        -- not-a-repo case degrades the whole snapshot to a directory glob;
        -- record why instead of degrading silently
        pcall(function()
            maki.log.warn("specialist-subagents: git repo check failed: " .. tostring(repo_err))
        end)
    end
    if is_git then
        local oid, oerr = M.base_oid(cwd)
        if not oid then
            pcall(function()
                maki.log.warn(
                    "specialist-subagents: HEAD unavailable ("
                        .. tostring(oerr)
                        .. "); diff selection uses no base commit"
                )
            end)
        end
        snap.base_oid = oid
    end
    local changed = nil
    if is_git then
        local ch, cerr = M.changed_files(cwd)
        if not ch then
            pcall(function()
                maki.log.warn(
                    "specialist-subagents: git status failed ("
                        .. tostring(cerr)
                        .. "); falling back to a directory glob"
                )
            end)
            snap.git = false
        else
            changed = ch
        end
    end
    local candidates = changed
    if not candidates then
        local ok_glob, globbed, gerr = pcall(maki.fs.glob, "**/*", { path = cwd, gitignore = true, limit = 2000 })
        local err_text = ok_glob and gerr or globbed
        if not ok_glob then
            globbed = nil
        end
        if not globbed then
            pcall(function()
                maki.log.warn("specialist-subagents: file glob failed: " .. tostring(err_text))
            end)
            globbed = {}
        end
        candidates = globbed
        table.sort(candidates, function(a, b)
            return a < b
        end)
    end
    for _, entry in ipairs(candidates) do
        local path, untracked
        if type(entry) == "table" then
            path, untracked = entry.path, entry.untracked
        else
            path, untracked = entry, true
        end
        local abs, aerr, rel = M.sanitize_path(cwd, path)
        if not abs then
            -- a rejected path silently dropping out of the review set would
            -- hide a traversal attempt
            pcall(function()
                maki.log.warn("specialist-subagents: snapshot path rejected: " .. tostring(aerr))
            end)
        else
            snap.files[#snap.files + 1] = { path = rel or path, untracked = untracked }
        end
    end
    return snap
end

return M
