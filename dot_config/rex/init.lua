-- Rex 配置入口
-- 键位绑定拆分在 keys.lua,restart_stale_agents 动作拆分在 restart_outdated_agents.lua,此处只负责装配
require("keys")
require("restart_outdated_agents")
