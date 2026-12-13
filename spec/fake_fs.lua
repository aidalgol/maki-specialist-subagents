-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Shared fake maki.fs helpers for specs that stub maki.fs.normalize and
-- maki.fs.joinpath. Purely string-based, like maki.fs.normalize ("does not
-- touch the filesystem"); the fake paths in the specs are absolute, so this
-- only collapses `.` and `..` segments.

local M = {}

function M.normalize(path)
    local parts = {}
    for seg in tostring(path):gmatch("[^/]+") do
        if seg == ".." then
            if #parts > 0 then
                table.remove(parts)
            end
        elseif seg ~= "." then
            parts[#parts + 1] = seg
        end
    end
    return "/" .. table.concat(parts, "/")
end

function M.joinpath(...)
    local parts = {}
    for i = 1, select("#", ...) do
        local seg = select(i, ...)
        if type(seg) == "string" and seg ~= "" then
            if #parts > 0 then
                seg = seg:gsub("^/+", "")
            end
            seg = seg:gsub("/+$", "")
            parts[#parts + 1] = seg
        end
    end
    return table.concat(parts, "/")
end

return M
