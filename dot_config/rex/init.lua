-- Rex config entry point
-- Key bindings live in keys.lua and the restart_stale_agents action in
-- restart_outdated_agents.lua; this file only wires them together
require("keys")
require("restart_outdated_agents")
