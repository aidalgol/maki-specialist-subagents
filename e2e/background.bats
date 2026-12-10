# SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
#
# SPDX-License-Identifier: MIT

# Background dispatch gating under `maki -p` and the action plumbing.
# `maki -p` has no live session to wake with results, so `background = true`
# is refused by design; the full receipt/aggregate/status/stop flow needs the
# TUI and stays manual (see CONTRIBUTING.md).

load 'helpers'

setup() {
    e2e_setup
}

BG_CALL='Call the delegate tool with exactly these arguments: {"targets":[{"specialist":"pass-reviewer","brief":"Review the file src/greet.sh","scope":{"files":["src/greet.sh"]}}],"background":true}. Quote the tool result verbatim. Do not retry and do not dispatch synchronously.'

# Background gating: maki -p has no task UI to wake, so the plugin
# refuses background dispatches.
@test "background = true is refused under maki -p" {
    run run_maki "$BG_CALL"
    assert_success
    local report
    report="$(result_of "$output")"
    assert grep -qF -- 'background dispatches need the task UI' <<<"$report"
}

# The plugin gates on the live session, not on the host flag: passing
# --background-timeout does not unlock background dispatches.
@test "background = true stays refused with --background-timeout" {
    run run_maki "$BG_CALL" --background-timeout 120
    assert_success
    local report
    report="$(result_of "$output")"
    assert grep -qF -- 'background dispatches need the task UI' <<<"$report"
}

# The action plumbing answers a status query with no dispatch in flight.
@test "action = status with no dispatch in flight reports none" {
    run run_maki 'Call the delegate tool with exactly these arguments: {"action":"status"}. Quote the tool result verbatim. Do not dispatch anything.'
    assert_success
    assert [ "$(is_error_of "$output")" = "false" ]
    local report
    report="$(result_of "$output")"
    assert grep -qF -- 'No running specialist dispatches' <<<"$report"
}
