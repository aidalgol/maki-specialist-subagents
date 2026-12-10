# SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
#
# SPDX-License-Identifier: MIT

# Task dispatch and in-flight join, driven through one live `maki -p` run
# per test. Nested delegation is not covered here: see CONTRIBUTING.md for
# the headless limitation.

load 'helpers'

setup() {
    e2e_setup
}

# The dispatched specialist lands the file its brief names, with the
# exact content, and the report records the path claims.
@test "task dispatch creates the instructed file and records claims" {
    run run_maki 'Dispatch a task to the file-writer specialist with exactly these arguments: {"specialist":"file-writer","brief":"Create the file notes/note.md with exactly this content: written-by-e2e. End your report with CREATED notes/note.md","claims":["notes/**"]}. Then quote the full tool output verbatim in your reply. Do not dispatch anything else.'
    assert_success
    assert [ "$(is_error_of "$output")" = "false" ]
    local report
    report="$(result_of "$output")"
    assert grep -qF -- 'CREATED notes/note.md' <<<"$report"
    assert grep -qF -- 'Claims: notes/**' <<<"$report"
    assert_file_exist "$FIXTURE/notes/note.md"
    assert [ "$(cat "$FIXTURE/notes/note.md")" = "written-by-e2e" ]
}

# Two identical review targets in one fan-out run one session, and the
# report flags the joined row.
@test "identical review targets join the in-flight session" {
    run run_maki 'Call the delegate tool with exactly these arguments: {"targets":[{"specialist":"pass-reviewer","brief":"Review the file src/greet.sh","scope":{"files":["src/greet.sh"]}},{"specialist":"pass-reviewer","brief":"Review the file src/greet.sh","scope":{"files":["src/greet.sh"]}}]}. Then quote the full tool output verbatim in your reply. Do not dispatch anything else.'
    assert_success
    assert [ "$(is_error_of "$output")" = "false" ]
    local report
    report="$(result_of "$output")"
    assert grep -qF -- 'JOINED IN-FLIGHT SESSION' <<<"$report"
    # one shared session: exactly one ledger entry for this review
    local ledger
    ledger="$(ledger_file)"
    assert_file_exist "$ledger"
    assert [ "$(jq '.entries | length' "$ledger")" -eq 1 ]
}
