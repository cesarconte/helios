--[[
ux_tweaks.lua — Mejoras de experiencia de uso para mpv:
1. Hold-to-2x en SPACE (tap = pausa, mantener = 2× temporal)
2. Limpieza automática de watch_later al llegar a >= 93% (y restaurar si retrocedes < 90%)
3. Pausa automática al minimizar la ventana (y reanudar al restaurar si fue pausado así)
4. Recorte automático de barras negras (autocrop)
5. Presets de audio rápidos (Original / Normal / Modo nocturno / Claridad películas clásicas)
6. Mostrar archivo en Folio (org.freedesktop.FileManager1.ShowItems con fallback xdg-open)
]]

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")

-- ============================================================
-- 1. HOLD-TO-2X (SPACE)
-- ============================================================
local hold = {
    timer = nil,
    active = false,
    orig_speed = 1.0,
}

local function end_hold_speed(from_reset)
    if hold.timer then
        hold.timer:kill()
        hold.timer = nil
    end
    if hold.active then
        hold.active = false
        mp.set_property_number("speed", hold.orig_speed or 1.0)
        if not from_reset then
            mp.osd_message("", 0)
            mp.commandv("script-binding", "uosc/flash-speed")
        end
    end
end

local function on_hold_speed(event)
    if not event or not event.event then
        return
    end
    if event.event == "down" then
        if hold.timer then
            hold.timer:kill()
            hold.timer = nil
        end
        if hold.active then
            return
        end
        hold.timer = mp.add_timeout(0.25, function()
            hold.timer = nil
            hold.orig_speed = mp.get_property_number("speed") or 1.0
            hold.active = true
            if mp.get_property_bool("pause") then
                mp.set_property_bool("pause", false)
            end
            mp.set_property_number("speed", 2.0)
            mp.osd_message("2× ▶▶", 60)
            mp.commandv("script-binding", "uosc/flash-speed")
        end)
    elseif event.event == "up" then
        if hold.timer then
            hold.timer:kill()
            hold.timer = nil
            mp.commandv("cycle", "pause")
            mp.commandv("script-binding", "uosc/flash-pause-indicator")
        elseif hold.active then
            end_hold_speed(false)
        end
    end
end

mp.add_key_binding(nil, "hold-speed", on_hold_speed, { complex = true })

-- ============================================================
-- 2. LIMPIEZA AUTOMÁTICA DE WATCH_LATER (>= 93%)
-- ============================================================
local wl = {
    orig_save = nil,
    cleared = false,
}

mp.observe_property("percent-pos", "number", function(_, pct)
    if not pct then
        return
    end
    local dur = mp.get_property_number("duration")
    if not dur or dur < 300 then
        return
    end
    if pct >= 93 and not wl.cleared then
        wl.cleared = true
        if wl.orig_save == nil then
            wl.orig_save = mp.get_property_bool("save-position-on-quit")
        end
        mp.commandv("delete-watch-later-config")
        mp.set_property_bool("save-position-on-quit", false)
        msg.verbose(string.format("watch_later limpiado automáticamente (%.1f%%)", pct))
    elseif pct < 90 and wl.cleared then
        wl.cleared = false
        if wl.orig_save ~= nil then
            mp.set_property_bool("save-position-on-quit", wl.orig_save)
        end
    end
end)

-- ============================================================
-- 4. PAUSA AUTOMÁTICA AL MINIMIZAR
-- ============================================================
local min_state = {
    wayland_min = false,
    hypr_min = false,
    effective_min = false,
    paused_by_min = false,
}

local function update_minimize_pause()
    local is_min = min_state.wayland_min or min_state.hypr_min
    if is_min == min_state.effective_min then
        return
    end
    min_state.effective_min = is_min
    if is_min then
        if not mp.get_property_bool("pause") then
            min_state.paused_by_min = true
            mp.set_property_bool("pause", true)
        end
    else
        if min_state.paused_by_min then
            min_state.paused_by_min = false
            mp.set_property_bool("pause", false)
        end
    end
end

mp.observe_property("window-minimized", "bool", function(_, minimized)
    min_state.wayland_min = (minimized == true)
    update_minimize_pause()
end)

mp.observe_property("user-data/helios/hypr-minimized", "bool", function(_, minimized)
    min_state.hypr_min = (minimized == true)
    update_minimize_pause()
end)

