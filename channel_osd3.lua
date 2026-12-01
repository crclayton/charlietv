local channel = ""
local channel_ov = nil
local channel_timer = nil
local info_ov = nil

local function clear_channel_osd()
    if channel_timer then channel_timer:stop(); channel_timer = nil end
    if channel_ov then channel_ov:remove(); channel_ov = nil end
end

local function fmt_dur(secs)
    if not secs or secs < 0 then return "?" end
    secs = math.floor(secs)
    local h = math.floor(secs / 3600)
    local m = math.floor((secs % 3600) / 60)
    if h > 0 then return h .. "h" .. m .. "min" else return m .. "min" end
end

local function clock_str()
    local t = os.date("*t")
    local h = t.hour % 12
    if h == 0 then h = 12 end
    local ampm = t.hour < 12 and "AM" or "PM"
    if t.min == 0 then
        return h .. ampm
    else
        return string.format("%d:%02d%s", h, t.min, ampm)
    end
end

-- OSD always shows the qwerty key labels, even under --dvorak, since
-- that's the layout printed on the keycaps.
local fullscreen_key = "f"

-- ── Pause-screen help ───────────────────────────────────────────────────
-- Each column is plain monospace art: draw it here exactly as it should
-- look. side_by_side() pads the left column so the right one lines up,
-- and stylize() handles fonts/colors, so no manual justification needed.
-- $FS is replaced with fullscreen_key.
local ADVANCED_CONTROLS = [[
(← and →)   change channels          
(SPACE)     pause/unpause

($FS)         toggle fullscreen
(x)         jump to beginning
(q)/(xx)    quit

(HOME)      keep new movie
(DEL)       delete new movie

(7) and (9) jump chapters
(4) and (6) jump files
(1) and (3) jump time

(8) random episode
(5) cycle filters
(0) start from beginning]]

local REMOTE_CONTROLS = [[
                         ┌───────────────┐
             +vol [🔊] ───┼────── ▲       │
                  -ch ───┼── ◀       ▶ ──┼──── +ch [✤]
                 -vol ───┼────── ▼       │
                         │               │
       pause/play [⚓] ───┼────── ⏯       │
     restart/quit [⚡] ───┼────── ⏹ ──────┼──── {white}hold to wake remote [{green}■{white}]{}
                         │               │
           rewind [⟁] ───┼── ◀◀     ▶▶ ──┼──── forward
 previous episode [☮] ───┼── ⏮       ⏭ ──┼──── next episode
                         │               │
                         └───────────────┘]]

-- Shown under the remote only while the USB mic is live (voice/voice_control.py
-- keeps VOICE_FLAG in place then). Its title is centred over the remote's box.
local VOICE_FLAG = "/tmp/charlietv3-voice"
local VOICE_GAP = 2   -- blank lines between the remote and the voice controls
local VOICE_CONTROLS = [[

                     say "next" ── go to next channel
                     say "back" ── go to previous channel]]

-- The remote sits on the left; the advanced column is pushed to the right
-- edge of the screen, keeping RIGHT_MARGIN character cells free there.
-- COLUMN_GAP is the minimum space between the columns (narrow screens).
local COLUMN_GAP = 6
local RIGHT_MARGIN = 10

-- Ubuntu Mono has the box-drawing characters but not arrows or media
-- symbols; left to font fallback those render wider and break alignment.
-- So icons are drawn in FreeMono, horizontally scaled so each one is exactly
-- one Ubuntu Mono cell wide. FreeMono's symbol advances vary per glyph, so
-- the scale is measured at runtime (see icon_scale); this is the fallback.
local BASE_FONT  = "Ubuntu Mono"
local BASE_SIZE  = 22
local ICON_FONT  = "FreeMono"
local ICON_SCALE_DEFAULT = 100 * 500 / 600
local ICONS = {}
for _, g in ipairs({ "←", "→", "▲", "▼", "◀", "▶", "⏯", "⏸", "⏹", "⏮", "⏭", "⏪", "⏩",
                        "🔊", "✤", "⚓", "⚡", "⟁", "☮", "■" }) do
    ICONS[g] = true
end
local ICON_COLOR = "&HFFFFFF&"
local LINE_COLOR = "&HFFFFFF&"   -- box + leader lines

