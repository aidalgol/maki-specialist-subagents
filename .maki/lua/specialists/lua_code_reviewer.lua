-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Reviews this plugin's own Lua for handler error propagation, permission
-- declarations, API use, and code duplication. Demonstrates deterministic
-- loading of a builtin skill (maki-plugin-dev).
return {
    name = "lua-code-reviewer",
    type = "review",
    description = "Reviews Lua for maki API misuse, error propagation, permission declarations, code duplication, and conventions.",
    instructions = "lua-code-reviewer.md",
    model = { spec = "synthetic/hf:deepseek-ai/DeepSeek-V4.1-Flash-1017" },
    thinking = "xhigh",
    review = { files = { "lua/**/*.lua", "spec/**/*.lua" } },
    skills = { "maki-plugin-dev" },
}
