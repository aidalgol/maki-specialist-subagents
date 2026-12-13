# SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
#
# SPDX-License-Identifier: 0BSD

[private]
@default:
  just --list

[doc('Run all tests')]
test:
    lua spec/run.lua

[doc('Run the e2e suite (live model runs, needs Synthetic auth)')]
e2e model:
    E2E_MODEL={{model}} bats e2e

[doc('Run all formatters')]
format:
    stylua . .maki
    rumdl check --fix .

[doc('Run all linters')]
lint:
    reuse lint
