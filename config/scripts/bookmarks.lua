--[[
bookmarks.lua — Marcadores personales por vídeo con menú nativo uosc
Atajos por defecto en input.conf:
  M      script-binding bookmarks/add
  Alt+m  script-binding bookmarks/menu
]]

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")

local script_name = mp.get_script_name()
local helios_state = os.getenv("HELIOS_STATE_DIR")
local state_dir = (helios_state and helios_state ~= "")
    and helios_state
    or mp.command_native({"expand-path", "~~state/"})
local store_path = utils.join_path(state_dir, "bookmarks.json")

local function format_time(sec)
    if not sec or sec < 0 then sec = 0 end
    local total = math.floor(sec + 0.5)
    local h = math.floor(total / 3600)
    local m = math.floor((total % 3600) / 60)
    local s = total % 60
    if h > 0 then
        return string.format("%d:%02d:%02d", h, m, s)
    end
    return string.format("%02d:%02d", m, s)
end

local function current_media_key()
    local path = mp.get_property("path")
    if not path or path == "" then
        return nil
    end
    if not path:match("^%a+://") and path:sub(1, 1) ~= "/" then
        local cwd = mp.get_property("working-directory") or ""
        if cwd ~= "" then
            path = utils.join_path(cwd, path)
        end
    end
    return path
end

local function load_store()
    local f = io.open(store_path, "r")
    if not f then
        return {}
    end
    local content = f:read("*a")
    f:close()
    if not content or content == "" then
        return {}
    end
    local data = utils.parse_json(content)
    if type(data) ~= "table" then
        return {}
    end
    return data
end

local function save_store(data)
    mp.command_native({
        name = "subprocess",
        playback_only = false,
        args = {"mkdir", "-p", state_dir},
    })
    local encoded = utils.format_json(data)
    if not encoded then
        msg.error("No se pudieron serializar los marcadores")
        return false
    end
    local f, err = io.open(store_path, "w")
    if not f then
        msg.error("Error guardando bookmarks.json: " .. tostring(err))
        return false
    end
    f:write(encoded)
    f:close()
    return true
end

local function get_bookmarks_for(key)
    local store = load_store()
    local list = store[key]
    if type(list) ~= "table" then
        return {}, store
    end
    return list, store
end

local function add_bookmark()
    local key = current_media_key()
    local pos = mp.get_property_number("time-pos")
    if not key or not pos then
        mp.osd_message("No hay reproducción activa para marcar", 1.5)
        return false
    end

    local list, store = get_bookmarks_for(key)
    local ch_title = mp.get_property("chapter-metadata/title")
    local label = (ch_title and ch_title ~= "")
        and ch_title
        or ("Escena " .. format_time(pos))

    table.insert(list, {
        time = pos,
        label = label,
    })
    table.sort(list, function(a, b)
        return (a.time or 0) < (b.time or 0)
    end)

    store[key] = list
    if save_store(store) then
        mp.osd_message(string.format("Marcador guardado (%s) ✓", format_time(pos)), 1.6)
        return true
    end
    return false
end

local function build_menu_data()
    local key = current_media_key()
    local list = key and get_bookmarks_for(key) or {}
    local items = {
        {
            title = "Añadir marcador aquí",
            icon = "bookmark_add",
            value = "__add__",
            bold = true,
            keep_open = true,
        },
    }

    if #list == 0 then
        table.insert(items, {
            title = "Sin marcadores en este vídeo",
            italic = true,
            muted = true,
            selectable = false,
            value = "ignore",
        })
    else
        items[1].separator = true
        for idx, bm in ipairs(list) do
            table.insert(items, {
                title = bm.label or ("Marcador " .. idx),
                hint = format_time(bm.time),
                icon = "bookmark",
                value = idx,
            })
        end
    end

    return {
        type = "bookmarks",
        title = "Marcadores",
        items = items,
        item_actions = {
            { name = "delete", icon = "delete", label = "Eliminar" },
        },
        item_actions_place = "inside",
        callback = { script_name, "bookmark-action" },
    }
end

local function open_menu()
    local json = utils.format_json(build_menu_data())
    if json then
        mp.commandv("script-message-to", "uosc", "open-menu", json)
    end
end

mp.register_script_message("bookmark-action", function(event_json)
    local ev = utils.parse_json(event_json)
    if type(ev) ~= "table" or ev.type ~= "activate" then
        return
    end

    if ev.value == "__add__" then
        if add_bookmark() then
            local json = utils.format_json(build_menu_data())
            if json then
                mp.commandv("script-message-to", "uosc", "update-menu", json)
            end
        end
        return
    end

    local idx = tonumber(ev.value)
    local key = current_media_key()
    if not idx or not key then
        return
    end

    local list, store = get_bookmarks_for(key)
    local bm = list[idx]
    if not bm then
        return
    end

    if ev.action == "delete" then
        table.remove(list, idx)
        if #list == 0 then
            store[key] = nil
        else
            store[key] = list
        end
        save_store(store)
        local json = utils.format_json(build_menu_data())
        if json then
            mp.commandv("script-message-to", "uosc", "update-menu", json)
        end
        return
    end

    mp.commandv("seek", bm.time, "absolute", "exact")
    mp.commandv("script-message-to", "uosc", "close-menu", "bookmarks")
    mp.osd_message(string.format("Marcador → %s", format_time(bm.time)), 1.4)
end)

mp.add_key_binding(nil, "add", add_bookmark)
mp.add_key_binding(nil, "menu", open_menu)
