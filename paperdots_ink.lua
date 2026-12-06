-- paperdots_ink.lua
-- Uneven ink density on book text: soft blotches (word scale) plus fine grain.
--
-- How it works: blending a layer of PAPER COLOR with a variable alpha over the
-- page lightens only the ink; paper pixels are blended with their own color and
-- stay exactly the same. So the effect is one alpha blit of a pre-built noise
-- mask over the freshly drawn page. The blit runs in KOReader's C blitter, no
-- per-pixel Lua code runs when a page is drawn. The mask only depends on the
-- region size, the paper color and the settings, so it is built once and reused.
--
-- With a PaperBG background image (document._paperbg_bg_path), the blended layer
-- is that image itself instead of one flat color, so the texture is untouched
-- and only the ink lightens.
--
-- IMPORTANT: the blend is done on crengine's own page buffer (plain RAM), right
-- before KOReader copies it to the screen. Screen.bb on e-readers is the mmap'd
-- framebuffer (device memory): reading it is extremely slow, so it is never read
-- here, only written by the normal blit.
--
-- The same noise field (in SCREEN coordinates) is shared by:
--   * the page text,
--   * the margin frames (painted into the page copy before blending),
--   * the paper dots (Ink.field(), used by paintAt in main.lua).
--
-- Hooks document.drawCurrentView (reflowable books only).

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Device = require("device")
local LuaSettings = require("luasettings")
local SpinWidget = require("ui/widget/spinwidget")
local UIManager = require("ui/uimanager")
local T = require("ffi/util").template
local bit = require("bit")
local ffi = require("ffi")
local logger = require("logger")
local _ = require("gettext")

local Screen = Device.screen

-- Logs the duration of the first few passes to paperdots_ink.log.
local LOG_TIMING = false
local timing_left = 4

local DEFAULTS = { enabled = false, strength = 45, grain = 25, size = 3 }
local LIMITS = {
    strength = { 0, 80 },
    grain = { 0, 60 },
    size = { 1, 8 },
}

local settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/paperdots_ink.lua")

local cfg = {}
for key, default in pairs(DEFAULTS) do
    local saved = settings:readSetting(key)
    if type(default) == "boolean" then
        if type(saved) == "boolean" then cfg[key] = saved else cfg[key] = default end
    else
        local v = type(saved) == "number" and saved or default
        local lim = LIMITS[key]
        cfg[key] = math.max(lim[1], math.min(lim[2], math.floor(v + 0.5)))
    end
end

local function save()
    for key in pairs(DEFAULTS) do settings:saveSetting(key, cfg[key]) end
    settings:flush()
end

-- Own log file (KOReader on Android has no crash.log)
local function logToFile(msg)
    logger.warn("paperdots_ink:", msg)
    local f = io.open(DataStorage:getDataDir() .. "/paperdots_ink.log", "a")
    if f then
        f:write(os.date("%Y-%m-%d %H:%M:%S "), tostring(msg), "\n")
        f:close()
    end
end

local disabled = false -- set after repeated errors, until the effect is toggled again
-- A single transient error (e.g. one failed image decode) must not switch the
-- effect off for the whole session: only consecutive failures do.
local failures = 0
local MAX_FAILURES = 3

-- Debug timeline: set to true to log page draws and screen refreshes (with
-- milliseconds) to paperdots_ink.log. Keep it false for normal use.
local TRACE = false
local trace_left = 150
local trace_t0

local function trace(msg)
    if not TRACE or trace_left <= 0 then return end
    trace_left = trace_left - 1
    local sec, usec = require("ffi/util").gettime()
    local t = sec * 1000 + usec / 1000
    trace_t0 = trace_t0 or t
    local f = io.open(DataStorage:getDataDir() .. "/paperdots_ink.log", "a")
    if f then
        f:write(string.format("[%8.1f] %s\n", t - trace_t0, msg))
        f:close()
    end
end

local TRACED_REFRESH = {
    "refreshFull", "refreshPartial", "refreshFlashPartial", "refreshUI",
    "refreshFlashUI", "refreshFast", "refreshA2", "refreshNoMergePartial",
}