mp.observe_property("pause", "bool", function(_, paused)
    if paused == false and min_state.paused_by_min then
        min_state.paused_by_min = false
    end
end)

-- ============================================================
-- 5. AUTOCROP (RECORTE AUTOMÁTICO DE BARRAS NEGRAS)
-- ============================================================
local crop_state = {
    timer = nil,
    orig_hwdec = nil,
    running = false,
}

local function cleanup_autocrop()
    if crop_state.timer then
        crop_state.timer:kill()
        crop_state.timer = nil
    end
    if crop_state.running then
        pcall(mp.commandv, "vf", "remove", "@autocrop_cd")
        if crop_state.orig_hwdec ~= nil then
            mp.set_property("hwdec", crop_state.orig_hwdec)
            crop_state.orig_hwdec = nil
        end
        crop_state.running = false
    end
end

local function toggle_autocrop()
    if crop_state.running then
        cleanup_autocrop()
        mp.osd_message("Detección de recorte cancelada", 1.5)
        return
    end

    local cur_crop = mp.get_property("video-crop") or ""
    if cur_crop ~= "" then
        mp.set_property("video-crop", "")
        mp.osd_message("Recorte de barras desactivado", 1.5)
        return
    end

    local vid = mp.get_property("vid")
    if not vid or vid == "no" then
        mp.osd_message("Sin pista de vídeo", 1.5)
        return
    end

    local vw = mp.get_property_number("video-params/w")
    local vh = mp.get_property_number("video-params/h")
    if not vw or not vh or vw <= 0 or vh <= 0 then
        mp.osd_message("Dimensiones de vídeo no disponibles", 1.5)
        return
    end

    local orig_hwdec = mp.get_property("hwdec") or "auto-safe"
    crop_state.orig_hwdec = orig_hwdec
    if orig_hwdec ~= "no" and orig_hwdec ~= "auto-copy" then
        mp.set_property("hwdec", "auto-copy")
    end

    local ok = mp.commandv("vf", "add", "@autocrop_cd:lavfi=[cropdetect=limit=24:round=2:reset=0]")
    if not ok then
        if orig_hwdec ~= nil then
            mp.set_property("hwdec", orig_hwdec)
            crop_state.orig_hwdec = nil
        end
        mp.osd_message("No se pudo analizar recorte", 1.5)
        return
    end

    crop_state.running = true
    mp.osd_message("Analizando barras negras…", 1.0)

    crop_state.timer = mp.add_timeout(0.45, function()
        crop_state.timer = nil
        local meta = mp.get_property_native("vf-metadata/autocrop_cd")
        cleanup_autocrop()

        if type(meta) ~= "table" then
            mp.osd_message("No se detectaron barras negras", 1.5)
            return
        end

        local cw = tonumber(meta["lavfi.cropdetect.w"])
        local ch = tonumber(meta["lavfi.cropdetect.h"])
        local cx = tonumber(meta["lavfi.cropdetect.x"])
        local cy = tonumber(meta["lavfi.cropdetect.y"])

        if cw and ch and cx and cy and cw >= 64 and ch >= 64
            and ((vw - cw) >= 8 or (vh - ch) >= 8)
        then
            local spec = string.format("%dx%d+%d+%d", cw, ch, cx, cy)
            mp.set_property("video-crop", spec)
            mp.osd_message("Recorte aplicado: " .. spec, 1.8)
        else
            mp.osd_message("No se detectaron barras negras", 1.5)
        end
    end)
end

mp.add_key_binding(nil, "autocrop", toggle_autocrop)

-- ============================================================
-- 10. PRESETS DE AUDIO RÁPIDOS + BOTÓN UOSC (4 MODOS)
-- ============================================================
local NORMAL_AUDIO_CHANNELS = "stereo"
local NORMAL_NORMALIZE_DOWNMIX = true
local RAW_AUDIO_CHANNELS = "auto-safe"
local RAW_NORMALIZE_DOWNMIX = false
local NIGHT_AF = "@nightmode:lavfi=[dynaudnorm=f=150:g=15:p=0.9]"
local CLASSIC_AF = "@classic_clarity:lavfi=[highpass=f=85,equalizer=f=2800:width_type=q:width=1.2:g=3,dynaudnorm=f=200:g=15:p=0.85]"

