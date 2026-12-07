--[[
lyrics.lua — Letras sincronizadas estilo karaoke para Helios (modo audio)
Fuentes (en orden de prioridad):
  1. Archivo .lrc junto a la canción
  2. Metadatos incrustados (SYNCEDLYRICS / LYRICS / USLT / SYLT)
  3. Caché local (~/.cache/helios/lyrics)
  4. Búsqueda automática y manual en LRCLIB (lrclib.net)
]]

local mp = require("mp")
local msg = require("mp.msg")
local options = require("mp.options")
local utils = require("mp.utils")
local assdraw = require("mp.assdraw")

local opts = {
    enabled = true,
    auto_fetch = true,
    cache_enabled = true,
    context_lines = 2,
    font_name = "Noto Sans",
    font_size = 38,
    context_font_size = 27,
    position = "center",
    panel_alpha = 72,
    curl_timeout = 8,
}

options.read_options(opts, "lyrics")

local script_name = mp.get_script_name()
local USER_AGENT = "Helios/1.0 (https://github.com/cesarconte/helios)"
local cache_root = os.getenv("XDG_CACHE_HOME")
if not cache_root or cache_root == "" then
    cache_root = (os.getenv("HOME") or "") .. "/.cache"
end
local cache_dir = utils.join_path(cache_root, "helios/lyrics")
local cache_dir_ready = false

local overlay = mp.create_osd_overlay("ass-events")
overlay.res_x = 1920
overlay.res_y = 1080

local state = {
    load_gen = 0,
    search_gen = 0,
    is_audio = false,
    auto_started = false,
    visible = false,
    fetching = false,
    status_text = nil,
    mode = nil, -- "synced" | "plain" | "instrumental" | nil
    source = nil, -- "local" | "embedded" | "cache" | "lrclib" | "manual"
    raw_synced = nil,
    raw_plain = nil,
    lines = {}, -- synced: {{time=num, text=str}, ...}, plain: {str, ...}
    offset = 0, -- user runtime offset in seconds
    track_title = "",
    track_artist = "",
    track_album = "",
    track_duration = nil,
    track_path = nil,
    cache_key = nil,
    last_render_key = "",
    last_btn_json = "",
    search_results = {},
    timer = nil,
}

-- ============================================================
-- UTILIDADES GENERALES Y UTF-8
-- ============================================================
local function trim(s)
    if not s then
        return ""
    end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function ass_escape(str)
    return (tostring(str or ""):gsub("\\", "\\\\"):gsub("{", "\\{"):gsub("}", "\\}"))
end

local function clamp(val, min_v, max_v)
    if val < min_v then
        return min_v
    end
    if val > max_v then
        return max_v
    end
    return val
end

