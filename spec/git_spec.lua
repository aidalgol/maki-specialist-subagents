-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- git.lua pure half: porcelain parsing, glob matching, path checks.

local lu = require("luaunit")

local TestGit = {}
local Git = require("specialist_subagents.git")

function TestGit:test_parse_porcelain_modified_untracked_staged()
    local entries = Git.parse_porcelain("M  lua/a.lua\0?? notes.md\0A  spec/new.lua\0")
    lu.assertEquals(#entries, 3)
    lu.assertEquals(entries[1].path, "lua/a.lua")
    lu.assertEquals(entries[1].untracked, false)
    lu.assertEquals(entries[2].path, "notes.md")
    lu.assertEquals(entries[2].untracked, true)
    lu.assertEquals(entries[3].path, "spec/new.lua")
    lu.assertEquals(entries[3].untracked, false)
end

function TestGit:test_parse_porcelain_renames_contribute_both_paths()
    local entries = Git.parse_porcelain("R  new.lua\0old.lua\0")
    lu.assertEquals(#entries, 2)
    local paths = {}
    for _, e in ipairs(entries) do
        paths[e.path] = true
    end
    lu.assertTrue(paths["new.lua"] and paths["old.lua"])
end

function TestGit:test_parse_porcelain_empty_and_unsorted_input()
    lu.assertEquals(#Git.parse_porcelain(""), 0)
    lu.assertEquals(#Git.parse_porcelain(nil), 0)
    local entries = Git.parse_porcelain("M  z.lua\0M  a.lua\0")
    lu.assertEquals(entries[1].path, "a.lua", "sorted output")
end

function TestGit:test_glob_match_crosses_separators_does_not()
    lu.assertTrue(Git.glob_match("**/*.lua", "a/b/c.lua"))
    lu.assertTrue(Git.glob_match("**/*.lua", "c.lua"))
    lu.assertEquals(Git.glob_match("*/*.lua", "a/b/c.lua"), false)
    lu.assertTrue(Git.glob_match("*/*.lua", "a/b.lua"))
    lu.assertTrue(Git.glob_match("spec/**", "spec/x/y.lua"))
    lu.assertTrue(Git.glob_match("spec/**", "spec/y.lua"))
    lu.assertEquals(Git.glob_match("spec/**", "specs/x.lua"), false, "no partial segment match")
    lu.assertTrue(Git.glob_match("?.lua", "a.lua"))
    lu.assertEquals(Git.glob_match("?.lua", "ab.lua"), false)
end

function TestGit:test_glob_match_regex_metacharacters_in_patterns_are_literal()
    lu.assertTrue(Git.glob_match("a-b.lua", "a-b.lua"))
    lu.assertTrue(Git.glob_match("x(1).lua", "x(1).lua"))
    lu.assertEquals(Git.glob_match("a(b).lua", "aab).lua"), false)
end

function TestGit:test_glob_match_dot_is_literal()
    lu.assertEquals(Git.glob_match(".github/**", "xgithub/foo"), false)
    lu.assertTrue(Git.glob_match(".github/**", ".github/workflows/ci.yml"))
    lu.assertTrue(Git.glob_match("a.lua", "a.lua"))
    lu.assertEquals(Git.glob_match("a.lua", "axlua"), false)
end

function TestGit:test_validate_relpath_traversal_dashes_backslashes()
    lu.assertEquals(Git.validate_relpath("lua/a.lua"), "lua/a.lua")
    lu.assertEquals(Git.validate_relpath("./lua/a.lua"), "lua/a.lua")
    lu.assertEquals(Git.validate_relpath("a\\b.lua"), "a/b.lua")
    lu.assertEquals(Git.validate_relpath("../escape"), nil)
    lu.assertEquals(Git.validate_relpath("a/../../b"), nil)
    lu.assertEquals(Git.validate_relpath("-flag"), nil)
    lu.assertEquals(Git.validate_relpath(""), nil)
    lu.assertEquals(Git.validate_relpath(42), nil)
end

-- Regression: file_diff's rejected-path half. The documented contract is
-- (nil, error) when validate_relpath rejects the path: a refused path must
-- never come back as a diff value. Before this fix, the code returned "",
-- which callers read as a genuinely-read empty diff. Only the rejection
-- half is under test here: the happy path runs the real `git diff` through
-- run_git (maki.fn.jobstart) against a live host, which a spec never has;
-- these cases pin what the pure validate_relpath gate returns on refusal.
function TestGit:test_file_diff_rejected_paths_return_error_not_empty_diff()
    local cases = { "../escape", "-flag", "" }
    for i, relpath in ipairs(cases) do
        local diff, err = Git.file_diff("/tmp/repo", relpath)
        lu.assertEquals(
            diff,
            nil,
            "case " .. i .. " [" .. tostring(relpath) .. "]: a rejected path must not come back as a diff value"
        )
        lu.assertTrue(err ~= nil, "case " .. i .. ": a rejected path reports its error, not an empty diff")
    end
end

function TestGit:test_filter_by_globs_nil_keeps_everything()
    lu.assertEquals(#Git.filter_by_globs({ "a.lua", "b.md" }, nil), 2)
    lu.assertEquals(Git.filter_by_globs({ "a.lua", "b.md" }, { "**/*.lua" }), { "a.lua" })
end

function TestGit:test_suggest_for_path_returns_all_matching_specialists_sorted()
    local catalog = {
        ["technical-writer"] = { name = "technical-writer", review = { files = { "**/*.md" } } },
        ["ci-security-engineer"] = { name = "ci-security-engineer", review = { files = { ".github/**" } } },
    }
    local expected = {
        { specialist = "ci-security-engineer", glob = ".github/**" },
        { specialist = "technical-writer", glob = "**/*.md" },
    }
    lu.assertEquals(Git.suggest_for_path(catalog, ".github/PULL_REQUEST_TEMPLATE.md"), expected)
    local reversed = {
        ["ci-security-engineer"] = catalog["ci-security-engineer"],
        ["technical-writer"] = catalog["technical-writer"],
    }
    lu.assertEquals(
        Git.suggest_for_path(reversed, ".github/PULL_REQUEST_TEMPLATE.md"),
        expected,
        "insertion order does not change the sorted result"
    )
end

function TestGit:test_suggest_for_path_no_match_returns_empty_list()
    local catalog = {
        ["lua-code-reviewer"] = { name = "lua-code-reviewer", review = { files = { "lua/**/*.lua" } } },
        ["technical-writer"] = { name = "technical-writer", review = { files = { "**/*.md" } } },
    }
    lu.assertEquals(Git.suggest_for_path(catalog, "x.unknown"), {})
end

function TestGit:test_suggest_for_path_one_candidate_per_specialist()
    local catalog = {
        ["technical-writer"] = {
            name = "technical-writer",
            review = { files = { "docs/**", "**/*.md", "README.md" } },
        },
    }
    lu.assertEquals(Git.suggest_for_path(catalog, "docs/guide.md"), {
        { specialist = "technical-writer", glob = "docs/**" },
    })
end

function TestGit:test_suggest_for_path_handles_missing_catalog()
    lu.assertEquals(Git.suggest_for_path(nil, "a.lua"), {})
end

return TestGit
