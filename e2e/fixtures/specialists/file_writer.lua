-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Fixture implementer for the e2e suite: creates the file its brief names,
-- with the content its brief gives, and can be asked to attempt nested
-- delegate calls so the harness refusals surface in its report.
return {
    name = "file-writer",
    type = "implementation",
    description = "Fixture implementer: creates the file its brief names with the content its brief gives.",
    instructions = "file-writer.md",
    delegate = { reviews = true },
}
