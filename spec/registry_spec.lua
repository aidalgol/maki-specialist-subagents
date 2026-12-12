-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Registry pure core: the yield-failure classifier. discover() is
-- host-bound end to end; its scan-failure branches are verified against the
-- CONTRIBUTING.md "Nested delegation" checklist (the yield-limitation branch)
-- and "Discovery read denial" checklist (the fail-closed branch, not yet met —
-- see that section's note) rather than a spec double of maki.fs.glob.

local lu = require("luaunit")

local TestRegistry = {}
local Registry = require("specialist_subagents.registry")

function TestRegistry:test_is_host_yield_error_accepts_both_boundary_texts()
    -- mlua/Luau's wording, the one maki's host actually raises.
    lu.assertTrue(Registry.is_host_yield_error("attempt to yield across metamethod/C-call boundary"))
    -- Plain Lua 5.2+ spells the same failure without the metamethod.
    lu.assertTrue(Registry.is_host_yield_error("attempt to yield across a C-call boundary"))
end

-- Negative case: the classifier must not over-match. A nil or a plain
-- denial is a real scan error, and treating it as a host limitation would
-- mask a genuine failure behind "not a broken definition".
function TestRegistry:test_is_host_yield_error_rejects_nil_empty_and_unrelated_texts()
    lu.assertFalse(Registry.is_host_yield_error(nil))
    lu.assertFalse(Registry.is_host_yield_error(""))
    lu.assertFalse(Registry.is_host_yield_error("permission denied"))
end

return TestRegistry