local function hookRefreshTrace()
    if not TRACE or Screen._paperdots_ink_trace then return end
    Screen._paperdots_ink_trace = true
    for _, base in ipairs(TRACED_REFRESH) do
        for _, name in ipairs({ base, base .. "Imp" }) do
            local orig = Screen[name]
            if type(orig) == "function" then
                local refresh_name = name
                local original_refresh = orig
                Screen[refresh_name] = function(self, x, y, w, h, ...)
                    trace(string.format("-> %s %s,%s %sx%s", refresh_name, tostring(x), tostring(y), tostring(w), tostring(h)))
                    local r = original_refresh(self, x, y, w, h, ...)
                    trace("<- " .. refresh_name)
                    return r
                end
            end
        end
    end
end

local band, bxor, rshift, arshift, tobit = bit.band, bit.bxor, bit.rshift, bit.arshift, bit.tobit
local floor = math.floor

-- Non-linear integer hash. Multipliers stay below 2^18 so every product is
-- exact in a double (< 2^53) before tobit() wraps it to 32 bits.
local function mix(h)
    h = bxor(h, rshift(h, 15))
    h = tobit(h * 180659)
    h = bxor(h, rshift(h, 13))
    h = tobit(h * 112755)
    h = bxor(h, rshift(h, 16))
    return h
end

-- Lattice value in 0..1
local function lattice(ix, iy, seed)
    local h = mix(bxor(mix(ix + seed * 65537), iy * 40503 + 12345))
    return band(h, 0xFFFFFF) / 0xFFFFFF
end

-- Fine grain: 256x256 tile, looked up in blocks of (1 << GRAIN_SHIFT) px
local GRAIN_SHIFT = 1
-- The 256x256 grain tile is generated only when Ink Variation is first
-- used. This keeps startup cheap when the feature is disabled by default.
local grain
local function ensureGrain()
    if grain then return end
    local generated = ffi.new("uint8_t[?]", 256 * 256)
    for i = 0, 256 * 256 - 1 do
        generated[i] = band(mix(i + 1234567), 255)
    end
    grain = generated
end

-- Page masks (see getMask below). Two are kept, most recently used first, so
-- switching between portrait and landscape (or between two paper colors) does
-- not rebuild the mask every time.
local MAX_MASKS = 2
local masks = {}

local function freeMasks()
    for i = #masks, 1, -1 do
        masks[i].buf:free()
        masks[i] = nil
    end
end

-- Blotches: smooth value noise, one entry per (1 << BLOT_SHIFT)^2 pixels.
-- The field is square (side >= both screen sides) so rotating the screen never
-- rebuilds it. Lattice values are generated once per octave on a small grid,
-- then interpolated, which keeps the build fast on slow CPUs.
local BLOT_SHIFT = 2
local blot, blot_w, blot_size, blot_dim = nil, 0, nil, 0

local function makeGrid(cols, rows, seed)
    local g = ffi.new("float[?]", cols * rows)
    for j = 0, rows - 1 do
        for i = 0, cols - 1 do
            g[j * cols + i] = lattice(i, j, seed)
        end
    end
    return g
end

local function sampleGrid(g, cols, fx, fy)
    local ix, iy = floor(fx), floor(fy)
    local tx, ty = fx - ix, fy - iy
    tx = tx * tx * (3 - 2 * tx)
    ty = ty * ty * (3 - 2 * ty)
    local i0 = iy * cols + ix
    local a, b = g[i0], g[i0 + 1]
    local c, d = g[i0 + cols], g[i0 + cols + 1]
    return (a + (b - a) * tx) * (1 - ty) + (c + (d - c) * tx) * ty
end

local function ensureBlot(min_dim)
    ensureGrain()
    local dim = math.max(min_dim, Screen:getWidth(), Screen:getHeight())
    if blot and blot_size == cfg.size and blot_dim >= dim then return end
    dim = math.max(dim, blot_dim)
    local step = bit.lshift(1, BLOT_SHIFT)
    local mw = math.ceil(dim / step)

    local cw1 = math.max(8, Screen:scaleBySize(14) * cfg.size) -- blotch width in px
    local ch1 = math.max(6, cw1 * 0.5)                         -- wider than tall, like words
    local cw2, ch2 = cw1 / 2.7, ch1 / 2.7

    local cols1, rows1 = math.ceil(dim / cw1) + 2, math.ceil(dim / ch1) + 2
    local cols2, rows2 = math.ceil(dim / cw2) + 2, math.ceil(dim / ch2) + 2
    local g1 = makeGrid(cols1, rows1, 11)
    local g2 = makeGrid(cols2, rows2, 29)

    local vals = ffi.new("float[?]", mw * mw)
    local lo, hi = math.huge, -math.huge
    for j = 0, mw - 1 do
        local y = j * step
        for i = 0, mw - 1 do
            local x = i * step
            local v = 0.65 * sampleGrid(g1, cols1, x / cw1, y / ch1)
                + 0.35 * sampleGrid(g2, cols2, x / cw2, y / ch2)
            vals[j * mw + i] = v
            if v < lo then lo = v end
            if v > hi then hi = v end
        end
    end
    local range = math.max(hi - lo, 1e-6)
    local out = ffi.new("uint8_t[?]", mw * mw)
    for k = 0, mw * mw - 1 do
        out[k] = floor((vals[k] - lo) / range * 255 + 0.5)
    end
    blot, blot_w, blot_size, blot_dim = out, mw, cfg.size, dim
    -- the page masks depend on the field: force their rebuild
    freeMasks()
