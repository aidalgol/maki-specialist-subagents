# SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
#
# SPDX-License-Identifier: MIT

# Shared setup for the e2e suite: loads the pinned bats helper libraries,
# builds an isolated fixture repository per test, and drives `maki -p`
# headlessly against it.

E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
E2E_REPO_ROOT="$(cd "$E2E_ROOT/.." && pwd)"

load "$E2E_ROOT/../external/bats-support/load"
load "$E2E_ROOT/../external/bats-assert/load"
load "$E2E_ROOT/../external/bats-file/load"

# A model ID must be specified in the outer environment.
: "${E2E_MODEL:=missing_model_id}"
: "${E2E_EFFORT:=low}"
# USD cap per `maki -p` run.
: "${E2E_BUDGET_USD:=0.25}"
# Parent turns per run; dispatches need the call turn plus a report turn.
: "${E2E_MAX_TURNS:=4}"
export E2E_MODEL E2E_EFFORT E2E_BUDGET_USD E2E_MAX_TURNS

# ---------------------------------------------------------------------------
# Per-test isolation
# ---------------------------------------------------------------------------

# Isolated XDG dirs plus a fixture repository. Call from every test file's
# setup(); every path a run touches lives under $BATS_TEST_TMPDIR.
e2e_setup() {
    E2E_TMP="$BATS_TEST_TMPDIR"
    FIXTURE="$E2E_TMP/repo"
    export XDG_CONFIG_HOME="$E2E_TMP/config"
    export XDG_STATE_HOME="$E2E_TMP/state"
    export XDG_DATA_HOME="$E2E_TMP/data"
    mkdir -p "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$XDG_DATA_HOME"
    # The isolated state dir has no stored credential, so the Synthetic key
    # travels through the environment; CI sets it explicitly.
    if [ -z "${SYNTHETIC_API_KEY:-}" ]; then
        local auth_file="$HOME/.local/state/maki/auth/synthetic.json"
        if [ -f "$auth_file" ] && command -v jq >/dev/null 2>&1; then
            SYNTHETIC_API_KEY="$(jq -r '.api_key // empty' "$auth_file")"
            export SYNTHETIC_API_KEY
        fi
    fi
    build_fixture "$@"
}

# ---------------------------------------------------------------------------
# Fixture repository
# ---------------------------------------------------------------------------

# A minimal "hello world" git repository: one committed source file plus a
# small working-tree change, so reviews have a diff. The plugin core is
# vendored into the fixture's .maki/ (that core is the code under test), and
# the fixture specialists are written fresh rather than copied from the real
# four. Pass "strict_claims" to start the plugin with strict_claims = true.
build_fixture() {
    rm -rf "$FIXTURE"
    mkdir -p "$FIXTURE/src"
    cat >"$FIXTURE/src/greet.sh" <<'EOF'
#!/bin/sh
echo "hello world"
EOF
    git -C "$FIXTURE" init -q
    git -C "$FIXTURE" -c user.name=e2e -c user.email=e2e@example.invalid add -A
    git -C "$FIXTURE" -c user.name=e2e -c user.email=e2e@example.invalid commit -qm "initial"

    local maki_dir="$FIXTURE/.maki"
    mkdir -p "$maki_dir/lua/specialists" "$maki_dir/specialists"
    cp "$E2E_REPO_ROOT/lua/specialist_subagents.lua" "$maki_dir/lua/"
    cp -R "$E2E_REPO_ROOT/lua/specialist_subagents" "$maki_dir/lua/"
    cp "$E2E_REPO_ROOT/plugin.toml" "$maki_dir/plugin.toml"
    cp "$E2E_ROOT/fixtures/specialists/"*.lua "$maki_dir/lua/specialists/"
    cp "$E2E_ROOT/fixtures/bodies/"*.md "$maki_dir/specialists/"
    write_fixture_init "$@"
    # The .maki/ tree is committed before the working-tree change: the review
    # scope then covers only the source file, not the whole plugin core.
    git -C "$FIXTURE" add -A
    git -C "$FIXTURE" -c user.name=e2e -c user.email=e2e@example.invalid commit -qm "vendor plugin core and fixture specialists"

    # Working-tree change left uncommitted: gives reviews a diff.
    cat >"$FIXTURE/src/greet.sh" <<'EOF'
#!/bin/sh
# Greet the operator.
echo "hello world"
EOF
}

