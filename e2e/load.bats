# SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
#
# SPDX-License-Identifier: MIT

# Plugin load and specialist discovery, driven headlessly through the
# rendered system prompt and the tool list. Model-free: `maki prompt` loads
# the full plugin host without spending a model turn.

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

# A definition that fails to load blocks dispatch, with the file and the
# reason named in the rendered prompt.
@test "broken definition: discovery error names file and reason" {
    printf '\nthis is not = = valid lua\n' >>"$FIXTURE/.maki/lua/specialists/pass_reviewer.lua"
    run bash -c "cd '$FIXTURE' && maki --trust prompt"
    assert_success
    assert_output --partial 'Specialist discovery FAILED'
    assert_output --partial 'pass_reviewer.lua'
    assert_output --partial 'syntax error'
}

# The delegate tool itself stays registered while discovery fails.
@test "broken definition: delegate tool still offered, dispatch context blocked" {
    printf '\nthis is not = = valid lua\n' >>"$FIXTURE/.maki/lua/specialists/pass_reviewer.lua"
    run bash -c "cd '$FIXTURE' && maki --trust prompt --tools --names"
    assert_success
    assert_output --partial 'delegate'
}

# Fixing the definition restores a healthy discovery.
@test "fixed definition: discovery healthy again" {
    printf '\nthis is not = = valid lua\n' >>"$FIXTURE/.maki/lua/specialists/pass_reviewer.lua"
    git -C "$FIXTURE" checkout -q -- .maki/lua/specialists/pass_reviewer.lua
    run bash -c "cd '$FIXTURE' && maki --trust prompt"
    assert_success
    assert_output --partial 'Specialists available via the delegate tool:'
    assert_output --partial 'pass-reviewer'
    refute_output --partial 'Specialist discovery FAILED'
}

# A definition that only warns still loads the plugin.
@test "warn-only definition: warning surfaced, plugin loads" {
    cat >"$FIXTURE/.maki/lua/specialists/warny.lua" <<'EOF'
return {
    name = "warny",
    type = "review",
    description = "Warn-only fixture definition.",
    model = { tier = "strong", spec = "synthetic/hf:thinkingmachines/Inkling-2-Mini" },
}
EOF
    run bash -c "cd '$FIXTURE' && maki --trust prompt"
    assert_success
    assert_output --partial 'Definition warnings:'
    assert_output --partial 'tier is ignored'
    refute_output --partial 'Specialist discovery FAILED'
}

# A corrupted specialists tree must fail closed, never read as "no
# specialists found".
@test "specialists tree corrupted: fail-closed discovery error" {
    rm -rf "$FIXTURE/.maki/lua/specialists"
    echo oops >"$FIXTURE/.maki/lua/specialists"
    run bash -c "cd '$FIXTURE' && maki --trust prompt"
    assert_success
    assert_output --partial 'Specialist discovery FAILED'
    refute_output --partial 'none discovered'
}

# A missing global config directory stays quiet.
@test "missing global config directory stays quiet" {
    assert [ ! -d "$XDG_CONFIG_HOME/maki/lua/specialists" ]
    run bash -c "cd '$FIXTURE' && maki --trust prompt"
    assert_success
    assert_output --partial 'pass-reviewer'
    refute_output --partial 'Specialist discovery FAILED'
}

# An invalid definition keeps the delegate tool registered, and discovery
# names the definition error instead of reporting an unknown name.
@test "type = bogus: delegate offered, discovery error names the definition" {
    cat >"$FIXTURE/.maki/lua/specialists/bogus_def.lua" <<'EOF'
return { name = "bogus-def", type = "bogus", description = "x" }
EOF
    run bash -c "cd '$FIXTURE' && maki --trust prompt --tools --names"
    assert_success
    assert_output --partial 'delegate'
    run bash -c "cd '$FIXTURE' && maki --trust prompt"
    assert_success
    assert_output --partial 'Specialist discovery FAILED'
    assert_output --partial 'bogus_def.lua'
    assert_output --partial 'type must be'
}
