<!--
SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>

SPDX-License-Identifier: MIT
-->

# Working on `specialist-subagents`

Maki plugin providing specialist subagents with harness-enforced delegation
workflows (see `README.md` for details). This repository uses the plugin itself.
The five specialists under `.maki/` are dispatched against changes made here.

## Review gate

Run `just format` to ensure all files are formatted, and `just lint` to ensure
all files are REUSE compliant.

Run the review gate when a substantial chunk of work is complete (the user's
requested task or an approved plan), not after individual edits. Dispatch the
relevant area specialists in one `delegate` `targets` call (your judgment).
Completion requires the report's coverage table to show every changed file
passing, with no `UNCOVERED` entries, and the verdict to satisfy the verdict
condition. All three canonical verdicts count as parsed review coverage; a
missing or unknown verdict counts as nothing. Only `approve` and
`approve-with-suggestions` satisfy the completion gate (once coverage is
complete); `request-changes` leaves blocking findings unresolved; fix the
blocking findings and rerun the review to complete the same gate. Report
remaining findings to the user instead of fixing them or rerunning the
review. A satisfied gate ends automatic review for that chunk: after
addressing findings from a review that satisfied the gate, report the fixes
and do not dispatch another review unless the user asks for one or a new
substantial chunk of work is complete. Every review dispatch runs a fresh
specialist session.

- `lua-code-reviewer` — Lua: handler error propagation, permission
  declarations, maki API use, code duplication (`lua/**/*.lua`, `spec/**/*.lua`).
- `security-engineer` — the plugin's privileged surface: trust boundaries,
  permission grants, argv/path/state injection, budgets.
- `ci-security-engineer` — CI and GitHub Actions: workflow triggers, token
  permissions, script injection, action/image pinning, secrets exposure, and PR
  supply-chain risks (`.github/**`, `.gitmodules`, `external/luaunit`).
- `technical-writer` — prose against the red-hat technical writing style
  (`**/*.md`, `**/*.lua`, `**/*.bats`, `**/*.bash`, `justfile`, `**/*.toml`).
- `test-engineer` — authors the LuaUnit specs in `spec/`; delegate test-writing
  to it rather than writing specs by hand.

## Running the tests

```sh
just test
```

Run the LuaUnit suite from the repository root. Note the following
requirements:

- The suite requires plain Lua 5.x.
- Luau's require-by-string refuses this layout: `lua/specialist_subagents.lua`
  beside `lua/specialist_subagents/` is an ambiguous component.
- LuaUnit is vendored in the `external/luaunit` submodule, so clone with
  `--recurse-submodules`.

## Conventions

- Follow [`style-guide.md`](./docs/style-guide.md) for code and prose conventions and
  [`security-model.md`](./docs/security-model.md) for the permission and security model;
  `just format` and `just lint` enforce the parts that the toolchain can
  check.
- Use the `git-commit-messages` and `humanizer` skills when writing commit
  messages.
- Run `reuse annotate` on every new file to add an SPDX header.
  - Pass `--license=MIT` for code and markdown, `--license=0BSD` for
    project-config files such as `.editorconfig` and `.gitignore`.
  - Pass `--copyright=''` with your name and email address.
  - Run `reuse annotate --help` for full command usage.
- Never edit anything under `external/` — vendored submodules. The
  writing-style skill is symlinked in via `.agents/`.
- An agent writing a `maki` stub must NEVER read the Maki source; a stub is
  based on documented behaviour only (see the stubbing rule in the
  Tests section of `docs/style-guide.md`).