end

-- The alpha mask: paper color + per-pixel alpha, same size as the page buffer.
--   BB8 page buffer   -> BB8A mask  (gray, alpha)
--   RGB32 page buffer -> RGB32 mask (r, g, b, alpha)
-- Alpha is looked up in SCREEN coordinates: the page buffer starts at (ox, oy).
local last_build_ms

-- Paper color seen on the last page (the dots blend toward it)
local paper_r, paper_g, paper_b = 255, 255, 255

-- Decodes PaperBG's prepared background (a screen-sized PNG) into a buffer of
-- the page buffer's type, so its bytes can be copied straight into the mask.
local function loadBackground(path, btype)
    local RenderImage = require("ui/renderimage")
    local ok, img = pcall(RenderImage.renderImageFile, RenderImage, path, false,
        Screen:getWidth(), Screen:getHeight())
    if not ok or not img then return nil end
    local bg = Blitbuffer.new(img:getWidth(), img:getHeight(), btype)
    bg:blitFrom(img, 0, 0, 0, 0, img:getWidth(), img:getHeight())
    img:free()
    return bg
end

local function getMask(w, h, ox, oy, bpp, pr, pg, pb, bg_path, invert_bg)
    local key = table.concat({ w, h, ox, oy, bpp, pr, pg, pb,
        cfg.strength, cfg.grain, cfg.size, bg_path or "", invert_bg and "1" or "0" }, ":")
    for i = 1, #masks do
        if masks[i].key == key then
            local entry = table.remove(masks, i)
            table.insert(masks, 1, entry)
            -- the dots blend toward the paper color this mask was built with
            paper_r, paper_g, paper_b = entry.pr, entry.pg, entry.pb
            return entry.buf
        end
    end

    local t0 = os.clock()
    ensureBlot(math.max(ox + w, oy + h))
    local m = Blitbuffer.new(w, h, bpp == 4 and Blitbuffer.TYPE_BBRGB32 or Blitbuffer.TYPE_BB8A)
    local data = ffi.cast("uint8_t*", m.data)
    local stride = tonumber(m.stride)
    local ps = bpp == 4 and 4 or 2 -- bytes per mask pixel
    local Sk = floor(cfg.strength * 256 / 100 + 0.5)
    local Gk = floor(cfg.grain * 256 / 100 + 0.5)
    local bl, mw = blot, blot_w

    for y = 0, h - 1 do
        local o = y * stride
        if band(y, 1) == 1 then
            -- grain and blotches are constant over 2-row pairs: copy the row above
            ffi.copy(data + o, data + o - stride, w * ps)
        else
            local ay = y + oy
            local brow = rshift(ay, BLOT_SHIFT) * mw
            local grow = band(rshift(ay, GRAIN_SHIFT), 255) * 256
            for x = 0, w - 1, 2 do
                local ax = x + ox
                local a = arshift(
                    Sk * bl[brow + rshift(ax, BLOT_SHIFT)]
                    + Gk * (grain[grow + band(rshift(ax, GRAIN_SHIFT), 255)] - 128), 8)
                if a < 0 then a = 0 elseif a > 230 then a = 230 end
                local n = (x + 1 < w) and 2 or 1
                for _k = 1, n do
                    if ps == 2 then
                        data[o] = pg
                        data[o + 1] = a
                    else
                        data[o] = pr
                        data[o + 1] = pg
                        data[o + 2] = pb
                        data[o + 3] = a
                    end
                    o = o + ps
                end
            end
        end
    end

    -- PaperBG image active: the layer blended over the page is the background
    -- itself (not one flat color), so only the ink lightens and the texture is
    -- left untouched.
    if bg_path then
        local bg = loadBackground(bg_path, bpp == 4 and Blitbuffer.TYPE_BBRGB32 or Blitbuffer.TYPE_BB8)
        if bg then
            local bgdata = ffi.cast("uint8_t*", bg.data)
            local bgstride = tonumber(bg.stride)
            local bw, bh = math.min(w, bg:getWidth()), math.min(h, bg:getHeight())
            for y = 0, bh - 1 do
                local o, s = y * stride, y * bgstride
                if ps == 4 then
                    for _x = 0, bw - 1 do
                        local r, g, b = bgdata[s], bgdata[s + 1], bgdata[s + 2]
                        -- In night mode crengine may invert image pixels while
                        -- rendering. Match the page buffer, not the cached PNG.
                        if invert_bg then
                            r, g, b = 255 - r, 255 - g, 255 - b
                        end
                        data[o], data[o + 1], data[o + 2] = r, g, b
                        o, s = o + 4, s + 4
                    end
                else
                    for _x = 0, bw - 1 do
                        local gray = bgdata[s]
                        data[o] = invert_bg and (255 - gray) or gray
                        o, s = o + 2, s + 1
                    end
                end
            end
            -- Paper dots blend toward the average background color as it is
            -- actually rendered into the page buffer (including night inversion).
            local sr, sg, sb, n = 0, 0, 0, 0
            for j = 0, 7 do
                local row = floor((j + 0.5) * bh / 8) * bgstride
                for i = 0, 7 do
                    local p = row + floor((i + 0.5) * bw / 8) * (ps == 4 and 4 or 1)
                    local r, g, b
                    if ps == 4 then
                        r, g, b = bgdata[p], bgdata[p + 1], bgdata[p + 2]
                    else
                        r = bgdata[p]
                        g, b = r, r
                    end
                    if invert_bg then
                        r, g, b = 255 - r, 255 - g, 255 - b
                    end
                    sr, sg, sb = sr + r, sg + g, sb + b
                    n = n + 1
                end
            end
            paper_r, paper_g, paper_b = floor(sr / n), floor(sg / n), floor(sb / n)
            bg:free()
        end
    end

    table.insert(masks, 1, { key = key, buf = m, pr = paper_r, pg = paper_g, pb = paper_b })
    while #masks > MAX_MASKS do
        table.remove(masks).buf:free()
    end
    last_build_ms = (os.clock() - t0) * 1000
    return m
