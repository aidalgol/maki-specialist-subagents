-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Verdict/finding parsing and report formatting.

local lu = require("luaunit")

local TestReport = {}
local Report = require("specialist_subagents.report")

function TestReport:test_verdict_plain_approve()
    lu.assertEquals(Report.parse_verdict("notes\nVERDICT: approve"), "approve")
end

function TestReport:test_verdict_request_changes_with_markdown_decoration()
    lu.assertEquals(Report.parse_verdict("**VERDICT:** `request-changes`."), "request-changes")
end

function TestReport:test_verdict_request_changes_with_a_space()
    lu.assertEquals(Report.parse_verdict("verdict: Request Changes"), "request-changes")
end

function TestReport:test_verdict_prose_prefix_with_markdown_decoration()
    lu.assertEquals(Report.parse_verdict("Review verdict: **approve**"), "approve")
end

function TestReport:test_verdict_prose_prefix_lowercase()
    lu.assertEquals(Report.parse_verdict("review verdict: approve"), "approve")
end

function TestReport:test_verdict_capitalised_word_mid_line()
    lu.assertEquals(Report.parse_verdict("Final Verdict: request-changes"), "request-changes")
end

function TestReport:test_verdict_unknown_token_is_unparsable()
    lu.assertEquals(Report.parse_verdict("VERDICT: maybe"), nil)
    lu.assertEquals(Report.parse_verdict("VERDICT: approved-ish"), nil)
end

function TestReport:test_verdict_absent_is_nil()
    lu.assertEquals(Report.parse_verdict("looks fine to me"), nil)
end

function TestReport:test_verdict_last_mention_wins()
    lu.assertEquals(Report.parse_verdict("VERDICT: request-changes\n...\nVERDICT: approve"), "approve")
end

function TestReport:test_verdict_non_string_input_never_raises()
    lu.assertEquals(Report.parse_verdict(nil), nil)
    lu.assertEquals(Report.parse_verdict(42), nil)
end

-- The full three-verdict contract: hyphenated and spaced aliases normalize
-- to the canonical tokens the review gate checks.
function TestReport:test_verdict_all_three_canonical_tokens_and_variants()
    local cases = {
        { "VERDICT: approve", "approve" },
        { "VERDICT: approved", "approve" },
        { "VERDICT: approve-with-suggestions", "approve-with-suggestions" },
        { "VERDICT: approve with suggestions", "approve-with-suggestions" },
        { "VERDICT: approved-with-suggestions", "approve-with-suggestions" },
        { "VERDICT: approved with suggestions", "approve-with-suggestions" },
        { "VERDICT: request-changes", "request-changes" },
        { "VERDICT: request changes", "request-changes" },
        { "VERDICT: changes-requested", "request-changes" },
        { "VERDICT: changes requested", "request-changes" },
    }
    for _, case in ipairs(cases) do
        lu.assertEquals(Report.parse_verdict(case[1]), case[2], case[1])
    end
end

-- Regression pin: the longer spaced alias must not collapse to its prefix
-- token `approve`, including when prose follows it on the line.
function TestReport:test_verdict_approve_with_suggestions_never_collapses_to_approve()
    lu.assertEquals(Report.parse_verdict("VERDICT: approve with suggestions"), "approve-with-suggestions")
    lu.assertEquals(Report.parse_verdict("VERDICT: approve with suggestions (minor nits)"), "approve-with-suggestions")
    lu.assertEquals(
        Report.parse_verdict("VERDICT: approve with suggestions because wording only"),
        "approve-with-suggestions"
    )
    lu.assertNotEquals(Report.parse_verdict("VERDICT: approve with suggestions"), "approve")
end

-- Regression pin: punctuation straight after a spaced alias ends the alias,
-- so trailing prose or an exclamation mark never collapses the verdict to
-- its short prefix token.
function TestReport:test_verdict_spaced_alias_before_punctuation()
    lu.assertEquals(
        Report.parse_verdict("VERDICT: approve with suggestions, mostly wording"),
        "approve-with-suggestions"
    )
    lu.assertEquals(Report.parse_verdict("VERDICT: approve with suggestions!"), "approve-with-suggestions")
end

function TestReport:test_verdict_unknown_tokens_are_rejected()
    for _, token in ipairs({
        "maybe",
        "needs-work",
        "suggestions",
        "approved-ish",
        "approve-with-suggestions-extra",
        "approve with suggestions-extra",
    }) do
        lu.assertEquals(Report.parse_verdict("VERDICT: " .. token), nil, token)
    end
end

