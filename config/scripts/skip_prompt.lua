--[[
skip_prompt.lua — Aviso interactivo para saltar intros/segmentos en mpv
- Capítulos de MKV (español/inglés/anime + heurística opcional para capítulos sin nombre)
- SponsorBlock en YouTube vía yt-dlp (asíncrono, interactivo)
- Salto inteligente por detección de silencio para archivos sin capítulos (smart-skip)
]]

local mp = require("mp")
local msg = require("mp.msg")
local options = require("mp.options")
local utils = require("mp.utils")
local assdraw = require("mp.assdraw")

local opts = {
    enable_chapters = true,
    enable_unnamed_episode_chapters = true,
    enable_sponsorblock = true,
    sponsorblock_categories = "sponsor,intro,outro,selfpromo,interaction,preview",
    enable_silence_skip = true,
    silence_noise_db = -30,
    silence_min_duration = 0.4,
    silence_max_skip = 135,
    silence_skip_speed = 40,
    enable_black_skip = true,
    black_min_duration = 0.2,
    black_pixel_threshold = 0.10,
    black_max_skip = 135,
    black_skip_speed = 25,
    fixed_skip_seconds = 85,
    prompt_key = "ENTER",
    dismiss_key = "BS",
    min_segment_remaining = 3,
    font_name = "Noto Sans",
}

options.read_options(opts, "skip_prompt")

local overlay = mp.create_osd_overlay("ass-events")
overlay.res_x = 1920
overlay.res_y = 1080

local state = {
    load_gen = 0,
    segments = {},
    dismissed = {},
    active_seg = nil,
    active_bindings = false,
    last_text = "",
    last_skip_btn_json = "",
    scan = nil,
}

local ACCENT_MAP = {
    ["á"] = "a", ["à"] = "a", ["ä"] = "a", ["â"] = "a",
    ["Á"] = "a", ["À"] = "a", ["Ä"] = "a", ["Â"] = "a",
    ["é"] = "e", ["è"] = "e", ["ë"] = "e", ["ê"] = "e",
    ["É"] = "e", ["È"] = "e", ["Ë"] = "e", ["Ê"] = "e",
    ["í"] = "i", ["ì"] = "i", ["ï"] = "i", ["î"] = "i",
    ["Í"] = "i", ["Ì"] = "i", ["Ï"] = "i", ["Î"] = "i",
    ["ó"] = "o", ["ò"] = "o", ["ö"] = "o", ["ô"] = "o",
    ["Ó"] = "o", ["Ò"] = "o", ["Ö"] = "o", ["Ô"] = "o",
    ["ú"] = "u", ["ù"] = "u", ["ü"] = "u", ["û"] = "u",
    ["Ú"] = "u", ["Ù"] = "u", ["Ü"] = "u", ["Û"] = "u",
    ["ñ"] = "n", ["Ñ"] = "n",
}

local function normalize_title(str)
    if not str then
        return ""
    end
    local out = str:gsub("[%z\1-\127\194-\244][\128-\191]*", function(ch)
        return ACCENT_MAP[ch] or ch
    end)
    out = out:lower():gsub("^%s+", ""):gsub("%s+$", "")
    return out
end

local function ass_escape(str)
    return (str:gsub("\\", "\\\\"):gsub("{", "\\{"):gsub("}", "\\}"))
end

local function format_key_label(key)
    if key == "ENTER" then
        return "Enter"
    elseif key == "BS" then
        return "Retroceso"
    end
    return key
end

local function utf8_len(str)
    local _, count = str:gsub("[^\128-\191]", "")
    return count
end

