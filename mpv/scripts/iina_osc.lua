-- iina_osc.lua (v2): Interfaz completa estilo IINA 1.4 (macOS) para mpv
-- Incluye:
--   - Pildora flotante inferior (volumen, -5s/Play/+5s, lista, ajustes, fullscreen, barra estilo IINA)
--   - Panel lateral IZQUIERDO: Lista de reproduccion de carpeta + Capitulos (scroll con rueda, loop, shuffle)
--   - Panel lateral DERECHO: 3 pestanas (Video, Audio, Subtitulos) con selectores de pista reales,
--     proporcion, rotacion, velocidad, brillo/contraste/saturacion/gama/tono, retrasos y escala de subtitulos.

local mp = require 'mp'
local assdraw = require 'mp.assdraw'
local utils = require 'mp.utils'
local msg = require 'mp.msg'

local state = {
    alpha = 1.0,
    last_move = mp.get_time(),
    mouse_x = -1,
    mouse_y = -1,
    osd_w = 1280,
    osd_h = 720,

    -- Interaccion / arrastre
    dragging = nil, -- nil | 'seek' | 'vol' | { type='slider', ... }
    show_remaining = true, -- En IINA por defecto muestra tiempo restante (-02:28)

    -- Paneles laterales
    left_open = false,
    left_tab = 'playlist', -- 'playlist' | 'chapters'
    left_scroll = 0,
    right_open = false,
    right_tab = 'video',   -- 'video' | 'audio' | 'sub'

    -- Carpeta / lista
    folder_files = {},
    folder_idx = 0,
    folder_dir = nil,
    shuffle = false,

    -- HUD temporal
    hud_text = nil,
    hud_until = 0,

    -- Hitboxes dinamicos reconstruidos cada frame
    hitboxes = {},
    sliders = {},
    pill = { x = 0, y = 0, w = 0, h = 0 },
    left_rect = { x = 0, y = 0, w = 0, h = 0 },
    right_rect = { x = 0, y = 0, w = 0, h = 0 },
    seekbar = { x = 0, y = 0, w = 0, h = 0 },
    volbar = { x = 0, y = 0, w = 0, h = 0 },
}

local HIDE_DELAY = 2.2
local FADE_DURATION = 0.20
local VIDEO_EXTS = {
    mov = true, mp4 = true, mkv = true, m4v = true,
    avi = true, webm = true, mts = true, m2ts = true, ts = true
}

local overlay = mp.create_osd_overlay('ass-events')

-- Colores ASS (formato BGR!)
local COL_BLUE  = 'F97D39' -- #397DF9 azul exacto muestreado de tus capturas de IINA
local COL_WHITE = 'FFFFFF'
local COL_SUB   = 'D8D8DE'
local COL_DIM   = 'A8A8B0'
local COL_GLASS = '3D3836' -- #36383D gris cristal oscuro translúcido estilo IINA

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function fmt_time(sec)
    if not sec or sec < 0 then sec = 0 end
    local s = math.floor(sec + 0.5)
    local h = math.floor(s / 3600)
    local m = math.floor((s % 3600) / 60)
    local r = s % 60
    if h > 0 then
        return string.format('%d:%02d:%02d', h, m, r)
    end
    return string.format('%02d:%02d', m, r)
end

local function alpha_hex(base_alpha_0_255, mult)
    local vis = (255 - base_alpha_0_255) * clamp(mult, 0, 1)
    local a = math.floor(255 - vis + 0.5)
    return string.format('%02X', clamp(a, 0, 255))
end

local function esc_ass(s)
    if not s then return '' end
    s = tostring(s)
    s = s:gsub('\\', '\\\\'):gsub('{', '\\{'):gsub('}', '\\}')
    return s
end

