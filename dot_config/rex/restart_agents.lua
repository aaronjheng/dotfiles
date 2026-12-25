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
--   Claude Code asks first when background tasks are running; the default
--   "Exit and stop tasks" is confirmed, so those tasks do not come back.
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
--
-- Rex stops an action after 30 seconds, so all panes quit at the same time
-- and are polled together. Panes still not done after TIME_LIMIT are left as
-- they are and named in the action's error.

local TIME_LIMIT = 24

local function sh(cmd)
  local ok, out = pcall(rex.exec, { "zsh", "-lc", cmd }, { timeout = 8 })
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

-- com.superlogical.terminal.input never delivers; raw bytes through
-- write() do ("\3" is ctrl+c, "\r" is return), whether or not the pane is
-- on screen.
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

-- Whether Claude Code's "Background work is running" dialog is open at the
-- bottom of the screen with "Exit and stop tasks" selected
local function exit_dialog_open(sid, bid)
  local out = rex.call("com.superlogical.terminal.format",
    { session_id = sid, block_id = bid, args = { trim = true } })
  local tail = (out and out.content or ""):gsub("%s+$", ""):sub(-4000)
  return tail:find("❯ 1%. Exit and stop tasks.-esc to cancel") ~= nil
end

-- The recorded resume command as a shell command line
local function shell_line(command)
  local quoted = {}
  for _, a in ipairs(command) do
    quoted[#quoted + 1] = "'" .. tostring(a):gsub("'", "'\\''") .. "'"
  end
  return table.concat(quoted, " ")
end

-- The panes to restart, as { sid, bid, pid, line, quit }: once pid is gone,
-- line is typed into the pane. quit is false for an attach client, which
-- `claude respawn` (run here) ends by itself.
local function find_panes()
  local bgs = background_sessions()
  local respawned = {}
  local panes = {}
  for _, sess in ipairs(rex.call("session.list", {}).sessions or {}) do
    local sid = sess.id or sess.session_id
    -- attach_all fails wholesale when any session is held by another
    -- client, and a failed wholesale attach leaves this client unable to
    -- attach anything; attach each session on its own instead
    pcall(rex.call, "session.attach", { session_id = sid })
    local ok, blocks = pcall(rex.call, "session.list_blocks", { session_id = sid })
    local bl = (ok and type(blocks) == "table") and (blocks.blocks or blocks) or {}
    for _, b in ipairs(bl) do
      local bid = b.block_id
      local fg = foreground(sid, bid)
      local ref = fg and fg.pid and attach_ref(fg)
      if ref then
        local bg = find_background(bgs, ref)
        if bg and not respawned[bg.id] then
          respawned[bg.id] = sh("claude respawn " .. bg.id .. " 2>&1"):match("restarted")
        end
        if bg and respawned[bg.id] then
          panes[#panes + 1] = { sid = sid, bid = bid, pid = fg.pid,
            line = "claude attach " .. bg.id, quit = false }
        end
      elseif fg and fg.pid then
        local rec = resume_record(sid, bid)
        if rec and rec.owner and runs_under(rec.owner.pid, fg.pid) then
          panes[#panes + 1] = { sid = sid, bid = bid, pid = rec.owner.pid,
            line = shell_line(rec.command), quit = true }
        end
      end
    end
  end
  return panes
end

-- Press ctrl+c twice in every pane that is due: at first, and again when the
-- agent is still there about 4 seconds later, as a busy one can spend the first
-- presses on interrupting its turn. Not once the exit dialog was confirmed.
local function press_quit(panes)
  local due = {}
  for _, p in ipairs(panes) do
    if p.quit and not p.confirmed and os.time() >= (p.next_press or 0) then
      p.next_press = os.time() + 4
      due[#due + 1] = p
    end
  end
  if #due == 0 then return end
  for _, p in ipairs(due) do write(p.sid, p.bid, "\3") end
  -- the TUIs exit on a quick second ctrl+c (pi wants it within 500ms)
  rex.exec{ "sleep", "0.25" }
  for _, p in ipairs(due) do write(p.sid, p.bid, "\3") end
end

-- Quit every agent and type its resume command once it exited, never into a
-- live TUI. Returns the panes that did not exit before the deadline.
local function restart(panes, deadline)
  while #panes > 0 and os.time() < deadline do
    press_quit(panes)
    rex.exec{ "sleep", "0.3" }
    local left = {}
    for _, p in ipairs(panes) do
      if not pid_alive(p.pid) then
        write(p.sid, p.bid, p.line .. "\r")
      else
        if p.quit and not p.confirmed and exit_dialog_open(p.sid, p.bid) then
          write(p.sid, p.bid, "\r")
          p.confirmed = true
        end
        left[#left + 1] = p
      end
    end
    panes = left
  end
  return panes
end

-- Two runs at once would both type the resume command, the second time into
-- the restarted agent
local running_until = 0

rex.action{
  name  = "restart_agents",
  title = "Restart Agents (all panes)",
  run   = function(ctx, args)
    local now = os.time()
    if now < running_until then error("already restarting agents", 0) end
    running_until = now + 30
    local panes = find_panes()
    local left = restart(panes, now + TIME_LIMIT)
    running_until = 0
    if #left > 0 then
      local names = {}
      for _, p in ipairs(left) do names[#names + 1] = p.bid .. " (" .. p.line .. ")" end
      error("did not exit: " .. table.concat(names, ", "), 0)
    end
    return { restarted = #panes }
  end,
}