end

-- Paper color = the most common color among a sparse grid of samples
-- (only used when there is no PaperBG background image)
local function samplePaper(bb, bpp, rx, ry, rw, rh)
    local counts, best_key, best_n = {}, 0, 0
    for j = 0, 7 do
        local yy = ry + floor((j + 0.5) * rh / 8)
        for i = 0, 7 do
            local xx = rx + floor((i + 0.5) * rw / 8)
            local c = bb:getPixel(xx, yy)
            local r, g, b
            if bpp == 4 then
                r, g, b = c.r, c.g, c.b
            else
                r = c:getColor8().a
                g, b = r, r
            end
            local k = r * 65536 + g * 256 + b
            local n = (counts[k] or 0) + 1
            counts[k] = n
            if n > best_n or (n == best_n and k > best_key) then
                best_n, best_key = n, k
            end
        end
    end
    return floor(best_key / 65536), floor(best_key / 256) % 256, best_key % 256
end

-- Scratch copy of the page: crengine's own buffer is NEVER modified, because
-- it is not always redrawn (e.g. when a menu closes over an unchanged page), so
-- blending into it would stack the effect again on every repaint.
local scratch, scratch_key

local function getScratch(w, h, btype)
    local key = w .. "x" .. h .. ":" .. btype
    if scratch and scratch_key == key then return scratch end
    if scratch then
        scratch:free()
        scratch, scratch_key = nil, nil
    end
    scratch = Blitbuffer.new(w, h, btype)
    scratch_key = key
    return scratch
end

-- Optional margins module (paperdots_margins): its frame is painted into the
-- page copy so it gets the same ink variation as the text.
local margins_mod
local margins_warned = false

