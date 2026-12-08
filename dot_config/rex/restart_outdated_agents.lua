-- restart_stale_agents: quit and resume agents whose binary is stale.
--
-- For each pane whose agent reports a Program Resume record, compare the
-- version of the binary the agent is running against the installed one.
-- The running version comes from the agent's own record (owner.pid) via
-- lsof, which reveals the nix store package it actually opened when it
-- started - even when launched through a profile symlink or under a login
-- shell, where the terminal's process API only shows the login/zsh direct
-- child. The installed version comes from `<prog> --version`. Stale means
-- the two versions differ.
--
-- A stale pane gets ctrl+c twice (with a pause, the TUIs exit on the
-- second press), then we wait until the reported owner pid is really
-- gone, and only then paste the recorded resume command. The resume
-- command runs in the pane's shell, so PATH resolves the freshly
-- installed binary and --resume/--session brings the conversation back.
--
-- A pane running `claude attach <id>` only shows a Claude Code background
-- session: the agent runs outside the pane, under the claude daemon, keeps
-- the version it started with, and reports no record. For those panes the
-- session's pid comes from `claude agents --json`, and a stale session is
-- restarted with `claude respawn <id>` (same session, current binary).
-- Respawn ends the attach client, so once it has exited we type
-- `claude attach <id>` into the pane again.
--
-- Panes whose agent is current, panes without a record (e.g. OpenCode,
-- which does not report yet), and panes whose versions cannot be
-- determined are left alone. Deterministic by design: same state in, same
-- restarts out. Run it when the agents are not mid-task.

local function sh(cmd)
  local ok, out = pcall(rex.exec, { "zsh", "-lc", cmd })
  return (type(out) == "table" and (out.stdout or out[1]) or out) or ""
end

-- First version-like token in a string: "2.1.334 (Claude Code)" -> 2.1.334
local function first_version(s)
  return tostring(s):match("%d+%.%d[%w%.%-]*")
end

local function installed_version(prog)
  if not prog:match("^[A-Za-z0-9._-]+$") then return nil end
  return first_version(sh(prog .. " --version 2>/dev/null"))
end

-- nix store package names end in -<version>: claude-code-2.1.332, pi-coding-agent-1.7.0
local function store_pkg_version(path)
  local name = tostring(path):match("^/nix/store/[^/]+") or ""
  name = name:match("-(.+)$") or ""
  return name:match("%-([%d%.]+)$")
end

