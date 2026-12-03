--[[
undo_redo.lua — Deshacer y rehacer saltos en la línea de tiempo de mpv
Atajos recomendados en input.conf:
  Ctrl+z script-binding undo_redo/undo
  Ctrl+y script-binding undo_redo/redo
]]

local mp = require("mp")

local MAX_HISTORY = 50

local state = {
    undo_stack = {},
    redo_stack = {},
    last_pos = nil,
    pending_from = nil,
    seeking = false,
    internal_seek = false,
}

local function format_time(sec)
    if not sec or sec < 0 then
        sec = 0
    end
    local total = math.floor(sec + 0.5)
    local h = math.floor(total / 3600)
    local m = math.floor((total % 3600) / 60)
    local s = total % 60
    if h > 0 then
        return string.format("%d:%02d:%02d", h, m, s)
    end
    return string.format("%02d:%02d", m, s)
end

local function reset()
    state.undo_stack = {}
    state.redo_stack = {}
    state.last_pos = nil
    state.pending_from = nil
    state.seeking = false
    state.internal_seek = false
end

local function push_undo(pos)
    table.insert(state.undo_stack, pos)
    if #state.undo_stack > MAX_HISTORY then
        table.remove(state.undo_stack, 1)
    end
    state.redo_stack = {}
end

local function do_undo()
    if #state.undo_stack == 0 then
        mp.osd_message("Nada que deshacer", 1.2)
        return
    end
    local cur = mp.get_property_number("time-pos")
    local target = table.remove(state.undo_stack)
    if cur then
        table.insert(state.redo_stack, cur)
    end
    state.internal_seek = true
    state.seeking = false
    state.pending_from = nil
    mp.commandv("seek", target, "absolute", "exact")
    mp.osd_message("Deshacer salto → " .. format_time(target), 1.5)
end

local function do_redo()
    if #state.redo_stack == 0 then
        mp.osd_message("Nada que rehacer", 1.2)
        return
    end
    local cur = mp.get_property_number("time-pos")
    local target = table.remove(state.redo_stack)
    if cur then
        table.insert(state.undo_stack, cur)
    end
    state.internal_seek = true
    state.seeking = false
    state.pending_from = nil
    mp.commandv("seek", target, "absolute", "exact")
    mp.osd_message("Rehacer salto → " .. format_time(target), 1.5)
end

mp.register_event("file-loaded", function()
    reset()
    state.last_pos = mp.get_property_number("time-pos")
end)

mp.register_event("end-file", reset)

mp.observe_property("time-pos", "number", function(_, pos)
    if not state.seeking and not state.internal_seek and pos then
        state.last_pos = pos
    end
end)

mp.register_event("seek", function()
    if state.internal_seek then
        return
    end
    if not state.seeking then
        state.pending_from = state.last_pos
        state.seeking = true
    end
end)

mp.register_event("playback-restart", function()
    local cur = mp.get_property_number("time-pos")
    if state.internal_seek then
        state.internal_seek = false
        state.seeking = false
        state.pending_from = nil
        state.last_pos = cur
        return
    end
    if state.seeking then
        if state.pending_from and cur and math.abs(cur - state.pending_from) >= 1.5 then
            push_undo(state.pending_from)
        end
        state.seeking = false
        state.pending_from = nil
        state.last_pos = cur
    end
end)

mp.add_key_binding(nil, "undo", do_undo)
mp.add_key_binding(nil, "redo", do_redo)
