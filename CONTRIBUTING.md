<!--
SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>

SPDX-License-Identifier: 0BSD
-->

# Contributing

Thank you for your interest in contributing to this Maki plugin. At this early stage, the focus is
on bugs and workflow issues, but any type of contribution is welcome.

## Development setup

1. Fork and clone the repo with `--recurse-submodules`.
2. Install dev dependencies:
   - Lua 5.5
   - [bats-core](https://github.com/bats-core/bats-core) 1.14 or later
   - [jq](https://jqlang.github.io/jq/)
   - Python 3
   - [StyLua](https://github.com/JohnnyMorganz/StyLua)
   - [rumdl](https://github.com/rvben/rumdl)
   - [reuse](https://codeberg.org/fsfe/reuse-tool)
   - [just](https://just.systems/)
3. Ensure your editor loads [`.editorconfig`](./.editorconfig).
4. Run `just` to see available tasks.
5. Read and follow [`style-guide.md`](./docs/style-guide.md) and
   [`security-model.md`](./docs/security-model.md). Changes to permission grants, privileged
   operations, or security controls must update `docs/security-model.md`,
   `plugin.toml`, and the relevant specialist review instructions together.

## Maki config

Because this project's `.maki/` loads the plugin itself, a global install of
the plugin clashes with it. Temporarily disable loading in your global config
before launching Maki in this project.

The specialists in this project use pinned model IDs for the inference provider
Synthetic. If you use a different provider, change the
`model` table before launching Maki in this project.

Support in this plugin for collaborators using different providers with
different available model IDs is planned.
