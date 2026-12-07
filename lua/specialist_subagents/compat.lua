-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Tolerant module loading, shared by every specialist_subagents module.
--
-- Inside maki, sibling modules load by dotted name
-- ("specialist_subagents.config"). A Luau-style loader that resolves
-- require-by-string relative to the requiring file refuses dotted names
-- and needs the sibling path ("./config") instead; maki's sandboxed
-- require does too when the module lives outside this plugin's own config
-- dir. require() tries the dotted name first and falls back to
-- the sibling path verbatim -- never a composition of the two, which can
-- only ever be an unresolvable module name. The plain-Lua spec suite
-- resolves the dotted form through spec/run.lua's package.path; the
-- sibling branch is driven there only through the injected reqfn.
--
-- reqfn is injectable so specs can drive both paths without a real host.

local M = {}

-- Load a sibling module: try the dotted name first, fall back to
-- `sibling` verbatim when the dotted require fails. `reqfn` defaults to
-- the global require and is injectable so specs can drive both paths
-- without a real host. Returns the module table.
function M.require(dotted, sibling, reqfn)
    reqfn = reqfn or require
    local ok, mod = pcall(reqfn, dotted)
    if ok and mod then
        return mod
    end
    return reqfn(sibling)
end

return M
