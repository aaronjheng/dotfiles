-- restart_agents: quit every agent in every pane and resume it.
--
-- Two kinds of panes hold an agent:
--
-- * A pane whose agent (claude, pi, ...) reports a Program Resume record
--   and still runs in the pane (the record's owner.pid is the pane's
--   foreground process or runs under it, e.g. below a wrapper script; a
--   record whose agent has since exited is ignored).
--   It gets ctrl+c twice in quick succession (the TUIs exit on the second
--   press); once the owner pid is really gone, the recorded resume command is
--   pasted. It runs in the pane's shell, so PATH resolves the installed
--   binary and --resume/--session brings the conversation back.
--
-- * A pane running `claude attach <id>`, which only shows a Claude Code
--   background session: the agent runs outside the pane, under the claude
--   daemon, and reports no record. The session is restarted with
--   `claude respawn <id>` (same session, installed binary). Respawn ends
--   the attach client, so once it has exited we type `claude attach <id>`
--   into the pane again.
--
-- Turning an attach pane into a normal interactive session: there is no
-- in-place conversion (`claude --resume <sessionId>` just re-attaches; the
-- background kind is registered in the daemon). Fork instead:
-- `claude --fork-session --resume <sessionId>` copies the transcript to a
-- new session id as a foreground interactive session. Worth it when
-- attach's trailing empty OSC 52 breaks drag-copy (the clipboard ends up
-- empty after a correct-text OSC 52). Costs divergence: results landing in
-- the background session afterwards don't reach the fork. Short id to
-- sessionId: `claude agents --json --all`.
--
-- Panes without an agent, or whose agent reports no record (e.g. OpenCode),
-- are left alone. Agents are restarted whether busy or not, so run it when
-- they are not mid-task; run from inside an agent, it restarts that agent
-- too.

local function sh(cmd)
  local ok, out = pcall(rex.exec, { "zsh", "-lc", cmd })
  return (type(out) == "table" and (out.stdout or out[1]) or out) or ""
end

local function pid_alive(pid)
  if not pid then return false end
  return sh("kill -0 " .. tostring(pid) .. " 2>/dev/null && echo alive || echo gone"):match("alive") ~= nil
end

-- Whether pid is ancestor or one of its descendants
local function runs_under(pid, ancestor)
  pid, ancestor = tonumber(pid), tonumber(ancestor)
  if not (pid and ancestor) then return false end
  return sh(([[p=%d; while [ "$p" -gt 1 ]; do
    [ "$p" -eq %d ] && echo yes && exit
    p=$(ps -o ppid= -p "$p" | tr -d ' '); [ -n "$p" ] || exit
  done]]):format(pid, ancestor)):match("yes") ~= nil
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

-- The pane's foreground process: { pid = ..., name = ... }
local function foreground(sid, bid)
  local ok, p = pcall(rex.call, "com.superlogical.terminal.process",
    { session_id = sid, block_id = bid, args = {} })
  return ok and type(p) == "table" and p.foreground or nil
end

-- The pane's chosen Program Resume record
local function resume_record(sid, bid)
  local ok, rec = pcall(rex.call, "com.superlogical.terminal.program_resume_records",
    { session_id = sid, block_id = bid, args = {} })
  local list = ok and type(rec) == "table" and (rec.records or rec) or nil
  local chosen
  if type(list) == "table" then
    for _, r in ipairs(list) do
      if r.chosen and r.command and r.command[1] then chosen = r end
    end
  end
  return chosen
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

-- The ref of `claude attach <ref>` when that is the foreground process
local function attach_ref(fg)
  if not tostring(fg.name or ""):find("claude", 1, true) then return nil end
  return sh("ps -o command= -p " .. tostring(fg.pid)):match("claude%S*%s+attach%s+(%S+)")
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

-- Quit the agent in the pane and paste its resume command
local function restart_in_pane(sid, bid, rec)
  local quoted = {}
  for _, a in ipairs(rec.command) do
    quoted[#quoted + 1] = "'" .. tostring(a):gsub("'", "'\\''") .. "'"
  end
  focus(bid)
  -- the TUIs exit on a quick second ctrl+c (pi wants it within 500ms)
  write(sid, bid, "\3")
  rex.exec{ "sleep", "0.25" }
  write(sid, bid, "\3")
  -- wait until it actually exited; never paste into a live TUI
  for _ = 1, 10 do
    rex.exec{ "sleep", "0.3" }
    if not pid_alive(rec.owner.pid) then
      write(sid, bid, table.concat(quoted, " ") .. "\r")
      return true
    end
  end
  return false
end

rex.action{
  name  = "restart_agents",
  title = "Restart Agents (all panes)",
  run   = function(ctx, args)
    local s = rex.call("session.list", {})
    local bgs = background_sessions()
    local respawned = {}
    local restarted = 0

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
        local fg = foreground(sid, bid)
        local ref = fg and fg.pid and attach_ref(fg)
        if ref then
          local bg = find_background(bgs, ref)
          if bg and respawned[bg.id] then
            -- another pane already respawned this session
            reattach(sid, bid, fg.pid, bg.id)
          elseif bg and sh("claude respawn " .. bg.id .. " 2>&1"):match("restarted") then
            respawned[bg.id] = true
            restarted = restarted + 1
            rex.log("restart_agents: respawned background session " .. bg.id)
            reattach(sid, bid, fg.pid, bg.id)
          end
        elseif fg and fg.pid then
          local rec = resume_record(sid, bid)
          if rec and rec.owner and runs_under(rec.owner.pid, fg.pid)
            and restart_in_pane(sid, bid, rec) then
            restarted = restarted + 1
            rex.log(("restart_agents: restarted %s in %s"):format(tostring(rec.command[1]), bid))
          end
        end
      end
    end
    rex.log("restart_agents: restarted " .. restarted .. " agent pane(s)")
  end,
}
