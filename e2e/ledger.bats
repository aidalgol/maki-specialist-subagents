# SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
#
# SPDX-License-Identifier: MIT

# Persisted review ledger under bad states: garbage, unreadable, wrong
# shape, missing, unwritable directory. The plugin warns through maki's log
# (not the delegate report) and never fails the review, so the assertions
# check the log file plus the ledger rewritten by the run.

load 'helpers'

setup() {
    e2e_setup
}

REVIEW_CALL='Call the delegate tool with exactly these arguments: {"targets":[{"specialist":"pass-reviewer","brief":"Review the file src/greet.sh","scope":{"files":["src/greet.sh"]}}]}. Then quote the full tool output verbatim in your reply. Do not dispatch anything else.'

REVIEW_CALL_ALT='Call the delegate tool with exactly these arguments: {"targets":[{"specialist":"alt-reviewer","brief":"Review the file src/greet.sh","scope":{"files":["src/greet.sh"]}}]}. Then quote the full tool output verbatim in your reply. Do not dispatch anything else.'

# The maki log only holds the most recent run, and the plugin logs the
# discarded-ledger warning there. Several load attempts can fire in one run,
# so the count is asserted loosely: warned, never errored.
assert_ledger_warned() {
    local log="$E2E_TMP/logs/maki/maki.log"
    assert_file_exist "$log"
    local count
    count="$(grep -c 'persisted ledger discarded' "$log" || true)"
    assert [ "$count" -ge 1 ]
}

# A garbage ledger is a decode failure: warned, fresh, successful.
@test "garbage ledger.json: warned, fresh ledger, review succeeds" {
    local lf
    lf="$(ledger_file)"
    mkdir -p "$(dirname "$lf")"
    printf 'this is not json {{{\n' >"$lf"
    run run_maki "$REVIEW_CALL"
    assert_success
    assert [ "$(is_error_of "$output")" = "false" ]
    assert grep -qF -- 'corrupt ledger' "$E2E_TMP/logs/maki/maki.log"
    assert_ledger_warned
    assert [ "$(jq -r '.entries[0].verdict' "$lf")" = "approve" ]
    assert [ "$(jq -r '.entries[0].specialist' "$lf")" = "pass-reviewer" ]
}

# An unreadable ledger is a read failure: warned, fresh, successful.
@test "unreadable ledger.json: warned, fresh ledger, review succeeds" {
    local lf
    lf="$(ledger_file)"
    mkdir -p "$(dirname "$lf")"
    printf '{"version":1,"entries":[]}' >"$lf"
    chmod 000 "$lf"
    run run_maki "$REVIEW_CALL_ALT"
    assert_success
    assert [ "$(is_error_of "$output")" = "false" ]
    assert_ledger_warned
    # maki's atomic write updates the file in place and keeps its mode
    chmod 644 "$lf"
    assert [ "$(jq -r '.entries[0].verdict' "$lf")" = "approve" ]
    assert [ "$(jq -r '.entries[0].specialist' "$lf")" = "alt-reviewer" ]
}

# A valid-JSON ledger without an entries table is a shape failure:
# warned, fresh, successful.
@test "wrong-shaped ledger.json: warned, fresh ledger, review succeeds" {
    local lf
    lf="$(ledger_file)"
    mkdir -p "$(dirname "$lf")"
    printf '{"version":1}' >"$lf"
    run run_maki "$REVIEW_CALL"
    assert_success
    assert [ "$(is_error_of "$output")" = "false" ]
    assert grep -qF -- 'unexpected shape' "$E2E_TMP/logs/maki/maki.log"
    assert_ledger_warned
    assert [ "$(jq -r '.entries[0].verdict' "$lf")" = "approve" ]
    assert [ "$(jq -r '.entries[0].specialist' "$lf")" = "pass-reviewer" ]
}

# No ledger file is the normal first run: fresh, no warning.
@test "missing ledger.json: fresh ledger, no warning" {
    assert [ ! -e "$(ledger_file)" ]
    run run_maki "$REVIEW_CALL"
    assert_success
    assert [ "$(is_error_of "$output")" = "false" ]
    refute grep -qF -- 'persisted ledger discarded' "$E2E_TMP/logs/maki/maki.log"
    assert [ "$(jq -r '.entries[0].specialist' "$(ledger_file)")" = "pass-reviewer" ]
}

# The review still succeeds even though nothing can be persisted.
@test "unwritable state directory: warned, review still succeeds" {
    local lf
    lf="$(ledger_file)"
    mkdir -p "$(dirname "$lf")"
    chmod 000 "$(dirname "$lf")"
    run run_maki "$REVIEW_CALL"
    assert_success
    assert [ "$(is_error_of "$output")" = "false" ]
    assert grep -qF -- 'ledger persist failed' "$E2E_TMP/logs/maki/maki.log"
    assert_ledger_warned
    chmod 755 "$(dirname "$lf")"
}
