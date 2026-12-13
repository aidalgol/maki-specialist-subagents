-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Fixture reviewer for the e2e suite: minimal brief, one-line verdict.
return {
    name = "pass-reviewer",
    type = "review",
    description = "Fixture reviewer that approves and reports a one-line verdict.",
    instructions = "pass-reviewer.md",
    review = { files = { "src/**" } },
}
