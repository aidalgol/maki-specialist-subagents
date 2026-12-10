# SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
#
# SPDX-License-Identifier: MIT

# Path claims under strict_claims, in one fan-out. The cross-dispatch half
# (a foreground dispatch against a still-running background dispatch) needs
# a live TUI session and stays manual; see CONTRIBUTING.md.

load 'helpers'

setup() {
    e2e_setup strict_claims
}

# One fan-out dispatching the same specialist twice with overlapping
# claims is a deliberate routing decision: no warning, no refusal, and
# both targets run.
@test "same-specialist overlapping claims in one fan-out are exempt" {
    run run_maki 'Call the delegate tool with exactly these arguments: {"targets":[{"specialist":"file-writer","brief":"Create the file out/a.md with exactly this content: aaa. End your report with CREATED out/a.md","claims":["out/**"]},{"specialist":"file-writer","brief":"Create the file out/b.md with exactly this content: bbb. End your report with CREATED out/b.md","claims":["out/**"]}]}. Then quote the full tool output verbatim in your reply. Do not dispatch anything else.'
    assert_success
    assert [ "$(is_error_of "$output")" = "false" ]
    local report
    report="$(result_of "$output")"
    refute grep -qF -- 'strict_claims' <<<"$report"
    assert_file_exist "$FIXTURE/out/a.md"
    assert [ "$(cat "$FIXTURE/out/a.md")" = "aaa" ]
    assert_file_exist "$FIXTURE/out/b.md"
    assert [ "$(cat "$FIXTURE/out/b.md")" = "bbb" ]
}

# Two different specialists with overlapping claims conflict: under
# strict_claims, the second one is refused instead of warned.
@test "cross-specialist overlapping claims are refused under strict_claims" {
    run run_maki 'Call the delegate tool with exactly these arguments: {"targets":[{"specialist":"file-writer","brief":"Create the file out/a.md with exactly this content: aaa. End your report with CREATED out/a.md","claims":["out/**"]},{"specialist":"copy-writer","brief":"Create the file out/b.md with exactly this content: bbb. End your report with CREATED out/b.md","claims":["out/**"]}]}. Then quote the full tool output verbatim in your reply. Do not dispatch anything else.'
    assert_success
    local report
    report="$(result_of "$output")"
    assert grep -qF -- 'strict_claims:' <<<"$report"
    # exactly one target ran: whichever checked its claims first
    local a=0 b=0
    [ -f "$FIXTURE/out/a.md" ] && a=1
    [ -f "$FIXTURE/out/b.md" ] && b=1
    assert [ "$((a + b))" -eq 1 ]
}
