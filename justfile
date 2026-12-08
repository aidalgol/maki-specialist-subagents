# SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
#
# SPDX-License-Identifier: 0BSD

[private]
@default:
  just --list

[doc('Run all tests')]
test:
    lua spec/run.lua

[doc('Run all formatters')]
format:
    stylua . .maki
    rumdl check --fix .

[doc('Run all linters')]
lint:
    reuse lint