# The fixture's .maki/init.lua. The iteration cap is raised well above the
# default: several tests re-review the same scope on purpose (corruption
# scenarios), which the default fix<->re-review cap of 3 would refuse.
# Only the strict_claims variant needs the extra opt; M.setup reaches the
# config module without a dotted require, which maki's loader refuses.
write_fixture_init() {
    local strict_line=""
    if [ "${1:-}" = "strict_claims" ]; then
        strict_line="opts.strict_claims = true"
    fi
    cat >"$FIXTURE/.maki/init.lua" <<EOF
-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Fixture config for the e2e suite: loads the vendored plugin core.
local plugin = require("specialist_subagents")
local opts = { iteration_cap = 50 }
$strict_line
plugin.setup(opts)
EOF
}

# The JSON envelope line of a `maki -p` run. bats' run merges stderr into
# $output, and maki prints "session: ..." and budget warnings there, so the
# envelope is picked out by its leading brace (one line per run).
envelope_of() {
    local line out=""
    while IFS= read -r line; do
        case "$line" in '{'*) out="$line" ;; esac
    done <<<"$1"
    printf '%s\n' "$out"
}

# The model-visible report text of a run.
result_of() {
    jq -r '.result // empty' <<<"$(envelope_of "$1")"
}

# The run's is_error flag.
is_error_of() {
    jq -r '.is_error' <<<"$(envelope_of "$1")"
}

# ---------------------------------------------------------------------------
# Driving maki
# ---------------------------------------------------------------------------

# One headless run in the fixture repository. $1 is the prompt; remaining
# arguments pass through to maki. Prints the JSON envelope on stdout.
run_maki() {
    local prompt="$1"
    shift
    (
        cd "$FIXTURE" && maki -p --output-format json --trust --yolo --no-commands \
            --model "$E2E_MODEL" --effort "$E2E_EFFORT" \
            --max-turns "$E2E_MAX_TURNS" --max-budget-usd "$E2E_BUDGET_USD" \
            "$@" "$prompt"
    )
}

# Same, but resuming a session by id for scripted follow-up turns.
run_maki_resume() {
    local session_id="$1"
    local prompt="$2"
    shift 2
    (
        cd "$FIXTURE" && maki -r "$session_id" -p --output-format json --trust --yolo --no-commands \
            --model "$E2E_MODEL" --effort "$E2E_EFFORT" \
            --max-turns "$E2E_MAX_TURNS" --max-budget-usd "$E2E_BUDGET_USD" \
            "$@" "$prompt"
    )
}

# The fixture's review ledger directory:
# state_dir()/specialists/<hash(project cwd)>/, where hash is the plugin's
# two-lane FNV-1a computed with double-precision multiplication (Luau
# numbers are doubles, so the exact integer product is rounded first).
# Needs python3 and jq. Prints the directory path.
ledger_dir() {
    python3 - "$FIXTURE" <<'PYEOF'
import sys

def fnv1a32(data, basis):
    h = basis
    for b in data.encode():
        h = h ^ b
        h = int(float(h) * 16777619.0) % (2**32)
    return h

cwd = sys.argv[1]
print(f"{fnv1a32(cwd, 2166136261):08x}{fnv1a32(cwd, 3184587111):08x}")
PYEOF
}

# Full path of the fixture's ledger.json (may not exist yet).
ledger_file() {
    printf '%s\n' "$XDG_STATE_HOME/maki/specialists/$(ledger_dir)/ledger.json"
}

# The most recent session id in the fixture project (from `maki session list`).
latest_session_id() {
    (
        cd "$FIXTURE" && maki session list --output-format json 2>/dev/null | jq -r '.[0].id // empty'
    )
}
