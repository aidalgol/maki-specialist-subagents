-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Reviews the repository's CI and GitHub Actions configuration against the
-- CI security baseline in SECURITY.md. Keeps the .github/** glob to itself so
-- UNCOVERED suggestions stay deterministic.
return {
    name = "ci-security-engineer",
    type = "review",
    description = "Reviews CI and GitHub Actions configuration for workflow-trigger, token-permission, script-injection, pinning, secrets, and PR supply-chain risks.",
    instructions = "ci-security-engineer.md",
    model = { spec = "synthetic/hf:deepseek-ai/DeepSeek-V4.1-Flash-1214" },
    thinking = "xhigh",
    review = { files = { ".github/**" } },
}