-- The resume record's owner.pid is the agent process itself; lsof reveals
-- the nix store package it opened at start.
local function running_version(prog, pid)
  if not pid then return nil end
  local text = sh("lsof -p " .. tostring(pid) .. " 2>/dev/null | grep -oE '/nix/store/[^ ]*' | sort -u")
  for path in tostring(text):gmatch("/nix/store/%S+") do
    local pkg = path:match("^/nix/store/[^/]+") or ""
    local name = pkg:match("-(.+)$") or ""
    -- package names look like "claude-code-2.1.334"; accept an exact match
    -- or a "<prog>-" prefix so "pi" matches "pi-coding-agent"
    if name == prog or name:sub(1, #prog + 1) == prog .. "-" then
      return store_pkg_version(pkg)
    end
  end
  return nil
end

local function pid_alive(pid)
  if not pid then return false end
  return sh("kill -0 " .. tostring(pid) .. " 2>/dev/null && echo alive || echo gone"):match("alive") ~= nil
end

-- Terminal input only lands in a block the UI has rendered, so focus it
-- and give the UI a moment to surface the pane before writing.
-- com.superlogical.terminal.input never delivers; raw bytes through
-- write() do ("\3" is ctrl+c, "\r" is return).
local function focus(bid)
  pcall(rex.call, "session.focus_block", { block_id = bid })
  rex.exec{ "sleep", "2.5" }
end

local function write(sid, bid, data)
  rex.call("com.superlogical.terminal.write", {
    session_id = sid, block_id = bid, args = { data = data },
  })
end

-- Running Claude Code background sessions, from `claude agents --json`
local function background_sessions()
  local ok, list = pcall(rex.json.decode, sh("claude agents --json 2>/dev/null"))
  local out = {}
  if ok and type(list) == "table" then
    for _, a in ipairs(list) do
      if a.kind == "background" and a.pid and tostring(a.id or ""):match("^[%w%-]+$") then
        out[#out + 1] = a
      end
    end
  end
  return out
end

-- The background session `claude attach <ref>` opened: ref is its short id,
-- its session id, or part of its name, as `claude attach` accepts
local function find_background(bgs, ref)
  for _, a in ipairs(bgs) do
    if a.id == ref or a.sessionId == ref then return a end
  end
  local hit
  for _, a in ipairs(bgs) do
    if type(a.name) == "string" and a.name:find(ref, 1, true) then
      if hit then return nil end -- ambiguous
      hit = a
    end
  end
  return hit
end

-- pid and ref of the pane's foreground process when it is `claude attach <ref>`
local function attach_client(sid, bid)
  local ok, p = pcall(rex.call, "com.superlogical.terminal.process",
    { session_id = sid, block_id = bid, args = {} })
  local fg = ok and type(p) == "table" and p.foreground or nil
  if not (fg and fg.pid and tostring(fg.name or ""):find("claude", 1, true)) then return nil end
  local ref = sh("ps -o command= -p " .. tostring(fg.pid)):match("claude%S*%s+attach%s+(%S+)")
  if ref then return fg.pid, ref end
end

-- Respawn ends every attach client of the session; once this pane's has
-- exited, attach again
local function reattach(sid, bid, attach_pid, id)
  for _ = 1, 20 do
    rex.exec{ "sleep", "0.3" }
    if not pid_alive(attach_pid) then
      focus(bid)
      write(sid, bid, "claude attach " .. id .. "\r")
      return true
    end
  end
  return false
end

rex.action{
  name  = "restart_stale_agents",
  title = "Restart Outdated Agents (all panes)",
  run   = function(ctx, args)
    local s = rex.call("session.list", {})
    local versions = {}
    local restarted = 0

    -- running version and installed version of prog, when they differ
    local function stale(prog, pid)
      if versions[prog] == nil then versions[prog] = installed_version(prog) or false end
      local inst_v, run_v = versions[prog], running_version(prog, pid)
      if inst_v and run_v and inst_v ~= run_v then return run_v, inst_v end
    end

    local bgs = background_sessions()
    local bg_pids = {}
    for _, a in ipairs(bgs) do bg_pids[tostring(a.pid)] = true end
    local respawned = {}

    for _, sess in ipairs(s.sessions or {}) do
      local sid = sess.id or sess.session_id
      -- attach_all fails wholesale when any session is held by another
      -- client, and a failed wholesale attach leaves this client unable to
      -- attach anything; attach each session on its own instead
      pcall(rex.call, "session.attach", { session_id = sid })
      local ok, blocks = pcall(rex.call, "session.list_blocks", { session_id = sid })
      if not ok then
        ok, blocks = pcall(rex.call, "session.list_blocks", { session_id = sid })
      end
      local bl = (ok and type(blocks) == "table") and (blocks.blocks or blocks) or {}
      for _, b in ipairs(bl) do
        local bid = b.block_id
        local attach_pid, ref = attach_client(sid, bid)
        if attach_pid then
          local bg = find_background(bgs, ref)
          if bg and respawned[bg.id] then
            -- another pane already respawned this session
            reattach(sid, bid, attach_pid, bg.id)
          elseif bg then
            local run_v, inst_v = stale("claude", bg.pid)
            if run_v and sh("claude respawn " .. bg.id .. " 2>&1"):match("restarted") then
              respawned[bg.id] = true
              restarted = restarted + 1
              rex.log(("restart_stale_agents: respawned background session %s (claude %s -> %s)")
                :format(bg.id, run_v, inst_v))
              reattach(sid, bid, attach_pid, bg.id)
            end
          end
        else
          local ok3, rec = pcall(rex.call,
            "com.superlogical.terminal.program_resume_records",
            { session_id = sid, block_id = bid, args = {} })
          local list = ok3 and type(rec) == "table" and (rec.records or rec) or nil
          local chosen
          if type(list) == "table" then
            for _, r in ipairs(list) do
              if r.chosen and r.command then chosen = r end
            end
          end
          local owner_pid = chosen and chosen.owner and chosen.owner.pid or nil
          -- a background session's record belongs to no pane's TUI: ctrl+c
          -- here would hit whatever the pane runs, not the agent
          if chosen and chosen.command and chosen.command[1] and not bg_pids[tostring(owner_pid)] then
            local prog = tostring(chosen.command[1])
            local run_v, inst_v = stale(prog, owner_pid)
            if run_v then
              local quoted = {}
              for _, a in ipairs(chosen.command) do
                quoted[#quoted + 1] = "'" .. tostring(a):gsub("'", "'\\''") .. "'"
              end
              local cmdline = table.concat(quoted, " ")
              focus(bid)
              -- quit the stale process: the TUIs exit on the second ctrl+c
              write(sid, bid, "\3")
              rex.exec{ "sleep", "0.6" }
              write(sid, bid, "\3")
              -- wait until it actually exited; never paste into a live TUI
              local dead = false
              for _ = 1, 10 do
                rex.exec{ "sleep", "0.3" }
                if not pid_alive(owner_pid) then dead = true break end
              end
              if dead then
                -- resume with the fresh binary
                write(sid, bid, cmdline .. "\r")
                restarted = restarted + 1
                rex.log(("restart_stale_agents: restarted %s in %s (%s -> %s)")
                  :format(prog, bid, run_v, inst_v))
              end
            end
          end
        end
      end
    end
    rex.log("restart_stale_agents: restarted " .. restarted .. " stale agent pane(s)")
  end,
}
