-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Verdict/finding parsing and caller-facing report text.
--
-- Pure Lua: no maki global, loadable and testable outside the host.
-- Parsing is lenient on formatting (markdown bold, whitespace, case) and
-- strict on tokens: all three canonical verdicts (`approve`,
-- `approve-with-suggestions`, `request-changes`) count as parsed review
-- coverage; a missing or unknown verdict counts as nothing. Only `approve`
-- and `approve-with-suggestions` satisfy the completion gate (once coverage
-- is complete); `request-changes` leaves blocking findings unresolved.

local M = {}

local KNOWN_VERDICTS = {
    approve = "approve",
    approved = "approve",
    ["approve-with-suggestions"] = "approve-with-suggestions",
    ["approve with suggestions"] = "approve-with-suggestions",
    ["approved-with-suggestions"] = "approve-with-suggestions",
    ["approved with suggestions"] = "approve-with-suggestions",
    ["request-changes"] = "request-changes",
    ["request changes"] = "request-changes",
    ["changes-requested"] = "request-changes",
    ["changes requested"] = "request-changes",
}

-- The canonical verdict tokens, derived from the alias map's values. Every
-- canonical verdict needs exactly one user-facing report form; the check below
-- keeps the two lists from drifting apart.
local CANONICAL_VERDICTS = {}
for _, verdict in pairs(KNOWN_VERDICTS) do
    CANONICAL_VERDICTS[verdict] = true
end

