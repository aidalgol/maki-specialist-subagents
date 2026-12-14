# SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
#
# SPDX-License-Identifier: 0BSD

[private]
@default:
  just --list

[doc('Run all unit tests')]
test:
    lua spec/run.lua

[doc('Run the end-to-end test suite (live model runs)')]
e2e model:
    E2E_MODEL={{model}} bats e2e

[doc('Run all formatters')]
format:
    stylua . .maki
    rumdl check --fix .

[doc('Run all linters')]
lint:
    reuse lint
