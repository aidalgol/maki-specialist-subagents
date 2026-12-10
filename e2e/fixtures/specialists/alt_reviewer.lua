-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Second fixture review variant: the review ledger keys entries per
-- specialist, so a second reviewer is needed to assert per-specialist
-- cache keying.
return {
    name = "alt-reviewer",
    type = "review",
    description = "Second fixture reviewer; keeps review-cache keying per specialist.",
    instructions = "alt-reviewer.md",
    review = { files = { "src/**" } },
}
