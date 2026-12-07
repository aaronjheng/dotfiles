-- 键位绑定 — 从 Ghostty 迁移
-- 参考:https://www.superlogical.com/rex/docs/customize/keyboard-shortcuts
-- 由 init.lua 通过 require("keys") 加载

-- Ghostty: keybind = cmd+left=previous_tab / cmd+right=next_tab
-- (覆盖 Rex 默认的 pane.send_key —— cmd+left/right 默认发给终端当 home/end)
rex.bind("cmd+left", "client.tab.previous")
rex.bind("cmd+right", "client.tab.next")

-- Ghostty: cmd+left_bracket / cmd+right_bracket 也切 tab
-- 注意:这会覆盖 Rex 默认的 pane 焦点切换(cmd+[ / cmd+]);
-- 分屏焦点仍可用 alt+cmd+方向键
rex.bind("cmd+[", "client.tab.previous")
rex.bind("cmd+]", "client.tab.next")

-- Ghostty: super+v=paste_from_clipboard(显式绑定粘贴)
rex.bind("cmd+v", "pane.paste")