-- Colour markup usable inside the art: {white}text{} colours text (and any
-- icons in it) until the next {name} or {} (back to the default). Markup takes
-- no space, so write it in without adjusting alignment.
local ART_COLORS = {
    white = "&HFFFFFF&",
    green = "&H00FF00&",
    gray  = "&H888888&",   -- section titles
}

local function utf8_chars(s)
    return s:gmatch("[%z\1-\127\194-\244][\128-\191]*")
end

local function split_lines(s)
    local t = {}
    for line in (s .. "\n"):gmatch("(.-)\n") do t[#t + 1] = line end
    return t
end

local function width(s)
    local n = 0
    for _ in utf8_chars((s:gsub("{%a*}", ""))) do n = n + 1 end
    return n
end

-- Join two blocks of lines column-wise, padding the left one to a common width.
local function side_by_side(left, right, gap)
    local lw = 0
    for _, l in ipairs(left) do lw = math.max(lw, width(l)) end
    local out = {}
    for i = 1, math.max(#left, #right) do
        local l, r = left[i] or "", right[i] or ""
        out[i] = l .. string.rep(" ", lw - width(l) + gap) .. r
    end
    return out
end

-- Width of the rendered ink of `text`, or nil if mpv can't compute bounds.
local measure_ov = nil
local function ink_width(text)
    measure_ov = measure_ov or mp.create_osd_overlay("ass-events")
    measure_ov.hidden = true
    measure_ov.compute_bounds = true
    measure_ov.data = "{\\an7\\pos(0,0)\\bord0\\shad0\\fs" .. BASE_SIZE .. "\\fn" .. BASE_FONT .. "}" .. text
    local b = measure_ov:update()
    if b and b.x0 and b.x1 then return b.x1 - b.x0 end
end

-- \fscx that makes glyph g (in ICON_FONT) advance exactly one base cell.
-- adv(g) - adv(X) = ink("X g X") - ink("XXX"), and cell = adv(X).
-- Advance of one base-font character, in overlay units (nil if unknown).
local cell_cache = nil
local function cell_width()
    if cell_cache then return cell_cache end
    local n = 40
    local wide = ink_width(string.rep("X", n + 1))
    local one  = ink_width("X")
    if wide and one and wide > one then cell_cache = (wide - one) / n end
    return cell_cache
end

local scale_cache = {}
local function icon_scale(g)
    if scale_cache[g] then return scale_cache[g] end
    local cell  = cell_width()
    local xx    = ink_width("XXX")
    local xgx   = ink_width("X{\\fn" .. ICON_FONT .. "}" .. g .. "{\\fn" .. BASE_FONT .. "}X")
    local scale = ICON_SCALE_DEFAULT
    if cell and xx and xgx then
        local adv  = cell + (xgx - xx)
        if cell > 0 and adv > 0 then scale = 100 * cell / adv end
    end
    scale_cache[g] = string.format("%.2f", scale)
    return scale_cache[g]
end

-- Turn a raw art line into ASS: icons get the icon font + white, box-drawing
-- lines go grey, everything else uses `color`. Spaces become hard spaces so
-- libass never collapses or trims them.
local function stylize(line, color)
    local out, cur, ov = { "{\\c" .. color .. "}" }, "text", nil
    local function restyle(kind)
        local c = (kind == "line" and LINE_COLOR) or ov or color
        out[#out + 1] = "{\\fn" .. BASE_FONT .. "\\fscx100\\c" .. c .. "}"
    end
    local pos = 1
    while pos <= #line do
        local tag_s, tag_e, name = line:find("^{(%a*)}", pos)
        if tag_s then
            ov = ART_COLORS[name]   -- {} (or an unknown name) resets
            restyle(cur)
            pos = tag_e + 1
        else
            local ch = line:match("^[%z\1-\127\194-\244][\128-\191]*", pos)
            pos = pos + #ch
            local kind = "text"
            if ICONS[ch] then
                kind = "icon"
            elseif ch:sub(1, 2) == "\226\148" or ch:sub(1, 2) == "\226\149" then -- U+2500..U+257F
                kind = "line"
            end
            if kind == "icon" then
                -- per-glyph scale, so every icon gets its own tag
                out[#out + 1] = "{\\fn" .. ICON_FONT .. "\\fscx" .. icon_scale(ch) .. "\\c" .. (ov or ICON_COLOR) .. "}"
            elseif kind ~= cur then
                restyle(kind)
            end
            cur = kind
            out[#out + 1] = (ch == " ") and "\\h" or ch
        end
    end
    if cur ~= "text" or ov then
        out[#out + 1] = "{\\fn" .. BASE_FONT .. "\\fscx100\\c" .. color .. "}"
    end
    return table.concat(out)
end

-- How many character cells fit across the screen (nil if unknown).
-- OSD overlays are 720 units tall, with the width following the aspect ratio.
local function screen_cells()
    local w, h = mp.get_osd_size()
    local cell = cell_width()
    if not (w and h and h > 0 and cell) then return nil end
    return math.floor(720 * w / h / cell)
end

local function controls_block()
    local remote = split_lines(REMOTE_CONTROLS)
    -- Centre a title over the remote's box (the line with ┌…┐).
    local function over_box(title)
        for _, l in ipairs(remote) do
            local pre, box = l:match("^(.-)(┌.*┐)")
            if box then
                local indent = width(pre) + math.floor((width(box) - width(title)) / 2)
                return string.rep(" ", math.max(0, indent)) .. title
            end
        end
        return title
    end
    local title_line = over_box("Remote controls")

    -- Voice controls, under the remote, only while the mic is live.
    local f = io.open(VOICE_FLAG, "r")
    if f then
        f:close()
        for _ = 1, VOICE_GAP do remote[#remote + 1] = "" end
        remote[#remote + 1] = "{gray}" .. over_box("Voice controls") .. "{}"
        for _, l in ipairs(split_lines(VOICE_CONTROLS)) do remote[#remote + 1] = l end
    end

    local adv = split_lines((ADVANCED_CONTROLS:gsub("%$FS", fullscreen_key)))
    table.insert(adv, 1, "")   -- blank under "Advanced controls:"; the remote's title sits right on its box
    local remote_w, adv_w = 0, 0
    for _, l in ipairs(remote) do remote_w = math.max(remote_w, width(l)) end
    for _, l in ipairs(adv) do adv_w = math.max(adv_w, width(l)) end

    -- Push the advanced column to the right edge, but never closer than COLUMN_GAP.
    local gap = COLUMN_GAP
    local cells = screen_cells()
    if cells then
        gap = math.max(COLUMN_GAP, cells - RIGHT_MARGIN - adv_w - remote_w)
    end


    -- Header row: pad the title to the remote's width so the right title lines up.
    title_line = title_line .. string.rep(" ", math.max(0, remote_w - width(title_line)))
    local header = side_by_side({ title_line }, { "Keyboard controls" }, gap)[1]
    local out = { stylize(header, "&H888888&") }
    for _, l in ipairs(side_by_side(remote, adv, gap)) do
        out[#out + 1] = stylize(l, "&H0596EB&")
    end
    return table.concat(out, "\\N") .. "\\N"
end

local function show_info()
    if info_ov then info_ov:remove() end
    info_ov = mp.create_osd_overlay("ass-events")
    local filename = mp.get_property("filename") or "unknown"
    local dur_secs  = mp.get_property_number("duration")
    local pos_secs  = mp.get_property_number("time-pos")
    local elapsed   = fmt_dur(pos_secs)
    local total     = fmt_dur(dur_secs)
    local remaining = fmt_dur(dur_secs and pos_secs and (dur_secs - pos_secs) or nil)
    local clock     = clock_str()
    local pre = "{\\an7\\fs" .. BASE_SIZE .. "\\fn" .. BASE_FONT .. "\\bord1\\shad2\\3c&H000000&\\4c&H000000&}"
    info_ov.data = pre
        .. "\\N\\N\\N"
        .. "{\\c&8888878&}" .. clock    .. "\\N"
        .. "{\\c&FFFFFFF&}\\N\\N" .. filename .. "\\N\\N"
        .. "{\\c&H0596EB&}" .. elapsed .. " elapsed / " .. remaining .. " remaining / " .. total .. " total" .. "\\N\\N\\N"
        .. "\\N\\N"
        .. controls_block()
        .. "{\\c&HFFFFFF&}"
    info_ov:update()
end

-- ── Boot screen ─────────────────────────────────────────────────────────
-- mpv is launched before the lineup is built, with nothing to play. Until the
-- first channel's picture is ready, cover everything with black and show the
-- name. Drawn above all other overlays (z), so the info screen and channel
-- number can come and go underneath it.
local BOOT_TEXT     = "Connecting to CharlieTV"
local BOOT_DOT_SECS = 0.4    -- dots animate "", ".", "..", "..." at this pace
local BOOT_COLOR    = "&H0596EB&"
local BOOT_SIZE     = 40
local BOOT_MIN_SECS = 2      -- show at least this long, even if loading is quick
local boot_ov, boot_started, boot_timer = nil, nil, nil

local function draw_boot(dots)
    -- pad with hard spaces so the centred text doesn't shift as dots change
    boot_ov.data =
        -- full-screen black box (wider than any aspect ratio needs)
        "{\\an7\\pos(0,0)\\bord0\\shad0\\c&H000000&\\p1}m 0 0 l 4000 0 4000 720 0 720{\\p0}\n"
        .. "{\\an5\\fn" .. BASE_FONT .. "\\fs" .. BOOT_SIZE
        .. "\\c" .. BOOT_COLOR .. "\\bord0\\shad0}" .. BOOT_TEXT
        .. string.rep(".", dots) .. string.rep("\\h", 3 - dots)
    boot_ov:update()
end

local function show_boot()
    boot_ov = mp.create_osd_overlay("ass-events")
    boot_ov.z = 1000
    local dots = 0
    draw_boot(dots)
    boot_timer = mp.add_periodic_timer(BOOT_DOT_SECS, function()
        dots = (dots + 1) % 4
        draw_boot(dots)
    end)
    boot_started = mp.get_time()
end

local function end_boot()
    if not boot_ov then return end
    local function finish()
        if boot_timer then boot_timer:kill(); boot_timer = nil end
        if boot_ov then boot_ov:remove(); boot_ov = nil end
    end
    local wait = BOOT_MIN_SECS - (mp.get_time() - boot_started)
    if wait > 0 then mp.add_timeout(wait, finish) else finish() end
end

if (mp.get_property_number("playlist-count") or 0) == 0 then
    show_boot()
end

mp.register_script_message("charlietv-channel", function(ch)
    channel = ch
end)

mp.register_event("file-loaded", function()
    if channel == "" then return end
    clear_channel_osd()
    channel_ov = mp.create_osd_overlay("ass-events")
    channel_ov.data = "{\\an9\\fs24\\fnNimbus Sans\\c&H0596EB&\\bord1\\shad3\\3c&H000000&\\4c&H000000&}Channel " .. channel
    channel_ov:update()
    channel_timer = mp.add_timeout(5, function()
        channel_ov:remove(); channel_ov = nil; channel_timer = nil
    end)
end)

-- Fires after seek completes (including while paused) — refresh info if it's visible
mp.register_event("playback-restart", function()
    end_boot()
    if info_ov then show_info() end
end)

-- Info screen and pause filter follow the pause state, however pause was
-- toggled (keys, remote, mouse/GUI, IPC). Paused: CRT filter + info screen.
-- Playing: no info, and whatever filter was on before pausing (e.g. a KP5 pick).
local PAUSE_SHADERS = "NoChroma.hook:crt-lottes.glsl"
local saved_shaders = nil
-- Darken the paused picture so the yellow info text stands out. Uses gamma,
-- not brightness, since charlietv3_keys.lua resets brightness on every seek.
local PAUSE_GAMMA = -5

mp.observe_property("pause", "bool", function(_, paused)
    if paused then
        if saved_shaders == nil then
            saved_shaders = mp.get_property_native("glsl-shaders") or {}
        end
        mp.set_property("glsl-shaders", PAUSE_SHADERS)
        mp.set_property_number("gamma", PAUSE_GAMMA)
        show_info()
    else
        if saved_shaders ~= nil then
            mp.set_property_native("glsl-shaders", saved_shaders)
            saved_shaders = nil
            mp.set_property_number("gamma", 0)
        end
        if info_ov then
            info_ov:remove()
            info_ov = nil
        end
    end
end)
