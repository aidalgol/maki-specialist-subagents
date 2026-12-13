# SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
#
# SPDX-License-Identifier: MIT

# Purge on raise: a specialist whose pipeline raises mid-dispatch must leave
# no claim row, no concurrency slot, and no in-flight entry, so an immediate
# re-dispatch runs cleanly instead of hitting a stale refusal. The breaker
# is a model spec the provider cannot resolve: the session opens, the first
# turn fails, and the pipeline raises.

load 'helpers'

setup() {
    e2e_setup
}

REVIEW_CALL='Call the delegate tool with exactly these arguments: {"targets":[{"specialist":"pass-reviewer","brief":"Review the file src/greet.sh","scope":{"files":["src/greet.sh"]}}]}. Then quote the full tool output verbatim in your reply. Do not dispatch anything else.'

# Purge on raise.
@test "pipeline raise purges state; immediate re-dispatch works" {
    sed -i 's|^    type = "review",$|    type = "review",\n    model = { spec = "synthetic/hf:nonexistent/model-xyz" },|' \
        "$FIXTURE/.maki/lua/specialists/pass_reviewer.lua"
    run run_maki "$REVIEW_CALL"
    assert_success
    local report
    report="$(result_of "$output")"
    assert grep -qF -- '== pass-reviewer (review) -- failed' <<<"$report"
    assert grep -qF -- 'prompt failed' <<<"$report"

    git -C "$FIXTURE" checkout -q -- .maki/lua/specialists/pass_reviewer.lua
    run run_maki "$REVIEW_CALL"
    assert_success
    report="$(result_of "$output")"
    assert grep -qF -- '== pass-reviewer (review) -- approve' <<<"$report"
    refute grep -qF -- 'duplicate' <<<"$report"
    # the re-dispatch recorded its own fresh verdict
    local ledger
    ledger="$(ledger_file)"
    assert [ "$(jq -r '.entries[0].specialist' "$ledger")" = "pass-reviewer" ]
    assert [ "$(jq -r '.entries[0].verdict' "$ledger")" = "approve" ]
}