local function trunc_left(s, max_chars)
    if #s <= max_chars then return s end
    return '...' .. s:sub(#s - max_chars + 4)
end

local function trunc_right(s, max_chars)
    if #s <= max_chars then return s end
    return s:sub(1, max_chars - 3) .. '...'
end

local function nat_key(str)
    return str:lower():gsub('(%d+)', function(d)
        return string.format('%010d', tonumber(d) or 0)
    end)
end

local function refresh_folder_list()
    local path = mp.get_property('path')
    if not path or path == '' then
        state.folder_files = {}
        state.folder_idx = 0
        state.folder_dir = nil
        return
    end
    local dir, fname = utils.split_path(path)
    if not dir or dir == '' then return end
    local entries = utils.readdir(dir, 'files')
    if not entries then return end

    local list = {}
    for _, name in ipairs(entries) do
        if name:sub(1, 2) ~= '._' and name:sub(1, 1) ~= '.' then
            local ext = name:match('%.([^%.]+)$')
            if ext and VIDEO_EXTS[ext:lower()] then
                table.insert(list, name)
            end
        end
    end
    table.sort(list, function(a, b) return nat_key(a) < nat_key(b) end)

    state.folder_dir = dir
    state.folder_files = list
    state.folder_idx = 0
    local fl = fname:lower()
    for i, name in ipairs(list) do
        if name:lower() == fl then
            state.folder_idx = i
            break
        end
    end
end

local function open_folder_index(idx)
    if not state.folder_dir or idx < 1 or idx > #state.folder_files then return end
    local target = utils.join_path(state.folder_dir, state.folder_files[idx])
    mp.commandv('loadfile', target, 'replace')
end

local function open_folder_step(delta)
    if #state.folder_files < 2 or state.folder_idx == 0 then refresh_folder_list() end
    if #state.folder_files < 2 or state.folder_idx == 0 then return end
    local next_i
    if state.shuffle then
        math.randomseed(math.floor(mp.get_time() * 1000))
        next_i = math.random(1, #state.folder_files)
    else
        next_i = state.folder_idx + delta
        if next_i < 1 then next_i = #state.folder_files end
        if next_i > #state.folder_files then next_i = 1 end
    end
    open_folder_index(next_i)
end

local function show_hud(text)
    state.hud_text = text
    state.hud_until = mp.get_time() + 1.1
end

local function in_rect(mx, my, x, y, w, h)
    return mx >= x and mx <= (x + w) and my >= y and my <= (y + h)
end

-- Helper vectorial ASS
local function ass_shape(x, y, style, draw_fn)
    local a = assdraw.ass_new()
    a:draw_start()
    draw_fn(a)
    a:draw_stop()
    return string.format('{\\an7\\pos(%.1f,%.1f)%s\\p1}%s{\\p0}', x, y, style, a.text)
end

local function draw_circle(a, cx, cy, r)
    local c = r * 0.55228475
    a:move_to(cx + r, cy)
    a:bezier_curve(cx + r, cy + c, cx + c, cy + r, cx, cy + r)
    a:bezier_curve(cx - c, cy + r, cx - r, cy + c, cx - r, cy)
    a:bezier_curve(cx - r, cy - c, cx - c, cy - r, cx, cy - r)
    a:bezier_curve(cx + c, cy - r, cx + r, cy - c, cx + r, cy)
end

-- Iconos vectoriales limpios estilo IINA / SF Symbols
local function icon_play(a, s)
    a:move_to(-4.5 * s, -7.2 * s)
    a:line_to(7.8 * s, 0)
    a:line_to(-4.5 * s, 7.2 * s)
end

local function icon_pause(a, s)
    a:round_rect_cw(-6.0 * s, -7.0 * s, -1.8 * s, 7.0 * s, 1.2 * s)
    a:round_rect_cw(1.8 * s, -7.0 * s, 6.0 * s, 7.0 * s, 1.2 * s)
end

local function icon_rewind(a, s)
    a:move_to(-7.8 * s, 0); a:line_to(-0.4 * s, -4.8 * s); a:line_to(-0.4 * s, 4.8 * s)
    a:move_to(-0.1 * s, 0); a:line_to(7.3 * s, -4.8 * s); a:line_to(7.3 * s, 4.8 * s)
end

local function icon_forward(a, s)
    a:move_to(7.8 * s, 0); a:line_to(0.4 * s, -4.8 * s); a:line_to(0.4 * s, 4.8 * s)
    a:move_to(0.1 * s, 0); a:line_to(-7.3 * s, -4.8 * s); a:line_to(-7.3 * s, 4.8 * s)
end

local function icon_prev(a, s)
    a:round_rect_cw(-6.6 * s, -5.2 * s, -4.8 * s, 5.2 * s, 0.7 * s)
    a:move_to(-4.2 * s, 0); a:line_to(5.4 * s, -5.3 * s); a:line_to(5.4 * s, 5.3 * s)
end

local function icon_next(a, s)
    a:round_rect_cw(4.8 * s, -5.2 * s, 6.6 * s, 5.2 * s, 0.7 * s)
    a:move_to(4.2 * s, 0); a:line_to(-5.4 * s, -5.3 * s); a:line_to(-5.4 * s, 5.3 * s)
end

local function icon_volume(a, s, muted, vol)
    a:move_to(-6.8 * s, -2.5 * s)
    a:line_to(-3.2 * s, -2.5 * s)
    a:line_to(1.2 * s, -6.0 * s)
    a:line_to(1.2 * s, 6.0 * s)
    a:line_to(-3.2 * s, 2.5 * s)
    a:line_to(-6.8 * s, 2.5 * s)
    if muted or vol <= 0 then
        a:move_to(3.4 * s, -3.0 * s); a:line_to(4.6 * s, -4.2 * s)
        a:line_to(8.0 * s, -0.8 * s); a:line_to(6.8 * s, 0.4 * s)
        a:move_to(6.8 * s, -4.2 * s); a:line_to(8.0 * s, -3.0 * s)
        a:line_to(4.6 * s, 0.4 * s); a:line_to(3.4 * s, -0.8 * s)
    else
        a:round_rect_cw(3.2 * s, -2.8 * s, 4.7 * s, 2.8 * s, 0.7 * s)
        if vol >= 50 then
            a:round_rect_cw(6.0 * s, -5.0 * s, 7.5 * s, 5.0 * s, 0.7 * s)
        end
    end
end

local function icon_playlist(a, s)
    local h = 1.6 * s
    a:round_rect_cw(-6.5 * s, -5.0 * s, 6.5 * s, -5.0 * s + h, 0.7 * s)
    a:round_rect_cw(-6.5 * s, -0.8 * s, 6.5 * s, -0.8 * s + h, 0.7 * s)
    a:round_rect_cw(-6.5 * s, 3.4 * s, 2.5 * s, 3.4 * s + h, 0.7 * s)
    -- Mini play a la derecha abajo
    a:move_to(3.8 * s, 2.2 * s); a:line_to(7.5 * s, 4.4 * s); a:line_to(3.8 * s, 6.6 * s)
end

local function icon_gear(a, s)
    -- Rueda dentada estilizada (8 dientes + anillo interior con circulo)
    for i = 0, 7 do
        local ang = i * (math.pi / 4)
        local cx, cy = math.cos(ang) * 6.0 * s, math.sin(ang) * 6.0 * s
        a:round_rect_cw(cx - 1.6 * s, cy - 1.6 * s, cx + 1.6 * s, cy + 1.6 * s, 0.6 * s)
    end
    draw_circle(a, 0, 0, 5.2 * s)
end

local function icon_fullscreen(a, s, is_fs)
    local t = 1.7 * s
    if not is_fs then
        a:rect_cw(-6.5 * s, -5.2 * s, -2.0 * s, -5.2 * s + t)
        a:rect_cw(-6.5 * s, -5.2 * s, -6.5 * s + t, -1.4 * s)
        a:rect_cw(2.0 * s, -5.2 * s, 6.5 * s, -5.2 * s + t)
        a:rect_cw(6.5 * s - t, -5.2 * s, 6.5 * s, -1.4 * s)
        a:rect_cw(-6.5 * s, 5.2 * s - t, -2.0 * s, 5.2 * s)
        a:rect_cw(-6.5 * s, 1.4 * s, -6.5 * s + t, 5.2 * s)
        a:rect_cw(2.0 * s, 5.2 * s - t, 6.5 * s, 5.2 * s)
        a:rect_cw(6.5 * s - t, 1.4 * s, 6.5 * s, 5.2 * s)
    else
        a:rect_cw(-6.5 * s, -1.6 * s - t, -2.2 * s, -1.6 * s)
        a:rect_cw(-2.2 * s - t, -5.4 * s, -2.2 * s, -1.6 * s)
        a:rect_cw(2.2 * s, -1.6 * s - t, 6.5 * s, -1.6 * s)
        a:rect_cw(2.2 * s, -5.4 * s, 2.2 * s + t, -1.6 * s)
        a:rect_cw(-6.5 * s, 1.6 * s, -2.2 * s, 1.6 * s + t)
        a:rect_cw(-2.2 * s - t, 1.6 * s, -2.2 * s, 5.4 * s)
        a:rect_cw(2.2 * s, 1.6 * s, 6.5 * s, 1.6 * s + t)
        a:rect_cw(2.2 * s, 1.6 * s, 2.2 * s + t, 5.4 * s)
    end
end

local function icon_chevron(a, s, dir)
    -- dir = -1 (<), +1 (>)
    local d = dir * 3.5 * s
    a:move_to(-d, -5.0 * s)
    a:line_to(d, 0)
    a:line_to(-d, 5.0 * s)
    a:line_to(-d - dir * 1.6 * s, 3.8 * s)
    a:line_to(d - dir * 2.0 * s, 0)
    a:line_to(-d - dir * 1.6 * s, -3.8 * s)
end

local function icon_loop(a, s)
    local t = 1.5 * s
    a:round_rect_cw(-5.5 * s, -4.4 * s, 4.5 * s, -4.4 * s + t, 0.5 * s)
    a:round_rect_cw(-4.5 * s, 4.4 * s - t, 5.5 * s, 4.4 * s, 0.5 * s)
    a:round_rect_cw(-6.2 * s, -3.6 * s, -6.2 * s + t, 2.0 * s, 0.5 * s)
    a:round_rect_cw(6.2 * s - t, -2.0 * s, 6.2 * s, 3.6 * s, 0.5 * s)
    a:move_to(3.0 * s, -6.6 * s); a:line_to(6.6 * s, -3.6 * s); a:line_to(3.0 * s, -0.6 * s)
    a:move_to(-3.0 * s, 6.6 * s); a:line_to(-6.6 * s, 3.6 * s); a:line_to(-3.0 * s, 0.6 * s)
end

local function icon_shuffle(a, s)
    local t = 1.5 * s
    a:move_to(-6.0 * s, -4.0 * s); a:line_to(4.0 * s, 4.0 * s); a:line_to(4.0 * s, 4.0 * s + t); a:line_to(-6.0 * s, -4.0 * s + t)
    a:move_to(-6.0 * s, 4.0 * s); a:line_to(4.0 * s, -4.0 * s); a:line_to(4.0 * s, -4.0 * s + t); a:line_to(-6.0 * s, 4.0 * s + t)
    a:move_to(3.2 * s, -6.2 * s); a:line_to(6.8 * s, -3.6 * s); a:line_to(3.2 * s, -1.0 * s)
    a:move_to(3.2 * s, 1.8 * s); a:line_to(6.8 * s, 4.4 * s); a:line_to(3.2 * s, 7.0 * s)
end

-- Helpers de UI para los paneles laterales
local function add_hitbox(x, y, w, h, on_click, on_rclick)
    table.insert(state.hitboxes, { x = x, y = y, w = w, h = h, click = on_click, rclick = on_rclick })
end

local function draw_card(lines, x, y, w, h, r, al)
    table.insert(lines, ass_shape(x, y,
        string.format('\\bord1\\shad0\\1c&HFFFFFF&\\1a&H%s&\\3c&HFFFFFF&\\3a&H%s&', alpha_hex(0xEE, al), alpha_hex(0xE6, al)),
        function(a) a:round_rect_cw(0, 0, w, h, r) end
    ))
end

local function draw_seg_row(lines, x, y, w, h, items, active_val, scale, al, on_select)
    local gap = 3 * scale
    local n = #items
    local total_w = 0
    for _, it in ipairs(items) do total_w = total_w + (it.weight or 1.0) end
    local usable = w - gap * (n - 1)
    -- Fondo grupo
    table.insert(lines, ass_shape(x, y,
        string.format('\\bord0\\shad0\\1c&H000000&\\1a&H%s&', alpha_hex(0xCE, al)),
        function(a) a:round_rect_cw(0, 0, w, h, 6 * scale) end
    ))
    local cur_x = x
    for _, it in ipairs(items) do
        local iw = usable * ((it.weight or 1.0) / total_w)
        local bx = cur_x
        local active = (it.val == active_val)
        local hov = in_rect(state.mouse_x, state.mouse_y, bx, y, iw, h)
        if active then
            table.insert(lines, ass_shape(bx, y,
                string.format('\\bord0\\shad0\\1c&H%s&\\1a&H%s&', COL_BLUE, alpha_hex(0x0A, al)),
                function(a) a:round_rect_cw(0, 0, iw, h, 6 * scale) end
            ))
        elseif hov then
            table.insert(lines, ass_shape(bx, y,
                string.format('\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&', alpha_hex(0xDC, al)),
                function(a) a:round_rect_cw(0, 0, iw, h, 6 * scale) end
            ))
        end
        local tc = active and COL_WHITE or COL_SUB
        table.insert(lines, string.format(
            '{\\an5\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\b%d\\bord0\\shad0\\1c&H%s&\\1a&H%s&}%s',
            bx + iw / 2, y + h / 2, 11.8 * scale, active and 1 or 0, tc, alpha_hex(0x06, al), esc_ass(it.label)
        ))
        add_hitbox(bx, y, iw, h, function() on_select(it.val) end)
        cur_x = cur_x + iw + gap
    end
end

local function draw_slider_row(lines, x, y, w, label, val, vmin, vmax, default_val, val_fmt, scale, al, on_change)
    local row_h = 26 * scale
    local lbl_w = 78 * scale
    local reset_r = 9 * scale
    local val_w = 38 * scale
    local sx = x + lbl_w
    local sw = w - lbl_w - val_w - reset_r * 2 - 12 * scale
    local cy = y + row_h / 2

    -- Etiqueta izquierda
    table.insert(lines, string.format(
        '{\\an4\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\b0\\bord0\\shad0\\1c&H%s&\\1a&H%s&}%s',
        x, cy, 12 * scale, COL_SUB, alpha_hex(0x10, al), esc_ass(label)
    ))

    -- Pista del slider
    local frac = clamp((val - vmin) / (vmax - vmin), 0, 1)
    local sh = 3.6 * scale
    table.insert(lines, ass_shape(sx, cy - sh / 2,
        string.format('\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&', alpha_hex(0xC8, al)),
        function(a) a:round_rect_cw(0, 0, sw, sh, sh / 2) end
    ))
    -- Marca central de valor por defecto
    local def_frac = clamp((default_val - vmin) / (vmax - vmin), 0, 1)
    table.insert(lines, ass_shape(sx + sw * def_frac - 0.8 * scale, cy - 4 * scale,
        string.format('\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&', alpha_hex(0xB0, al)),
        function(a) a:rect_cw(0, 0, 1.6 * scale, 8 * scale) end
    ))
    -- Bolita blanca
    local hov_s = in_rect(state.mouse_x, state.mouse_y, sx - 6, cy - 10 * scale, sw + 12, 20 * scale)
    local kr = (hov_s and 6.2 or 5.2) * scale
    table.insert(lines, ass_shape(sx + sw * frac, cy,
        string.format('\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&', alpha_hex(0x00, al)),
        function(a) draw_circle(a, 0, 0, kr) end
    ))
    table.insert(state.sliders, {
        x = sx, y = cy - 11 * scale, w = sw, h = 22 * scale,
        vmin = vmin, vmax = vmax, on_change = on_change
    })

    -- Valor numerico
    local vtxt = val_fmt and val_fmt(val) or string.format('%.0f', val)
    table.insert(lines, string.format(
        '{\\an6\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\b0\\bord0\\shad0\\1c&H%s&\\1a&H%s&}%s',
        x + w - reset_r * 2 - 4 * scale, cy, 11.5 * scale, COL_DIM, alpha_hex(0x10, al), esc_ass(vtxt)
    ))

    -- Boton reset circular "R" / flecha sutil
    local rx = x + w - reset_r
    local hov_r = in_rect(state.mouse_x, state.mouse_y, rx - reset_r, cy - reset_r, reset_r * 2, reset_r * 2)
    local changed = (math.abs(val - default_val) > 0.005)
    table.insert(lines, ass_shape(rx, cy,
        string.format('\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&', alpha_hex(hov_r and 0xC8 or 0xE6, al)),
        function(a) draw_circle(a, 0, 0, reset_r) end
    ))
    table.insert(lines, string.format(
        '{\\an5\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\b1\\bord0\\shad0\\1c&H%s&\\1a&H%s&}0',
        rx, cy, 10 * scale, changed and COL_WHITE or COL_DIM, alpha_hex(0x18, al)
    ))
    add_hitbox(rx - reset_r, cy - reset_r, reset_r * 2, reset_r * 2, function() on_change(default_val) end)
end

local function draw_track_list(lines, x, y, w, h, track_type, scale, al)
    draw_card(lines, x, y, w, h, 9 * scale, al)
    local tracks = mp.get_property_native('track-list') or {}
    local prop_id = (track_type == 'video') and 'vid' or ((track_type == 'audio') and 'aid' or 'sid')
    local cur_id = mp.get_property(prop_id, 'no')
    local cur_num = tonumber(cur_id)

    local rows = { { id = 'no', label = '<Ninguno>', selected = (cur_id == 'no' or cur_id == 'false' or not cur_num) } }
    for _, tr in ipairs(tracks) do
        if tr.type == track_type then
            local parts = {}
            if tr.title and tr.title ~= '' then table.insert(parts, tr.title) end
            if tr.lang and tr.lang ~= '' then table.insert(parts, tr.lang:upper()) end
            local detail = {}
            if tr.codec then table.insert(detail, tr.codec) end
            if track_type == 'video' and tr['demux-w'] and tr['demux-h'] then
                table.insert(detail, string.format('%dx%d', tr['demux-w'], tr['demux-h']))
                if tr['demux-fps'] then table.insert(detail, string.format('%.0ffps', tr['demux-fps'])) end
            elseif track_type == 'audio' then
                if tr['demux-channel-count'] then table.insert(detail, string.format('%dch', tr['demux-channel-count'])) end
                if tr['demux-samplerate'] then table.insert(detail, string.format('%dkHz', math.floor(tr['demux-samplerate'] / 1000 + 0.5))) end
            end
            if tr.default then table.insert(detail, 'Predet.') end
            local title = (#parts > 0) and table.concat(parts, ' · ') or ('Pista ' .. tostring(tr.id))
            if #detail > 0 then title = title .. ' (' .. table.concat(detail, ', ') .. ')' end
            table.insert(rows, { id = tr.id, label = title, selected = (tr.selected == true) })
        end
    end

    local row_h = 25 * scale
    local max_rows = math.max(1, math.floor((h - 8 * scale) / row_h))
    for i = 1, math.min(#rows, max_rows) do
        local r = rows[i]
        local ry = y + 4 * scale + (i - 1) * row_h
        local hov = in_rect(state.mouse_x, state.mouse_y, x + 4 * scale, ry, w - 8 * scale, row_h)
        if hov then
            table.insert(lines, ass_shape(x + 4 * scale, ry,
                string.format('\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&', alpha_hex(0xE2, al)),
                function(a) a:round_rect_cw(0, 0, w - 8 * scale, row_h, 5 * scale) end
            ))
        end
        if r.selected then
            -- Indicador vertical azul estilo IINA
            table.insert(lines, ass_shape(x + 8 * scale, ry + 4 * scale,
                string.format('\\bord0\\shad0\\1c&H%s&\\1a&H%s&', COL_BLUE, alpha_hex(0x05, al)),
                function(a) a:round_rect_cw(0, 0, 3 * scale, row_h - 8 * scale, 1.5 * scale) end
            ))
        end
        local tc = r.selected and COL_WHITE or COL_SUB
        table.insert(lines, string.format(
            '{\\an4\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\b%d\\bord0\\shad0\\1c&H%s&\\1a&H%s&}%s',
            x + 16 * scale, ry + row_h / 2, 12 * scale, r.selected and 1 or 0, tc, alpha_hex(0x0A, al), esc_ass(trunc_right(r.label, 46))
        ))
        add_hitbox(x + 4 * scale, ry, w - 8 * scale, row_h, function()
            mp.set_property(prop_id, tostring(r.id))
        end)
    end
end

-- Dibujo del panel lateral IZQUIERDO (Lista de videos / Capitulos)
local function render_left_sidebar(lines, W, H, scale)
    local sw = clamp(305 * scale, 240 * scale, W * 0.36)
    local sx, sy, sh = 0, 0, H
    state.left_rect = { x = sx, y = sy, w = sw, h = sh }
    local al = 1.0

    -- Fondo cristal oscuro mas translucido + borde derecho sutil
    table.insert(lines, ass_shape(sx, sy,
        string.format('\\bord0\\shad0\\1c&H%s&\\1a&H46&', COL_GLASS),
        function(a) a:rect_cw(0, 0, sw, sh) end
    ))
    table.insert(lines, ass_shape(sw - 1, 0,
        '\\bord0\\shad0\\1c&HFFFFFF&\\1a&HD8&',
        function(a) a:rect_cw(0, 0, 1, sh) end
    ))

    local pad = 14 * scale
    local hdr_y = 14 * scale
    local hdr_h = 30 * scale

    -- Pestanas Lista / Capitulos (estilo IINA)
    draw_seg_row(lines, pad, hdr_y, sw - pad * 2 - 36 * scale, hdr_h, {
        { label = 'Lista', val = 'playlist' },
        { label = 'Capitulos', val = 'chapters' },
    }, state.left_tab, scale, al, function(v) state.left_tab = v; state.left_scroll = 0 end)

    -- Boton cerrar (<)
    local close_cx = sw - pad - 14 * scale
    local close_cy = hdr_y + hdr_h / 2
    local hov_c = in_rect(state.mouse_x, state.mouse_y, close_cx - 14 * scale, close_cy - 14 * scale, 28 * scale, 28 * scale)
    table.insert(lines, ass_shape(close_cx, close_cy,
        string.format('\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&', hov_c and 'C8' or 'E4'),
        function(a) draw_circle(a, 0, 0, 13 * scale) end
    ))
    table.insert(lines, ass_shape(close_cx, close_cy, '\\bord0\\shad0\\1c&HFFFFFF&\\1a&H10&', function(a) icon_chevron(a, 0.9 * scale, -1) end))
    add_hitbox(close_cx - 14 * scale, close_cy - 14 * scale, 28 * scale, 28 * scale, function() state.left_open = false end)

    -- Area de lista
    local list_top = hdr_y + hdr_h + 12 * scale
    local footer_h = 40 * scale
    local list_h = H - list_top - footer_h - 6 * scale
    local row_h = 28 * scale
    local vis_rows = math.max(1, math.floor(list_h / row_h))

    if state.left_tab == 'playlist' then
        local total = #state.folder_files
        local max_scroll = math.max(0, total - vis_rows)
        state.left_scroll = clamp(state.left_scroll, 0, max_scroll)

        for i = 1, vis_rows do
            local idx = state.left_scroll + i
            if idx > total then break end
            local name = state.folder_files[idx]
            local ry = list_top + (i - 1) * row_h
            local is_cur = (idx == state.folder_idx)
            local hov = in_rect(state.mouse_x, state.mouse_y, pad * 0.5, ry, sw - pad, row_h)

            if is_cur then
                table.insert(lines, ass_shape(pad * 0.5, ry + 1,
                    string.format('\\bord0\\shad0\\1c&H%s&\\1a&HD4&', COL_BLUE),
                    function(a) a:round_rect_cw(0, 0, sw - pad, row_h - 2, 6 * scale) end
                ))
            elseif hov then
                table.insert(lines, ass_shape(pad * 0.5, ry + 1,
                    '\\bord0\\shad0\\1c&HFFFFFF&\\1a&HE4&',
                    function(a) a:round_rect_cw(0, 0, sw - pad, row_h - 2, 6 * scale) end
                ))
            end

            if is_cur then
                table.insert(lines, ass_shape(pad + 4 * scale, ry + row_h / 2,
                    '\\bord0\\shad0\\1c&HFFFFFF&\\1a&H08&',
                    function(a) icon_play(a, 0.55 * scale) end
                ))
            end

            local tc = is_cur and COL_WHITE or COL_SUB
            table.insert(lines, string.format(
                '{\\an4\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\b%d\\bord0\\shad0\\1c&H%s&\\1a&H0C&}%s',
                pad + 16 * scale, ry + row_h / 2, 12.2 * scale, is_cur and 1 or 0, tc, esc_ass(trunc_left(name, 26))
            ))
            table.insert(lines, string.format(
                '{\\an6\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\b0\\bord0\\shad0\\1c&H%s&\\1a&H28&}%d',
                sw - pad, ry + row_h / 2, 11 * scale, COL_DIM, idx
            ))
            add_hitbox(pad * 0.5, ry, sw - pad, row_h, function() open_folder_index(idx) end)
        end
    else
        local chaps = mp.get_property_native('chapter-list') or {}
        if #chaps == 0 then
            table.insert(lines, string.format(
                '{\\an5\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\bord0\\shad0\\1c&H%s&\\1a&H20&}Sin capitulos',
                sw / 2, list_top + 60 * scale, 13 * scale, COL_DIM
            ))
        else
            local cur_ch = (mp.get_property_number('chapter', -1) or -1) + 1
            for i = 1, math.min(#chaps, vis_rows) do
                local ch = chaps[i]
                local ry = list_top + (i - 1) * row_h
                local is_cur = (i == cur_ch)
                local hov = in_rect(state.mouse_x, state.mouse_y, pad * 0.5, ry, sw - pad, row_h)
                if is_cur or hov then
                    table.insert(lines, ass_shape(pad * 0.5, ry + 1,
                        string.format('\\bord0\\shad0\\1c&H%s&\\1a&H%s&', is_cur and COL_BLUE or COL_WHITE, is_cur and 'D4' or 'E4'),
                        function(a) a:round_rect_cw(0, 0, sw - pad, row_h - 2, 6 * scale) end
                    ))
                end
                local title = (ch.title and ch.title ~= '') and ch.title or ('Capitulo ' .. i)
                table.insert(lines, string.format(
                    '{\\an4\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\b%d\\bord0\\shad0\\1c&H%s&\\1a&H0C&}%s',
                    pad + 6 * scale, ry + row_h / 2, 12.2 * scale, is_cur and 1 or 0, is_cur and COL_WHITE or COL_SUB, esc_ass(trunc_right(title, 24))
                ))
                table.insert(lines, string.format(
                    '{\\an6\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\bord0\\shad0\\1c&H%s&\\1a&H24&}%s',
                    sw - pad, ry + row_h / 2, 11 * scale, COL_DIM, fmt_time(ch.time or 0)
                ))
                add_hitbox(pad * 0.5, ry, sw - pad, row_h, function() mp.set_property_number('chapter', i - 1) end)
            end
        end
    end

    -- Pie del panel izquierdo (Loop + Shuffle + contador, igual que IINA)
    local fy = H - footer_h
    table.insert(lines, ass_shape(0, fy, '\\bord0\\shad0\\1c&HFFFFFF&\\1a&HE4&', function(a) a:rect_cw(0, 0, sw, 1) end))
    local fcy = fy + footer_h / 2
    local loop_file = mp.get_property('loop-file', 'no')
    local is_loop = (loop_file == 'inf' or loop_file == 'yes')

    local function footer_btn(bx, draw_fn, active, on_click)
        local hov = in_rect(state.mouse_x, state.mouse_y, bx - 14 * scale, fcy - 14 * scale, 28 * scale, 28 * scale)
        if hov then
            table.insert(lines, ass_shape(bx, fcy, '\\bord0\\shad0\\1c&HFFFFFF&\\1a&HE0&', function(a) draw_circle(a, 0, 0, 13 * scale) end))
        end
        table.insert(lines, ass_shape(bx, fcy,
            string.format('\\bord0\\shad0\\1c&H%s&\\1a&H10&', active and COL_BLUE or COL_SUB),
            draw_fn
        ))
        add_hitbox(bx - 14 * scale, fcy - 14 * scale, 28 * scale, 28 * scale, on_click)
    end

    footer_btn(pad + 12 * scale, function(a) icon_loop(a, 0.95 * scale) end, is_loop, function()
        mp.command('cycle-values loop-file inf no')
    end)
    footer_btn(pad + 44 * scale, function(a) icon_shuffle(a, 0.95 * scale) end, state.shuffle, function()
        state.shuffle = not state.shuffle
    end)

    table.insert(lines, string.format(
        '{\\an6\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\bord0\\shad0\\1c&H%s&\\1a&H20&}%d clips',
        sw - pad, fcy, 11.5 * scale, COL_DIM, #state.folder_files
    ))
end

-- Dibujo del panel lateral DERECHO (Video / Audio / Subtitulos, estilo IINA)
local function render_right_sidebar(lines, W, H, scale)
    local sw = clamp(395 * scale, 310 * scale, W * 0.42)
    local sx = W - sw
    state.right_rect = { x = sx, y = 0, w = sw, h = H }
    local al = 1.0

    -- Fondo cristal oscuro mas translucido + borde izquierdo sutil
    table.insert(lines, ass_shape(sx, 0,
        string.format('\\bord0\\shad0\\1c&H%s&\\1a&H46&', COL_GLASS),
        function(a) a:rect_cw(0, 0, sw, H) end
    ))
    table.insert(lines, ass_shape(sx, 0,
        '\\bord0\\shad0\\1c&HFFFFFF&\\1a&HD8&',
        function(a) a:rect_cw(0, 0, 1, H) end
    ))

    local pad = 14 * scale
    local hdr_y = 14 * scale
    local hdr_h = 30 * scale
    local inner_w = sw - pad * 2

    -- Boton cerrar (>) a la izquierda del header (igual que IINA!)
    local close_cx = sx + pad + 14 * scale
    local close_cy = hdr_y + hdr_h / 2
    local hov_c = in_rect(state.mouse_x, state.mouse_y, close_cx - 14 * scale, close_cy - 14 * scale, 28 * scale, 28 * scale)
    table.insert(lines, ass_shape(close_cx, close_cy,
        string.format('\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&', hov_c and 'C8' or 'E4'),
        function(a) draw_circle(a, 0, 0, 13 * scale) end
    ))
    table.insert(lines, ass_shape(close_cx, close_cy, '\\bord0\\shad0\\1c&HFFFFFF&\\1a&H10&', function(a) icon_chevron(a, 0.9 * scale, 1) end))
    add_hitbox(close_cx - 14 * scale, close_cy - 14 * scale, 28 * scale, 28 * scale, function() state.right_open = false end)

    -- Pestanas Video | Audio | Subtitulos
    draw_seg_row(lines, sx + pad + 36 * scale, hdr_y, inner_w - 36 * scale, hdr_h, {
        { label = 'Video', val = 'video' },
        { label = 'Audio', val = 'audio' },
        { label = 'Subtitulos', val = 'sub' },
    }, state.right_tab, scale, al, function(v) state.right_tab = v end)

    local cy = hdr_y + hdr_h + 14 * scale
    local ix = sx + pad

    if state.right_tab == 'video' then
        -- 1) Selector pistas de video
        local tr_h = 84 * scale
        draw_track_list(lines, ix, cy, inner_w, tr_h, 'video', scale, al)
        cy = cy + tr_h + 12 * scale

        -- 2) Tarjeta Proporcion y Rotacion
        local card2_h = 114 * scale
        draw_card(lines, ix, cy, inner_w, card2_h, 9 * scale, al)
        local cpad = 10 * scale
        local cw = inner_w - cpad * 2

        table.insert(lines, string.format('{\\an4\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\b1\\bord0\\shad0\\1c&H%s&\\1a&H14&}Proporcion', ix + cpad, cy + 16 * scale, 12 * scale, COL_WHITE))
        local cur_ar = mp.get_property('video-aspect-override', '-1')
        local ar_key = (cur_ar == '-1' or cur_ar == '-1.000000' or cur_ar == 'no') and 'default' or cur_ar
        if tonumber(cur_ar) then
            local v = tonumber(cur_ar)
            if math.abs(v - 4/3) < 0.02 then ar_key = '4:3'
            elseif math.abs(v - 16/9) < 0.02 then ar_key = '16:9'
            elseif math.abs(v - 16/10) < 0.02 then ar_key = '16:10'
            elseif math.abs(v - 21/9) < 0.05 then ar_key = '21:9'
            elseif v < 0 then ar_key = 'default' end
        end
        draw_seg_row(lines, ix + cpad, cy + 28 * scale, cw, 24 * scale, {
            { label = 'Predeterminado', val = 'default', weight = 2.35 },
            { label = '4:3', val = '4:3', weight = 1.0 },
            { label = '16:9', val = '16:9', weight = 1.0 },
            { label = '16:10', val = '16:10', weight = 1.1 },
            { label = '21:9', val = '21:9', weight = 1.0 },
        }, ar_key, scale, al, function(v)
            mp.set_property('video-aspect-override', v == 'default' and '-1' or v)
        end)

        table.insert(lines, string.format('{\\an4\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\b1\\bord0\\shad0\\1c&H%s&\\1a&H14&}Rotacion', ix + cpad, cy + 68 * scale, 12 * scale, COL_WHITE))
        local cur_rot = tostring(mp.get_property_number('video-rotate', 0) or 0)
        draw_seg_row(lines, ix + cpad, cy + 80 * scale, cw, 24 * scale, {
            { label = '0°', val = '0' },
            { label = '90°', val = '90' },
            { label = '180°', val = '180' },
            { label = '270°', val = '270' },
        }, cur_rot, scale, al, function(v)
            mp.set_property_number('video-rotate', tonumber(v))
        end)
        cy = cy + card2_h + 12 * scale

        -- 3) Tarjeta Velocidad
        local spd_h = 46 * scale
        draw_card(lines, ix, cy, inner_w, spd_h, 9 * scale, al)
        local cur_spd = mp.get_property_number('speed', 1.0) or 1.0
        draw_slider_row(lines, ix + cpad, cy + 10 * scale, cw, 'Velocidad', cur_spd, 0.25, 4.0, 1.0,
            function(v) return string.format('%.2gx', v) end, scale, al,
            function(v) mp.set_property_number('speed', math.floor(v * 20 + 0.5) / 20) end
        )
        cy = cy + spd_h + 12 * scale

        -- 4) Tarjeta Ecualizador de imagen (Brillo, Contraste, Saturacion, Gama, Tono)
        local eq_h = 152 * scale
        draw_card(lines, ix, cy, inner_w, eq_h, 9 * scale, al)
        local eq_items = {
            { 'Brillo',     'brightness' },
            { 'Contraste',  'contrast'   },
            { 'Saturacion', 'saturation' },
            { 'Gama',       'gamma'      },
            { 'Tono',       'hue'        },
        }
        for i, item in ipairs(eq_items) do
            local ev = mp.get_property_number(item[2], 0) or 0
            draw_slider_row(lines, ix + cpad, cy + 10 * scale + (i - 1) * 27 * scale, cw, item[1], ev, -100, 100, 0,
                function(v) return string.format('%.0f', v) end, scale, al,
                function(v) mp.set_property_number(item[2], math.floor(v + 0.5)) end
            )
        end

    elseif state.right_tab == 'audio' then
        -- 1) Selector pistas de audio
        local tr_h = 130 * scale
        draw_track_list(lines, ix, cy, inner_w, tr_h, 'audio', scale, al)
        cy = cy + tr_h + 12 * scale

        -- 2) Retraso de audio + Volumen
        local cpad = 10 * scale
        local cw = inner_w - cpad * 2
        local card_h = 84 * scale
        draw_card(lines, ix, cy, inner_w, card_h, 9 * scale, al)
        local adelay = mp.get_property_number('audio-delay', 0) or 0
        draw_slider_row(lines, ix + cpad, cy + 12 * scale, cw, 'Retraso', adelay, -5.0, 5.0, 0.0,
            function(v) return string.format('%.1fs', v) end, scale, al,
            function(v) mp.set_property_number('audio-delay', math.floor(v * 10 + 0.5) / 10) end
        )
        local vol = mp.get_property_number('volume', 100) or 100
        draw_slider_row(lines, ix + cpad, cy + 44 * scale, cw, 'Volumen', vol, 0, 130, 100,
            function(v) return string.format('%.0f%%', v) end, scale, al,
            function(v) mp.set_property_bool('mute', false); mp.set_property_number('volume', math.floor(v + 0.5)) end
        )

    elseif state.right_tab == 'sub' then
        -- 1) Selector pistas de subtitulos
        local tr_h = 130 * scale
        draw_track_list(lines, ix, cy, inner_w, tr_h, 'sub', scale, al)
        cy = cy + tr_h + 12 * scale

        -- 2) Ajustes de subtitulos (Visibilidad, Retraso, Posicion, Escala)
        local cpad = 10 * scale
        local cw = inner_w - cpad * 2
        local card_h = 134 * scale
        draw_card(lines, ix, cy, inner_w, card_h, 9 * scale, al)

        local sub_vis = mp.get_property_bool('sub-visibility', true)
        draw_seg_row(lines, ix + cpad, cy + 10 * scale, cw, 24 * scale, {
            { label = 'Mostrar subtitulos', val = true },
            { label = 'Ocultar', val = false },
        }, sub_vis, scale, al, function(v) mp.set_property_bool('sub-visibility', v) end)

        local sdelay = mp.get_property_number('sub-delay', 0) or 0
        draw_slider_row(lines, ix + cpad, cy + 44 * scale, cw, 'Retraso', sdelay, -5.0, 5.0, 0.0,
            function(v) return string.format('%.1fs', v) end, scale, al,
            function(v) mp.set_property_number('sub-delay', math.floor(v * 10 + 0.5) / 10) end
        )
        local spos = mp.get_property_number('sub-pos', 100) or 100
        draw_slider_row(lines, ix + cpad, cy + 72 * scale, cw, 'Posicion', spos, 0, 100, 100,
            function(v) return string.format('%.0f%%', v) end, scale, al,
            function(v) mp.set_property_number('sub-pos', math.floor(v + 0.5)) end
        )
        local sscale = mp.get_property_number('sub-scale', 1.0) or 1.0
        draw_slider_row(lines, ix + cpad, cy + 100 * scale, cw, 'Escala', sscale, 0.5, 2.0, 1.0,
            function(v) return string.format('%.1fx', v) end, scale, al,
            function(v) mp.set_property_number('sub-scale', math.floor(v * 10 + 0.5) / 10) end
        )
    end
