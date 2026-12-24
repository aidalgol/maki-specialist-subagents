-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Second fixture review variant, so a fan-out can dispatch two reviewers.
return {
    name = "alt-reviewer",
    type = "review",
    description = "Second fixture reviewer for multi-reviewer fan-outs.",
    instructions = "alt-reviewer.md",
    review = { files = { "src/**" } },
}
