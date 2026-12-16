# SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
#
# SPDX-License-Identifier: MIT

# Review fan-out, driven through one live `maki -p` run per test.

load 'helpers'

setup() {
    e2e_setup
}

REVIEW_CALL='Call the delegate tool with exactly these arguments: {"targets":[{"specialist":"pass-reviewer","brief":"Review the file src/greet.sh","scope":{"files":["src/greet.sh"]}}]}. Then quote the full tool output verbatim in your reply. Do not dispatch anything else.'

FANOUT_CALL='Call the delegate tool with exactly these arguments: {"targets":[{"specialist":"pass-reviewer","brief":"Review the file src/greet.sh","scope":{"files":["src/greet.sh"]}},{"specialist":"alt-reviewer","brief":"Review the file src/greet.sh","scope":{"files":["src/greet.sh"]}}]}. Then quote the full tool output verbatim in your reply. Do not dispatch anything else.'

# Review fan-out: parsed verdicts, costs, coverage table.
@test "review fan-out carries verdicts, costs, and the coverage table" {
    run run_maki "$FANOUT_CALL"
    assert_success
    assert [ "$(is_error_of "$output")" = "false" ]
    local report
    report="$(result_of "$output")"
    assert grep -qE -- 'Cost: [0-9]' <<<"$report"
    assert grep -qF -- 'Review coverage:' <<<"$report"
    assert grep -qE -- 'pass-reviewer, alt-reviewer|alt-reviewer, pass-reviewer' <<<"$report"
    assert grep -qF -- 'src/greet.sh' <<<"$report"
    assert grep -qF -- '== pass-reviewer (review) -- approve' <<<"$report"
    assert grep -qF -- '== alt-reviewer (review) -- approve' <<<"$report"
}

# Cost and duration lines appear in each session row.
@test "review report shows token costs and duration" {
    run run_maki "$REVIEW_CALL"
    assert_success
    local report
    report="$(result_of "$output")"
    assert grep -qE -- 'Cost: [0-9.]+k in / [0-9.]+k out, [0-9.]+s' <<<"$report"
}