function TestReport:test_findings_numbered_block()
    local f = Report.parse_findings("FINDINGS:\n1. first\n2. second")
    lu.assertEquals(#f, 2)
    lu.assertEquals(f[1], { n = 1, text = "first" })
    lu.assertEquals(f[2], { n = 2, text = "second" })
end

function TestReport:test_findings_parenthesized_and_dashed_numbers()
    local f = Report.parse_findings("Findings:\n1) alpha\n- 2. beta")
    lu.assertEquals(#f, 2)
    lu.assertEquals(f[1].text, "alpha")
    lu.assertEquals(f[2].text, "beta")
end

function TestReport:test_findings_inline_with_the_header()
    local f = Report.parse_findings("FINDINGS: 1. only one")
    lu.assertEquals(#f, 1)
    lu.assertEquals(f[1].text, "only one")
end

function TestReport:test_findings_block_ends_at_verdict_and_blank_lines()
    local f = Report.parse_findings("FINDINGS:\n1. one\n\nVERDICT: approve")
    lu.assertEquals(#f, 1)
end

function TestReport:test_findings_none()
    lu.assertEquals(#Report.parse_findings("FINDINGS:\nVERDICT: approve"), 0)
    lu.assertEquals(#Report.parse_findings("no findings here"), 0)
end

-- A finding that quotes a section word mid-text must not close the block:
-- the item shape wins over the marker match, so neither that finding nor
-- the ones after it are dropped.
function TestReport:test_findings_quoting_marker_words_do_not_close_block()
    local text = table.concat({
        "FINDINGS:",
        "1. The tail must end with VERDICT: approve",
        "2. second issue",
        "VERDICT: request-changes",
    }, "\n")
    local f = Report.parse_findings(text)
    lu.assertEquals(#f, 2)
    -- strip_markdown drops the markdown characters but keeps the colon
    lu.assertEquals(f[1], { n = 1, text = "The tail must end with VERDICT: approve" })
    lu.assertEquals(f[2], { n = 2, text = "second issue" })
    -- the last line is the real marker, so the verdict survives intact
    lu.assertEquals(Report.parse_review(text).verdict, "request-changes")
end

-- A bold-anchored finding quoting "FINDINGS:" mid-text is stored, not
-- mistaken for the block opener or a terminator.
function TestReport:test_findings_bold_anchor_quoting_marker_word_is_stored()
    local f = Report.parse_findings(table.concat({
        "### Findings",
        "**a:9** — must emit FINDINGS: before VERDICT:",
        "",
        "### Verdict",
        "VERDICT: approve",
    }, "\n"))
    lu.assertEquals(#f, 1)
    lu.assertStrContains(f[1].text, "a:9 — ")
    lu.assertStrContains(f[1].text, "must emit FINDINGS: before")
end

-- Ranked finding contract: group headers and prefixed IDs become
-- { id, severity, text } rows in input order.
function TestReport:test_findings_ranked_group_headers_and_prefixed_ids_parse_to_rows()
    local f = Report.parse_findings(table.concat({
        "SUMMARY: ranked tail",
        "FINDINGS:",
        "BLOCKING:",
        "B1. blocking one",
        "HIGH:",
        "H2 high two",
        "MEDIUM:",
        "M3) medium three",
        "LOW:",
        "L4: low four",
        "NIT:",
        "N5. nit five",
        "VERDICT: request-changes",
    }, "\n"))
    lu.assertEquals(f, {
        { id = "B1", severity = "blocking", text = "blocking one" },
        { id = "H2", severity = "high", text = "high two" },
        { id = "M3", severity = "medium", text = "medium three" },
        { id = "L4", severity = "low", text = "low four" },
        { id = "N5", severity = "nit", text = "nit five" },
    })
end

function TestReport:test_findings_markdown_rank_header_and_lowercase_id_normalize()
    local f = Report.parse_findings(table.concat({
        "FINDINGS:",
        "**HIGH:**",
        "- h2. lower id",
    }, "\n"))
    lu.assertEquals(f, { { id = "H2", severity = "high", text = "lower id" } })
end

-- Unnumbered finding-shaped items under a rank header inherit that rank and
-- take the next generated ID for the group; explicit IDs advance the
-- per-group counter so generated IDs do not collide.
function TestReport:test_findings_unnumbered_items_inherit_group_rank_with_generated_ids()
    local f = Report.parse_findings(table.concat({
        "FINDINGS:",
        "BLOCKING:",
        "B4. explicit blocking",
        "- bullet blocking",
        "**file.lua:1** — bold blocking",
        "1. legacy numbered blocking",
        "HIGH:",
        "- bullet high",
    }, "\n"))
    lu.assertEquals(#f, 5)
    lu.assertEquals(f[1], { id = "B4", severity = "blocking", text = "explicit blocking" })
    lu.assertEquals(f[2], { id = "B5", severity = "blocking", text = "bullet blocking" })
    lu.assertEquals(f[3].id, "B6")
    lu.assertEquals(f[3].severity, "blocking")
    lu.assertStrContains(f[3].text, "file.lua:1")
    lu.assertStrContains(f[3].text, "bold blocking")
    lu.assertEquals(f[4], { id = "B7", severity = "blocking", text = "legacy numbered blocking" })
    lu.assertEquals(f[5], { id = "H1", severity = "high", text = "bullet high" })
end

function TestReport:test_findings_ids_infer_rank_without_group_header()
    local f = Report.parse_findings(table.concat({
        "FINDINGS:",
        "H2. high one",
        "B1. blocking one",
    }, "\n"))
    lu.assertEquals(f, {
        { id = "H2", severity = "high", text = "high one" },
        { id = "B1", severity = "blocking", text = "blocking one" },
    })
end

-- Group headers belong to the findings block and keep it open even after a
-- blank line; a blank only separates prose from the block.
function TestReport:test_findings_rank_headers_do_not_close_block_across_blank_lines()
    local f = Report.parse_findings(table.concat({
        "FINDINGS:",
        "BLOCKING:",
        "B1. first",
        "",
        "HIGH:",
        "H1. second",
        "",
        "- inherited high bullet",
        "LOW:",
        "",
        "L2. third low",
    }, "\n"))
    lu.assertEquals(f, {
        { id = "B1", severity = "blocking", text = "first" },
        { id = "H1", severity = "high", text = "second" },
        { id = "H2", severity = "high", text = "inherited high bullet" },
        { id = "L2", severity = "low", text = "third low" },
    })
end

-- A finding-shaped line wins over section-marker and rank-header matching,
-- so a finding that quotes VERDICT:, HIGH:, or FINDINGS: is stored rather
-- than closing the block.
function TestReport:test_findings_lines_quoting_section_or_rank_words_stay_findings()
    local f = Report.parse_findings(table.concat({
        "FINDINGS:",
        "HIGH:",
        "- must end with VERDICT: approve",
        "H2. must not contain HIGH: header text",
        "**a.lua:9** — quotes FINDINGS: and VERDICT: request-changes",
    }, "\n"))
    lu.assertEquals(#f, 3)
    lu.assertEquals(f[1], { id = "H1", severity = "high", text = "must end with VERDICT: approve" })
    lu.assertEquals(f[2], { id = "H2", severity = "high", text = "must not contain HIGH: header text" })
    lu.assertEquals(f[3].id, "H3")
    lu.assertEquals(f[3].severity, "high")
    lu.assertStrContains(f[3].text, "quotes FINDINGS: and VERDICT: request-changes")
end

-- Unknown rank labels and malformed ID prefixes never gain severity or id
-- metadata: non-finding lines are ignored, legacy shapes still parse.
function TestReport:test_findings_unknown_rank_labels_and_malformed_ids_add_no_metadata()
    local f = Report.parse_findings(table.concat({
        "FINDINGS:",
        "CRITICAL:",
        "C1. unknown label item",
        "X1. unknown prefix",
        "B. missing number",
        "B1x malformed suffix",
        "B1",
        "1. legacy numbered",
        "- legacy bullet",
    }, "\n"))
    lu.assertEquals(f, {
        { n = 1, text = "legacy numbered" },
        { n = 2, text = "legacy bullet" },
    })
    for _, row in ipairs(f) do
        lu.assertNil(row.id)
        lu.assertNil(row.severity)
    end
    for _, line in ipairs({ "X1. x", "B. x", "B1x x", "B1" }) do
        lu.assertEquals(#Report.parse_findings("FINDINGS:\n" .. line), 0, line)
    end
end

-- Regression: an unknown rank header resets group inheritance, so following
-- unnumbered items never inherit the previous group's rank or generated ID.
function TestReport:test_findings_unknown_rank_header_does_not_leak_previous_rank()
    local f = Report.parse_findings(table.concat({
        "FINDINGS:",
        "NIT:",
        "N1. nit item",
        "BLOCKER:",
        "- critical thing",
    }, "\n"))
    lu.assertEquals(f, {
        { id = "N1", severity = "nit", text = "nit item" },
        { n = 2, text = "critical thing" },
    })
    lu.assertNil(f[2].severity)
    lu.assertNil(f[2].id)
end

-- Blank-line behavior around an unknown header-shaped line: without a blank
-- the block stays open with no current rank; after a blank the unknown line
-- closes the block.
function TestReport:test_findings_unknown_header_blank_line_behavior()
    local open = Report.parse_findings(table.concat({
        "FINDINGS:",
        "NIT:",
        "N1. nit item",
        "BLOCKER:",
        "- critical thing",
    }, "\n"))
    lu.assertEquals(#open, 2)

    -- whitespace-only blank line: the line splitter drops zero-length lines
    local closed = Report.parse_findings(table.concat({
        "FINDINGS:",
        "NIT:",
        "N1. nit item",
        " ",
        "BLOCKER:",
        "- critical thing",
    }, "\n"))
    lu.assertEquals(closed, { { id = "N1", severity = "nit", text = "nit item" } })
end

function TestReport:test_summary_inline()
    lu.assertEquals(Report.parse_summary("SUMMARY: all good\nVERDICT: approve"), "all good")
end

function TestReport:test_summary_continues_across_lines_until_a_blank()
    lu.assertEquals(Report.parse_summary("Summary:\nfirst part\nsecond part\n\nFINDINGS:"), "first part second part")
end

function TestReport:test_summary_markdown_stripped()
    lu.assertEquals(Report.parse_summary("**SUMMARY:** **bold** claim"), "bold claim")
end

-- A non-empty inline SUMMARY: value keeps collecting continuation lines
-- until a blank line or section marker, joining them with spaces. This keeps
-- out-of-scope notes that follow the inline summary visible to the
-- orchestrator.
function TestReport:test_summary_inline_value_captures_continuation_until_findings_marker()
    local text = table.concat({
        "SUMMARY: all good",
        "Out of scope: update docs/foo.md; owned by another specialist.",
        "FINDINGS:",
    }, "\n")
    lu.assertEquals(
        Report.parse_summary(text),
        "all good Out of scope: update docs/foo.md; owned by another specialist."
    )
end

function TestReport:test_summary_inline_continuation_stops_at_blank_line()
    local text = table.concat({
        "SUMMARY: all good",
        "more detail",
        "",
        "FINDINGS:",
    }, "\n")
    lu.assertEquals(Report.parse_summary(text), "all good more detail")
end

function TestReport:test_summary_inline_continuation_stops_at_section_markers()
    for _, marker in ipairs({ "FINDINGS:", "VERDICT: approve", "### Findings" }) do
        local text = table.concat({
            "SUMMARY: all good",
            "more detail",
            marker,
            "dropped",
        }, "\n")
        lu.assertEquals(Report.parse_summary(text), "all good more detail", "stops at: " .. marker)
    end
end

function TestReport:test_summary_inline_single_line_preserved_before_section_marker()
    lu.assertEquals(Report.parse_summary("SUMMARY: all good\nFINDINGS:\n1. x"), "all good")
    lu.assertEquals(Report.parse_summary("SUMMARY: all good\nVERDICT: approve"), "all good")
end

function TestReport:test_summary_inline_continuation_remains_visible_through_format_target()
    local p = Report.parse_review(table.concat({
        "SUMMARY: all good",
        "Out of scope: update docs/foo.md; owned by another specialist.",
        "FINDINGS:",
        "VERDICT: approve",
    }, "\n"))
    lu.assertEquals(p.summary, "all good Out of scope: update docs/foo.md; owned by another specialist.")
    local text = Report.format_target({
        specialist = "r",
        kind = "review",
        status = "done",
        verdict = p.verdict,
        findings = p.findings,
        summary = p.summary,
        scope_files = {},
        warnings = {},
    })
    lu.assertStrContains(text, "Summary: all good Out of scope: update docs/foo.md; owned by another specialist.")
end

function TestReport:test_summary_absent()
    lu.assertEquals(Report.parse_summary("nothing"), nil)
end

function TestReport:test_parse_review_full_tail()
    local p = Report.parse_review(table.concat({
        "## Review",
        "The change looks mostly fine.",
        "",
        "SUMMARY: one issue with the guard",
        "FINDINGS:",
        "1. missing error check on read",
        "2. session not closed on error path",
        "VERDICT: request-changes",
    }, "\n"))
    lu.assertEquals(p.known, true)
    lu.assertEquals(p.verdict, "request-changes")
    lu.assertEquals(#p.findings, 2)
    lu.assertEquals(p.summary, "one issue with the guard")
end

function TestReport:test_parse_review_garbage_degrades_to_raw()
    local p = Report.parse_review("this model ignored the contract entirely")
    lu.assertEquals(p.known, false)
    lu.assertEquals(p.verdict, nil)
    lu.assertEquals(p.raw, "this model ignored the contract entirely")
end

function TestReport:test_format_target_review_section_carries_verdict()
    local text = Report.format_target({
        specialist = "scss-reviewer",
        kind = "review",
        status = "done",
        verdict = "approve",
        scope_files = { "a.scss" },
        warnings = {},
        tokens = { input = 1200, output = 300 },
        duration_ms = 45000,
    })
    lu.assertStrContains(text, "scss-reviewer (review) -- approve")
    lu.assertStrContains(text, "Files: a.scss")
    lu.assertStrContains(text, "1.2k in / 0.3k out")
    lu.assertNotStrContains(text, "Chain:", "the per-target report carries no invocation chain line")
end

function TestReport:test_format_target_unparsable_review_surfaces_raw_text()
    local text = Report.format_target({
        specialist = "r",
        kind = "review",
        status = "done",
        scope_files = {},
        warnings = {},
        raw = "no tail at all",
    })
    lu.assertStrContains(text, "unparsed verdict")
    lu.assertStrContains(text, "no tail at all")
end

function TestReport:test_format_aggregate_counts_totals_warning_dedup()
    local text = Report.format_aggregate({
        {
            specialist = "a",
            kind = "review",
            status = "done",
            verdict = "approve",
            tokens = { input = 100, output = 50 },
            duration_ms = 1000,
            warnings = { "w1" },
        },
        {
            specialist = "b",
            kind = "review",
            status = "done",
            verdict = "request-changes",
            tokens = { input = 200, output = 100 },
            duration_ms = 2500,
            warnings = { "w1", "w2" },
        },
        { specialist = "c", kind = "task", status = "refused", error = "nope", warnings = {} },
    })
    lu.assertStrContains(text, "3 target(s), 2 completed, 1 not completed")
    lu.assertStrContains(text, "0.3k in / 0.1k out")
    lu.assertStrContains(text, "Warnings (2):")
    lu.assertStrContains(text, "w2")
end

function TestReport:test_format_coverage_table_and_uncovered_suggestions()
    local text = Report.format_coverage({
        { path = "a.scss", specialist = "scss-reviewer", verdict = "approve" },
    }, {
        {
            path = "src/x.lua",
            suggestions = {
                { specialist = "ci-security-engineer", glob = ".github/**" },
                { specialist = "technical-writer", glob = "**/*.md" },
            },
        },
    })
    lu.assertStrContains(text, "Review coverage:")
    lu.assertStrContains(text, "a.scss")
    lu.assertStrContains(text, "approve")
    lu.assertNotStrContains(text, "CACHED")
    lu.assertStrContains(text, "UNCOVERED")
    lu.assertStrContains(text, "src/x.lua")
    lu.assertStrContains(
        text,
        "  [suggested: ci-security-engineer matches .github/**, technical-writer matches **/*.md]"
    )
end

-- An uncovered row with no candidates, or an empty candidate list, renders no
-- suggested bracket.
function TestReport:test_format_coverage_uncovered_without_suggestions_omits_bracket()
    local text = Report.format_coverage(nil, {
        { path = "src/y.lua", suggestions = {} },
        { path = "src/z.lua" },
    })
    lu.assertStrContains(text, "src/y.lua")
    lu.assertStrContains(text, "src/z.lua")
    lu.assertNotStrContains(text, "suggested:")
    lu.assertNotStrContains(text, "[")
end

function TestReport:test_format_coverage_empty_input_is_empty()
    lu.assertEquals(Report.format_coverage(nil, nil), "")
end

-- Two specialists covering one file render on one row, comma-joined, with
-- each verdict on its own entry. A single-specialist row is unchanged from
-- the legacy format.
function TestReport:test_format_coverage_renders_multi_specialist_rows()
    local text = Report.format_coverage({
        {
            path = "a.lua",
            reviewers = {
                { specialist = "new-reviewer", verdict = "request-changes" },
                { specialist = "old-reviewer", verdict = "approve" },
            },
        },
        { path = "b.lua", reviewers = {
            { specialist = "solo-reviewer", verdict = "approve" },
        } },
    }, nil)
    lu.assertStrContains(text, "new-reviewer, old-reviewer")
    lu.assertStrContains(text, "request-changes, approve")
    lu.assertNotStrContains(text, "CACHED")
    lu.assertStrContains(text, "solo-reviewer")
    lu.assertStrContains(text, "b.lua")
    -- no format change for the single-specialist case
    lu.assertTrue(
        text:find("solo%-reviewer%s+approve\n") ~= nil
            or text:find("solo%-reviewer%s+approve$") ~= nil
            or text:find("solo%-reviewer%s+approve") ~= nil
    )
end

-- Rendering canonicalizes rank headers and IDs from severity and position:
-- input order, model-written IDs, and empty groups never choose the output.
function TestReport:test_format_target_groups_ranked_findings_canonically_and_renumbers()
    local text = Report.format_target({
        specialist = "r",
        kind = "review",
        status = "done",
        verdict = "request-changes",
        findings = {
            { id = "N5", severity = "nit", text = "nit text" },
            { id = "B9", severity = "blocking", text = "first block" },
            { id = "H7", severity = "high", text = "high text" },
            { id = "B12", severity = "blocking", text = "second block" },
            { id = "M9", severity = "medium", text = "medium text" },
            { id = "L8", severity = "low", text = "low text" },
        },
        summary = "s",
        scope_files = {},
        warnings = {},
    })
    local expected_order = {
        "BLOCKING:",
        "B1. first block",
        "B2. second block",
        "HIGH:",
        "H1. high text",
        "MEDIUM:",
        "M1. medium text",
        "LOW:",
        "L1. low text",
        "NIT:",
        "N1. nit text",
    }
    local previous = 0
    for _, line in ipairs(expected_order) do
        local pos = text:find(line, 1, true)
        lu.assertNotNil(pos, "expected output line: " .. line)
        lu.assertTrue(pos > previous, "line out of canonical order: " .. line)
        previous = pos
    end
    for _, model_id in ipairs({ "B9", "B12", "H7", "M9", "L8", "N5" }) do
        lu.assertNotStrContains(text, model_id)
    end
end

function TestReport:test_format_target_omits_empty_ranked_groups()
    local text = Report.format_target({
        specialist = "r",
        kind = "review",
        status = "done",
        verdict = "approve-with-suggestions",
        findings = { { id = "H1", severity = "high", text = "only high" } },
        summary = "s",
        scope_files = {},
        warnings = {},
    })
    lu.assertStrContains(text, "HIGH:\nH1. only high")
    for _, empty in ipairs({ "BLOCKING:", "MEDIUM:", "LOW:", "NIT:" }) do
        lu.assertNotStrContains(text, empty)
    end
end

function TestReport:test_format_target_keeps_legacy_numbered_list_without_ranked_findings()
    local text = Report.format_target({
        specialist = "r",
        kind = "review",
        status = "done",
        verdict = "request-changes",
        findings = {
            { n = 1, text = "legacy one" },
            { n = 2, text = "legacy two" },
        },
        summary = "s",
        scope_files = {},
        warnings = {},
    })
    lu.assertStrContains(text, "\n 1. legacy one\n 2. legacy two")
    for _, header in ipairs({ "BLOCKING:", "HIGH:", "MEDIUM:", "LOW:", "NIT:" }) do
        lu.assertNotStrContains(text, header)
    end
end

-- Mixed canonical ranked rows and legacy/non-canonical rows all render:
-- canonical groups are ordered and renumbered, while remaining rows keep the
-- legacy numbered form without leaking unknown severity labels or model IDs.
function TestReport:test_format_target_renders_mixed_ranked_and_legacy_findings()
    local text = Report.format_target({
        specialist = "r",
        kind = "review",
        status = "done",
        verdict = "request-changes",
        findings = {
            { id = "N5", severity = "nit", text = "ranked nit" },
            { n = 7, text = "numbered legacy" },
            { id = "H9", severity = "high", text = "ranked high" },
            { text = "unnumbered legacy" },
            { id = "C7", severity = "critical", text = "weird severity row" },
        },
        summary = "s",
        scope_files = {},
        warnings = {},
    })
    lu.assertStrContains(text, "\nHIGH:\nH1. ranked high\nNIT:\nN1. ranked nit\n")
    lu.assertStrContains(text, "\n 7. numbered legacy\n 2. unnumbered legacy\n 3. weird severity row")
    for _, model_id in ipairs({ "H9", "N5", "C7" }) do
        lu.assertNotStrContains(text, model_id)
    end
    lu.assertNotStrContains(text, "CRITICAL:")
    lu.assertNotStrContains(text, "critical")
end

-- parse_review keeps the summary handler and raw fallback alongside ranked
-- findings.
function TestReport:test_parse_review_ranked_tail_and_raw_fallback()
    local p = Report.parse_review(table.concat({
        "Summary prose.",
        "SUMMARY: one high issue",
        "FINDINGS:",
        "LOW:",
        "L1. low item",
        "HIGH:",
        "H1. high item",
        "BLOCKING:",
        "B1. blocking item",
        "VERDICT: request-changes",
    }, "\n"))
    lu.assertEquals(p.known, true)
    lu.assertEquals(p.verdict, "request-changes")
    lu.assertEquals(p.summary, "one high issue")
    lu.assertEquals(#p.findings, 3)
    lu.assertEquals(p.findings[1].severity, "low")
    lu.assertEquals(p.findings[2].severity, "high")
    lu.assertEquals(p.findings[3].severity, "blocking")

    local rendered = Report.format_target({
        specialist = "r",
        kind = "review",
        status = "done",
        verdict = p.verdict,
        findings = p.findings,
        summary = p.summary,
        scope_files = {},
        warnings = {},
    })
    lu.assertStrContains(rendered, "\nBLOCKING:\nB1. blocking item\nHIGH:\nH1. high item\nLOW:\nL1. low item")

    local raw = Report.parse_review("this model ignored the contract entirely")
    lu.assertEquals(raw.known, false)
    lu.assertEquals(raw.findings, {})
    lu.assertEquals(raw.raw, "this model ignored the contract entirely")
end

function TestReport:test_format_coverage_longer_verdict_column_is_not_truncated_or_misaligned()
    local text = Report.format_coverage({
        {
            path = "lua/x.lua",
            reviewers = {
                { specialist = "lua-code-reviewer", verdict = "approve-with-suggestions" },
            },
        },
        {
            path = "lua/y.lua",
            specialist = "lua-code-reviewer",
            verdict = "approve-with-suggestions",
        },
    }, nil)
    local row = string.format(" %-46s %-24s %s", "lua/x.lua", "lua-code-reviewer", "approve-with-suggestions")
    lu.assertTrue(text:find(row, 1, true) ~= nil, "longer verdict keeps the row alignment intact")
    lu.assertStrContains(text, "approve-with-suggestions")
    lu.assertNotStrContains(text, "CACHED")
end

function TestReport:test_format_aggregate_consult_result_renders_without_review_machinery()
    local long = string.rep("advice ", 800) -- well past any line length, under the 4000 cap
    local text = Report.format_aggregate({
        {
            specialist = "technical-writer",
            kind = "consult",
            status = "done",
            summary = long:sub(1, 4000),
            raw = long,
            warnings = {},
            tokens = { input = 900, output = 700 },
            duration_ms = 12000,
        },
    })
    lu.assertStrContains(text, "1 target(s), 1 completed, 0 not completed")
    lu.assertStrContains(text, "technical-writer (consult) -- done")
    lu.assertStrContains(text, "Summary: advice")
    lu.assertEquals(text:find("VERDICT", 1, true), nil, "no review machinery")
    lu.assertEquals(text:find("UNCOVERED", 1, true), nil, "no coverage audit for consults")
end

-- ---------------------------------------------------------------------------
-- Background receipts, status, and action results (plan: refined-casual-grouse)
-- ---------------------------------------------------------------------------

function TestReport:test_format_receipt_lists_specialists_and_do_not_redispatch()
    local text = Report.format_receipt("bg-3", {
        { specialist = "lua-code-reviewer", kind = "review" },
        { specialist = "security-engineer", kind = "review" },
    }, {})
    lu.assertStrContains(text, "bg-3")
    lu.assertStrContains(text, "lua-code-reviewer(review)")
    lu.assertStrContains(text, "security-engineer(review)")
    lu.assertStrContains(text, "do not re-dispatch")
    lu.assertStrContains(text, "arrive as a message")
end

function TestReport:test_format_receipt_lists_validation_refusals()
    local text = Report.format_receipt("bg-9", {
        { specialist = "a", kind = "review" },
    }, { { specialist = "b", status = "refused", error = "unknown specialist: b" } })
    lu.assertStrContains(text, "Refused at validation: b -- unknown specialist: b")
    lu.assertStrContains(text, "1 specialist(s)")
end

function TestReport:test_format_status_empty_and_populated()
    lu.assertEquals(Report.format_status(nil), "No running specialist dispatches.")
    lu.assertEquals(Report.format_status({}), "No running specialist dispatches.")
    local text = Report.format_status({
        {
            id = "bg-2",
            background = true,
            started_at = 100,
            targets = {
                { specialist = "r1", kind = "review", status = "running" },
                { specialist = "t1", kind = "task", status = "stopping" },
            },
        },
        {
            id = "d-1",
            background = false,
            started_at = 90,
            targets = { { specialist = "r0", kind = "review", status = "running" } },
        },
    }, 150)
    lu.assertStrContains(text, "Running specialist dispatches: 2")
    lu.assertStrContains(text, "bg-2 (background, 50s): r1(review) running, t1(task) stopping")
    lu.assertStrContains(text, "d-1 (60s): r0(review) running")
end

function TestReport:test_format_action_result_counts_delivered_and_refused()
    local text = Report.format_action_result("message", {
        { dispatch = "bg-1", specialist = "r1", kind = "review", ok = true, detail = "queued" },
        {
            dispatch = "bg-1",
            specialist = "r2",
            kind = "review",
            ok = false,
            detail = "no live session (not started yet, or already finished)",
        },
    })
    lu.assertStrContains(text, "Message result: 1 delivered, 1 not delivered")
    lu.assertStrContains(text, "bg-1 r1(review): queued")
    lu.assertStrContains(text, "bg-1 r2(review): refused (no live session")
    -- empty match set stays a single informative line
    text = Report.format_action_result("stop", {})
    lu.assertStrContains(text, "Stop result: 0 delivered, 0 not delivered")
    lu.assertStrContains(text, "no matched specialist sessions")
end

-- ---------------------------------------------------------------------------
-- Widened parsers: heading-form summaries, bullet and bold-anchored findings,
-- and the raw-dump / coverage wording that came with them.
-- ---------------------------------------------------------------------------

-- A verbatim tail of a live drift incident: a heading-shaped findings block,
-- bold-anchored findings separated by blank lines, and a heading-form verdict.
-- None of this parsed before the widening.
function TestReport:test_parse_review_bold_anchored_findings_fixture()
    local p = Report.parse_review(table.concat({
        "### Findings",
        "",
        [[**AGENTS.md:55-60** — The bullet point contains two separate ideas in a single sentence, violating the style guide's "one idea per sentence" rule. The clause "Cover it in `spec/*_spec.lua`" should be a separate sentence. The instruction for placing logic ends with a period after the parenthetical list.]],
        "",
        [[**AGENTS.md:73** — The path string `.maki/specialists/*.md` is missing inline code formatting. The surrounding code uses backticks for paths (e.g., `lua/specialist_subagents.lua` on line 42), but this path lacks the markdown code span markers around it.]],
        "",
        "### Verdict",
        "",
        "VERDICT: request-changes",
    }, "\n"))
    lu.assertEquals(p.known, true)
    lu.assertEquals(p.verdict, "request-changes")
    lu.assertEquals(p.summary, nil)
    lu.assertEquals(#p.findings, 2)
    -- unnumbered items get sequential numbers from an internal counter
    lu.assertEquals(p.findings[1].n, 1)
    lu.assertEquals(p.findings[2].n, 2)
    -- the bold anchor is kept in the stored text (whole line, stripped)
    local prefix1 = "AGENTS.md:55-60 — "
    lu.assertEquals(p.findings[1].text:sub(1, #prefix1), prefix1)
    lu.assertStrContains(p.findings[1].text, "one idea per sentence")
    -- strip_markdown mangles inline code slightly (`spec/*_spec.lua` ->
    -- `spec/spec.lua`), so assert against the stripped form
    lu.assertStrContains(p.findings[1].text, [[The clause "Cover it in spec/spec.lua" should be a separate sentence]])
    local prefix2 = "AGENTS.md:73 — "
    lu.assertEquals(p.findings[2].text:sub(1, #prefix2), prefix2)
    lu.assertStrContains(p.findings[2].text, "is missing inline code formatting")
    -- the "### Verdict" heading closed the block; it must not be a finding
    for _, f in ipairs(p.findings) do
        lu.assertEquals(f.text:find("Verdict", 1, true), nil)
    end
end

-- A "### Summary" heading collects the prose below it until a blank line or
-- any section marker; it never swallows the findings opener.
function TestReport:test_summary_heading_form_stops_before_findings_opener()
    lu.assertEquals(
        Report.parse_summary(table.concat({
            "### Summary",
            "One issue found.",
            "",
            "### Findings",
            "1. whatever",
        }, "\n")),
        "One issue found."
    )
    -- no blank line before the findings opener: it still terminates
    lu.assertEquals(
        Report.parse_summary(table.concat({
            "### Summary",
            "Two lines",
            "of summary text.",
            "### Findings",
            "1. x",
        }, "\n")),
        "Two lines of summary text."
    )
end

-- "**FINDINGS:**" opens the block too; bullet items carry no explicit number,
-- so the internal counter numbers them sequentially.
function TestReport:test_findings_bold_opener_with_bullets_numbers_sequentially()
    local f = Report.parse_findings(table.concat({
        "**FINDINGS:**",
        "",
        "- one issue",
        "",
        "- two issue",
    }, "\n"))
    lu.assertEquals(f, { { n = 1, text = "one issue" }, { n = 2, text = "two issue" } })
end

-- A blank line is only a soft separator: unnumbered prose after it is not
-- finding-shaped, so the block closes and the prose is dropped.
function TestReport:test_findings_prose_after_blank_is_not_a_finding()
    local f = Report.parse_findings(table.concat({
        "FINDINGS:",
        "1. one",
        "",
        "some closing prose",
    }, "\n"))
    lu.assertEquals(#f, 1)
    lu.assertEquals(f[1], { n = 1, text = "one" })
end

-- A "### Verdict" heading closes the findings block without a preceding
-- blank line, so the verdict heading is never slurped into a finding.
function TestReport:test_findings_verdict_heading_closes_without_blank()
    local f = Report.parse_findings(table.concat({
        "### Findings",
        "**a:1** — bad thing",
        "",
        "### Verdict",
        "VERDICT: request-changes",
    }, "\n"))
    lu.assertEquals(#f, 1)
    lu.assertEquals(f[1].n, 1)
    local prefix = "a:1 — "
    lu.assertEquals(f[1].text:sub(1, #prefix), prefix)
end

-- A parsed verdict with neither findings nor summary is only partially
-- parsed: the note says so and the raw tail follows.
function TestReport:test_format_target_partially_parsed_review_appends_raw_after_note()
    local text = Report.format_target({
        specialist = "r",
        kind = "review",
        status = "done",
        verdict = "request-changes",
        findings = {},
        summary = nil,
        scope_files = {},
        warnings = {},
        raw = "some raw tail",
    })
    lu.assertStrContains(text, "Note: report tail was unparsable or only partially parsed; raw review text follows.")
    lu.assertStrContains(text, "some raw tail")
end

-- A verdict plus at least one finding is a fully parsed review: the raw
-- review text stays hidden.
function TestReport:test_format_target_verdict_with_findings_hides_raw()
    local text = Report.format_target({
        specialist = "r",
        kind = "review",
        status = "done",
        verdict = "approve",
        findings = { { n = 1, text = "x" } },
        summary = nil,
        scope_files = {},
        warnings = {},
        raw = "SECRET RAW",
    })
    lu.assertStrContains(text, " 1. x")
    lu.assertEquals(text:find("SECRET RAW", 1, true), nil)
end

-- A verdict plus a summary also counts as parsed: no raw dump either.
function TestReport:test_format_target_verdict_with_summary_only_hides_raw()
    local text = Report.format_target({
        specialist = "r",
        kind = "review",
        status = "done",
        verdict = "approve",
        findings = {},
        summary = "fine overall",
        scope_files = {},
        warnings = {},
        raw = "STILL SECRET",
    })
    lu.assertStrContains(text, "Summary: fine overall")
    lu.assertEquals(text:find("STILL SECRET", 1, true), nil)
end

-- A legacy row (no reviewers list) that never got a review renders
-- UNREVIEWED; a reviewers-list entry without a verdict is still just
-- unparsed.
function TestReport:test_format_coverage_legacy_row_without_verdict_is_unreviewed()
    local text = Report.format_coverage({
        { path = "a.lua", specialist = "r", verdict = nil },
        { path = "b.lua", reviewers = { { specialist = "s", verdict = nil } } },
    }, nil)
    lu.assertStrContains(text, "a.lua")
    lu.assertStrContains(text, "UNREVIEWED")
    lu.assertStrContains(text, "b.lua")
    lu.assertStrContains(text, "unparsed")
end

-- ---------------------------------------------------------------------------
-- Scope-list render bound: at most 200 paths, then an honest count suffix.
-- ---------------------------------------------------------------------------

local function numbered_paths(n)
    local paths = {}
    for i = 1, n do
        paths[i] = "src/f" .. i .. ".lua"
    end
    return paths
end

function TestReport:test_render_scope_files_within_limit_renders_all_without_suffix()
    local shown, suffix = Report.render_scope_files(numbered_paths(200))
    lu.assertEquals(#shown, 200)
    lu.assertEquals(shown[1], "src/f1.lua")
    lu.assertEquals(shown[200], "src/f200.lua")
    lu.assertEquals(suffix, "")
end

function TestReport:test_render_scope_files_over_limit_renders_first_200_and_counts_the_rest()
    local shown, suffix = Report.render_scope_files(numbered_paths(250))
    lu.assertEquals(#shown, 200)
    lu.assertEquals(shown[200], "src/f200.lua")
    lu.assertEquals(suffix, "... and 50 more file(s) (total 250)")

    -- boundary: one past the limit names exactly one dropped file
    shown, suffix = Report.render_scope_files(numbered_paths(201))
    lu.assertEquals(#shown, 200)
    lu.assertEquals(suffix, "... and 1 more file(s) (total 201)")
end

-- The report's call site joins the rendered paths with ", " and appends the
-- suffix after another ", ".
function TestReport:test_format_target_files_line_truncates_with_count_suffix()
    local text = Report.format_target({
        specialist = "r",
        kind = "review",
        status = "done",
        verdict = "approve",
        findings = { { n = 1, text = "x" } },
        scope_files = numbered_paths(205),
        warnings = {},
    })
    lu.assertStrContains(text, "Files: src/f1.lua, ")
    lu.assertStrContains(text, "src/f200.lua, ... and 5 more file(s) (total 205)")
    lu.assertNotStrContains(text, "src/f201.lua")
end

-- ---------------------------------------------------------------------------
-- Canonical finding ranks, review reporting guidance, and aggregate footer
-- ---------------------------------------------------------------------------

-- Ranks are the single source for severity group order and ID prefixes:
-- every entry carries severity, header, and prefix in output order, and the
-- returned tables are copies so a caller cannot mutate the canonical list.
function TestReport:test_ranks_returns_canonical_rank_entries_in_output_order_as_copies()
    local ranks = Report.ranks()
    lu.assertEquals(ranks, {
        { severity = "blocking", header = "BLOCKING", prefix = "B" },
        { severity = "high", header = "HIGH", prefix = "H" },
        { severity = "medium", header = "MEDIUM", prefix = "M" },
        { severity = "low", header = "LOW", prefix = "L" },
        { severity = "nit", header = "NIT", prefix = "N" },
    })
    ranks[1].severity = "mutated"
    ranks[1].header = "MUTATED"
    ranks[1].prefix = "X"
    local again = Report.ranks()
    lu.assertEquals(again[1], { severity = "blocking", header = "BLOCKING", prefix = "B" })
    lu.assertFalse(rawequal(ranks[1], again[1]), "each call returns fresh entry tables")
end

function TestReport:test_reporting_guidance_lists_shared_rules()
    local g = Report.reporting_guidance()
    lu.assertStrContains(
        g,
        "Report review findings per specialist: replace `specialist-name` with the specialist's name"
    )
    lu.assertStrContains(g, "report only remaining findings")
    lu.assertStrContains(g, "state separately which findings you fixed")
    lu.assertStrContains(g, "keep each finding's ID, cited location (`file:line`), and text in its bullet")
    lu.assertStrContains(g, "omit a severity section when it has no findings")
    lu.assertStrContains(g, "Keep the verdict unchanged")
    lu.assertStrContains(g, "the heading always follows the report's canonical verdict")
    lu.assertStrContains(g, "only the count of remaining findings changes")
    lu.assertStrContains(
        g,
        "A missing or unknown verdict has no heading; report it as unparsed verdict, and it satisfies no gate."
    )
    lu.assertStrContains(g, "A satisfied gate ends automatic review for that chunk")
    lu.assertStrContains(g, "do not dispatch another review unless the user asks for one")
end

-- Each canonical verdict renders as a full report form in canonical order:
-- the request-changes, approve-with-suggestions, and approve headings follow
-- the verdict conditions, and each form shows only its own severity sections.
-- `…` is the literal ellipsis placeholder in the example bullets.
function TestReport:test_reporting_guidance_renders_report_forms_in_canonical_order()
    local g = Report.reporting_guidance()

    local rc_condition =
        "When there are blocking findings and you are not auto-fixing them (the verdict is `request-changes`), report:"
    local aws_condition =
        "When there are no blocking findings and at least one non-blocking finding (the verdict is `approve-with-suggestions`), report:"
    local approve_condition = "When there are no findings (the verdict is `approve`), report:"

    local rc_start = g:find(rc_condition, 1, true)
    lu.assertNotNil(rc_start, "expected request-changes condition")
    local aws_start = g:find(aws_condition, 1, true)
    lu.assertNotNil(aws_start, "expected approve-with-suggestions condition")
    local approve_start = g:find(approve_condition, 1, true)
    lu.assertNotNil(approve_start, "expected approve condition")
    lu.assertTrue(rc_start < aws_start, "verdict conditions out of order")
    lu.assertTrue(aws_start < approve_start, "verdict conditions out of order")

    local rc_form = g:sub(rc_start, aws_start - 1)
    local rc_heading = "# `specialist-name` — **Request Changes**"
    lu.assertStrContains(rc_form, rc_heading)
    lu.assertStrContains(rc_form, "Blocking issues found!")
    local rc_previous = 0
    for _, header in ipairs({ "## BLOCKING", "## HIGH", "## MEDIUM", "## LOW", "## NIT" }) do
        local pos = rc_form:find(header, 1, true)
        lu.assertNotNil(pos, "expected request-changes section: " .. header)
        lu.assertTrue(pos > rc_previous, "request-changes section out of order: " .. header)
        rc_previous = pos
    end
    for _, rank in ipairs(Report.ranks()) do
        lu.assertStrContains(
            rc_form,
            string.format("## %s\n- %s1. …\n- %s2. …", rank.header, rank.prefix, rank.prefix),
            false,
            "expected bullets for " .. rank.header
        )
    end
    lu.assertStrContains(rc_form, "- B1. …")
    lu.assertStrContains(rc_form, "- B2. …")

    local aws_form = g:sub(aws_start, approve_start - 1)
    local aws_heading = "# `specialist-name` — **Approve with suggestions**"
    lu.assertStrContains(aws_form, aws_heading)
    lu.assertStrContains(
        aws_form,
        aws_heading .. "\nN non-blocking findings.\n`N` is the total number of findings across all severities."
    )
    lu.assertNotStrContains(aws_form, "## BLOCKING")
    local aws_previous = aws_form:find(aws_heading, 1, true)
    for _, header in ipairs({ "## HIGH", "## MEDIUM", "## LOW", "## NIT" }) do
        local pos = aws_form:find(header, 1, true)
        lu.assertNotNil(pos, "expected approve-with-suggestions section: " .. header)
        lu.assertTrue(pos > aws_previous, "approve-with-suggestions section out of order: " .. header)
        aws_previous = pos
    end
    local ranks = Report.ranks()
    for _, rank in ipairs(ranks) do
        if rank.severity ~= "blocking" then
            lu.assertStrContains(
                aws_form,
                string.format("## %s\n- %s1. …\n- %s2. …", rank.header, rank.prefix, rank.prefix),
                false,
                "expected bullets for " .. rank.header
            )
        end
    end

    local approve_heading = "# `specialist-name` — **Approve**"
    local approve_form_start = g:find(approve_heading, 1, true)
    lu.assertNotNil(approve_form_start, "expected approve heading")
    local closing_start = g:find("Keep the verdict unchanged:", approve_form_start, true)
    lu.assertNotNil(closing_start, "expected closing invariant paragraph")
    local approve_form = g:sub(approve_form_start, closing_start - 1)
    lu.assertStrContains(approve_form, approve_heading .. "\nNo findings.")
    lu.assertNotStrContains(approve_form, "\n## ")
    for _, rank in ipairs(ranks) do
        lu.assertNotStrContains(approve_form, string.format("- %s1. …", rank.prefix))
    end

    local rc_pos = g:find(rc_heading, 1, true)
    local aws_pos = g:find(aws_heading, 1, true)
    local approve_pos = g:find(approve_heading, 1, true)
    lu.assertTrue(rc_pos < aws_pos, "verdict headings out of canonical order")
    lu.assertTrue(aws_pos < approve_pos, "verdict headings out of canonical order")
end

function TestReport:test_reporting_footer_empty_and_non_review_results_are_empty()
    lu.assertEquals(Report.reporting_footer(nil), "")
    lu.assertEquals(Report.reporting_footer({}), "")
    lu.assertEquals(
        Report.reporting_footer({
            { specialist = "t", kind = "task", status = "done" },
            { specialist = "c", kind = "consult", status = "done" },
        }),
        ""
    )
end

function TestReport:test_reporting_footer_failed_or_aborted_review_is_empty()
    for _, item in ipairs({
        { specialist = "r", kind = "review", status = "failed", error = "boom" },
        { specialist = "r", kind = "review", status = "refused", error = "nope" },
        { specialist = "r", kind = "review", status = "cancelled" },
    }) do
        lu.assertEquals(Report.reporting_footer({ item }), "", item.status)
    end
end

function TestReport:test_reporting_footer_completed_review_has_leading_blank_and_guidance()
    local footer = Report.reporting_footer({
        { specialist = "r", kind = "review", status = "done", verdict = "approve" },
        { specialist = "t", kind = "task", status = "done" },
    })
    lu.assertEquals(footer, "\n\nReporting review findings to the user:\n" .. Report.reporting_guidance())
end

function TestReport:test_reporting_footer_is_single_for_multiple_completed_reviews()
    local footer = Report.reporting_footer({
        { specialist = "a", kind = "review", status = "done", verdict = "approve" },
        { specialist = "b", kind = "review", status = "done", verdict = "request-changes" },
        { specialist = "c", kind = "review", status = "done", verdict = "approve-with-suggestions" },
    })
    lu.assertEquals(footer, "\n\nReporting review findings to the user:\n" .. Report.reporting_guidance())
    local _, count = footer:gsub("Reporting review findings to the user:", "")
    lu.assertEquals(count, 1)
end

function TestReport:test_task_and_consult_aggregates_stay_free_of_reporting_footer()
    local results = {
        { specialist = "t", kind = "task", status = "done", summary = "done", warnings = {} },
        { specialist = "c", kind = "consult", status = "done", summary = "advice", warnings = {} },
    }
    local text = Report.format_aggregate(results) .. Report.reporting_footer(results)
    lu.assertStrContains(text, "t (task) -- done")
    lu.assertStrContains(text, "c (consult) -- done")
    lu.assertNotStrContains(text, "Reporting review findings to the user:")
    lu.assertNotStrContains(text, "Report review findings per specialist")
end

return TestReport
