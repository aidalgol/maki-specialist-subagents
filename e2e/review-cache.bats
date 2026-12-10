# SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
#
# SPDX-License-Identifier: MIT

# Review fan-out and the persisted review cache (ledger), driven through one
# live `maki -p` run per test.

load 'helpers'

setup() {
    e2e_setup
}

REVIEW_CALL='Call the delegate tool with exactly these arguments: {"targets":[{"specialist":"pass-reviewer","brief":"Review the file src/greet.sh","scope":{"files":["src/greet.sh"]}}]}. Then quote the full tool output verbatim in your reply. Do not dispatch anything else.'

FANOUT_CALL='Call the delegate tool with exactly these arguments: {"targets":[{"specialist":"pass-reviewer","brief":"Review the file src/greet.sh","scope":{"files":["src/greet.sh"]}},{"specialist":"alt-reviewer","brief":"Review the file src/greet.sh","scope":{"files":["src/greet.sh"]}}]}. Then quote the full tool output verbatim in your reply. Do not dispatch anything else.'

# Review fan-out: parsed verdicts, costs, coverage table, ledger entries.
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
    # The ledger is the deterministic artifact: one entry per specialist,
    # both approved. Quoted prose may be reformatted by the model.
    local ledger
    ledger="$(ledger_file)"
    assert_file_exist "$ledger"
    assert [ "$(jq '.entries | length' "$ledger")" -eq 2 ]
    assert [ "$(jq -c '[.entries[].verdict] | unique' "$ledger")" = '["approve"]' ]
    assert [ "$(jq -c '[.entries[].specialist] | sort' "$ledger")" = '["alt-reviewer","pass-reviewer"]' ]
}

# Cost and duration lines appear in each session row.
@test "review report shows token costs and duration" {
    run run_maki "$REVIEW_CALL"
    assert_success
    local report
    report="$(result_of "$output")"
    assert grep -qE -- 'Cost: [0-9.]+k in / [0-9.]+k out, [0-9.]+s' <<<"$report"
}

# Repeat review: the ledger is untouched by the second run (a cache hit
# re-records nothing and spends no specialist session).
@test "repeat review is a cache hit at zero cost" {
    run run_maki "$REVIEW_CALL"
    assert_success
    assert [ "$(is_error_of "$output")" = "false" ]
    local ledger ts1
    ledger="$(ledger_file)"
    # run 1 must have recorded a verdict, or run 2 is just another fresh run
    assert [ "$(jq '.entries | length' "$ledger")" -eq 1 ]
    assert [ "$(jq -r '.entries[0].verdict' "$ledger")" = "approve" ]
    ts1="$(jq -r '.entries[0].ts' "$ledger")"
    run run_maki "$REVIEW_CALL"
    assert_success
    assert [ "$(is_error_of "$output")" = "false" ]
    # no re-record happened: the entry keeps the first run's timestamp
    assert [ "$(jq -r '.entries[0].ts' "$ledger")" = "$ts1" ]
    assert [ "$(jq '.entries | length' "$ledger")" -eq 1 ]
    assert [ "$(jq -r '.entries[0].specialist' "$ledger")" = "pass-reviewer" ]
    assert [ "$(jq -r '.entries[0].verdict' "$ledger")" = "approve" ]
}
