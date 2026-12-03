--[[
ux_tweaks.lua — Mejoras de experiencia de uso para mpv:
1. Hold-to-2x en SPACE (tap = pausa, mantener = 2× temporal)
2. Limpieza automática de watch_later al llegar a >= 93% (y restaurar si retrocedes < 90%)
3. Pausa automática al minimizar la ventana (y reanudar al restaurar si fue pausado así)
4. Recorte automático de barras negras (autocrop)
5. Presets de audio rápidos (Normal / Modo nocturno / Claridad películas clásicas)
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
    paused_by_min = false,
}

mp.observe_property("window-minimized", "bool", function(_, minimized)
    if minimized == true then
        if not mp.get_property_bool("pause") then
            min_state.paused_by_min = true
            mp.set_property_bool("pause", true)
        end
    elseif minimized == false then
        if min_state.paused_by_min then
            min_state.paused_by_min = false
            mp.set_property_bool("pause", false)
        end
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
-- 10. PRESETS DE AUDIO RÁPIDOS + BOTÓN UOSC (3 MODOS)
-- ============================================================
local audio_btn_state = {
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

local function update_uosc_audio_button(force)
    local payload
    if has_af_label("nightmode") then
        payload = {
            icon = "bedtime",
            active = true,
            tooltip = "Audio: Modo nocturno (diálogos)",
            command = "script-binding ux_tweaks/audio-preset-cycle",
            hide = false,
        }
    elseif has_af_label("classic_clarity") then
        payload = {
            icon = "hearing",
            active = true,
            tooltip = "Audio: Claridad (películas clásicas)",
            command = "script-binding ux_tweaks/audio-preset-cycle",
            hide = false,
        }
    else
        payload = {
            icon = "equalizer",
            active = false,
            tooltip = "Audio: Normal",
            command = "script-binding ux_tweaks/audio-preset-cycle",
            hide = false,
        }
    end
    local encoded = utils.format_json(payload)
    if not encoded then
        return
    end
    if not force and encoded == audio_btn_state.last_json then
        return
    end
    audio_btn_state.last_json = encoded
    mp.commandv("script-message-to", "uosc", "set-button", "audio_preset", encoded)
end

local function audio_preset_normal()
    remove_af_label("nightmode")
    remove_af_label("classic_clarity")
    update_uosc_audio_button(false)
    mp.osd_message("Audio: Normal", 1.5)
end

local function audio_preset_night()
    remove_af_label("classic_clarity")
    if has_af_label("nightmode") then
        remove_af_label("nightmode")
        mp.osd_message("Audio: Normal", 1.5)
    else
        mp.commandv("af", "add", "@nightmode:lavfi=[dynaudnorm=f=150:g=15:p=0.9]")
        mp.osd_message("Audio: Modo nocturno (diálogos)", 1.6)
    end
    update_uosc_audio_button(false)
end

local function audio_preset_classic()
    remove_af_label("nightmode")
    if has_af_label("classic_clarity") then
        remove_af_label("classic_clarity")
        mp.osd_message("Audio: Normal", 1.5)
    else
        mp.commandv("af", "add", "@classic_clarity:lavfi=[highpass=f=85,equalizer=f=2800:width_type=q:width=1.2:g=3,dynaudnorm=f=200:g=15:p=0.85]")
        mp.osd_message("Audio: Claridad (películas clásicas)", 1.6)
    end
    update_uosc_audio_button(false)
end

local function audio_preset_cycle()
    if has_af_label("nightmode") then
        remove_af_label("nightmode")
        mp.commandv("af", "add", "@classic_clarity:lavfi=[highpass=f=85,equalizer=f=2800:width_type=q:width=1.2:g=3,dynaudnorm=f=200:g=15:p=0.85]")
        mp.osd_message("Audio: Claridad (películas clásicas)", 1.6)
    elseif has_af_label("classic_clarity") then
        remove_af_label("classic_clarity")
        mp.osd_message("Audio: Normal", 1.5)
    else
        mp.commandv("af", "add", "@nightmode:lavfi=[dynaudnorm=f=150:g=15:p=0.9]")
        mp.osd_message("Audio: Modo nocturno (diálogos)", 1.6)
    end
    update_uosc_audio_button(false)
end

mp.observe_property("af", "native", function()
    update_uosc_audio_button(false)
end)

mp.add_key_binding(nil, "audio-preset-cycle", audio_preset_cycle)
mp.add_key_binding(nil, "audio-preset-normal", audio_preset_normal)
mp.add_key_binding(nil, "audio-preset-night", audio_preset_night)
mp.add_key_binding(nil, "audio-preset-classic", audio_preset_classic)

update_uosc_audio_button(true)
mp.add_timeout(0.5, function() update_uosc_audio_button(true) end)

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
    update_uosc_audio_button(true)
end)
mp.register_event("end-file", reset_file_state)