local audio_state = {
    raw = false,
    last_json = "",
}

local function has_af_label(label)
    local af = mp.get_property_native("af") or {}
    for _, f in ipairs(af) do
        if f.label == label and f.enabled ~= false then
            return true
        end
    end
    return false
end

local function remove_af_label(label)
    if has_af_label(label) then
        pcall(mp.commandv, "af", "remove", "@" .. label)
    end
end

local function is_downmix_af(f)
    if f.label == "cinema_downmix" then
        return true
    end
    if f.name == "lavfi" and type(f.params) == "table" then
        local graph = f.params.graph or f.params[1] or ""
        if type(graph) == "string" and string.find(graph, "pan=stereo", 1, true) then
            return true
        end
    end
    return false
end

local function set_downmix_af_enabled(enabled)
    local af = mp.get_property_native("af")
    if type(af) ~= "table" then
        return
    end
    local changed = false
    for _, f in ipairs(af) do
        if is_downmix_af(f) and (f.enabled ~= false) ~= enabled then
            f.enabled = enabled
            changed = true
        end
    end
    if changed then
        mp.set_property_native("af", af)
    end
end

local function get_audio_mode()
    if has_af_label("nightmode") then
        return "night"
    elseif has_af_label("classic_clarity") then
        return "classic"
    elseif audio_state.raw then
        return "original"
    else
        return "normal"
    end
end

local AUDIO_BUTTON_MODES = {
    night = {
        icon = "bedtime",
        active = true,
        tooltip = "Audio: Modo nocturno (diálogos)",
    },
    classic = {
        icon = "hearing",
        active = true,
        tooltip = "Audio: Claridad (películas clásicas)",
    },
    original = {
        icon = "graphic_eq",
        active = false,
        tooltip = "Audio: Original (sin procesado)",
    },
    normal = {
        icon = "equalizer",
        active = true,
        tooltip = "Audio: Normal (downmix estéreo)",
    },
}

local function update_uosc_audio_button(force)
    local cfg = AUDIO_BUTTON_MODES[get_audio_mode()]
    local payload = {
        icon = cfg.icon,
        active = cfg.active,
        tooltip = cfg.tooltip,
        command = "script-binding ux_tweaks/audio-preset-cycle",
        hide = false,
    }
    local encoded = utils.format_json(payload)
    if not encoded then
        return
    end
    if not force and encoded == audio_state.last_json then
        return
    end
    audio_state.last_json = encoded
    mp.commandv("script-message-to", "uosc", "set-button", "audio_preset", encoded)
end

local function apply_helios_base_audio()
    audio_state.raw = false
    mp.set_property("audio-channels", NORMAL_AUDIO_CHANNELS)
    mp.set_property_bool("audio-normalize-downmix", NORMAL_NORMALIZE_DOWNMIX)
    set_downmix_af_enabled(true)
end

local function apply_audio_original()
    audio_state.raw = true
    remove_af_label("nightmode")
    remove_af_label("classic_clarity")
    set_downmix_af_enabled(false)
    mp.set_property("audio-channels", RAW_AUDIO_CHANNELS)
    mp.set_property_bool("audio-normalize-downmix", RAW_NORMALIZE_DOWNMIX)
    update_uosc_audio_button(false)
    mp.osd_message("Audio: Original (sin procesado)", 1.6)
end

local function apply_audio_normal()
    remove_af_label("nightmode")
    remove_af_label("classic_clarity")
    apply_helios_base_audio()
    update_uosc_audio_button(false)
    mp.osd_message("Audio: Normal (downmix estéreo)", 1.5)
end

local function apply_audio_night()
    remove_af_label("classic_clarity")
    apply_helios_base_audio()
    if not has_af_label("nightmode") then
        mp.commandv("af", "add", NIGHT_AF)
    end
    update_uosc_audio_button(false)
    mp.osd_message("Audio: Modo nocturno (diálogos)", 1.6)
end

local function apply_audio_classic()
    remove_af_label("nightmode")
    apply_helios_base_audio()
    if not has_af_label("classic_clarity") then
        mp.commandv("af", "add", CLASSIC_AF)
    end
    update_uosc_audio_button(false)
    mp.osd_message("Audio: Claridad (películas clásicas)", 1.6)
end

local function audio_preset_original()
    apply_audio_original()