local function render_pill(text)
    text = text or ""
    if text == state.last_text then
        return
    end
    state.last_text = text

    if text == "" then
        overlay.data = ""
        overlay:remove()
        return
    end

    msg.verbose("Aviso mostrado: " .. text)
    local main_txt, hint_txt = text:match("^(.-)%s%s(%[.+%])$")
    if not main_txt then
        main_txt = text
        hint_txt = nil
    end

    local chars = utf8_len(text)
    local pill_w = math.max(190, math.min(640, chars * 13 + 52))
    local pill_h = 46
    local x1 = 1875
    local y1 = 975
    local x0 = x1 - pill_w
    local y0 = y1 - pill_h

    local ass = assdraw.ass_new()

    -- Borde sutil (#2e3440 -> BGR 40342E)
    ass:new_event()
    ass:pos(0, 0)
    ass:append("{\\an7\\bord0\\shad0\\1c&H40342E&\\1a&H10&}")
    ass:draw_start()
    ass:round_rect_cw(x0 - 1, y0 - 1, x1 + 1, y1 + 1, 8)
    ass:draw_stop()

    -- Fondo Nord (#181c22 -> BGR 221C18)
    ass:new_event()
    ass:pos(0, 0)
    ass:append("{\\an7\\bord0\\shad0\\1c&H221C18&\\1a&H14&}")
    ass:draw_start()
    ass:round_rect_cw(x0, y0, x1, y1, 7)
    ass:draw_stop()

    -- Franja lateral de acento Nord (#88c0d0 -> BGR D0C088)
    ass:new_event()
    ass:pos(0, 0)
    ass:append("{\\an7\\bord0\\shad0\\1c&HD0C088&\\1a&H00&}")
    ass:draw_start()
    ass:rect_cw(x0, y0 + 6, x0 + 4, y1 - 6)
    ass:draw_stop()

    -- Texto principal (#eceff4) y atajo en acento (#88c0d0)
    local label_ass = string.format("{\\1c&HF4EFEC&}%s", ass_escape(main_txt))
    if hint_txt then
        label_ass = label_ass .. string.format("  {\\1c&HD0C088&}%s", ass_escape(hint_txt))
    end
    ass:new_event()
    ass:pos((x0 + 4 + x1) / 2, (y0 + y1) / 2)
    ass:append(string.format(
        "{\\an5\\fn%s\\fs23\\b1\\bord0\\shad0}%s",
        ass_escape(opts.font_name),
        label_ass
    ))

    overlay.data = ass.text
    overlay:update()
end

local stop_scan
local update_prompt

local function on_prompt_accept()
    if state.scan then
        stop_scan(true, "Búsqueda detenida")
        return
    end
    local seg = state.active_seg
    if not seg then
        return
    end
    state.dismissed[seg.id] = true
    local target = seg.end_time
    local label = seg.label
    state.active_seg = nil
    render_pill("")
    if state.active_bindings then
        mp.remove_key_binding("skip_prompt_accept")
        mp.remove_key_binding("skip_prompt_dismiss")
        state.active_bindings = false
    end
    msg.verbose(("Saltando segmento '%s' hasta %.2fs"):format(label, target))
    mp.commandv("seek", target, "absolute", "exact")
    mp.osd_message(label .. " ✓", 1.5)
end

local function on_prompt_dismiss()
    if state.scan then
        stop_scan(true, "Búsqueda detenida")
        return
    end
    if state.active_seg then
        state.dismissed[state.active_seg.id] = true
        state.active_seg = nil
    end
    render_pill("")
    if state.active_bindings then
        mp.remove_key_binding("skip_prompt_accept")
        mp.remove_key_binding("skip_prompt_dismiss")
        state.active_bindings = false
    end
end

local function set_bindings(enable)
    if enable and not state.active_bindings then
        mp.add_forced_key_binding(opts.prompt_key, "skip_prompt_accept", on_prompt_accept)
        mp.add_forced_key_binding(opts.dismiss_key, "skip_prompt_dismiss", on_prompt_dismiss)
        state.active_bindings = true
    elseif not enable and state.active_bindings then
        mp.remove_key_binding("skip_prompt_accept")
        mp.remove_key_binding("skip_prompt_dismiss")
        state.active_bindings = false
    end
end

local CHAPTER_RULES = {
    {
        label = "Saltar resumen",
        patterns = {
            "recap",
            "resumen",
            "previously%s+on",
            "anteriormente",
            "en%s+capitulos%s+anteriores",
        },
    },
    {
        label = "Saltar intro",
        patterns = {
            "creditos%s+iniciales",
            "opening%s+credits?",
            "title%s+sequence",
            "main%s+titles?",
            "theme%s+song",
            "introduccion",
            "cabecera",
            "opening",
            "intro",
            "^op$",
            "^op%s*%d+$",
        },
    },
    {
        label = "Saltar avance",
        patterns = {
            "next%s+episode",
            "proximo%s+capitulo",
            "proximo%s+episodio",
            "preview",
            "avance",
        },
    },
    {
        label = "Saltar créditos",
        patterns = {
            "closing%s+credits?",
            "end%s+credits?",
            "creditos",
            "credits?",
            "ending",
            "outro",
            "^ed$",
            "^ed%s*%d+$",
        },
    },
}

local function match_word_or_anchored(norm, pat)
    if pat:sub(1, 1) == "^" then
        return norm:match(pat) ~= nil
    end
    local padded = " " .. norm .. " "
    return padded:match("[%s%p]" .. pat .. "[%s%p]") ~= nil
end

local function classify_chapter(title)
    local norm = normalize_title(title)
    if norm == "" or norm:find("^sponsorblock segment ") then
        return nil, norm
    end
    for _, rule in ipairs(CHAPTER_RULES) do
        for _, pat in ipairs(rule.patterns) do
            if match_word_or_anchored(norm, pat) then
                return rule.label, norm
            end
        end
    end
    return nil, norm
end

local function is_generic_chapter_title(norm)
    if norm:find("^sponsorblock segment ") then
        return false
    end
    if norm == "" then
        return true
    end
    local generic_patterns = {
        "^chapter%s*%d+$",
        "^capitulo%s*%d+$",
        "^parte?%s*%d+$",
        "^scene%s*%d+$",
        "^escena%s*%d+$",
        "^%d+$",
        "^%d+:%d+$",
    }
    for _, pat in ipairs(generic_patterns) do
        if norm:match(pat) then
            return true
        end
    end
    return false
end

local function add_segment(seg)
    if not seg.end_time or seg.end_time <= seg.start_time then
        return
    end
    table.insert(state.segments, seg)
end

local function rebuild_chapter_segments()
    local filtered = {}
    for _, seg in ipairs(state.segments) do
        if seg.source ~= "chapter" and seg.source ~= "chapter-heuristic" then
            table.insert(filtered, seg)
        end
    end
    state.segments = filtered

    if not opts.enable_chapters then
        return
    end

    local chapters = mp.get_property_native("chapter-list")
    if not chapters or #chapters == 0 then
        return
    end

    local duration = mp.get_property_number("duration")
    for i, ch in ipairs(chapters) do
        local start_time = tonumber(ch.time)
        if start_time then
            local end_time = nil
            if chapters[i + 1] and chapters[i + 1].time then
                end_time = tonumber(chapters[i + 1].time)
            elseif duration and duration > start_time + 0.5 then
                end_time = duration - 0.5
            end

            if end_time and end_time > start_time then
                local label, norm = classify_chapter(ch.title)
                if label then
                    msg.verbose(("Capítulo detectado [%d] '%s' -> %s (%.2f - %.2f)"):format(
                        i, tostring(ch.title), label, start_time, end_time
                    ))
                    add_segment({
                        id = string.format("ch:%d:%.3f", i, start_time),
                        start_time = start_time,
                        end_time = end_time,
                        label = label,
                        source = "chapter",
                    })
                elseif opts.enable_unnamed_episode_chapters
                    and duration and duration <= 4800
                    and start_time <= 480
                    and (end_time - start_time) >= 25
                    and (end_time - start_time) <= 135
                    and is_generic_chapter_title(norm)
                then
                    msg.verbose(("Capítulo sin nombre heurístico [%d] '%s' (%.2f - %.2f)"):format(
                        i, tostring(ch.title), start_time, end_time
                    ))
                    add_segment({
                        id = string.format("chh:%d:%.3f", i, start_time),
                        start_time = start_time,
                        end_time = end_time,
                        label = "Saltar posible intro",
                        source = "chapter-heuristic",
                    })
                end
            end
        end
    end
end

local SPONSORBLOCK_LABELS = {
    sponsor = "Saltar patrocinador",
    intro = "Saltar intro",
    outro = "Saltar outro",
    selfpromo = "Saltar autopromoción",
    interaction = "Saltar recordatorio",
    preview = "Saltar avance",
    music_offtopic = "Saltar parte no musical",
}

local function extract_youtube_id(path)
    if not path or path == "" then
        return nil
    end
    local clean = path:gsub("^ytdl://", "")
    local patterns = {
        "youtube%.com/watch%?[^#]*[%?&]v=([%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-])",
        "youtu%.be/([%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-])",
        "youtube%.com/shorts/([%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-])",
        "youtube%.com/embed/([%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-])",
        "youtube%.com/live/([%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-][%w_-])",
    }
    for _, pat in ipairs(patterns) do
        local id = clean:match(pat)
        if id then
            return id
        end
    end
    return nil
end

local function inject_sponsorblock_chapters(sb_segments)
    if not sb_segments or #sb_segments == 0 then
        return
    end
    local existing = mp.get_property_native("chapter-list") or {}
    local merged = {}
    for _, ch in ipairs(existing) do
        local norm = normalize_title(ch.title)
        if not norm:find("^sponsorblock segment ") then
            table.insert(merged, ch)
        end
    end
    for idx, seg in ipairs(sb_segments) do
        table.insert(merged, {
            title = string.format("SponsorBlock Segment Start (sb%d)", idx),
            time = seg.start_time,
        })
        table.insert(merged, {
            title = string.format("SponsorBlock Segment End (sb%d)", idx),
            time = seg.end_time,
        })
    end
    table.sort(merged, function(a, b)
        return (a.time or 0) < (b.time or 0)
    end)
    mp.set_property_native("chapter-list", merged)
end

local function fetch_sponsorblock(gen)
    if not opts.enable_sponsorblock then
        return
    end
    local path = mp.get_property("path")
    local video_id = extract_youtube_id(path)
    if not video_id then
        return
    end

    local cats = {}
    for cat in opts.sponsorblock_categories:gmatch("[^,%s]+") do
        table.insert(cats, cat)
    end
    if #cats == 0 then
        return
    end

    local cats_json, err = utils.format_json(cats)
    if not cats_json then
        msg.verbose("Error serializando categorías SponsorBlock: " .. tostring(err))
        return
    end

    msg.verbose("Consultando SponsorBlock para videoID=" .. video_id)
    mp.command_native_async({
        name = "subprocess",
        playback_only = true,
        capture_stdout = true,
        capture_stderr = true,
        args = {
            "curl", "-sS", "--max-time", "6", "-G",
            "https://sponsor.ajay.app/api/skipSegments",
            "--data-urlencode", "videoID=" .. video_id,
            "--data-urlencode", "categories=" .. cats_json,
        },
    }, function(success, result, error_str)
        if gen ~= state.load_gen then
            return
        end
        if not success or not result or result.status ~= 0 then
            msg.verbose("SponsorBlock sin respuesta válida: " .. tostring(error_str or (result and result.stderr)))
            return
        end
        local body = result.stdout or ""
        if body == "" or body == "Not Found" or body:sub(1, 1) ~= "[" then
            msg.verbose("SponsorBlock sin segmentos para " .. video_id)
            return
        end
        local parsed = utils.parse_json(body)
        if type(parsed) ~= "table" then
            return
        end
        local sb_segments = {}
        for _, item in ipairs(parsed) do
            if type(item) == "table" and type(item.segment) == "table" then
                local s0 = tonumber(item.segment[1])
                local s1 = tonumber(item.segment[2])
                local cat = tostring(item.category or "")
                local label = SPONSORBLOCK_LABELS[cat] or ("Saltar " .. cat)
                if s0 and s1 and s1 > s0 then
                    local seg = {
                        id = "sb:" .. tostring(item.UUID or (cat .. ":" .. s0)),
                        start_time = s0,
                        end_time = s1,
                        label = label,
                        source = "sponsorblock",
                    }
                    add_segment(seg)
                    table.insert(sb_segments, seg)
                end
            end
        end
        if #sb_segments > 0 then
            inject_sponsorblock_chapters(sb_segments)
        end
        update_prompt(mp.get_property_number("time-pos"))
    end)
end

local function find_active_segment(pos)
    if not pos then
        return nil
    end
    for _, seg in ipairs(state.segments) do
        if not state.dismissed[seg.id]
            and pos >= seg.start_time
            and pos < seg.end_time
            and (seg.end_time - pos) >= opts.min_segment_remaining
        then
            return seg
        end
    end
    return nil
end

local function send_uosc_button(name, state_key, payload)
    local encoded = utils.format_json(payload)
    if not encoded or encoded == state[state_key] then
        return
    end
    state[state_key] = encoded
    mp.commandv("script-message-to", "uosc", "set-button", name, encoded)
end

local function update_uosc_skip_button()
    if state.scan then
        send_uosc_button("skip_intro", "last_skip_btn_json", {
            icon = "stop",
            active = true,
            tooltip = "Detener búsqueda",
            command = "script-binding skip_prompt/smart-skip",
            hide = false,
        })
    elseif state.active_seg then
        send_uosc_button("skip_intro", "last_skip_btn_json", {
            icon = "start",
            active = true,
            tooltip = string.format("%s [%s]", state.active_seg.label, format_key_label(opts.prompt_key)),
            command = "script-binding skip_prompt/smart-skip",
            hide = false,
        })
    else
        send_uosc_button("skip_intro", "last_skip_btn_json", {
            icon = "start",
            active = false,
            tooltip = "Salto inteligente",
            command = "script-binding skip_prompt/smart-skip",
            hide = false,
        })
    end
end

update_prompt = function(pos)
    if state.scan then
        render_pill(state.scan.pill_text)
        set_bindings(true)
        update_uosc_skip_button()
        return
    end

    local seg = find_active_segment(pos)
    state.active_seg = seg
    if seg then
        render_pill(string.format("%s  [%s]", seg.label, format_key_label(opts.prompt_key)))
        set_bindings(true)
    else
        render_pill("")
        set_bindings(false)
    end
    update_uosc_skip_button()
end

local SCAN_MODES = {
    silence = {
        track_prop = "aid",
        no_track_msg = "Sin pista de audio para detectar silencio",
        filter_cmd = "af",
        label = "@skip_sd",
        meta_prop = "af-metadata/skip_sd",
        start_key = "lavfi.silence_start",
        end_key = "lavfi.silence_end",
        pill_fmt = "Buscando fin de intro…  [%s / y para parar]",
        fail_msg = "No se pudo iniciar detección de silencio",
        start_label = "Escaneo por silencio",
        detect_label = "Silencio",
        end_detect_label = "Fin de silencio",
        done_msg = "Fin de intro detectado ✓",
        force_hwdec_copy = false,
    },
    black = {
        track_prop = "vid",
        no_track_msg = "Sin pista de vídeo para detectar fundido a negro",
        filter_cmd = "vf",
        label = "@skip_bd",
        meta_prop = "vf-metadata/skip_bd",
        start_key = "lavfi.black_start",
        end_key = "lavfi.black_end",
        pill_fmt = "Buscando fundido a negro…  [%s / Alt+y para parar]",
        fail_msg = "No se pudo iniciar detección de fundido a negro",
        start_label = "Escaneo por fundido a negro",
        detect_label = "Negro",
        end_detect_label = "Fin de negro",
        done_msg = "Fundido a negro detectado ✓",
        force_hwdec_copy = true,
    },
}

local function on_scan_metadata(_, val)
    local scan = state.scan
    if not scan or type(val) ~= "table" then
        return
    end
    local cfg = scan.cfg
    local t_start = tonumber(val[cfg.start_key])
    local t_end = tonumber(val[cfg.end_key])

    if t_start and t_start ~= scan.last_start and (t_start - scan.start_pos) >= 3.0 then
        scan.last_start = t_start
        scan.saw_trigger = true
        msg.verbose(string.format("%s detectado a los %.2fs", cfg.detect_label, t_start))
    end
    if t_end and t_end ~= scan.last_end and scan.saw_trigger and (t_end - scan.start_pos) >= 3.0 then
        scan.last_end = t_end
        msg.verbose(string.format("%s detectado a los %.2fs", cfg.end_detect_label, t_end))
        stop_scan(false, cfg.done_msg)
    end
end

stop_scan = function(cancelled, osd_msg)
    local scan = state.scan
    if not scan then
        return
    end
    state.scan = nil

    if scan.timer then
        scan.timer:kill()
    end
    mp.unobserve_property(on_scan_metadata)
    pcall(mp.commandv, scan.cfg.filter_cmd, "remove", scan.cfg.label)

    if scan.orig_hwdec ~= nil then
        mp.set_property("hwdec", scan.orig_hwdec)
    end
    mp.set_property_number("speed", scan.orig_speed)
    mp.set_property_bool("mute", scan.orig_mute)
    mp.set_property("video-sync", scan.orig_video_sync)
    if scan.pause_on_finish then
        mp.set_property_bool("pause", true)
    end

    update_prompt(mp.get_property_number("time-pos"))
    if osd_msg and osd_msg ~= "" then
        mp.osd_message(osd_msg, 1.8)
    elseif cancelled then
        mp.osd_message("Búsqueda cancelada", 1.5)
    end
end

local function start_scan(mode)
    if state.scan then
        stop_scan(true, "Búsqueda detenida")
        return
    end

    local cfg = SCAN_MODES[mode]
    local track = mp.get_property(cfg.track_prop)
    if not track or track == "no" then
        mp.osd_message(cfg.no_track_msg, 2.0)
        return
    end

    local start_pos = mp.get_property_number("time-pos") or 0
    local orig_speed = mp.get_property_number("speed") or 1
    local orig_mute = mp.get_property_bool("mute") or false
    local orig_video_sync = mp.get_property("video-sync") or "audio"
    local orig_hwdec = nil

    if cfg.force_hwdec_copy then
        orig_hwdec = mp.get_property("hwdec") or "auto-safe"
        if orig_hwdec ~= "no" and orig_hwdec ~= "auto-copy" then
            mp.set_property("hwdec", "auto-copy")
        end
    end

    local filter_spec, scan_speed, max_skip
    if mode == "silence" then
        filter_spec = string.format("%s:lavfi=[silencedetect=n=%gdB:d=%g]", cfg.label, opts.silence_noise_db, opts.silence_min_duration)
        scan_speed = opts.silence_skip_speed
        max_skip = opts.silence_max_skip
    else
        filter_spec = string.format("%s:lavfi=[blackdetect=d=%g:pix_th=%g]", cfg.label, opts.black_min_duration, opts.black_pixel_threshold)
        scan_speed = opts.black_skip_speed
        max_skip = opts.black_max_skip
    end

    local ok = mp.commandv(cfg.filter_cmd, "add", filter_spec)
    if not ok then
        if orig_hwdec ~= nil then
            mp.set_property("hwdec", orig_hwdec)
        end
        mp.osd_message(cfg.fail_msg, 2.0)
        return
    end

    local scan = {
        mode = mode,
        cfg = cfg,
        start_pos = start_pos,
        orig_speed = orig_speed,
        orig_mute = orig_mute,
        orig_video_sync = orig_video_sync,
        orig_hwdec = orig_hwdec,
        saw_trigger = false,
        pause_on_finish = false,
        pill_text = string.format(cfg.pill_fmt, format_key_label(opts.prompt_key)),
        timer = nil,
    }
    state.scan = scan

    mp.set_property_bool("pause", false)
    mp.set_property("video-sync", "audio")
    mp.set_property_bool("mute", true)
    mp.set_property_number("speed", scan_speed)

    mp.observe_property(cfg.meta_prop, "native", on_scan_metadata)

    scan.timer = mp.add_periodic_timer(0.15, function()
        if not state.scan then
            return
        end
        local pos = mp.get_property_number("time-pos") or start_pos
        local eof = mp.get_property_bool("eof-reached")
        if eof then
            stop_scan(true, "Fin de archivo alcanzado")
        elseif (pos - start_pos) >= max_skip then
            stop_scan(true, string.format("Límite de búsqueda (%ds) alcanzado", max_skip))
        end
    end)

    msg.verbose(cfg.start_label .. " iniciado en " .. string.format("%.2fs", start_pos))
    update_prompt(start_pos)
end

local function smart_skip()
    if state.scan then
        stop_scan(true, "Búsqueda detenida")
        return
    end
    if state.active_seg then
        on_prompt_accept()
        return
    end

    local pos = mp.get_property_number("time-pos")
    local chapters = mp.get_property_native("chapter-list")
    local ch_idx = mp.get_property_number("chapter")
    if pos and chapters and ch_idx ~= nil then
        local next_ch = chapters[ch_idx + 2]
        if next_ch and next_ch.time and (next_ch.time - pos) > 0 and (next_ch.time - pos) <= 240 then
            mp.commandv("add", "chapter", "1")
            mp.osd_message("Siguiente capítulo ✓", 1.5)
            return
        end
    end

    if opts.enable_silence_skip then
        start_scan("silence")
    else
        mp.commandv("seek", opts.fixed_skip_seconds, "relative")
        mp.osd_message(string.format("Salto +%ds", opts.fixed_skip_seconds), 1.5)
    end
end

local function black_skip()
    if state.scan then
        stop_scan(true, "Búsqueda detenida")
        return
    end
    if opts.enable_black_skip then
        start_scan("black")
    end
end

local function skip_fixed()
    if state.scan then
        stop_scan(true, "Búsqueda detenida")
        return
    end
    mp.commandv("seek", opts.fixed_skip_seconds, "relative")
    mp.osd_message(string.format("Salto +%ds", opts.fixed_skip_seconds), 1.5)
end

local function reset_state()
    state.load_gen = state.load_gen + 1
    if state.scan then
        stop_scan(true, nil)
    end
    state.segments = {}
    state.dismissed = {}
    state.active_seg = nil
    render_pill("")
    set_bindings(false)
end

mp.register_event("file-loaded", function()
    reset_state()
    local gen = state.load_gen
    rebuild_chapter_segments()
    fetch_sponsorblock(gen)
    update_prompt(mp.get_property_number("time-pos"))
end)

mp.register_event("end-file", function()
    reset_state()
end)

mp.observe_property("chapter-list", "native", function()
    if state.load_gen == 0 then
        return
    end
    rebuild_chapter_segments()
    update_prompt(mp.get_property_number("time-pos"))
end)

mp.observe_property("time-pos", "number", function(_, pos)
    update_prompt(pos)
end)

mp.add_key_binding(nil, "smart-skip", smart_skip)
mp.add_key_binding(nil, "black-skip", black_skip)
mp.add_key_binding(nil, "skip-fixed", skip_fixed)

local function sync_uosc_buttons()
    state.last_skip_btn_json = ""
    update_uosc_skip_button()
end

sync_uosc_buttons()
mp.add_timeout(0.5, sync_uosc_buttons)
