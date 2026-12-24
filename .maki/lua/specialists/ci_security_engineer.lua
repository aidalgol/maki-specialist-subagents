-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Reviews the repository's CI and GitHub Actions configuration, .gitmodules,
-- and the external/luaunit submodule gitlink against the CI security baseline
-- in docs/security-model.md. .github/** belongs to this specialist, but technical-writer's
-- **/*.md also matches Markdown under .github/; suggestions report every
-- specialist with a matching review.files glob.
return {
    name = "ci-security-engineer",
    type = "review",
    description = "Reviews CI and GitHub Actions configuration, .gitmodules, and the external/luaunit submodule gitlink for workflow-trigger, token-permission, script-injection, pinning, secrets, setup steps, sandbox policy, and PR supply-chain risks.",
    instructions = "ci-security-engineer.md",
    model = { spec = "synthetic/hf:deepseek-ai/DeepSeek-V4.1-Flash-1214" },
    thinking = "xhigh",
    review = { files = { ".github/**", ".gitmodules", "external/luaunit" } },
}
