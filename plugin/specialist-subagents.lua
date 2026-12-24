-- SPDX-FileCopyrightText: 2026 Aidan Gauland <aidalgol+git@fastmail.net>
--
-- SPDX-License-Identifier: MIT

-- Package entrypoint. Maki runs every plugin/*.lua in a pack-installed
-- package, unless the install declares a custom load function, which then
-- loads the package in its place; the module registers everything (delegate,
-- /specialists, the prompt hint, the permission relay, the compact-defer
-- slot layer) at require time either way.
--
-- This file reads no options: Maki scopes require to the calling config dir,
-- so a pack-installed module is unreachable from init.lua. To configure a
-- pack install, pass maki.pack.add a custom `load` function that calls
-- require("specialist_subagents").setup(opts). It runs as the package owner,
-- so the require inside it reaches the module (see README, Configuration).
require("specialist_subagents")