end

local function render()
    local dims = mp.get_property_native('osd-dimensions')
    if not dims or dims.w <= 0 or dims.h <= 0 then return end
    local W, H = dims.w, dims.h
    state.osd_w, state.osd_h = W, H
    state.hitboxes = {}
    state.sliders = {}
    state.left_rect = { x = 0, y = 0, w = 0, h = 0 }
    state.right_rect = { x = 0, y = 0, w = 0, h = 0 }

    local scale = clamp(math.min(W / 1600, H / 900), 0.78, 1.32)
    local now = mp.get_time()

    local over_ui = in_rect(state.mouse_x, state.mouse_y, state.pill.x - 12, state.pill.y - 12, state.pill.w + 24, state.pill.h + 24)
        or (state.left_open and state.mouse_x <= 360 * scale)
        or (state.right_open and state.mouse_x >= W - 430 * scale)

    if state.dragging or over_ui or state.left_open or state.right_open then
        state.last_move = now
        state.alpha = 1.0
    else
        local elapsed = now - state.last_move
        if elapsed < HIDE_DELAY then
            state.alpha = 1.0
        elseif elapsed < HIDE_DELAY + FADE_DURATION then
            state.alpha = 1.0 - (elapsed - HIDE_DELAY) / FADE_DURATION
        else
            state.alpha = 0.0
        end
    end

    local lines = {}

    -- HUD temporal de volumen/atajos
    if state.hud_text and now < state.hud_until then
        local hud_w = 132 * scale
        local hud_h = 36 * scale
        local hx = (W - hud_w) / 2
        local hy = H * 0.14
        table.insert(lines, ass_shape(hx, hy, '\\bord1\\shad0\\1c&H262322&\\1a&H30&\\3c&HFFFFFF&\\3a&HD8&', function(a)
            a:round_rect_cw(0, 0, hud_w, hud_h, 10 * scale)
        end))
        table.insert(lines, string.format(
            '{\\an5\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\b1\\bord0\\shad0\\1c&HFFFFFF&\\1a&H08&}%s',
            hx + hud_w / 2, hy + hud_h / 2, 14.5 * scale, esc_ass(state.hud_text)
        ))
    end

    if state.alpha <= 0.01 and not state.left_open and not state.right_open then
        overlay.res_x = W
        overlay.res_y = H
        overlay.data = table.concat(lines, '\n')
        overlay:update()
        return
    end

    -- Paneles laterales (si estan abiertos)
    if state.left_open then render_left_sidebar(lines, W, H, scale) end
    if state.right_open then render_right_sidebar(lines, W, H, scale) end

    -- Area de video libre entre paneles para centrar la pildora flotante
    local vid_l = state.left_open and state.left_rect.w or 0
    local vid_r = state.right_open and state.right_rect.x or W
    local vid_w = math.max(300 * scale, vid_r - vid_l)
    local vid_cx = vid_l + vid_w / 2

    local al = state.alpha
    local paused = mp.get_property_bool('pause', false)
    local muted = mp.get_property_bool('mute', false)
    local vol = mp.get_property_number('volume', 100) or 100
    local is_fs = mp.get_property_bool('fullscreen', false)
    local pos = mp.get_property_number('time-pos', 0) or 0
    local dur = mp.get_property_number('duration', 0) or 0
    local cache_end = mp.get_property_number('demuxer-cache-time', 0) or 0
    local fname = mp.get_property('filename', '') or ''

    -- 1) Titulo sutil arriba centrado sobre el video (solo al pasar raton)
    if fname ~= '' and al > 0.02 then
        local label = fname
        if #state.folder_files > 1 and state.folder_idx > 0 then
            label = string.format('%s   (%d / %d)', fname, state.folder_idx, #state.folder_files)
        end
        local top_h = 30 * scale
        local top_w = clamp((#label * 7.6 + 30) * scale, 160 * scale, vid_w - 48 * scale)
        local tx = vid_cx - top_w / 2
        local ty = 14 * scale
        table.insert(lines, ass_shape(tx, ty,
            string.format('\\bord1\\shad0\\1c&H%s&\\1a&H%s&\\3c&HFFFFFF&\\3a&H%s&', COL_GLASS, alpha_hex(0x5E, al), alpha_hex(0xD8, al)),
            function(a) a:round_rect_cw(0, 0, top_w, top_h, 9 * scale) end
        ))
        table.insert(lines, string.format(
            '{\\an5\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\b0\\bord0\\shad0\\1c&HF2F2F7&\\1a&H%s&}%s',
            vid_cx, ty + top_h / 2, 13 * scale, alpha_hex(0x12, al), esc_ass(label)
        ))
    end

    -- 2) Pildora flotante principal estilo IINA 1.4 (mas translucida y con Prev/Next)
    local pill_w = clamp(560 * scale, 380 * scale, vid_w - 32 * scale)
    local pill_h = 78 * scale
    local px = vid_cx - pill_w / 2
    local py = H - pill_h - 24 * scale
    local radius = 12 * scale
    state.pill = { x = px, y = py, w = pill_w, h = pill_h }

    -- Sombra suave + cuerpo cristal oscuro translucido IINA
    table.insert(lines, ass_shape(px, py + 3 * scale,
        string.format('\\bord0\\shad0\\blur6\\1c&H000000&\\1a&H%s&', alpha_hex(0xB8, al)),
        function(a) a:round_rect_cw(0, 0, pill_w, pill_h, radius) end
    ))
    table.insert(lines, ass_shape(px, py,
        string.format('\\bord1\\shad0\\1c&H%s&\\1a&H%s&\\3c&HFFFFFF&\\3a&H%s&', COL_GLASS, alpha_hex(0x56, al), alpha_hex(0xCC, al)),
        function(a) a:round_rect_cw(0, 0, pill_w, pill_h, radius) end
    ))

    local row1_y = py + 26 * scale
    local row2_y = py + 57 * scale

    local function pill_btn(bx, by, br, draw_fn, active, on_click)
        local hov = in_rect(state.mouse_x, state.mouse_y, bx - br, by - br, br * 2, br * 2)
        if hov then
            table.insert(lines, ass_shape(bx, by,
                string.format('\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&', alpha_hex(0xDC, al)),
                function(a) draw_circle(a, 0, 0, br) end
            ))
        end
        local col = active and COL_BLUE or COL_WHITE
        local ia = hov and alpha_hex(0x00, al) or alpha_hex(0x1C, al)
        table.insert(lines, ass_shape(bx, by, string.format('\\bord0\\shad0\\1c&H%s&\\1a&H%s&', col, ia), draw_fn))
        add_hitbox(bx - br, by - br, br * 2, br * 2, on_click)
    end

    -- IZQUIERDA FILA 1: Volumen (icono + barra deslizante)
    pill_btn(px + 24 * scale, row1_y, 13 * scale, function(a) icon_volume(a, 0.92 * scale, muted, vol) end, false, function()
        mp.command('cycle mute')
    end)

    local vb_x = px + 42 * scale
    local vb_w = 78 * scale
    local vb_h = 3.8 * scale
    state.volbar = { x = vb_x, y = row1_y - 12 * scale, w = vb_w, h = 24 * scale }
    local vol_frac = muted and 0 or clamp(vol / 100.0, 0, 1)
    table.insert(lines, ass_shape(vb_x, row1_y - vb_h / 2,
        string.format('\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&', alpha_hex(0xC4, al)),
        function(a) a:round_rect_cw(0, 0, vb_w, vb_h, vb_h / 2) end
    ))
    if vol_frac > 0.01 then
        table.insert(lines, ass_shape(vb_x, row1_y - vb_h / 2,
            string.format('\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&', alpha_hex(0x14, al)),
            function(a) a:round_rect_cw(0, 0, vb_w * vol_frac, vb_h, vb_h / 2) end
        ))
    end
    local vol_hov = (state.dragging == 'vol') or in_rect(state.mouse_x, state.mouse_y, state.volbar.x, state.volbar.y, state.volbar.w, state.volbar.h)
    table.insert(lines, ass_shape(vb_x + vb_w * vol_frac, row1_y,
        string.format('\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&', alpha_hex(0x00, al)),
        function(a) draw_circle(a, 0, 0, (vol_hov and 6.0 or 5.0) * scale) end
    ))

    -- CENTRO FILA 1: Anterior (|◀), -5s (◀◀), Play/Pausa, +5s (▶▶), Siguiente (▶|)
    pill_btn(vid_cx - 76 * scale, row1_y, 14 * scale, function(a) icon_prev(a, 0.92 * scale) end, false, function() open_folder_step(-1) end)
    pill_btn(vid_cx - 40 * scale, row1_y, 14 * scale, function(a) icon_rewind(a, 0.92 * scale) end, false, function() mp.commandv('seek', -5, 'relative') end)
    pill_btn(vid_cx,              row1_y, 18 * scale, function(a)
        if paused then icon_play(a, 1.32 * scale) else icon_pause(a, 1.32 * scale) end
    end, false, function() mp.command('cycle pause') end)
    pill_btn(vid_cx + 40 * scale, row1_y, 14 * scale, function(a) icon_forward(a, 0.92 * scale) end, false, function() mp.commandv('seek', 5, 'relative') end)
    pill_btn(vid_cx + 76 * scale, row1_y, 14 * scale, function(a) icon_next(a, 0.92 * scale) end, false, function() open_folder_step(1) end)

    -- DERECHA FILA 1: Lista (panel izq), Ajustes (panel der), Pantalla completa
    pill_btn(px + pill_w - 86 * scale, row1_y, 14 * scale, function(a) icon_playlist(a, 0.95 * scale) end, state.left_open, function()
        state.left_open = not state.left_open
    end)
    pill_btn(px + pill_w - 55 * scale, row1_y, 14 * scale, function(a) icon_gear(a, 0.90 * scale) end, state.right_open, function()
        state.right_open = not state.right_open
    end)
    pill_btn(px + pill_w - 24 * scale, row1_y, 14 * scale, function(a) icon_fullscreen(a, 0.90 * scale, is_fs) end, is_fs, function()
        mp.command('cycle fullscreen')
    end)

    -- FILA 2: Tiempo + Seekbar con cabezal vertical estilo IINA + Tiempo restante
    local time_pad = 18 * scale
    local time_col_w = 48 * scale
    local sb_x = px + time_pad + time_col_w + 6 * scale
    local sb_w = pill_w - 2 * (time_pad + time_col_w + 6 * scale)
    local sb_h = 3.8 * scale
    state.seekbar = { x = sb_x, y = row2_y - 12 * scale, w = sb_w, h = 24 * scale }

    table.insert(lines, string.format(
        '{\\an4\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\bord0\\shad0\\1c&HE5E5EA&\\1a&H%s&}%s',
        px + time_pad, row2_y, 12 * scale, alpha_hex(0x24, al), fmt_time(pos)
    ))
    local right_time_str = state.show_remaining and ('-' .. fmt_time(math.max(0, dur - pos))) or fmt_time(dur)
    table.insert(lines, string.format(
        '{\\an6\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\bord0\\shad0\\1c&HE5E5EA&\\1a&H%s&}%s',
        px + pill_w - time_pad, row2_y, 12 * scale, alpha_hex(0x24, al), right_time_str
    ))
    add_hitbox(px + pill_w - time_pad - time_col_w, row2_y - 11 * scale, time_col_w + 4 * scale, 22 * scale, function()
        state.show_remaining = not state.show_remaining
    end)

    local frac = (dur > 0) and clamp(pos / dur, 0, 1) or 0
    local cache_frac = (dur > 0) and clamp(cache_end / dur, 0, 1) or 0
    local sb_hov = (state.dragging == 'seek') or in_rect(state.mouse_x, state.mouse_y, state.seekbar.x, state.seekbar.y, state.seekbar.w, state.seekbar.h)
    local cur_sb_h = sb_hov and 5.2 * scale or sb_h

    -- Pista seekbar
    table.insert(lines, ass_shape(sb_x, row2_y - cur_sb_h / 2,
        string.format('\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&', alpha_hex(0xC8, al)),
        function(a) a:round_rect_cw(0, 0, sb_w, cur_sb_h, cur_sb_h / 2) end
    ))
    -- Cache seekbar
    if cache_frac > frac + 0.005 then
        table.insert(lines, ass_shape(sb_x, row2_y - cur_sb_h / 2,
            string.format('\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&', alpha_hex(0xA6, al)),
            function(a) a:round_rect_cw(0, 0, sb_w * cache_frac, cur_sb_h, cur_sb_h / 2) end
        ))
    end
    -- Progreso seekbar
    if frac > 0.002 then
        table.insert(lines, ass_shape(sb_x, row2_y - cur_sb_h / 2,
            string.format('\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&', alpha_hex(0x26, al)),
            function(a) a:round_rect_cw(0, 0, sb_w * frac, cur_sb_h, cur_sb_h / 2) end
        ))
    end
    -- Cabezal vertical capsula estilo IINA (| blanco nitido!)
    local kw = (sb_hov and 3.8 or 3.0) * scale
    local kh = (sb_hov and 15.0 or 12.5) * scale
    table.insert(lines, ass_shape(sb_x + sb_w * frac - kw / 2, row2_y - kh / 2,
        string.format('\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&', alpha_hex(0x00, al)),
        function(a) a:round_rect_cw(0, 0, kw, kh, kw / 2) end
    ))

    -- Tooltip tiempo al pasar por la barra
    if sb_hov and dur > 0 then
        local hfrac = clamp((state.mouse_x - sb_x) / sb_w, 0, 1)
        local tw = 54 * scale
        local th = 22 * scale
        local ttx = clamp(sb_x + sb_w * hfrac - tw / 2, sb_x, sb_x + sb_w - tw)
        local tty = row2_y - 32 * scale
        table.insert(lines, ass_shape(ttx, tty,
            string.format('\\bord1\\shad0\\1c&H181616&\\1a&H%s&\\3c&HFFFFFF&\\3a&H%s&', alpha_hex(0x1E, al), alpha_hex(0xD0, al)),
            function(a) a:round_rect_cw(0, 0, tw, th, 6 * scale) end
        ))
        table.insert(lines, string.format(
            '{\\an5\\pos(%.1f,%.1f)\\fnSegoe UI\\fs%.1f\\b1\\bord0\\shad0\\1c&HFFFFFF&\\1a&H%s&}%s',
            ttx + tw / 2, tty + th / 2, 11.5 * scale, alpha_hex(0x05, al), fmt_time(hfrac * dur)
        ))
    end

    overlay.res_x = W
    overlay.res_y = H
    overlay.data = table.concat(lines, '\n')
    overlay:update()
end

local function update_drag()
    if not state.dragging then return end
    if state.dragging == 'seek' then
        local dur = mp.get_property_number('duration', 0) or 0
        if dur > 0 and state.seekbar.w > 0 then
            local frac = clamp((state.mouse_x - state.seekbar.x) / state.seekbar.w, 0, 1)
            mp.commandv('seek', frac * 100, 'absolute-percent', 'exact')
        end
    elseif state.dragging == 'vol' then
        if state.volbar.w > 0 then
            local frac = clamp((state.mouse_x - state.volbar.x) / state.volbar.w, 0, 1)
            mp.set_property_bool('mute', false)
            mp.set_property_number('volume', math.floor(frac * 100 + 0.5))
        end
    elseif type(state.dragging) == 'table' then
        local sl = state.dragging
        local frac = clamp((state.mouse_x - sl.x) / sl.w, 0, 1)
        sl.on_change(sl.vmin + frac * (sl.vmax - sl.vmin))
    end
end

mp.observe_property('mouse-pos', 'native', function(_, val)
    if not val then return end
    if val.x ~= state.mouse_x or val.y ~= state.mouse_y then
        state.mouse_x = val.x
        state.mouse_y = val.y
        state.last_move = mp.get_time()
        if state.dragging then update_drag() end
        render()
    end
end)

local last_bg_click = 0

mp.add_forced_key_binding('MBTN_LEFT', 'iina-mbtn-left', function(ev)
    state.last_move = mp.get_time()
    if ev.event == 'down' then
        if in_rect(state.mouse_x, state.mouse_y, state.seekbar.x, state.seekbar.y, state.seekbar.w, state.seekbar.h) then
            state.dragging = 'seek'; update_drag(); render(); return
        end
        if in_rect(state.mouse_x, state.mouse_y, state.volbar.x, state.volbar.y, state.volbar.w, state.volbar.h) then
            state.dragging = 'vol'; update_drag(); render(); return
        end
        for _, sl in ipairs(state.sliders) do
            if in_rect(state.mouse_x, state.mouse_y, sl.x, sl.y, sl.w, sl.h) then
                state.dragging = sl; update_drag(); render(); return
            end
        end
        -- Recorrer hitboxes en orden inverso (lo dibujado encima tiene prioridad)
        for i = #state.hitboxes, 1, -1 do
            local b = state.hitboxes[i]
            if in_rect(state.mouse_x, state.mouse_y, b.x, b.y, b.w, b.h) then
                if b.click then b.click() end
                render()
                return
            end
        end
        -- Si clic dentro de un panel lateral sin pulsar control, no pausar el video
        if (state.left_open and in_rect(state.mouse_x, state.mouse_y, state.left_rect.x, state.left_rect.y, state.left_rect.w, state.left_rect.h)) or
           (state.right_open and in_rect(state.mouse_x, state.mouse_y, state.right_rect.x, state.right_rect.y, state.right_rect.w, state.right_rect.h)) or
           in_rect(state.mouse_x, state.mouse_y, state.pill.x, state.pill.y, state.pill.w, state.pill.h) then
            render()
            return
        end
        -- Clic en el video: doble clic = fullscreen, clic simple = play/pausa
        local now = mp.get_time()
        if (now - last_bg_click) < 0.30 then
            last_bg_click = 0
            mp.command('cycle pause')
            mp.command('cycle fullscreen')
        else
            last_bg_click = now
            mp.command('cycle pause')
        end
        render()
    elseif ev.event == 'up' then
        state.dragging = nil
        render()
    end
end, { complex = true })

mp.add_forced_key_binding('MBTN_RIGHT', 'iina-mbtn-right', function()
    for i = #state.hitboxes, 1, -1 do
        local b = state.hitboxes[i]
        if in_rect(state.mouse_x, state.mouse_y, b.x, b.y, b.w, b.h) and b.rclick then
            b.rclick(); render(); return
        end
    end
    state.right_open = not state.right_open
    render()
end)

mp.add_key_binding('WHEEL_UP', 'iina-wheel-up', function()
    if state.left_open and in_rect(state.mouse_x, state.mouse_y, state.left_rect.x, state.left_rect.y, state.left_rect.w, state.left_rect.h) then
        state.left_scroll = math.max(0, state.left_scroll - 3)
        render()
        return
    end
    mp.command('add volume 5')
    show_hud(string.format('Vol %d%%', math.floor((mp.get_property_number('volume', 100) or 100) + 0.5)))
    render()
end)

mp.add_key_binding('WHEEL_DOWN', 'iina-wheel-down', function()
    if state.left_open and in_rect(state.mouse_x, state.mouse_y, state.left_rect.x, state.left_rect.y, state.left_rect.w, state.left_rect.h) then
        state.left_scroll = state.left_scroll + 3
        render()
        return
    end
    mp.command('add volume -5')
    show_hud(string.format('Vol %d%%', math.floor((mp.get_property_number('volume', 100) or 100) + 0.5)))
    render()
end)

-- Atajos de teclado comodos
mp.add_key_binding('PGUP',  'iina-prev-file', function() open_folder_step(-1) end)
mp.add_key_binding('PGDWN', 'iina-next-file', function() open_folder_step(1) end)
mp.add_key_binding('l',     'iina-toggle-left',  function() state.left_open = not state.left_open; render() end)
mp.add_key_binding('g',     'iina-toggle-right', function() state.right_open = not state.right_open; render() end)
mp.add_key_binding('c',     'iina-cycle-color',  function()
    local cur = mp.get_property('target-prim', 'dci-p3')
    local order = { 'dci-p3', 'bt.709', 'bt.2020' }
    local labels = { ['dci-p3'] = 'Color: DCI-P3 (OLED)', ['bt.709'] = 'Color: BT.709', ['bt.2020'] = 'Color: BT.2020' }
    local nxt = order[1]
    for i, v in ipairs(order) do
        if cur == v then nxt = order[(i % #order) + 1]; break end
    end
    mp.set_property('target-prim', nxt)
    show_hud(labels[nxt] or nxt)
    render()
end)
mp.add_key_binding('ESC',   'iina-esc', function()
    if state.left_open or state.right_open then
        state.left_open = false; state.right_open = false; render()
    elseif mp.get_property_bool('fullscreen', false) then
        mp.set_property_bool('fullscreen', false)
    end
end)

mp.register_event('file-loaded', function()
    refresh_folder_list()
    state.last_move = mp.get_time()
    render()
end)

mp.add_periodic_timer(0.065, function()
    local now = mp.get_time()
    if state.alpha > 0 or state.left_open or state.right_open or (state.hud_text and now < state.hud_until) or state.dragging then
        render()
    end
end)

msg.info('iina_osc.lua v2 cargado correctamente')