-- Returns a copy of `buf` with the effect applied (or nil if not applicable).
-- (ox, oy) is where the buffer is drawn on the screen.
-- bg_path: PaperBG's prepared background image, if one is active.
local function inkBuffer(buf, ox, oy, bg_path, invert_bg)
    local w, h = buf:getWidth(), buf:getHeight()
    if w <= 0 or h <= 0 or ox < 0 or oy < 0 then return end
    ox, oy = ox - band(ox, 1), oy - band(oy, 1) -- even: keeps the 2x2 grain blocks aligned

    local btype = buf:getType()
    local bpp
    if Blitbuffer.TYPE_BBRGB32 and btype == Blitbuffer.TYPE_BBRGB32 then
        bpp = 4
    elseif btype == Blitbuffer.TYPE_BB8 then
        bpp = 1
    else
        return -- other pixel formats: not supported
    end

    local pr, pg, pb = 255, 255, 255 -- fallback if the background image can't be loaded
    if not bg_path then
        pr, pg, pb = samplePaper(buf, bpp, 0, 0, w, h)
        paper_r, paper_g, paper_b = pr, pg, pb
    end
    -- Only compensate when crengine itself inverts images in night mode.
    -- With no PaperBG image, retain the original samplePaper behavior.
    invert_bg = bg_path ~= nil and invert_bg == true
    local m = getMask(w, h, ox, oy, bpp, pr, pg, pb, bg_path, invert_bg)

    local out = getScratch(w, h, btype)
    if not out:canUseCbbTogether(m) then
        disabled = true
        logToFile("C blitter not available for this buffer, effect disabled")
        return
    end
    out:blitFrom(buf, 0, 0, 0, 0, w, h)

    -- Margin frame: only when the buffer covers the whole screen from (0, 0),
    -- so the frame's screen coordinates are valid inside the copy.
    local framed = false
    if margins_mod and ox == 0 and oy == 0
        and w == Screen:getWidth() and h == Screen:getHeight() then
        local okm, res = pcall(margins_mod.paintInto, out)
        if okm then
            framed = res and true or false
        elseif not margins_warned then
            margins_warned = true
            logToFile("margins into page copy failed: " .. tostring(res))
        end
    end

    out:alphablitFrom(m, 0, 0, 0, 0, w, h)
    return out, bpp, framed
end

-- Frees every buffer held by the effect (page masks and the page copy).
local function freeBuffers()
    freeMasks()
    if scratch then
        scratch:free()
        scratch, scratch_key = nil, nil
    end
end

local function applyInk(buf, ox, oy, bg_path, invert_bg)
    last_build_ms = nil
    local t0 = os.clock()
    local ok, out, bpp, framed = pcall(inkBuffer, buf, ox, oy, bg_path, invert_bg)
    if not ok then
        failures = failures + 1
        logToFile("error (" .. failures .. "/" .. MAX_FAILURES .. "): " .. tostring(out))
        if failures >= MAX_FAILURES then
            disabled = true
            logToFile("effect disabled after repeated errors")
        end
        return nil
    end
    failures = 0
    if out and LOG_TIMING and timing_left > 0 then
        timing_left = timing_left - 1
        local total = (os.clock() - t0) * 1000
        local build = last_build_ms or 0
        logToFile(string.format("pass %.1f ms (mask build %.1f ms, blend %.1f ms, bpp %d, buffer %dx%d at %d,%d, margins %s)",
            total, build, total - build, bpp, buf:getWidth(), buf:getHeight(), ox, oy, tostring(framed)))
    end
    return out, framed
end

local Ink = {}

local active = false -- a reflowable book with the effect hooked is open

