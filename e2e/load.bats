# SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
#
# SPDX-License-Identifier: MIT

# Plugin load and tool registration, driven headlessly through the tool
# list. Model-free: `maki --trust prompt --tools --names` loads the full
# plugin host without spending a model turn.

load 'helpers'

setup() {
    e2e_setup
}

# Tool registration.
@test "plugin tools register in a healthy project" {
    run bash -c "cd '$FIXTURE' && maki --trust prompt --tools --names"
    assert_success
    assert_output --partial 'delegate'
    assert_output --partial 'specialist_reviews'
}

# The delegate tool itself stays registered while discovery fails.
@test "broken definition: delegate tool still offered" {
    printf '\nthis is not = = valid lua\n' >>"$FIXTURE/.maki/lua/specialists/pass_reviewer.lua"
    run bash -c "cd '$FIXTURE' && maki --trust prompt --tools --names"
    assert_success
    assert_output --partial 'delegate'
}