local function utf8_chars(str)
    local out = {}
    for ch in tostring(str or ""):gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        out[#out + 1] = ch
    end
    return out
end

local function utf8_len(str)
    local _, count = tostring(str or ""):gsub("[^\128-\191]", "")
    return count
end

local function utf8_wrap(str, max_chars)
    str = trim(str)
    if str == "" then
        return {}
    end
    if utf8_len(str) <= max_chars then
        return { str }
    end

    local lines = {}
    local current = ""
    local current_len = 0

    for word in str:gmatch("%S+") do
        local wlen = utf8_len(word)
        if current == "" then
            if wlen <= max_chars then
                current = word
                current_len = wlen
            else
                local chars = utf8_chars(word)
                local chunk = {}
                for _, ch in ipairs(chars) do
                    chunk[#chunk + 1] = ch
                    if #chunk >= max_chars then
                        lines[#lines + 1] = table.concat(chunk)
                        chunk = {}
                    end
                end
                if #chunk > 0 then
                    current = table.concat(chunk)
                    current_len = #chunk
                end
            end
        elseif current_len + 1 + wlen <= max_chars then
            current = current .. " " .. word
            current_len = current_len + 1 + wlen
        else
            lines[#lines + 1] = current
            if wlen <= max_chars then
                current = word
                current_len = wlen
            else
                current = ""
                current_len = 0
                local chars = utf8_chars(word)
                local chunk = {}
                for _, ch in ipairs(chars) do
                    chunk[#chunk + 1] = ch
                    if #chunk >= max_chars then
                        lines[#lines + 1] = table.concat(chunk)
                        chunk = {}
                    end
                end
                if #chunk > 0 then
                    current = table.concat(chunk)
                    current_len = #chunk
                end
            end
        end
    end

    if current ~= "" then
        lines[#lines + 1] = current
    end
    return lines
end

local function url_encode(str)
    str = tostring(str or "")
    return (str:gsub("([^A-Za-z0-9%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function format_mmss(sec)
    if not sec or sec < 0 then
        return "--:--"
    end
    local total = math.floor(sec + 0.5)
    return string.format("%02d:%02d", math.floor(total / 60), total % 60)
end

local function format_lrc_ts(sec)
    if sec < 0 then
        sec = 0
    end
    local total_cs = math.floor(sec * 100 + 0.5)
    local mm = math.floor(total_cs / 6000)
    local ss = math.floor((total_cs % 6000) / 100)
    local cs = total_cs % 100
    return string.format("[%02d:%02d.%02d]", mm, ss, cs)
end

local function hash_hex(str)
    local h1 = 5381
    local h2 = 0
    for i = 1, #str do
        local b = str:byte(i)
        h1 = (h1 * 33 + b) % 0x100000000
        h2 = (h2 * 65599 + b) % 0x100000000
    end
    return string.format("%08x%08x", h1, h2)
end

local function is_url(path)
    return type(path) == "string" and path:match("^%a[%w%+%-%.]*://") ~= nil
end

local function resolve_local_path(path)
    if not path or path == "" or is_url(path) then
        return nil
    end
    if path:sub(1, 1) ~= "/" then
        local cwd = mp.get_property("working-directory") or ""
        if cwd ~= "" then
            path = utils.join_path(cwd, path)
        end
    end
    return path
end

local function ensure_cache_dir()
    if cache_dir_ready then
        return true
    end
    local res = mp.command_native({
        name = "subprocess",
        playback_only = false,
        args = { "mkdir", "-p", cache_dir },
    })
    if res and res.status == 0 then
        cache_dir_ready = true
        return true
    end
    return false
end

-- ============================================================
-- DETECCIÓN DE MODO AUDIO Y METADATOS
-- ============================================================
local function is_audio_only()
    local tracks = mp.get_property_native("track-list") or {}
    local has_audio = false
    local has_real_video = false
    for _, t in ipairs(tracks) do
        if t.type == "audio" then
            has_audio = true
        elseif t.type == "video" then
            if not t.albumart and not t.image then
                has_real_video = true
            end
        end
    end
    return has_audio and not has_real_video
end

local function find_meta_ci(meta, keys)
    if type(meta) ~= "table" then
        return nil
    end
    local lower_map = {}
    for k, v in pairs(meta) do
        if type(k) == "string" and type(v) == "string" and trim(v) ~= "" then
            lower_map[k:lower()] = trim(v)
        end
    end
    for _, key in ipairs(keys) do
        local hit = lower_map[key:lower()]
        if hit and hit ~= "" then
            return hit
        end
    end
    return nil
end

local function parse_artist_title_from_label(label)
    local clean = trim(label)
    if clean == "" then
        return "", ""
    end
    clean = clean:gsub("^%d+%s*[%-%._]%s*", "")
    local a, t = clean:match("^(.-)%s+%-%s+(.+)$")
    if a and t and trim(a) ~= "" and trim(t) ~= "" then
        return trim(a), trim(t)
    end
    return "", clean
end

local function refresh_track_info()
    local meta = mp.get_property_native("metadata") or {}
    local artist = find_meta_ci(meta, { "artist", "album_artist", "albumartist", "performer" }) or ""
    local title = find_meta_ci(meta, { "title" }) or ""
    local album = find_meta_ci(meta, { "album" }) or ""

    local label = mp.get_property("filename/no-ext")
    if not label or label == "" or is_url(mp.get_property("path") or "") then
        label = mp.get_property("media-title") or label or ""
    end
    local parsed_artist, parsed_title = parse_artist_title_from_label(label)

    if artist == "" then
        artist = parsed_artist
    end
    if title == "" then
        title = parsed_title
    end

    local dur = mp.get_property_number("duration")
    if dur and dur > 0 then
        dur = math.floor(dur + 0.5)
    else
        dur = nil
    end

    state.track_artist = artist
    state.track_title = title
    state.track_album = album
    state.track_duration = dur
    state.track_path = mp.get_property("path")

    local dur_bucket = dur and tostring(math.floor(dur / 5)) or "0"
    local key_seed
    if artist ~= "" and title ~= "" then
        key_seed = artist:lower() .. "|" .. title:lower() .. "|" .. dur_bucket
    elseif title ~= "" then
        key_seed = title:lower() .. "|" .. dur_bucket
    else
        key_seed = tostring(state.track_path or "")
    end
    state.cache_key = hash_hex(key_seed)
end

-- ============================================================
-- PARSEO DE LRC Y LETRAS PLANAS
-- ============================================================
local function parse_lrc(raw)
    if type(raw) ~= "string" or raw == "" then
        return {}
    end

    local header_offset_sec = 0
    local entries = {}
    local seq = 0

    for raw_line in raw:gmatch("([^\r\n]+)") do
        local line = trim(raw_line)
        if line ~= "" then
            local off_ms = line:match("^%[offset:([%+%-]?%d+)%]$")
            if off_ms then
                header_offset_sec = (tonumber(off_ms) or 0) / 1000.0
            elseif not line:match("^%[[a-zA-Z]+:.*%]$") then
                local times = {}
                local pos = 1
                while true do
                    local s, e, m_str, s_str, frac_str =
                        line:find("^%[(%d+):(%d%d?)([%.:]%d+)%]", pos)
                    if not s then
                        s, e, m_str, s_str = line:find("^%[(%d+):(%d%d?)%]", pos)
                        frac_str = nil
                    end
                    if not s then
                        break
                    end
                    local mins = tonumber(m_str) or 0
                    local secs = tonumber(s_str) or 0
                    local frac = 0
                    if frac_str then
                        local digits = frac_str:sub(2)
                        frac = tonumber("0." .. digits) or 0
                    end
                    times[#times + 1] = mins * 60 + secs + frac
                    pos = e + 1
                end

                if #times > 0 then
                    local text = line:sub(pos)
                    -- Eliminar etiquetas inline de LRC mejorado (<mm:ss.xx>)
                    text = text:gsub("<%d+:%d+[^>]*>", "")
                    text = trim(text)
                    for _, t in ipairs(times) do
                        seq = seq + 1
                        entries[#entries + 1] = {
                            time = math.max(0, t + header_offset_sec),
                            text = text,
                            seq = seq,
                        }
                    end
                end
            end
        end
    end

    table.sort(entries, function(a, b)
        if a.time == b.time then
            return a.seq < b.seq
        end
        return a.time < b.time
    end)

    return entries
end

local function parse_plain_lyrics(raw)
    if type(raw) ~= "string" or trim(raw) == "" then
        return {}
    end
    local out = {}
    local prev_blank = true
    for line in (raw .. "\n"):gmatch("([^\r\n]*)\r?\n") do
        local cleaned = trim(line)
        if cleaned == "" then
            if not prev_blank then
                out[#out + 1] = ""
                prev_blank = true
            end
        else
            out[#out + 1] = cleaned
            prev_blank = false
        end
    end
    while #out > 0 and out[#out] == "" do
        table.remove(out)
    end
    return out
end

local function apply_lyrics_data(data, source_name)
    state.fetching = false
    state.status_text = nil
    state.source = source_name

    if data.instrumental and (not data.synced_lrc or trim(data.synced_lrc) == "")
        and (not data.plain_lyrics or trim(data.plain_lyrics) == "")
    then
        state.mode = "instrumental"
        state.raw_synced = nil
        state.raw_plain = nil
        state.lines = {}
        return true
    end

    if type(data.synced_lrc) == "string" and trim(data.synced_lrc) ~= "" then
        local parsed = parse_lrc(data.synced_lrc)
        if #parsed > 0 then
            state.mode = "synced"
            state.raw_synced = data.synced_lrc
            state.raw_plain = data.plain_lyrics
            state.lines = parsed
            return true
        end
    end

    if type(data.plain_lyrics) == "string" and trim(data.plain_lyrics) ~= "" then
        local plain = parse_plain_lyrics(data.plain_lyrics)
        if #plain > 0 then
            state.mode = "plain"
            state.raw_synced = nil
            state.raw_plain = data.plain_lyrics
            state.lines = plain
            return true
        end
    end

    state.mode = nil
    state.raw_synced = nil
    state.raw_plain = nil
    state.lines = {}
    return false
end

-- ============================================================
-- CACHÉ LOCAL
-- ============================================================
local function cache_file_path(key)
    if not key or key == "" then
        return nil
    end
    return utils.join_path(cache_dir, key .. ".json")
end

local function read_cache(key)
    if not opts.cache_enabled then
        return nil
    end
    local path = cache_file_path(key)
    if not path then
        return nil
    end
    local f = io.open(path, "r")
    if not f then
        return nil
    end
    local content = f:read("*a")
    f:close()
    if not content or content == "" then
        return nil
    end
    local data = utils.parse_json(content)
    if type(data) ~= "table" then
        return nil
    end
    return data
end

local function write_cache(key, payload)
    if not opts.cache_enabled or not key or key == "" then
        return
    end
    if not ensure_cache_dir() then
        return
    end
    local path = cache_file_path(key)
    if not path then
        return
    end
    local encoded = utils.format_json(payload)
    if not encoded then
        return
    end
    local f, err = io.open(path, "w")
    if not f then
        msg.verbose("No se pudo escribir caché de letras: " .. tostring(err))
        return
    end
    f:write(encoded)
    f:close()
end

-- ============================================================
-- FUENTES LOCALES (.lrc Y METADATOS INCRUSTADOS)
-- ============================================================
local function load_local_lrc(path)
    local local_path = resolve_local_path(path)
    if not local_path then
        return nil
    end
    local base = local_path:match("^(.*)%.[^./\\]+$") or local_path
    for _, ext in ipairs({ ".lrc", ".LRC" }) do
        local cand = base .. ext
        local info = utils.file_info(cand)
        if info and info.is_file then
            local f = io.open(cand, "r")
            if f then
                local content = f:read("*a")
                f:close()
                if content and trim(content) ~= "" then
                    msg.verbose("Letras cargadas desde archivo local: " .. cand)
                    return {
                        synced_lrc = content,
                        plain_lyrics = content,
                    }
                end
            end
        end
    end
    return nil
end

local function load_embedded_lyrics()
    local meta = mp.get_property_native("metadata")
    if type(meta) ~= "table" then
        return nil
    end

    local synced_cand = nil
    local plain_cand = nil

    for k, v in pairs(meta) do
        if type(k) == "string" and type(v) == "string" and trim(v) ~= "" then
            local kl = k:lower()
            if kl:find("lyric", 1, true) or kl == "uslt" or kl == "sylt" or kl == "©lyr" then
                if #parse_lrc(v) > 0 then
                    synced_cand = v
                    break
                elseif not plain_cand then
                    plain_cand = v
                end
            end
        end
    end

    if synced_cand then
        msg.verbose("Letras sincronizadas cargadas desde metadatos incrustados")
        return { synced_lrc = synced_cand, plain_lyrics = plain_cand }
    elseif plain_cand then
        msg.verbose("Letras sin sincronizar cargadas desde metadatos incrustados")
        return { plain_lyrics = plain_cand }
    end
    return nil
end

-- ============================================================
-- BOTÓN UOSC Y RENDERIZADO ASS ESTILO KARAOKE (NORD)
-- ============================================================
local function update_uosc_button()
    local icon = "lyrics"
    local active = false
    local tooltip

    if state.fetching then
        tooltip = "Letras: buscando en LRCLIB… (clic para ocultar)"
        active = state.visible
    elseif state.mode == "synced" then
        active = state.visible
        tooltip = state.visible
            and "Letras sincronizadas activas (clic para ocultar)"
            or "Mostrar letras sincronizadas (Alt+l)"
    elseif state.mode == "plain" then
        active = state.visible
        tooltip = state.visible
            and "Letras sin sincronizar activas (clic para ocultar)"
            or "Mostrar letras (Alt+l)"
    elseif state.mode == "instrumental" then
        active = state.visible
        tooltip = "Pista instrumental (clic para mostrar/ocultar)"
    else
        active = state.visible
        tooltip = "Letras (Alt+l para mostrar / Alt+L para buscar)"
    end

    local payload = utils.format_json({
        icon = icon,
        active = active,
        tooltip = tooltip,
        command = "script-binding lyrics/toggle",
        hide = not state.is_audio,
    })
    if payload and payload ~= state.last_btn_json then
        state.last_btn_json = payload
        mp.commandv("script-message-to", "uosc", "set-button", "lyrics", payload)
    end
end

local function clear_overlay()
    if state.last_render_key ~= "" then
        state.last_render_key = ""
        overlay.data = ""
        overlay:remove()
    end
end

local function find_active_synced_index(pos)
    local lines = state.lines
    local n = #lines
    if n == 0 then
        return 0
    end
    if pos < lines[1].time then
        return 0
    end
    local lo, hi, ans = 1, n, 1
    while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        if lines[mid].time <= pos then
            ans = mid
            lo = mid + 1
        else
            hi = mid - 1
        end
    end
    return ans
end

local function find_active_plain_index()
    local n = #state.lines
    if n == 0 then
        return 0
    end
    local pct = mp.get_property_number("percent-pos") or 0
    local idx = math.floor((pct / 100.0) * n) + 1
    return clamp(idx, 1, n)
end

local function render_overlay()
    if not state.visible then
        clear_overlay()
        return
    end

    local header_title
    if state.track_artist ~= "" and state.track_title ~= "" then
        header_title = state.track_artist .. " — " .. state.track_title
    elseif state.track_title ~= "" then
        header_title = state.track_title
    else
        header_title = "Helios"
    end

    if state.fetching and not state.mode then
        local key = "status:fetching:" .. header_title
        if key == state.last_render_key then
            return
        end
        state.last_render_key = key

        local ass = assdraw.ass_new()
        local w, h = 560, 74
        local x0 = (1920 - w) / 2
        local y0 = (opts.position == "bottom") and (940 - h) or (540 - h / 2)
        local x1, y1 = x0 + w, y0 + h
        local alpha_hex = string.format("%02X", clamp(tonumber(opts.panel_alpha) or 72, 0, 255))

        ass:new_event()
        ass:pos(0, 0)
        ass:append(string.format("{\\an7\\bord0\\shad0\\1c&H40342E&\\1a&H%s&}", alpha_hex))
        ass:draw_start()
        ass:round_rect_cw(x0 - 1, y0 - 1, x1 + 1, y1 + 1, 10)
        ass:draw_stop()

        ass:new_event()
        ass:pos(0, 0)
        ass:append(string.format("{\\an7\\bord0\\shad0\\1c&H221C18&\\1a&H%s&}", alpha_hex))
        ass:draw_start()
        ass:round_rect_cw(x0, y0, x1, y1, 9)
        ass:draw_stop()

        ass:new_event()
        ass:pos(960, (y0 + y1) / 2)
        ass:append(string.format(
            "{\\an5\\fn%s\\fs24\\bord0\\shad0\\1c&HD0C088&}♪  Buscando letras en LRCLIB…",
            ass_escape(opts.font_name)
        ))

        overlay.data = ass.text
        overlay:update()
        return
    end

    if state.mode == "instrumental" then
        local key = "mode:instrumental:" .. header_title
        if key == state.last_render_key then
            return
        end
        state.last_render_key = key

        local ass = assdraw.ass_new()
        local w, h = 440, 74
        local x0 = (1920 - w) / 2
        local y0 = (opts.position == "bottom") and (940 - h) or (540 - h / 2)
        local x1, y1 = x0 + w, y0 + h
        local alpha_hex = string.format("%02X", clamp(tonumber(opts.panel_alpha) or 72, 0, 255))

        ass:new_event()
        ass:pos(0, 0)
        ass:append(string.format("{\\an7\\bord0\\shad0\\1c&H221C18&\\1a&H%s&}", alpha_hex))
        ass:draw_start()
        ass:round_rect_cw(x0, y0, x1, y1, 9)
        ass:draw_stop()

        ass:new_event()
        ass:pos(960, (y0 + y1) / 2)
        ass:append(string.format(
            "{\\an5\\fn%s\\fs25\\bord0\\shad0\\1c&HD0C088&}♪  Pista instrumental",
            ass_escape(opts.font_name)
        ))

        overlay.data = ass.text
        overlay:update()
        return
    end

    if not state.mode or #state.lines == 0 then
        clear_overlay()
        return
    end

    local active_idx
    if state.mode == "synced" then
        local pos = (mp.get_property_number("time-pos") or 0) - state.offset
        active_idx = find_active_synced_index(pos)
    else
        active_idx = find_active_plain_index()
    end

    local off_label = ""
    if state.mode == "synced" and math.abs(state.offset) >= 0.01 then
        off_label = string.format("  [%+.2fs]", state.offset)
    elseif state.mode == "plain" then
        off_label = "  [Sin sincronizar]"
    end

    local render_key = table.concat({
        state.mode,
        tostring(active_idx),
        header_title,
        off_label,
        tostring(opts.position),
        tostring(opts.context_lines),
    }, "|")
    if render_key == state.last_render_key then
        return
    end
    state.last_render_key = render_key

    local ctx_n = clamp(tonumber(opts.context_lines) or 2, 0, 4)
    local rows = {}

    for delta = -ctx_n, ctx_n do
        local idx = active_idx + delta
        local dist = math.abs(delta)
        local max_c = (dist == 0) and 50 or 64
        local fs = (dist == 0) and (tonumber(opts.font_size) or 38) or (tonumber(opts.context_font_size) or 27)
        local line_h = math.floor(fs * 1.38)
        local raw_text = ""

        if idx >= 1 and idx <= #state.lines then
            local entry = state.lines[idx]
            raw_text = (state.mode == "synced") and (entry.text or "") or (entry or "")
        end

        if dist == 0 and raw_text == "" then
            raw_text = "♪   ♪   ♪"
        end

        local wrapped = utf8_wrap(raw_text, max_c)
        if #wrapped == 0 then
            wrapped = { "" }
        end

        rows[#rows + 1] = {
            dist = dist,
            fs = fs,
            line_h = line_h,
            wrapped = wrapped,
            is_gap = (dist == 0 and raw_text == "♪   ♪   ♪"),
        }
    end

    -- Calcular altura del panel
    local header_h = 44
    local pad_x = 44
    local pad_y = 22
    local content_h = 0
    for _, r in ipairs(rows) do
        content_h = content_h + (#r.wrapped * r.line_h) + ((r.dist == 0) and 14 or 6)
    end

    local panel_w = 1120
    local panel_h = header_h + content_h + pad_y * 2
    local x0 = (1920 - panel_w) / 2
    local y0
    if opts.position == "bottom" then
        y0 = math.max(90, 960 - panel_h)
    else
        y0 = math.max(80, (1080 - panel_h) / 2)
    end
    local x1 = x0 + panel_w
    local y1 = y0 + panel_h
    local alpha_hex = string.format("%02X", clamp(tonumber(opts.panel_alpha) or 72, 0, 255))

    local ass = assdraw.ass_new()

    -- Borde exterior Nord (#2e3440 -> BGR 40342E)
    ass:new_event()
    ass:pos(0, 0)
    ass:append(string.format("{\\an7\\bord0\\shad0\\1c&H40342E&\\1a&H%s&}", alpha_hex))
    ass:draw_start()
    ass:round_rect_cw(x0 - 1, y0 - 1, x1 + 1, y1 + 1, 13)
    ass:draw_stop()

    -- Fondo Nord (#181c22 -> BGR 221C18)
    ass:new_event()
    ass:pos(0, 0)
    ass:append(string.format("{\\an7\\bord0\\shad0\\1c&H221C18&\\1a&H%s&}", alpha_hex))
    ass:draw_start()
    ass:round_rect_cw(x0, y0, x1, y1, 12)
    ass:draw_stop()

    -- Cabecera sutil
    local header_disp = header_title
    if utf8_len(header_disp) > 64 then
        local chars = utf8_chars(header_disp)
        local sliced = {}
        for i = 1, 63 do
            sliced[i] = chars[i]
        end
        header_disp = table.concat(sliced) .. "…"
    end
    ass:new_event()
    ass:pos(960, y0 + 26)
    ass:append(string.format(
        "{\\an5\\fn%s\\fs19\\bord0\\shad0\\1c&HD0C088&\\1a&H28&}♪  %s{\\1c&HB4A59A&\\1a&H50&}%s",
        ass_escape(opts.font_name),
        ass_escape(header_disp),
        ass_escape(off_label)
    ))

    -- Renderizar filas
    local cur_y = y0 + pad_y + header_h
    for _, r in ipairs(rows) do
        local block_h = #r.wrapped * r.line_h
        if r.dist == 0 then
            cur_y = cur_y + 4
            -- Franja de acento Nord (#88c0d0 -> BGR D0C088) junto a la línea activa
            ass:new_event()
            ass:pos(0, 0)
            ass:append("{\\an7\\bord0\\shad0\\1c&HD0C088&\\1a&H18&}")
            ass:draw_start()
            ass:round_rect_cw(x0 + 20, cur_y + 4, x0 + 25, cur_y + block_h - 4, 2)
            ass:draw_stop()
        end

        local color_tag
        if r.dist == 0 then
            if r.is_gap then
                color_tag = "\\b1\\1c&HD0C088&\\1a&H10&"
            else
                color_tag = "\\b1\\1c&HF4EFEC&\\1a&H00&"
            end
        elseif r.dist == 1 then
            color_tag = "\\b0\\1c&HE9DED8&\\1a&H50&"
        else
            color_tag = "\\b0\\1c&HB4A59A&\\1a&H8E&"
        end

        for li, text_line in ipairs(r.wrapped) do
            if text_line ~= "" then
                local line_y = cur_y + (li - 0.5) * r.line_h
                ass:new_event()
                ass:pos(960, line_y)
                ass:append(string.format(
                    "{\\an5\\fn%s\\fs%d\\bord0\\shad0%s}%s",
                    ass_escape(opts.font_name),
                    r.fs,
                    color_tag,
                    ass_escape(text_line)
                ))
            end
        end

        cur_y = cur_y + block_h + ((r.dist == 0) and 10 or 6)
    end

    overlay.data = ass.text
    overlay:update()
end

-- ============================================================
-- TEMPORIZADOR DE REFRESCO
-- ============================================================
local function sync_timer()
    local should_run = state.visible
        and (state.mode == "synced" or state.mode == "plain")
        and not mp.get_property_bool("pause", false)

    if should_run and not state.timer then
        state.timer = mp.add_periodic_timer(0.1, render_overlay)
    elseif not should_run and state.timer then
        state.timer:kill()
        state.timer = nil
    end
end

-- ============================================================
-- CLIENTE LRCLIB (HTTP ASÍNCRONO CON CURL)
-- ============================================================
local function http_get_json_async(url, cb)
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = {
            "curl", "-sS",
            "-m", tostring(tonumber(opts.curl_timeout) or 8),
            "-w", "\n%{http_code}",
            "-A", USER_AGENT,
            url,
        },
    }, function(success, result)
        if not success or not result or result.status ~= 0 or not result.stdout then
            cb(nil, 0)
            return
        end
        local body, code_str = result.stdout:match("^(.*)\n(%d%d%d)%s*$")
        local code = tonumber(code_str) or 0
        if code ~= 200 or not body or body == "" then
            cb(nil, code)
            return
        end
        local parsed = utils.parse_json(body)
        cb(parsed, code)
    end)
end

local function pick_best_lrclib_result(items, artist, title, duration)
    if type(items) ~= "table" or #items == 0 then
        return nil
    end

    local al = artist:lower()
    local tl = title:lower()
    local best = nil
    local best_score = -1e9

    for _, item in ipairs(items) do
        if type(item) == "table" then
            local has_synced = type(item.syncedLyrics) == "string" and trim(item.syncedLyrics) ~= ""
            local has_plain = type(item.plainLyrics) == "string" and trim(item.plainLyrics) ~= ""
            if has_synced or has_plain or item.instrumental then
                local score = 0
                if has_synced then
                    score = score + 1000
                elseif has_plain then
                    score = score + 250
                elseif item.instrumental then
                    score = score + 50
                end

                local item_artist = tostring(item.artistName or ""):lower()
                local item_title = tostring(item.trackName or ""):lower()
                if al ~= "" and item_artist == al then
                    score = score + 120
                elseif al ~= "" and item_artist:find(al, 1, true) then
                    score = score + 60
                end
                if tl ~= "" and item_title == tl then
                    score = score + 120
                elseif tl ~= "" and item_title:find(tl, 1, true) then
                    score = score + 60
                end

                if duration and type(item.duration) == "number" then
                    local diff = math.abs(item.duration - duration)
                    if diff <= 2 then
                        score = score + 90
                    elseif diff <= 5 then
                        score = score + 50
                    elseif diff <= 15 then
                        score = score + 15
                    else
                        score = score - math.min(200, diff)
                    end
                end

                if score > best_score then
                    best_score = score
                    best = item
                end
            end
        end
    end
    return best
end

local function lrclib_item_to_payload(item)
    return {
        synced_lrc = item.syncedLyrics,
        plain_lyrics = item.plainLyrics,
        instrumental = item.instrumental == true,
        track_name = item.trackName,
        artist_name = item.artistName,
        negative = false,
    }
end

local function fetch_from_lrclib(gen, cache_key, artist, title, album, duration, on_done)
    local function finish_with_payload(payload)
        if gen ~= state.load_gen then
            return
        end
        if payload then
            write_cache(cache_key, payload)
            apply_lyrics_data(payload, "lrclib")
            on_done(true)
        else
            write_cache(cache_key, { negative = true })
            state.fetching = false
            on_done(false)
        end
    end

    local function run_search(fallback_payload)
        local q = trim((artist ~= "" and (artist .. " ") or "") .. title)
        if q == "" then
            finish_with_payload(fallback_payload)
            return
        end
        local url = "https://lrclib.net/api/search?q=" .. url_encode(q)
        http_get_json_async(url, function(items)
            if gen ~= state.load_gen then
                return
            end
            local best = pick_best_lrclib_result(items, artist, title, duration)
            if best then
                local best_payload = lrclib_item_to_payload(best)
                if best_payload.synced_lrc and trim(best_payload.synced_lrc) ~= "" then
                    finish_with_payload(best_payload)
                    return
                elseif fallback_payload then
                    finish_with_payload(fallback_payload)
                    return
                else
                    finish_with_payload(best_payload)
                    return
                end
            end
            finish_with_payload(fallback_payload)
        end)
    end

    if artist ~= "" and title ~= "" then
        local params = {
            "artist_name=" .. url_encode(artist),
            "track_name=" .. url_encode(title),
        }
        if album ~= "" then
            params[#params + 1] = "album_name=" .. url_encode(album)
        end
        if duration and duration > 0 then
            params[#params + 1] = "duration=" .. tostring(duration)
        end
        local get_url = "https://lrclib.net/api/get?" .. table.concat(params, "&")
        http_get_json_async(get_url, function(item)
            if gen ~= state.load_gen then
                return
            end
            if type(item) == "table" and (item.syncedLyrics or item.plainLyrics or item.instrumental) then
                local payload = lrclib_item_to_payload(item)
                if type(payload.synced_lrc) == "string" and trim(payload.synced_lrc) ~= "" then
                    finish_with_payload(payload)
                    return
                end
                run_search(payload)
            else
                run_search(nil)
            end
        end)
    else
        run_search(nil)
    end
end

-- ============================================================
-- FLUJO DE RESOLUCIÓN PARA LA PISTA ACTUAL
-- ============================================================
local function resolve_lyrics(force_fetch, show_when_found)
    local gen = state.load_gen
    refresh_track_info()

    if not state.track_path or state.track_path == "" then
        return
    end

    -- 1. Archivo .lrc local
    if not force_fetch then
        local local_data = load_local_lrc(state.track_path)
        if local_data and apply_lyrics_data(local_data, "local") then
            if show_when_found then
                state.visible = true
            end
            render_overlay()
            update_uosc_button()
            sync_timer()
            return
        end

        -- 2. Metadatos incrustados
        local emb_data = load_embedded_lyrics()
        if emb_data and apply_lyrics_data(emb_data, "embedded") then
            if show_when_found then
                state.visible = true
            end
            render_overlay()
            update_uosc_button()
            sync_timer()
            return
        end

        -- 3. Caché local
        local cached = read_cache(state.cache_key)
        if cached then
            if cached.negative then
                msg.verbose("Caché negativa para pista actual (" .. tostring(state.cache_key) .. ")")
                update_uosc_button()
                return
            elseif apply_lyrics_data(cached, "cache") then
                if show_when_found then
                    state.visible = true
                end
                render_overlay()
                update_uosc_button()
                sync_timer()
                return
            end
        end
    end

    -- 4. Búsqueda automática en LRCLIB
    if not force_fetch and not opts.auto_fetch then
        update_uosc_button()
        return
    end
    if trim(state.track_title) == "" then
        update_uosc_button()
        return
    end

    state.fetching = true
    if show_when_found then
        state.visible = true
    end
    render_overlay()
    update_uosc_button()

    fetch_from_lrclib(
        gen,
        state.cache_key,
        state.track_artist,
        state.track_title,
        state.track_album,
        state.track_duration,
        function(found)
            if gen ~= state.load_gen then
                return
            end
            if not found then
                if force_fetch then
                    mp.osd_message("No se encontraron letras en LRCLIB", 2.0)
                    state.visible = false
                elseif state.visible and not state.mode then
                    state.visible = false
                end
            elseif show_when_found then
                state.visible = true
                if force_fetch then
                    mp.osd_message("Letras descargadas de LRCLIB ✓", 1.8)
                end
            end
            render_overlay()
            update_uosc_button()
            sync_timer()
        end
    )
end

-- ============================================================
-- MENÚ INTERACTIVO DE BÚSQUEDA EN LRCLIB (UOSC)
-- ============================================================
local function build_search_menu_payload(items, title)
    return {
        type = "lyrics_search",
        title = title or "Buscar letras (LRCLIB)",
        items = items,
        search_style = "palette",
        on_search = "callback",
        search_debounce = "submit",
        callback = { script_name, "search-event" },
    }
end

local function perform_manual_search(query)
    query = trim(query)
    if query == "" then
        return
    end

    state.search_gen = state.search_gen + 1
    local sgen = state.search_gen
    local pgen = state.load_gen

    local loading_payload = build_search_menu_payload({
        {
            icon = "spinner",
            title = "Buscando «" .. query .. "»…",
            align = "center",
            muted = true,
            selectable = false,
        },
    }, "LRCLIB: " .. query)
    local loading_json = utils.format_json(loading_payload)
    if loading_json then
        mp.commandv("script-message-to", "uosc", "update-menu", loading_json)
    end

    local url = "https://lrclib.net/api/search?q=" .. url_encode(query)
    http_get_json_async(url, function(results)
        if sgen ~= state.search_gen or pgen ~= state.load_gen then
            return
        end

        state.search_results = {}
        local items = {}

        if type(results) == "table" and #results > 0 then
            local limit = math.min(#results, 25)
            for i = 1, limit do
                local r = results[i]
                if type(r) == "table" then
                    state.search_results[i] = r
                    local kind
                    local icon
                    if type(r.syncedLyrics) == "string" and trim(r.syncedLyrics) ~= "" then
                        kind = "Sync"
                        icon = "lyrics"
                    elseif type(r.plainLyrics) == "string" and trim(r.plainLyrics) ~= "" then
                        kind = "Texto"
                        icon = "subject"
                    elseif r.instrumental then
                        kind = "Instrumental"
                        icon = "music_note"
                    else
                        kind = "Vacío"
                        icon = "music_note"
                    end
                    local artist = tostring(r.artistName or "Desconocido")
                    local dur_str = format_mmss(tonumber(r.duration))
                    items[#items + 1] = {
                        title = tostring(r.trackName or "Sin título"),
                        hint = string.format("%s · %s · %s", artist, dur_str, kind),
                        icon = icon,
                        value = i,
                    }
                end
            end
        end

        if #items == 0 then
            items = {
                {
                    title = "Sin resultados para «" .. query .. "»",
                    align = "center",
                    italic = true,
                    muted = true,
                    selectable = false,
                },
            }
        end

        local update_json = utils.format_json(build_search_menu_payload(items, "LRCLIB: " .. query))
        if update_json then
            mp.commandv("script-message-to", "uosc", "update-menu", update_json)
        end
    end)
end

local function open_search_menu()
    refresh_track_info()
    local default_query = trim((state.track_artist ~= "" and (state.track_artist .. " ") or "") .. state.track_title)
    local initial_items = {
        {
            title = "Escribe artista y canción y pulsa Enter",
            align = "center",
            muted = true,
            italic = true,
            selectable = false,
        },
    }
    local payload = build_search_menu_payload(initial_items, "Buscar letras (LRCLIB)")
    payload.search_suggestion = default_query
    payload.search_submit = (default_query ~= "")

    local json = utils.format_json(payload)
    if json then
        mp.commandv("script-message-to", "uosc", "open-menu", json)
    end
end

mp.register_script_message("search-event", function(event_json)
    local ev = utils.parse_json(event_json)
    if type(ev) ~= "table" then
        return
    end
    if ev.type == "search" then
        perform_manual_search(ev.query or "")
    elseif ev.type == "activate" then
        local idx = tonumber(ev.value)
        local item = idx and state.search_results[idx]
        if not item then
            return
        end
        local payload = lrclib_item_to_payload(item)
        if state.cache_key then
            write_cache(state.cache_key, payload)
        end
        apply_lyrics_data(payload, "manual")
        state.visible = true
        state.last_render_key = ""
        render_overlay()
        update_uosc_button()
        sync_timer()
        mp.commandv("script-message-to", "uosc", "close-menu", "lyrics_search")
        mp.osd_message(
            string.format("Letras cargadas: %s — %s ✓",
                tostring(item.artistName or ""),
                tostring(item.trackName or "")),
            2.0
        )
    end
end)

-- ============================================================
-- ACCIONES Y ATAJOS
-- ============================================================
local function toggle_lyrics()
    if state.visible then
        state.visible = false
        clear_overlay()
        update_uosc_button()
        sync_timer()
        mp.osd_message("Letras ocultas", 1.2)
        return
    end

    state.visible = true
    if state.mode then
        render_overlay()
        update_uosc_button()
        sync_timer()
    elseif not state.fetching then
        resolve_lyrics(true, true)
    else
        render_overlay()
        update_uosc_button()
    end
end

local function reload_lyrics()
    if not mp.get_property("path") then
        return
    end
    state.mode = nil
    state.lines = {}
    state.last_render_key = ""
    resolve_lyrics(true, true)
end

local function save_lrc_file()
    local local_path = resolve_local_path(mp.get_property("path"))
    if not local_path then
        mp.osd_message("Solo se puede guardar .lrc en archivos locales", 2.0)
        return
    end
    if not state.mode or state.mode == "instrumental" or #state.lines == 0 then
        mp.osd_message("No hay letras cargadas para guardar", 1.8)
        return
    end

    local out_content
    if state.mode == "synced" then
        local out_lines = {}
        if state.track_artist ~= "" then
            out_lines[#out_lines + 1] = "[ar:" .. state.track_artist .. "]"
        end
        if state.track_title ~= "" then
            out_lines[#out_lines + 1] = "[ti:" .. state.track_title .. "]"
        end
        if state.track_album ~= "" then
            out_lines[#out_lines + 1] = "[al:" .. state.track_album .. "]"
        end
        for _, entry in ipairs(state.lines) do
            out_lines[#out_lines + 1] = format_lrc_ts(entry.time + state.offset) .. (entry.text or "")
        end
        out_content = table.concat(out_lines, "\n") .. "\n"
    else
        out_content = table.concat(state.lines, "\n") .. "\n"
    end

    local base = local_path:match("^(.*)%.[^./\\]+$") or local_path
    local target = base .. ".lrc"
    local f, err = io.open(target, "w")
    if not f then
        mp.osd_message("Error guardando .lrc: " .. tostring(err), 2.5)
        return
    end
    f:write(out_content)
    f:close()
    local _, fname = utils.split_path(target)
    mp.osd_message("Guardado: " .. (fname or target) .. " ✓", 2.0)
end

local function adjust_offset(delta)
    if state.mode ~= "synced" then
        mp.osd_message("Solo aplicable a letras sincronizadas", 1.5)
        return
    end
    if delta == 0 then
        state.offset = 0
    else
        state.offset = state.offset + delta
    end
    state.last_render_key = ""
    render_overlay()
    mp.osd_message(string.format("Desfase de letras: %+.2f s", state.offset), 1.4)
end

mp.add_key_binding(nil, "toggle", toggle_lyrics)
mp.add_key_binding(nil, "search", open_search_menu)
mp.add_key_binding(nil, "reload", reload_lyrics)
mp.add_key_binding(nil, "save-lrc", save_lrc_file)
mp.add_key_binding(nil, "offset-minus", function() adjust_offset(-0.25) end)
mp.add_key_binding(nil, "offset-plus", function() adjust_offset(0.25) end)
mp.add_key_binding(nil, "offset-reset", function() adjust_offset(0) end)

-- ============================================================
-- CICLO DE VIDA DE PISTA
-- ============================================================
local function reset_state()
    state.load_gen = state.load_gen + 1
    state.is_audio = false
    state.auto_started = false
    state.visible = false
    state.fetching = false
    state.status_text = nil
    state.mode = nil
    state.source = nil
    state.raw_synced = nil
    state.raw_plain = nil
    state.lines = {}
    state.offset = 0
    state.track_title = ""
    state.track_artist = ""
    state.track_album = ""
    state.track_duration = nil
    state.track_path = nil
    state.cache_key = nil
    state.search_results = {}
    clear_overlay()
    sync_timer()
    update_uosc_button()
end

local function on_track_loaded_or_updated()
    local audio_now = is_audio_only()
    if audio_now ~= state.is_audio then
        state.is_audio = audio_now
        update_uosc_button()
    end
    if state.is_audio and opts.enabled and not state.auto_started then
        state.auto_started = true
        state.visible = true
        resolve_lyrics(false, true)
    end
end

mp.register_event("file-loaded", function()
    reset_state()
    on_track_loaded_or_updated()
end)

mp.register_event("end-file", reset_state)

mp.observe_property("track-list", "native", function()
    if mp.get_property("path") then
        on_track_loaded_or_updated()
    end
end)

mp.observe_property("pause", "bool", function()
    sync_timer()
end)

mp.register_event("seek", function()
    if state.visible then
        render_overlay()
    end
end)

mp.register_event("playback-restart", function()
    if state.visible then
        render_overlay()
        sync_timer()
    end
end)

update_uosc_button()
mp.add_timeout(0.5, function()
    state.last_btn_json = ""
    update_uosc_button()
end)