-- Multi-word aliases, longest first, so trailing prose after an alias never
-- collapses a longer verdict to a shorter prefix (for example,
-- `approve with suggestions` must not fall back to `approve`).
local VERDICT_PHRASES = {}
for alias in pairs(KNOWN_VERDICTS) do
    if alias:find(" ", 1, true) then
        VERDICT_PHRASES[#VERDICT_PHRASES + 1] = alias
    end
end
table.sort(VERDICT_PHRASES, function(a, b)
    return #a > #b
end)

-- Canonical finding ranks in output order; each has a fixed header label and
-- ID prefix. Only these five labels become severity metadata.
local RANKS = {
    { severity = "blocking", header = "BLOCKING", prefix = "B" },
    { severity = "high", header = "HIGH", prefix = "H" },
    { severity = "medium", header = "MEDIUM", prefix = "M" },
    { severity = "low", header = "LOW", prefix = "L" },
    { severity = "nit", header = "NIT", prefix = "N" },
}

local RANK_BY_HEADER = {}
local RANK_BY_PREFIX = {}
local PREFIX_BY_RANK = {}
for _, rank in ipairs(RANKS) do
    RANK_BY_HEADER[rank.severity] = rank
    RANK_BY_PREFIX[rank.prefix] = rank
    PREFIX_BY_RANK[rank.severity] = rank.prefix
end

-- User-facing report forms for the canonical verdicts, in the order the
-- orchestrator reports them. Each form carries a verdict token, a bold heading
-- label, a summary line, an optional note that follows the summary, the
-- condition that introduces it, and an `include` predicate that selects the
-- RANKS severities for its sections; machine-facing output keeps the
-- kebab-case tokens.
local REPORT_FORMS = {
    {
        verdict = "request-changes",
        heading = "Request Changes",
        summary = "Blocking issues found!",
        condition = "When there are blocking findings and you are not auto-fixing them",
        include = function()
            return true
        end,
    },
    {
        verdict = "approve-with-suggestions",
        heading = "Approve with suggestions",
        summary = "N non-blocking findings.",
        note = "`N` is the total number of findings across all severities.",
        condition = "When there are no blocking findings and at least one non-blocking finding",
        include = function(rank)
            return rank.severity ~= "blocking"
        end,
    },
    {
        verdict = "approve",
        heading = "Approve",
        summary = "No findings.",
        condition = "When there are no findings",
        include = function()
            return false
        end,
    },
}

-- Load-time invariant: the forms and the canonical verdict set must cover each
-- other exactly, so adding a canonical verdict without a report form (or a form
-- for an unknown verdict) fails where the module loads instead of silently
-- dropping the verdict from the reporting guidance.
do
    local seen = {}
    for _, form in ipairs(REPORT_FORMS) do
        if not CANONICAL_VERDICTS[form.verdict] then
            error("report form names an unknown verdict: " .. tostring(form.verdict))
        end
        if seen[form.verdict] then
            error("duplicate report form for verdict: " .. form.verdict)
        end
        seen[form.verdict] = true
    end
    for verdict in pairs(CANONICAL_VERDICTS) do
        if not seen[verdict] then
            error("missing report form for canonical verdict: " .. verdict)
        end
    end
end

-- Renders one report form: the heading, summary line, an optional note, and
-- two example bullets per included severity section. The form's `include`
-- predicate selects sections, and the renderer iterates RANKS, so severity
-- order, `##` headers, and ID prefixes keep one source of truth.
local function render_report_form(form)
    local out = {
        "# `specialist-name` — **" .. form.heading .. "**",
        form.summary,
    }
    if form.note then
        out[#out + 1] = form.note
    end
    for _, rank in ipairs(RANKS) do
        if form.include(rank) then
            out[#out + 1] = ""
            out[#out + 1] = "## " .. rank.header
            out[#out + 1] = string.format("- %s1. …", rank.prefix)
            out[#out + 1] = string.format("- %s2. …", rank.prefix)
        end
    end
    return table.concat(out, "\n")
end

local function strip_markdown(s)
    s = s:gsub("[%*_`#]+", "")
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_blank(line)
    return line:match("^%s*$") ~= nil
end

-- True when the line opens the next report section and therefore ends the
-- current one: "VERDICT: ..." / "SUMMARY: ..." / "FINDINGS: ..." (markdown
-- bold allowed anywhere), the same words as headings where the colon is
-- optional ("### Verdict"), and any other ATX heading.
local function section_marker(line)
    if line:match("^%s*#+") then
        return true
    end
    if
        line:lower():find("verdict%s*:", 1, false)
        or line:lower():find("summary%s*:", 1, false)
        or line:lower():find("findings%s*:", 1, false)
    then
        return true
    end
    return line:match("^%s*#*%s*%**[Vv][Ee][Rr][Dd][Ii][Cc][Tt]%**%s*:?%s*$") ~= nil
        or line:match("^%s*#*%s*%**[Ff][Ii][Nn][Dd][Ii][Nn][Gg][Ss]%**%s*:?%s*$") ~= nil
        or line:match("^%s*#*%s*%**[Ss][Uu][Mm][Mm][Aa][Rr][Yy]%**%s*:?%s*$") ~= nil
end

-- The findings-block opener. Returns any item text found on the opener line
-- after the colon (possibly ""), or nil when the line is not an opener.
local function findings_header(line)
    return line:match("^%s*%**[Ff][Ii][Nn][Dd][Ii][Nn][Gg][Ss]%**%s*:%s*(.-)%s*$")
end

-- Heading-shaped opener ("### Findings", "**FINDINGS**"): the colon is
-- optional when the word is the entire heading.
local function findings_heading(line)
    if line:match("^%s*#*%s*%**[Ff][Ii][Nn][Dd][Ii][Nn][Gg][Ss]%**%s*:?%s*$") then
        return ""
    end
    return nil
end

-- A rank header ("BLOCKING:", "**HIGH:**", and so on). Returns the
-- canonical severity and any inline text after the colon on a known rank;
-- returns nil, rest, true for any other `WORD:` line (header-shaped but an
-- unknown label); returns nil, nil, false when the line is not header-shaped.
-- Unknown labels never become severity metadata.
local function rank_header(line)
    local cleaned = strip_markdown(line)
    local word, rest = cleaned:match("^([%a][%a%-]*)%s*:%s*(.-)$")
    if not word then
        return nil, nil, false
    end
    local rank = RANK_BY_HEADER[word:lower()]
    if not rank then
        return nil, rest, true
    end
    return rank.severity, rest, true
end

-- One finding-shaped line. Returns a table describing the item, or nil when
-- the line is not finding-shaped:
--   { kind = "ranked", id = "B1", severity = "blocking", text = body } for a
--     prefixed ID ("B1. x", "H1 x", "M2) x"); only the five known prefixes
--     become severity metadata.
--   { kind = "numbered", n = 12, text = body } for legacy explicit numbering.
--   { kind = "unnumbered", text = body } for a bullet or bold-anchored item.
local function finding_parts(line)
    local mark, num, body = line:match("^%s*[-*+]?%s*([BHMNLbhmnl])(%d+)[%.%)%:]+%s*(.+)$")
    if not mark then
        mark, num, body = line:match("^%s*[-*+]?%s*([BHMNLbhmnl])(%d+)%s+(.+)$")
    end
    if mark then
        local rank = RANK_BY_PREFIX[mark:upper()]
        return { kind = "ranked", id = rank.prefix .. num, severity = rank.severity, text = body }
    end
    local number, numbered_body = line:match("^%s*%-?%s*(%d+)[%.%)%s]+%s*(.+)$")
    if number then
        return { kind = "numbered", n = tonumber(number), text = numbered_body }
    end
    -- bold-anchored: "**file:line** — text" (optionally bullet-marked); the
    -- anchor stays: like a numbered item, the whole line is the finding, only
    -- markdown markers are stripped downstream
    if line:match("^%s*[-*+]?%s*%*%*[^%*]+%*%*%s*%S") then
        return { kind = "unnumbered", text = line }
    end
    local bullet = line:match("^%s*[-*+]%s+(.-)%s*$")
    if bullet then
        return { kind = "unnumbered", text = bullet }
    end
    return nil
end

-- Map one normalized verdict token to its canonical form, or nil when it
-- is unknown. Multi-word phrases are matched before the first-token
-- fallback so `approve with suggestions` does not collapse to `approve`.
local function match_verdict(token)
    if KNOWN_VERDICTS[token] then
        return KNOWN_VERDICTS[token]
    end
    for _, alias in ipairs(VERDICT_PHRASES) do
        if token:sub(1, #alias) == alias then
            local next_char = token:sub(#alias + 1, #alias + 1)
            if next_char == "" or not next_char:match("[%w%-]") then
                return KNOWN_VERDICTS[alias]
            end
            -- An alias with a rejected continuation is an unknown token; it
            -- must not fall through to a shorter first-token prefix.
            return nil
        end
    end
    local first = token:match("^(%S+)")
    if first and KNOWN_VERDICTS[first] then
        return KNOWN_VERDICTS[first]
    end
    return nil
end

-- Extract the gate verdict from a review report. Scans every line for a
-- `VERDICT:` marker (markdown and leading prose tolerated), normalizes the
-- value, and maps known tokens ("approve", "approve-with-suggestions",
-- "request-changes", and common variants) to their canonical form. Returns
-- the canonical verdict string, or nil when the text holds no VERDICT line
-- or only an unknown token: an unparsable verdict satisfies no review gate.
function M.parse_verdict(text)
    if type(text) ~= "string" then
        return nil
    end
    local verdict
    for line in text:gmatch("[^\r\n]+") do
        local value = line:match("^%s*%**[Vv][Ee][Rr][Dd][Ii][Cc][Tt]%**%s*:%s*(.-)%s*$")
        if value == nil then
            -- also match when the line has leading markdown or prose
            value = line:match("[Vv]%s*[Ee]%s*[Rr]%s*[Dd]%s*[Ii]%s*[Cc]%s*[Tt]%s*%*?%s*:%s*(%S+.-)%s*$")
        end
        if value then
            local token = strip_markdown(value):gsub("%.$", ""):gsub("%s+", " "):lower()
            -- an explicit but unknown token is unparsable, not absent
            verdict = match_verdict(token)
        end
    end
    return verdict
end

-- Extract the summary from a review report. Matches an inline `SUMMARY:`
-- value and any continuation lines; when that value is empty or the word is a
-- bare heading ("### Summary"), collects the lines that follow it. Collection
-- stops at a blank line or section marker. Returns the summary with markdown
-- stripped, or nil when the report has none.
function M.parse_summary(text)
    if type(text) ~= "string" then
        return nil
    end
    local lines = {}
    for line in text:gmatch("[^\r\n]+") do
        lines[#lines + 1] = line
    end
    for i, line in ipairs(lines) do
        local inline = line:match("%**[Ss][Uu][Mm][Mm][Aa][Rr][Yy]%**%s*:%s*(.-)%s*$")
        if inline then
            inline = strip_markdown(inline)
            local buf = {}
            if inline ~= "" then
                buf[#buf + 1] = inline
            end
            -- summary continues on following lines until the next section
            for j = i + 1, #lines do
                local nxt = lines[j]
                if is_blank(nxt) or section_marker(nxt) then
                    break
                end
                buf[#buf + 1] = strip_markdown(nxt)
            end
            if #buf > 0 then
                return table.concat(buf, " ")
            end
        elseif line:match("^%s*#*%s*%**[Ss][Uu][Mm][Mm][Aa][Rr][Yy]%**%s*:?%s*$") then
            -- heading-form summary ("### Summary"); the text below it runs until
            -- the next section opener and never swallows it
            local buf = {}
            for j = i + 1, #lines do
                local nxt = lines[j]
                if is_blank(nxt) or section_marker(nxt) then
                    break
                end
                buf[#buf + 1] = strip_markdown(nxt)
            end
            if #buf > 0 then
                return table.concat(buf, " ")
            end
        end
    end
    return nil
end

-- Extract the findings from a report's FINDINGS section. Accepts rank
-- groups (`BLOCKING:`, `HIGH:`, `MEDIUM:`, `LOW:`, `NIT:`), prefixed rank IDs
-- (`B1.`, `H1`, `M2)`, and so on) as well as legacy explicitly numbered,
-- bullet, and bold-anchored items, inside a block that opens at a `FINDINGS:`
-- line or heading. Returns an ordered list: ranked items are
-- { id, severity, text }, legacy items are { n, text } with n the explicit
-- number when given, else the sequential position. Empty when there is no
-- findings block.
function M.parse_findings(text)
    local findings = {}
    if type(text) ~= "string" then
        return findings
    end
    local lines = {}
    for line in text:gmatch("[^\r\n]+") do
        lines[#lines + 1] = line
    end
    local in_block = false
    local at_blank = false
    local current_rank = nil
    local rank_counts = {}
    local n = 0

    local function next_rank_id(severity)
        local count = (rank_counts[severity] or 0) + 1
        rank_counts[severity] = count
        return PREFIX_BY_RANK[severity] .. count
    end

    local function add_item(item, inherited_severity)
        n = n + 1
        local text = strip_markdown(item.text)
        if item.kind == "ranked" then
            local severity = item.severity
            local id_num = tonumber(item.id:sub(2)) or 0
            if id_num > (rank_counts[severity] or 0) then
                rank_counts[severity] = id_num
            end
            findings[#findings + 1] = { id = item.id, severity = severity, text = text }
        elseif inherited_severity then
            findings[#findings + 1] = {
                id = next_rank_id(inherited_severity),
                severity = inherited_severity,
                text = text,
            }
        else
            findings[#findings + 1] = { n = item.n or n, text = text }
        end
    end

    for _, line in ipairs(lines) do
        local rest = findings_header(line) or findings_heading(line)
        if rest then
            in_block = true
            at_blank = false
            current_rank = nil
            rank_counts = {}
            n = 0
            -- a finding may share the opener line: "FINDINGS: 1. something"
            local item = finding_parts(strip_markdown(rest))
            if item then
                add_item(item, nil)
            end
        elseif in_block then
            if is_blank(line) then
                -- soft separator: the block resumes for a following finding-shaped
                -- line or a rank header, otherwise it closes
                at_blank = true
            else
                local item = finding_parts(line)
                if item then
                    -- a finding that quotes a section word ("1. must end with
                    -- VERDICT:") matches the item shapes first and must not close the
                    -- block
                    add_item(item, current_rank)
                    at_blank = false
                else
                    local severity, header_rest, header_shaped = rank_header(line)
                    if severity then
                        -- group headers are part of the findings block and do not
                        -- close it, even after a blank line
                        current_rank = severity
                        at_blank = false
                        if header_rest and header_rest ~= "" then
                            local inline = finding_parts(header_rest)
                            if inline then
                                add_item(inline, severity)
                            else
                                add_item({ kind = "unnumbered", text = header_rest }, severity)
                            end
                        end
                    elseif section_marker(line) then
                        in_block = false
                        current_rank = nil
                    elseif at_blank then
                        -- a non-blank line after a blank closes the block only when it
                        -- is neither finding-shaped, nor a rank header, nor a section
                        -- marker
                        in_block = false
                        current_rank = nil
                    elseif header_shaped then
                        -- header-shaped but not a known rank: end the previous
                        -- group's rank inheritance while the block stays open
                        current_rank = nil
                    end
                    -- without a preceding blank the block stays open: a prose line
                    -- directly after a finding does not close it
                end
            end
        end
    end
    return findings
end

-- Parse a review report. Unparsable tails degrade to raw text; this never
-- raises on model output.
function M.parse_review(text)
    local parsed = {
        verdict = M.parse_verdict(text),
        findings = M.parse_findings(text),
        summary = M.parse_summary(text),
        raw = text,
    }
    parsed.known = parsed.verdict ~= nil
    return parsed
end

-- ---------------------------------------------------------------------------
-- Report formatting
-- ---------------------------------------------------------------------------

-- Token cost as "X.Xk in / Y.Yk out", or nil when no counts are known.
local function fmt_tokens(r)
    if not r.tokens then
        return nil
    end
    local parts = {}
    if r.tokens.input then
        parts[#parts + 1] = string.format("%.1fk in", r.tokens.input / 1000)
    end
    if r.tokens.output then
        parts[#parts + 1] = string.format("%.1fk out", r.tokens.output / 1000)
    end
    if #parts == 0 then
        return nil
    end
    return table.concat(parts, " / ")
end

-- A duration in ms as a short human string: ms below one second, else
-- seconds with one decimal.
local function fmt_duration(ms)
    if not ms then
        return nil
    end
    if ms < 1000 then
        return string.format("%dms", ms)
    end
    return string.format("%.1fs", ms / 1000)
end

-- First line of one target's section: "== name (kind) -- state", the state
-- being the verdict for a finished review.
local function target_header(r)
    local head = string.format("== %s (%s)", r.specialist, r.kind or "?")
    local state = r.status
    if r.status == "done" and r.kind == "review" then
        state = r.verdict or "unparsed verdict"
    end
    return string.format("%s -- %s", head, state)
end

-- Bound on how many scope file paths render into reviewer-facing text
-- (briefs, per-target reports); anything past it collapses into the count
-- suffix so a large files-basis scope cannot blow up prompt or report size.
local RENDER_SCOPE_LIMIT = 200

-- Render a scope's file list: at most RENDER_SCOPE_LIMIT paths, then an
-- honest count suffix. Returns the rendered paths (strings) and the suffix
-- ("" when nothing was dropped); call sites format — the brief wants one
-- path per line, the report a joined line.
function M.render_scope_files(paths)
    local n = #paths
    local shown = {}
    for i = 1, math.min(n, RENDER_SCOPE_LIMIT) do
        shown[#shown + 1] = tostring(paths[i])
    end
    local suffix = ""
    if n > RENDER_SCOPE_LIMIT then
        suffix = string.format("... and %d more file(s) (total %d)", n - RENDER_SCOPE_LIMIT, n)
    end
    return shown, suffix
end

-- True when a finding row carries a canonical severity and text and is
-- therefore rendered as part of a canonical ranked group.
local function is_canonical_ranked(f)
    return type(f) == "table"
        and type(f.severity) == "string"
        and PREFIX_BY_RANK[f.severity] ~= nil
        and type(f.text) == "string"
end

-- One target's caller-facing section.
function M.format_target(r)
    local out = { target_header(r) }
    if r.error then
        out[#out + 1] = "Error: " .. r.error
    end
    if r.scope_files and #r.scope_files > 0 then
        local paths, more = M.render_scope_files(r.scope_files)
        local line = "Files: " .. table.concat(paths, ", ")
        if more ~= "" then
            line = line .. ", " .. more
        end
        out[#out + 1] = line
    end
    if r.claims and #r.claims > 0 then
        out[#out + 1] = "Claims: " .. table.concat(r.claims, ", ")
    end
    if r.summary then
        out[#out + 1] = "Summary: " .. r.summary
    end
    if r.findings and #r.findings > 0 then
        out[#out + 1] = "Findings:"
        local has_ranked = false
        for _, f in ipairs(r.findings) do
            if is_canonical_ranked(f) then
                has_ranked = true
                break
            end
        end
        if has_ranked then
            -- Group in canonical order and number each group from 1: rank
            -- labels and output IDs come from the canonical table, never from
            -- model-written header or ID text.
            for _, rank in ipairs(RANKS) do
                local group = {}
                for _, f in ipairs(r.findings) do
                    if is_canonical_ranked(f) and f.severity == rank.severity then
                        group[#group + 1] = f.text
                    end
                end
                if #group > 0 then
                    out[#out + 1] = rank.header .. ":"
                    for i, text in ipairs(group) do
                        out[#out + 1] = string.format("%s%d. %s", rank.prefix, i, text)
                    end
                end
            end
        end
        -- Remaining rows (legacy or non-canonical severity) render in the legacy
        -- numbered form: no unknown severity label or model-written ID is printed.
        local legacy_n = 0
        for _, f in ipairs(r.findings) do
            if type(f) == "table" and type(f.text) == "string" and not is_canonical_ranked(f) then
                legacy_n = legacy_n + 1
                local n = tonumber(f.n) or legacy_n
                out[#out + 1] = string.format(" %d. %s", n, f.text)
            end
        end
    elseif
        r.kind == "review"
        and r.status == "done"
        and (not r.verdict or (not r.summary and not next(r.findings or {})))
    then
        out[#out + 1] = "Note: report tail was unparsable or only partially parsed; raw review text follows."
        out[#out + 1] = (r.raw or ""):gsub("%s+$", "")
    end
    local cost_bits = {}
    local tk = fmt_tokens(r)
    if tk then
        cost_bits[#cost_bits + 1] = tk
    end
    local dur = fmt_duration(r.duration_ms)
    if dur then
        cost_bits[#cost_bits + 1] = dur
    end
    if #cost_bits > 0 then
        out[#out + 1] = "Cost: " .. table.concat(cost_bits, ", ")
    end
    for _, w in ipairs(r.warnings or {}) do
        out[#out + 1] = "Warning: " .. w
    end
    return table.concat(out, "\n")
end

-- Aggregated report over a fan-out. `results` is the ordered per-target list.
function M.format_aggregate(results)
    local ok_count, fail_count = 0, 0
    local tot_in, tot_out, tot_ms = 0, 0, 0
    local warnings = {}
    local seen_warnings = {}
    for _, r in ipairs(results) do
        if r.status == "done" then
            ok_count = ok_count + 1
            if r.tokens then
                tot_in = tot_in + (r.tokens.input or 0)
                tot_out = tot_out + (r.tokens.output or 0)
            end
            tot_ms = tot_ms + (r.duration_ms or 0)
        elseif r.status == "refused" or r.status == "failed" or r.status == "cancelled" then
            fail_count = fail_count + 1
        end
        for _, w in ipairs(r.warnings or {}) do
            if not seen_warnings[w] then
                seen_warnings[w] = true
                warnings[#warnings + 1] = w
            end
        end
    end
    local head = string.format(
        "Specialist delegation: %d target(s), %d completed, %d not completed",
        #results,
        ok_count,
        fail_count
    )
    local tot = fmt_tokens({ tokens = { input = tot_in, output = tot_out } })
    if tot then
        head = head .. " | total " .. tot .. ", " .. fmt_duration(tot_ms)
    end
    local out = { head, "" }
    for i, r in ipairs(results) do
        if i > 1 then
            out[#out + 1] = ""
        end
        out[#out + 1] = M.format_target(r)
    end
    if #warnings > 0 then
        out[#out + 1] = ""
        out[#out + 1] = "Warnings (" .. #warnings .. "):"
        for _, w in ipairs(warnings) do
            out[#out + 1] = " - " .. w
        end
    end
    return table.concat(out, "\n")
end

-- Review coverage audit: computed coverage table plus UNCOVERED list.
-- `coverage` is an ordered list of rows. A row either carries `reviewers`
-- (the per-path list of { specialist, verdict } entries collected by the
-- coverage audit, newest first) or the legacy singular fields
-- { path, specialist, verdict }.
-- `uncovered` is a list of { path, suggestions }. `suggestions` is an
-- optional list of { specialist, glob } candidates; all candidates render in
-- one `[suggested: ...]` bracket, and the bracket is omitted when the list
-- is nil or empty.
function M.format_coverage(coverage, uncovered)
    local out = {}
    if coverage and #coverage > 0 then
        out[#out + 1] = "Review coverage:"
        for _, c in ipairs(coverage) do
            local specialists, verdicts = {}, {}
            if c.reviewers then
                for _, e in ipairs(c.reviewers) do
                    specialists[#specialists + 1] = e.specialist or "-"
                    verdicts[#verdicts + 1] = e.verdict or "unparsed"
                end
            else
                specialists[1] = c.specialist or "-"
                -- no reviewer for this path at all, not a review that failed to
                -- parse
                verdicts[1] = c.verdict or "UNREVIEWED"
            end
            out[#out + 1] =
                string.format(" %-46s %-24s %s", c.path, table.concat(specialists, ", "), table.concat(verdicts, ", "))
        end
    end
    if uncovered and #uncovered > 0 then
        out[#out + 1] = "UNCOVERED (changed files no dispatched scope covered):"
        for _, u in ipairs(uncovered) do
            local line = " " .. u.path
            if u.suggestions and #u.suggestions > 0 then
                local parts = {}
                for _, s in ipairs(u.suggestions) do
                    parts[#parts + 1] = string.format("%s matches %s", s.specialist, s.glob)
                end
                line = line .. "  [suggested: " .. table.concat(parts, ", ") .. "]"
            end
            out[#out + 1] = line
        end
    end
    return table.concat(out, "\n")
end

-- Returns copies of the canonical finding ranks in output order. Callers
-- that render the severity order or ID prefixes use this list so `RANKS`
-- stays the single source.
function M.ranks()
    local out = {}
    for i, rank in ipairs(RANKS) do
        out[i] = { severity = rank.severity, header = rank.header, prefix = rank.prefix }
    end
    return out
end

-- Returns the canonical review-reporting instruction shared by the
-- `tool_usage` prompt hint and the aggregate report footer. `REPORT_FORMS`
-- supplies the forms in reporting order; `render_report_form` selects each
-- form's sections with its `include` predicate and renders them from `RANKS`,
-- which supplies severity order, `##` headers, and ID prefixes.
function M.reporting_guidance()
    local out = {
        "Report review findings per specialist: replace `specialist-name` with the specialist's name, "
            .. "report only remaining findings, state separately which findings you fixed, keep each finding's "
            .. "ID, cited location (`file:line`), and text in its bullet, and omit a severity section when it "
            .. "has no findings.",
    }
    for _, form in ipairs(REPORT_FORMS) do
        out[#out + 1] = string.format("%s (the verdict is `%s`), report:", form.condition, form.verdict)
        out[#out + 1] = render_report_form(form)
    end
    out[#out + 1] = "Keep the verdict unchanged: the heading always follows the report's canonical verdict, "
        .. "and only the count of remaining findings changes. A missing or unknown verdict has no heading; "
        .. "report it as unparsed verdict, and it satisfies no gate."
    out[#out + 1] = "A satisfied gate ends automatic review for that chunk of work: after addressing findings "
        .. "from a review that satisfied the gate, report the fixes and do not dispatch another review unless "
        .. "the user asks for one or a new substantial chunk of work is complete."
    return table.concat(out, "\n")
end

-- Footer appended to a completed review aggregate, so the orchestrator's
-- user-facing reporting format arrives with the results. Returns "" unless
-- `results` contains a completed review, and returns at most one footer per
-- aggregate regardless of how many review targets completed. The block
-- includes its leading blank line so callers can append it directly.
function M.reporting_footer(results)
    for _, r in ipairs(results or {}) do
        if r.kind == "review" and r.status == "done" then
            return "\n\nReporting review findings to the user:\n" .. M.reporting_guidance()
        end
    end
    return ""
end

-- Background dispatch receipt: returned by the tool call immediately, while
-- the fan-out runs in a spawned task. `targets` lists the dispatchable
-- targets cleared for the run by the synchronous validation pass; `refused`
-- lists targets rejected there (they never open a session).
function M.format_receipt(dispatch_id, targets, refused)
    local names = {}
    for _, t in ipairs(targets) do
        names[#names + 1] = tostring(t.specialist) .. "(" .. tostring(t.kind or "?") .. ")"
    end
    local out = {
        string.format(
            "Background dispatch %s started: %d specialist(s): %s.",
            dispatch_id,
            #targets,
            table.concat(names, ", ")
        ),
        "Results arrive as a message when the dispatch completes; do not re-dispatch.",
        'delegate { action = "status", dispatch = "'
            .. dispatch_id
            .. '" } checks progress; '
            .. 'action = "message" / "stop" reach the running specialists.',
    }
    for _, r in ipairs(refused or {}) do
        out[#out + 1] = "Refused at validation: " .. r.specialist .. " -- " .. tostring(r.error)
    end
    return table.concat(out, "\n")
end

-- `action = "status"` over running dispatches (oldest first).
function M.format_status(entries, now_t)
    if not entries or #entries == 0 then
        return "No running specialist dispatches."
    end
    local out = { string.format("Running specialist dispatches: %d", #entries) }
    for _, e in ipairs(entries) do
        local elapsed = now_t and e.started_at and math.max(0, now_t - e.started_at) or nil
        local head = string.format(
            " %s (%s%s",
            e.id,
            e.background and "background, " or "",
            elapsed and (elapsed .. "s") or "elapsed ?"
        )
        local parts = {}
        for _, t in ipairs(e.targets) do
            parts[#parts + 1] = string.format("%s(%s) %s", t.specialist, t.kind or "?", t.status or "?")
        end
        out[#out + 1] = head .. "): " .. table.concat(parts, ", ")
    end
    return table.concat(out, "\n")
end

-- `action = "message" | "stop"` result: per-specialist outcome rows.
-- A row: { dispatch, specialist, kind, ok, detail }.
function M.format_action_result(action, rows)
    local verb = action == "message" and "Message" or "Stop"
    local ok_n, fail_n = 0, 0
    local out = {}
    for _, r in ipairs(rows or {}) do
        if r.ok then
            ok_n = ok_n + 1
        else
            fail_n = fail_n + 1
        end
        out[#out + 1] = string.format(
            " - %s %s(%s): %s",
            r.dispatch,
            r.specialist,
            r.kind or "?",
            r.ok and tostring(r.detail) or "refused (" .. tostring(r.detail) .. ")"
        )
    end
    local head = string.format("%s result: %d delivered, %d not delivered", verb, ok_n, fail_n)
    if #out == 0 then
        return head .. " (no matched specialist sessions)"
    end
    return head .. "\n" .. table.concat(out, "\n")
end

return M
