-- Key bindings, migrated from Ghostty
-- Reference: https://www.superlogical.com/rex/docs/customize/keyboard-shortcuts
-- Loaded by init.lua via require("keys")

-- Ghostty: keybind = cmd+left=previous_tab / cmd+right=next_tab
-- (overrides Rex's default pane.send_key, which sends cmd+left/right to the
-- terminal as home/end)
rex.bind("cmd+left", "client.tab.previous")
rex.bind("cmd+right", "client.tab.next")

-- Ghostty: cmd+left_bracket / cmd+right_bracket also switch tabs
-- Note: this overrides Rex's default pane focus switching (cmd+[ / cmd+]);
-- split focus is still available with alt+cmd+arrow keys
rex.bind("cmd+[", "client.tab.previous")
rex.bind("cmd+]", "client.tab.next")

-- Ghostty: super+v=paste_from_clipboard (bind paste explicitly)
rex.bind("cmd+v", "pane.paste")
