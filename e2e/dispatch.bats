# SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
#
# SPDX-License-Identifier: MIT

# Task dispatch, driven through one live `maki -p` run per test. Specialists
# never dispatch: review dispatches are covered in review.bats, driven from
# the main session.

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