-- `margins` (optional): the paperdots_margins module
function Ink.attach(document, margins)
    if not document or document._paperdots_ink then return end
    if type(document.drawCurrentView) ~= "function" then return end -- not a reflowable book
    document._paperdots_ink = true
    active = true
    margins_mod = margins
    hookRefreshTrace()
    local orig = document.drawCurrentView
    document.drawCurrentView = function(self, target, x, y, rect, ...)
        if margins_mod then margins_mod.clearPainted() end
        if not cfg.enabled or disabled or not rect or target ~= Screen.bb then
            trace(string.format("draw: pass-through (enabled=%s disabled=%s screen=%s)",
                tostring(cfg.enabled), tostring(disabled), tostring(target == Screen.bb)))
            return orig(self, target, x, y, rect, ...)
        end
        -- Stand-in for the screen: when crengine copies its page buffer to it,
        -- the effect is applied to a copy of that buffer first, then the real
        -- blit follows.
        local proxy = setmetatable({}, {
            __index = function(_, k)
                local v = target[k]
                if type(v) == "function" then
                    return function(_, ...) return v(target, ...) end
                end
                return v
            end,
        })
        local inked = false
        proxy.blitFrom = function(_, source, ...)
            if not inked then
                inked = true
                -- CreDocument passes this same condition to crengine's
                -- drawCurrentPage(), which inverts background-image pixels.
                local invert_bg = Screen.night_mode and self._nightmode_images == true
                local out, framed = applyInk(source, floor(x), floor(y), self._paperbg_bg_path, invert_bg)
                if out then
                    source = out
                    -- the frame is already in the copy: skip its normal paint
                    if framed and margins_mod then margins_mod.markPainted() end
                end
                trace("draw: ink applied on a copy, copying page to screen")
            end
            return target:blitFrom(source, ...)
        end
        trace("draw: start")
        return orig(self, proxy, x, y, rect, ...)
    end
end

function Ink.release()
    active = false
    margins_mod = nil
    freeBuffers()
end

-- Noise field for other painters (the paper dots), in screen coordinates.
-- Returns nothing when the effect is off. Otherwise:
--   blot, blot_w, Sk, Gk, grain, paper_r, paper_g, paper_b
-- alpha(x, y) = arshift(Sk * blot[(y >> 2) * blot_w + (x >> 2)]
--                 + Gk * (grain[((y >> 1) & 255) * 256 + ((x >> 1) & 255)] - 128), 8)
-- clamped to 0..230. The shifts (2 and 1) must match BLOT_SHIFT / GRAIN_SHIFT.
function Ink.field()
    if not (active and cfg.enabled and not disabled) then return nil end
    local ok = pcall(ensureBlot, 0)
    if not ok or not blot then return nil end
    return blot, blot_w,
        floor(cfg.strength * 256 / 100 + 0.5), floor(cfg.grain * 256 / 100 + 0.5),
        grain, paper_r, paper_g, paper_b
end

-- True while the effect is hooked on an open book and switched on
function Ink.isActive()
    return active and cfg.enabled and not disabled
end

local function repaint()
    trace("repaint requested")
    -- "ui" instead of "full": a full refresh flashes the whole e-ink screen
    UIManager:setDirty("all", "ui")
end

local function showSpin(touchmenu_instance, title, key, step, hold)
    local lim = LIMITS[key]
    UIManager:show(SpinWidget:new{
        title_text = title,
        value = cfg[key],
        value_min = lim[1],
        value_max = lim[2],
        value_step = step,
        value_hold_step = hold,
        default_value = DEFAULTS[key],
        ok_text = _("Set"),
        callback = function(spin)
            cfg[key] = spin.value
            save()
            repaint()
            if touchmenu_instance then touchmenu_instance:updateItems() end
        end,
    })
end

function Ink.menuItem()
    return {
        text = _("Ink variation"),
        sub_item_table = {
            {
                text = _("Enable"),
                checked_func = function() return cfg.enabled end,
                callback = function()
                    cfg.enabled = not cfg.enabled
                    disabled = false -- try again after a manual toggle
                    failures = 0
                    -- switched off: give the screen-sized buffers back right away
                    if not cfg.enabled then freeBuffers() end
                    save()
                    repaint()
                end,
                separator = true,
            },
            {
                text_func = function() return T(_("Strength: %1%"), cfg.strength) end,
                help_text = _("How much lighter the palest zones get. 0 = no variation."),
                keep_menu_open = true,
                callback = function(inst) showSpin(inst, _("Strength (%)"), "strength", 5, 10) end,
            },
            {
                text_func = function() return T(_("Grain: %1%"), cfg.grain) end,
                help_text = _("Fine speckle inside the letters."),
                keep_menu_open = true,
                callback = function(inst) showSpin(inst, _("Grain (%)"), "grain", 5, 10) end,
            },
            {
                text_func = function() return T(_("Blotch size: %1"), cfg.size) end,
                help_text = _("Size of the light and dark zones. 1 = about a letter, higher = several words."),
                keep_menu_open = true,
                callback = function(inst) showSpin(inst, _("Blotch size"), "size", 1, 1) end,
            },
        },
    }
end

return Ink