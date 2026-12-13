-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Second fixture implementer: same contract as file-writer. The claims
-- tests need two implementation specialists to observe a cross-specialist
-- claim conflict inside one fan-out (same-specialist overlap is exempt).
return {
    name = "copy-writer",
    type = "implementation",
    description = "Second fixture implementer: creates the file its brief names with the content its brief gives.",
    instructions = "file-writer.md",
    delegate = { reviews = true },
}
