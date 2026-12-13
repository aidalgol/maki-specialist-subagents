-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Reviews prose written by any other agent: docs and code comments. Uses the
-- project skill that ships with this repo (reachable through the .agents/
-- symlink into the external/ submodule).
return {
    name = "technical-writer",
    type = "review",
    description = "Reviews documentation and code comments against the red-hat technical writing style and flags AI tells with the humanizer skill.",
    instructions = "technical-writer.md",
    model = { spec = "synthetic/hf:thinkingmachines/Inkling-2-Mini" },
    thinking = "high",
    review = { files = { "**/*.md", "**/*.lua", "**/*.bats", "**/*.bash", "justfile", "**/*.toml" } },
    skills = { "red-hat-tech-writing-style", "humanizer" },
}