end

local function audio_preset_normal()
    if get_audio_mode() == "normal" then
        apply_audio_original()
    else
        apply_audio_normal()
    end
end

local function audio_preset_night()
    if get_audio_mode() == "night" then
        apply_audio_original()
    else
        apply_audio_night()
    end
end

local function audio_preset_classic()
    if get_audio_mode() == "classic" then
        apply_audio_original()
    else
        apply_audio_classic()
    end
end

local function audio_preset_cycle()
    local mode = get_audio_mode()
    if mode == "normal" then
        apply_audio_night()
    elseif mode == "night" then
        apply_audio_classic()
    elseif mode == "classic" then
        apply_audio_original()
    else
        apply_audio_normal()
    end
end

mp.observe_property("af", "native", function()
    if has_af_label("nightmode") or has_af_label("classic_clarity") then
        audio_state.raw = false
    elseif audio_state.raw then
        set_downmix_af_enabled(false)
    end
    update_uosc_audio_button(false)
end)

mp.add_key_binding(nil, "audio-preset-cycle", audio_preset_cycle)
mp.add_key_binding(nil, "audio-preset-original", audio_preset_original)
mp.add_key_binding(nil, "audio-preset-normal", audio_preset_normal)
mp.add_key_binding(nil, "audio-preset-night", audio_preset_night)
mp.add_key_binding(nil, "audio-preset-classic", audio_preset_classic)

update_uosc_audio_button(true)
mp.add_timeout(0.5, function() update_uosc_audio_button(true) end)

-- ============================================================
-- 11. MOSTRAR EN FOLIO (FileManager1.ShowItems + fallback xdg-open)
-- ============================================================
local function path_to_file_uri(path)
    local encoded = path:gsub("([^%w%-%._~/])", function(c)
        return string.format("%%%02X", string.byte(c))
    end)
    if encoded:sub(1, 1) ~= "/" then
        encoded = "/" .. encoded
    end
    return "file://" .. encoded
end

local function show_in_directory()
    local path = mp.get_property("path")
    if not path or path == "" or path:match("^%a+://") then
        return
    end
    if path:sub(1, 1) ~= "/" then
        local cwd = mp.get_property("working-directory") or ""
        if cwd ~= "" then
            path = utils.join_path(cwd, path)
        end
    end

    local dirname = utils.split_path(path)
    local uri = path_to_file_uri(path)

    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = {
            "busctl", "--user", "call",
            "org.freedesktop.FileManager1",
            "/org/freedesktop/FileManager1",
            "org.freedesktop.FileManager1",
            "ShowItems", "ass", "1", uri, "",
        },
    }, function(success, result)
        if not success or not result or result.status ~= 0 then
            if dirname and dirname ~= "" then
                mp.command_native_async({
                    name = "subprocess",
                    playback_only = false,
                    detach = true,
                    args = { "xdg-open", dirname },
                }, function() end)
            end
        end
    end)
end

local function register_uosc_overrides()
    mp.commandv(
        "script-message-to",
        "uosc",
        "overwrite-binding",
        "show-in-directory",
        "script-binding ux_tweaks/show-in-directory"
    )
end

mp.add_key_binding(nil, "show-in-directory", show_in_directory)
register_uosc_overrides()
mp.add_timeout(0.5, register_uosc_overrides)

-- ============================================================
-- RESET EN CAMBIO / FIN DE ARCHIVO
-- ============================================================
local function reset_file_state()
    end_hold_speed(true)
    cleanup_autocrop()
    min_state.paused_by_min = false
    if wl.cleared and wl.orig_save ~= nil then
        mp.set_property_bool("save-position-on-quit", wl.orig_save)
    end
    wl.cleared = false
    wl.orig_save = nil
    if (mp.get_property("video-crop") or "") ~= "" then
        mp.set_property("video-crop", "")
    end
end

mp.register_event("file-loaded", function()
    reset_file_state()
    register_uosc_overrides()
    if audio_state.raw then
        set_downmix_af_enabled(false)
        mp.set_property("audio-channels", RAW_AUDIO_CHANNELS)
        mp.set_property_bool("audio-normalize-downmix", RAW_NORMALIZE_DOWNMIX)
    end
    update_uosc_audio_button(true)
end)
mp.register_event("end-file", reset_file_state)
