local Blitbuffer = require("ffi/blitbuffer")
local ButtonDialog = require("ui/widget/buttondialog")
local DataStorage = require("datastorage")
local Device = require("device")
local LuaSettings = require("luasettings")
local UIManager = require("ui/uimanager")
local T = require("ffi/util").template
local _ = require("gettext")

local Screen = Device.screen

local HAS_COLOR = true
if Screen.isColorScreen then HAS_COLOR = Screen:isColorScreen() and true or false end

local MAX_DRAW_COMMANDS = 12000

local DEFAULTS = {
    enabled = false,
    style = "greek",
    thickness = 2,
    inset = 28,
    top_inset = 28,
    bottom_inset = 28,
    color = "#000000",
}

local STYLES = {
    { value = "greek", label = _("Greek key") },
    { value = "aztec", label = _("Aztec") },
    { value = "film", label = _("Film strip") },
    { value = "circuit", label = _("Circuit") },
    { value = "brick", label = _("Brickwork") },
    { value = "checker", label = _("Chess") },
    { value = "marquee", label = _("Marquee") },
    { value = "chain", label = _("Chain") },
    { value = "halftone", label = _("Halftone") },
    { value = "battlements", label = _("Battlements") },
    { value = "chevron", label = _("Chevron") },
    { value = "ogham", label = _("Ogham") },
    { value = "plus", label = _("Plus") },
    { value = "invaders", label = _("Space invaders") },
    { value = "ruler", label = _("Ruler") },
    { value = "piano", label = _("Piano keys") },
    { value = "scallops", label = _("Scallops") },
    { value = "stitch", label = _("Stitching") },
    { value = "braid", label = _("Braid") },
    { value = "bunting", label = _("Bunting") },
    { value = "dominoes", label = _("Dominoes") },
    { value = "garden", label = _("Garden") },
    { value = "butterflies", label = _("Butterflies") },
    { value = "vine", label = _("Vine") },
    { value = "moons", label = _("Moon phases") },
    { value = "pines", label = _("Pines") },
    { value = "gears", label = _("Gears") },
    { value = "suits", label = _("Card suits") },
    { value = "laurel", label = _("Laurel") },
    { value = "snowflakes", label = _("Snowflakes") },
}

local VALID_STYLES = {}
for _idx, style in ipairs(STYLES) do
    VALID_STYLES[style.value] = true
end

local THICKNESS_OPTIONS = {
    { value = 1, label = _("Fine (1 px)") },
    { value = 2, label = _("Regular (2 px)") },
    { value = 3, label = _("Bold (3 px)") },
    { value = 4, label = _("Extra bold (4 px)") },
    { value = 5, label = _("Ultra bold (5 px)") },
    { value = 6, label = _("Heavy (6 px)") },
    { value = 8, label = _("Black (8 px)") },
}

local INSET_OPTIONS = {
    { value = 0, label = _("At screen edge (0 px)") },
    { value = 14, label = _("Very close (14 px)") },
    { value = 20, label = _("Close (20 px)") },
    { value = 28, label = _("Normal (28 px)") },
    { value = 38, label = _("Wide (38 px)") },
    { value = 50, label = _("Very wide (50 px)") },
}

local COLORS = {
    { label = _("Red"),     hex = "#D84343" },
    { label = _("Coral"),   hex = "#E8673C" },
    { label = _("Orange"),  hex = "#E8871E" },
    { label = _("Amber"),   hex = "#EBA70F" },
    { label = _("Gold"),    hex = "#CDAA2B" },
    { label = _("Lime"),    hex = "#8FB83A" },
    { label = _("Green"),   hex = "#4FA24A" },
    { label = _("Mint"),    hex = "#3DB38C" },
    { label = _("Teal"),    hex = "#2FA39E" },
    { label = _("Cyan"),    hex = "#2BB5C9" },
    { label = _("Sky"),     hex = "#4A9FE0" },
    { label = _("Blue"),    hex = "#3F7FDB" },
    { label = _("Navy"),    hex = "#4A62B3" },
    { label = _("Indigo"),  hex = "#6366CC" },
    { label = _("Violet"),  hex = "#8A63D2" },
    { label = _("Purple"),  hex = "#A55CC0" },
    { label = _("Magenta"), hex = "#C9459F" },
    { label = _("Pink"),    hex = "#E0679F" },
    { label = _("Rose"),    hex = "#DE5A6A" },
    { label = _("Brown"),   hex = "#9A6A47" },
    { label = _("Tan"),     hex = "#B8935F" },
    { label = _("Olive"),   hex = "#9A9A3A" },
    { label = _("Slate"),   hex = "#6F8799" },
    { label = _("Gray"),    hex = "#8A8A8A" },
}

---------------------------------------------------------------------------
-- Drawing primitives (every design is built from filled rectangles)
---------------------------------------------------------------------------

local function round(value)
    return math.floor(value + 0.5)
end

local function rect(bb, x, y, w, h)
    x = math.floor(x)
    y = math.floor(y)
    w = math.floor(w)
    h = math.floor(h)
    if w > 0 and h > 0 then
        bb:paintRect(x, y, w, h)
    end
end

local function hline(bb, x, y, length, thickness)
    rect(bb, x, y, length, thickness)
end

local function vline(bb, x, y, length, thickness)
    rect(bb, x, y, thickness, length)
end

local function outline(bb, x, y, w, h, thickness)
    if w <= 0 or h <= 0 then return end
    hline(bb, x, y, w, thickness)
    hline(bb, x, y + h - thickness, w, thickness)
    vline(bb, x, y, h, thickness)
    vline(bb, x + w - thickness, y, h, thickness)
end

local function inner_outline(bb, left, top, w, h, gap)
    if w > gap * 2 + 40 and h > gap * 2 + 40 then
        outline(bb, left + gap, top + gap, w - gap * 2, h - gap * 2, 1)
    end
end

local function dot(bb, cx, cy, size)
    local half = math.floor(size / 2)
    rect(bb, cx - half, cy - half, size, size)
end

local function bulb(bb, cx, cy, size)
    if size < 3 then
        dot(bb, cx, cy, size)
        return
    end
    local half = math.floor(size / 2)
    rect(bb, cx - half, cy - half + 1, size, size - 2)
    rect(bb, cx - half + 1, cy - half, size - 2, size)
end

-- Walks the rectangle clockwise from the top-left corner. Every side is split
-- into an even number of equal segments, so patterns land exactly on the four
-- corners and alternating patterns stay in phase around the frame.
-- callback(x1, y1, x2, y2, inward_x, inward_y, index, is_corner)
local function each_perimeter_segment(left, top, right, bottom, step, callback)
    local function split(length)
        local count = math.max(2, 2 * round(length / step / 2))
        return count, length / count
    end

    local nx, sx = split(right - left)
    local ny, sy = split(bottom - top)
    local index = 0

    for i = 0, nx - 1 do
        callback(left + i * sx, top, left + (i + 1) * sx, top, 0, 1, index, i == 0)
        index = index + 1
    end
    for i = 0, ny - 1 do
        callback(right, top + i * sy, right, top + (i + 1) * sy, -1, 0, index, i == 0)
        index = index + 1
    end
    for i = 0, nx - 1 do
        callback(right - i * sx, bottom, right - (i + 1) * sx, bottom, 0, -1, index, i == 0)
        index = index + 1
    end
    for i = 0, ny - 1 do
        callback(left, bottom - i * sy, left, bottom - (i + 1) * sy, 1, 0, index, i == 0)
        index = index + 1
    end
end

-- Rectangle in band-local coordinates: u runs along the side, v runs from the
-- outer edge towards the page center. (ax, ay) and (bx, by) map u and v to the
-- screen.
local function band_rect(bb, ox, oy, ax, ay, bx, by, u, v, du, dv)
    local x1 = ox + ax * u + bx * v
    local y1 = oy + ay * u + by * v
    local x2 = ox + ax * (u + du) + bx * (v + dv)
    local y2 = oy + ay * (u + du) + by * (v + dv)
    rect(bb, math.min(x1, x2), math.min(y1, y2), math.abs(x2 - x1), math.abs(y2 - y1))
end

-- Calls callback(ox, oy, ax, ay, bx, by, length) once per side, with the four
-- corner squares (band x band) excluded from `length`. Every side is the same
-- band rotated, so patterns flow around the page without breaking.
local function each_side(left, top, right, bottom, band, callback)
    local w = right - left
    local h = bottom - top
    callback(left + band, top, 1, 0, 0, 1, w - band * 2)
    callback(right, top + band, 0, 1, -1, 0, h - band * 2)
    callback(right - band, bottom, -1, 0, 0, -1, w - band * 2)
    callback(left, bottom - band, 0, -1, 1, 0, h - band * 2)
end

local function each_corner(left, top, right, bottom, band, callback)
    callback(left, top)
    callback(right - band, top)
    callback(left, bottom - band)
    callback(right - band, bottom - band)
end

local function corner_dot(bb, x, y, band, s)
    outline(bb, x, y, band, band, s)
    rect(bb, x + 2 * s, y + 2 * s, s, s)
end

local function corner_cross(bb, x, y, band, s)
    outline(bb, x, y, band, band, s)
    local cx = x + math.floor(band / 2)
    local cy = y + math.floor(band / 2)
    rect(bb, cx - math.floor(s / 2), y + s, s, band - 2 * s)
    rect(bb, x + s, cy - math.floor(s / 2), band - 2 * s, s)
end

---------------------------------------------------------------------------
-- Styles
---------------------------------------------------------------------------

-- One meander side: a rail plus hooks (5 cells wide and tall, cell = s px) spread
-- evenly, with a closing post so both ends of every side look identical.
local function key_side(bb, ox, oy, ax, ay, bx, by, length, s)
    band_rect(bb, ox, oy, ax, ay, bx, by, 0, 0, length, s)

    local span = length - 3 * s
    local units = math.floor(span / (6 * s))
    if units < 1 then return end
    local period = span / units

    for k = 0, units - 1 do
        local u = s + round(k * period)
        band_rect(bb, ox, oy, ax, ay, bx, by, u, 0, s, 5 * s)
        band_rect(bb, ox, oy, ax, ay, bx, by, u, 4 * s, 5 * s, s)
        band_rect(bb, ox, oy, ax, ay, bx, by, u + 4 * s, 2 * s, s, 3 * s)
        band_rect(bb, ox, oy, ax, ay, bx, by, u + 2 * s, 2 * s, 3 * s, s)
        band_rect(bb, ox, oy, ax, ay, bx, by, u + 2 * s, 0, s, 3 * s)
    end
    band_rect(bb, ox, oy, ax, ay, bx, by, length - 2 * s, 0, s, 5 * s)
end

local function draw_greek(bb, left, top, right, bottom, thickness)
    local w = right - left
    local h = bottom - top
    local s = math.max(2, thickness + 1)
    local band = s * 5
    if w < band * 4 or h < band * 4 then return end

    each_corner(left, top, right, bottom, band, function(x, y)
        corner_dot(bb, x, y, band, s)
    end)
    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        key_side(bb, ox, oy, ax, ay, bx, by, length, s)
    end)
    inner_outline(bb, left, top, w, h, band + 3)
end

local function draw_checker(bb, left, top, right, bottom, thickness)
    local c = math.max(4, thickness * 2 + 2)
    local rows = 2
    local w = right - left
    local h = bottom - top
    local nx = math.floor(w / c)
    local ny = math.floor(h / c)
    if nx < rows * 2 + 4 or ny < rows * 2 + 4 then return end

    local ox = left + math.floor((w - nx * c) / 2)
    local oy = top + math.floor((h - ny * c) / 2)

    local function cell(i, j)
        if (i + j) % 2 == 0 then
            rect(bb, ox + i * c, oy + j * c, c, c)
        end
    end

    for i = 0, nx - 1 do
        for j = 0, rows - 1 do
            cell(i, j)
            cell(i, ny - 1 - j)
        end
    end
    for j = rows, ny - 1 - rows do
        for i = 0, rows - 1 do
            cell(i, j)
            cell(nx - 1 - i, j)
        end
    end

    outline(bb, ox - 3, oy - 3, nx * c + 6, ny * c + 6, 1)
    outline(bb, ox + rows * c + 3, oy + rows * c + 3,
        (nx - rows * 2) * c - 6, (ny - rows * 2) * c - 6, 1)
end

local function draw_marquee(bb, left, top, right, bottom, thickness)
    local big = math.max(5, thickness * 2 + 3)
    local small = math.max(2, thickness)
    local half = math.floor(big / 2)

    each_perimeter_segment(left + half, top + half, right - half - 1, bottom - half - 1,
        big + 5, function(x1, y1, _x2, _y2, _nx, _ny, index)
            if index % 2 == 0 then
                bulb(bb, round(x1), round(y1), big)
            else
                dot(bb, round(x1), round(y1), small)
            end
        end)

    inner_outline(bb, left, top, right - left, bottom - top, big + 4)
end

-- Hollow link with softened corners (the corner pixel is left out).
local function link_ring(bb, cx, cy, w, h, t)
    local x = cx - math.floor(w / 2)
    local y = cy - math.floor(h / 2)
    hline(bb, x + 1, y, w - 2, t)
    hline(bb, x + 1, y + h - t, w - 2, t)
    vline(bb, x, y + 1, h - 2, t)
    vline(bb, x + w - t, y + 1, h - 2, t)
end

local function draw_chain(bb, left, top, right, bottom, thickness)
    local ring_t = math.max(1, math.floor((thickness + 1) / 2))
    local bar_len = 6 + 2 * ring_t
    local step = math.min(7 + thickness * 2, 3 + bar_len)
    local ring_w = step * 2 - 4
    local ring_h = step + 1
    local bar_h = ring_t + 2
    local corner = ring_h + 2
    local m = math.floor(corner / 2) + 1

    each_perimeter_segment(left + m, top + m, right - m - 1, bottom - m - 1, step,
        function(x1, y1, _x2, y2, _nx, _ny, index, is_corner)
            local cx, cy = round(x1), round(y1)
            local horizontal = (y1 == y2)
            if is_corner then
                link_ring(bb, cx, cy, corner, corner, ring_t)
            elseif index % 2 == 0 then
                if horizontal then
                    link_ring(bb, cx, cy, ring_w, ring_h, ring_t)
                else
                    link_ring(bb, cx, cy, ring_h, ring_w, ring_t)
                end
            elseif horizontal then
                rect(bb, cx - bar_len / 2, cy - math.floor(bar_h / 2), bar_len, bar_h)
            else
                rect(bb, cx - math.floor(bar_h / 2), cy - bar_len / 2, bar_h, bar_len)
            end
        end)
end

local function draw_halftone(bb, left, top, right, bottom, thickness)
    local pitch = 10 + thickness
    local base = thickness + 3
    local sizes = { base, math.max(1, base - 2), math.max(1, base - 4) }
    local w = right - left
    local h = bottom - top

    for ring = 1, #sizes do
        local inset = (ring - 1) * pitch + math.floor(sizes[1] / 2)
        if w - inset * 2 < 40 or h - inset * 2 < 40 then break end
        local size = sizes[ring]
        each_perimeter_segment(left + inset, top + inset, right - inset - 1, bottom - inset - 1,
            pitch, function(x1, y1)
                bulb(bb, round(x1), round(y1), size)
            end)
    end
end

local function draw_battlements(bb, left, top, right, bottom, thickness)
    local t = thickness
    local m = thickness + 5
    local tower = m * 3
    local w = right - left
    local h = bottom - top
    if w < tower * 4 or h < tower * 4 then return end

    outline(bb, left, top, w, h, t)

    each_corner(left, top, right, bottom, tower, function(x, y)
        outline(bb, x, y, tower, tower, t)
        rect(bb, x + math.floor(tower / 2) - 1, y + math.floor(tower / 4), 2, math.floor(tower / 2))
    end)

    -- Merlons grow inwards from the wall, skipping the corner towers.
    local keep = tower + math.floor(m / 2)
    local half = math.floor(m / 2)
    each_perimeter_segment(left + t, top + t, right - t, bottom - t, m * 2,
        function(x1, y1, _x2, _y2, nx, ny, index, is_corner)
            if is_corner or index % 2 ~= 0 then return end
            local cx, cy = round(x1), round(y1)
            if ny ~= 0 then
                if cx - left < keep or right - cx < keep then return end
                rect(bb, cx - half, math.min(cy, cy + ny * m), m, m)
            else
                if cy - top < keep or bottom - cy < keep then return end
                rect(bb, math.min(cx, cx + nx * m), cy - half, m, m)
            end
        end)

    local g = t + m + 3
    hline(bb, left + tower, top + g, w - tower * 2, 1)
    hline(bb, left + tower, bottom - g - 1, w - tower * 2, 1)
    vline(bb, left + g, top + tower, h - tower * 2, 1)
    vline(bb, right - g - 1, top + tower, h - tower * 2, 1)
end

local function draw_aztec(bb, left, top, right, bottom, thickness)
    local w = right - left
    local h = bottom - top
    local s = math.max(2, thickness + 1)
    local band = s * 5
    if w < band * 4 or h < band * 4 then return end

    each_corner(left, top, right, bottom, band, function(x, y)
        corner_dot(bb, x, y, band, s)
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        band_rect(bb, ox, oy, ax, ay, bx, by, 0, 0, length, s)

        -- n + 1 pyramids with a square in every notch, including the two notches
        -- next to the corner blocks. The leftover length is spread evenly.
        local n = math.floor((length - 14 * s) / (10 * s))
        if n < 1 then return end
        local period = (length - 14 * s) / n

        for k = 0, n do
            local u = 2 * s + round(k * period)
            for row = 0, 3 do
                band_rect(bb, ox, oy, ax, ay, bx, by,
                    u + (1 + row) * s, (1 + row) * s, (8 - 2 * row) * s, s)
            end
        end
        for j = 0, n + 1 do
            local center = 2 * s + (j - 0.5) * period + 5 * s
            band_rect(bb, ox, oy, ax, ay, bx, by, round(center - s), 3 * s, 2 * s, 2 * s)
        end
    end)

    inner_outline(bb, left, top, w, h, band + 3)
end

local function draw_film(bb, left, top, right, bottom, thickness)
    local w = right - left
    local h = bottom - top
    local r = thickness + 1
    local band = r * 4
    if w < band * 4 or h < band * 4 then return end

    each_corner(left, top, right, bottom, band, function(x, y)
        outline(bb, x, y, band, band, r)
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local function br(u, v, du, dv)
            band_rect(bb, ox, oy, ax, ay, bx, by, u, v, du, dv)
        end
        -- rounds an edge so the right half is the exact reflection of the left half
        local function edge(x)
            if x <= length / 2 then return math.floor(x + 0.5 + 1e-7) end
            return length - math.floor(length - x + 0.5 + 1e-7)
        end

        br(0, 0, length, r)
        br(0, 3 * r, length, r)

        -- n holes (2r wide) with the same solid post before, between and after them
        local hole = 2 * r
        local n = math.floor((length - r) / (hole + r))
        if n < 1 then
            br(0, r, length, hole)
            return
        end
        local post = (length - n * hole) / (n + 1)
        local from = 0
        for k = 0, n - 1 do
            local c = post * (k + 1) + hole * (k + 0.5)
            local e1, e2 = edge(c - r), edge(c + r)
            br(from, r, e1 - from, hole)
            from = e2
        end
        br(from, r, length - from, hole)
    end)

    inner_outline(bb, left, top, w, h, band + 3)
end

local function draw_circuit(bb, left, top, right, bottom, thickness)
    local w = right - left
    local h = bottom - top
    local lw = math.max(1, round(thickness / 2))
    local sc = math.ceil(lw / 2)
    local band = 22 * sc
    if w < band * 4 or h < band * 4 then return end

    each_corner(left, top, right, bottom, band, function(x, y)
        outline(bb, x, y, band, band, thickness)
        rect(bb, x + 7 * sc, y + 7 * sc, 8 * sc, 8 * sc)
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local function br(u, v, du, dv)
            band_rect(bb, ox, oy, ax, ay, bx, by, u, v, du, dv)
        end
        br(0, 0, length, thickness)

        local period = 36 * sc
        local units = math.floor(length / period)
        if units < 1 then return end
        local start = math.floor((length - units * period) / 2)

        for k = 0, units - 1 do
            local u = start + k * period
            -- A: short branch ending in a hollow square pad.
            br(u + 4 * sc, 0, lw, 9 * sc)
            br(u + 1 * sc, 9 * sc, 7 * sc, lw)
            br(u + 1 * sc, 16 * sc - lw, 7 * sc, lw)
            br(u + 1 * sc, 9 * sc, lw, 7 * sc)
            br(u + 8 * sc - lw, 9 * sc, lw, 7 * sc)
            -- B: branch with a right-angle jog ending in a solid pad.
            br(u + 15 * sc, 0, lw, 6 * sc + lw)
            br(u + 15 * sc, 6 * sc, 9 * sc + lw, lw)
            br(u + 24 * sc, 6 * sc, lw, 8 * sc)
            br(u + 22 * sc, 14 * sc, 5 * sc, 5 * sc)
            -- C: stub ending in a via.
            br(u + 31 * sc, 0, lw, 6 * sc)
            br(u + 30 * sc, 6 * sc, 3 * sc, 3 * sc)
        end
    end)

    inner_outline(bb, left, top, w, h, band + 2)
end

local function draw_brick(bb, left, top, right, bottom, thickness)
    local w = right - left
    local h = bottom - top
    local lw = math.max(1, round(thickness * 0.6))
    local rh = 5 + lw * 2
    local band = rh * 3 + lw
    local brick = rh * 2 + 4
    if w < band * 4 or h < band * 4 then return end

    local inset = thickness + 3
    each_corner(left, top, right, bottom, band, function(x, y)
        outline(bb, x, y, band, band, thickness)
        outline(bb, x + inset, y + inset, band - inset * 2, band - inset * 2, lw)
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local function br(u, v, du, dv)
            band_rect(bb, ox, oy, ax, ay, bx, by, u, v, du, dv)
        end
        br(0, 0, length, thickness)
        br(0, rh, length, lw)
        br(0, rh * 2, length, lw)
        br(0, rh * 3, length, lw)

        local base = math.floor((length % brick) / 2)
        for course = 0, 2 do
            local u = base + ((course % 2 == 1) and math.floor(brick / 2) or 0)
            while u + lw <= length do
                if u > 0 then
                    br(u, course * rh, lw, rh + lw)
                end
                u = u + brick
            end
        end
    end)
end

local function draw_chevron(bb, left, top, right, bottom, thickness)
    local s = math.max(2, thickness + 1)
    local band = s * 7
    local w = right - left
    local h = bottom - top
    if w < band * 4 or h < band * 4 then return end

    each_corner(left, top, right, bottom, band, function(x, y)
        outline(bb, x, y, band, band, s)
        local cx = x + math.floor(band / 2)
        local cy = y + math.floor(band / 2)
        local arm = s * 2
        for i = 0, arm - 1 do
            rect(bb, cx - i - math.floor(s / 2), cy - arm + i, s, s)
            rect(bb, cx + i - math.floor(s / 2), cy - arm + i, s, s)
        end
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local function br(u, v, du, dv)
            band_rect(bb, ox, oy, ax, ay, bx, by, u, v, du, dv)
        end
        br(0, 0, length, s)
        br(0, 6 * s, length, s)

        local n_periods = math.floor((length - 2 * s) / (6 * s))
        if n_periods < 1 then
            br(0, 3 * s, length, s)
            return
        end

        -- 6 cells per period plus 1 extra cell: the pattern starts and ends in
        -- the same "valley" (height 4), so both ends of every side look identical.
        local n_sub = n_periods * 6 + 1
        local span = length - 2 * s
        local heights = { 4, 3, 2, 1, 2, 3 }

        -- Cell edges are whole pixels computed from the exact fraction: u2 of cell
        -- k is the same expression as u1 of cell k + 1, so cells always touch with
        -- no gaps or overlaps at any screen size.
        for k = 0, n_sub - 1 do
            local u1 = round(s + k * span / n_sub)
            local u2 = round(s + (k + 1) * span / n_sub)
            if u2 > u1 then
                br(u1, heights[(k % 6) + 1] * s, u2 - u1, 2 * s)
            end
        end
    end)
end

local function draw_ogham(bb, left, top, right, bottom, thickness)
    local s = math.max(2, thickness + 1)
    local band = s * 5
    local w = right - left
    local h = bottom - top
    if w < band * 4 or h < band * 4 then return end

    each_corner(left, top, right, bottom, band, function(x, y)
        corner_cross(bb, x, y, band, s)
    end)

    local notch_heights = { 1, 2, 3, 2, 1, 2, 3, 1 }

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local function br(u, v, du, dv)
            band_rect(bb, ox, oy, ax, ay, bx, by, u, v, du, dv)
        end
        br(0, 0, length, s)
        br(0, 4 * s, length, s)

        -- Minimum gap of 2s between notches and at both ends, then a single
        -- margin is recomputed so ALL gaps are identical:
        --   [margin][notch][margin][notch] ... [notch][margin]
        local min_gap = 2 * s
        local count = math.floor((length - min_gap) / (s + min_gap))
        if count < 1 then return end
        local margin = (length - count * s) / (count + 1)

        for k = 0, count - 1 do
            local u = margin + k * (s + margin)
            br(u, s, s, notch_heights[(k % #notch_heights) + 1] * s)
        end
    end)
end

local function draw_plus(bb, left, top, right, bottom, thickness)
    local s = math.max(2, thickness + 1)
    local band = s * 5
    local w = right - left
    local h = bottom - top
    if w < band * 4 or h < band * 4 then return end

    each_corner(left, top, right, bottom, band, function(x, y)
        corner_cross(bb, x, y, band, s)
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local function br(u, v, du, dv)
            band_rect(bb, ox, oy, ax, ay, bx, by, u, v, du, dv)
        end
        br(0, 0, length, s)
        br(0, 4 * s, length, s)

        local cross_w = 3 * s
        local min_gap = 2 * s
        local count = math.floor((length - min_gap) / (cross_w + min_gap))
        if count < 1 then return end
        local margin = (length - count * cross_w) / (count + 1)

        for k = 0, count - 1 do
            local u = margin + k * (cross_w + margin)
            br(u, 2 * s, 3 * s, s)
            br(u + s, s, s, 3 * s)
        end
    end)
end

---------------------------------------------------------------------------
-- New styles (they only use the drawing primitives above)
---------------------------------------------------------------------------

local atan2 = math.atan2 or function(y, x) return math.atan(y, x) end

-- Rounds an edge position along a side so that mirrored edges stay mirrored
-- to the pixel (the right half is the exact reflection of the left half).
local function msym(x, length)
    if x <= length / 2 then return math.floor(x + 0.5 + 1e-7) end
    return length - math.floor(length - x + 0.5 + 1e-7)
end

-- Left edge of a fixed-size item centered at c, with the same mirror guarantee.
local function place(c, size, length)
    if c <= length / 2 then return math.floor(c - size / 2 + 0.5 + 1e-7) end
    return length - size - math.floor(length - c - size / 2 + 0.5 + 1e-7)
end

-- Round ring of thickness t filling the d x d corner square at (x, y).
local function corner_ring(bb, x, y, d, t)
    local r = d / 2
    local r_in = r - t
    for row = 0, d - 1 do
        local dy = row + 0.5 - r
        local outer = math.sqrt(math.max(0, r * r - dy * dy))
        local inner = math.abs(dy) < r_in and math.sqrt(r_in * r_in - dy * dy) or 0
        local a, b = msym(r - outer, d), msym(r - inner, d)
        local c, e = msym(r + inner, d), msym(r + outer, d)
        if b > a then rect(bb, x + a, y + row, b - a, 1) end
        if e > c then rect(bb, x + c, y + row, e - c, 1) end
    end
end

-- Spreads equal items along a side with the SAME gap before the first one,
-- between all of them and after the last one. With `odd` the count is odd, so
-- an A-B-A-B pattern starts and ends with the same figure.
-- callback(u, k, n, center)
local function spread(length, item, min_gap, odd, callback)
    local n = math.floor((length - min_gap) / (item + min_gap))
    if odd and n % 2 == 0 then n = n - 1 end
    if n < 1 then return end
    local gap = (length - n * item) / (n + 1)
    for k = 0, n - 1 do
        local c = gap * (k + 1) + item * (k + 0.5)
        callback(place(c, item, length), k, n, c)
    end
end

-- Draws a bitmap ('#' = filled) in band coordinates. Horizontal runs are
-- merged into a single rectangle, so a sprite costs a handful of commands.
local function sprite(bb, ox, oy, ax, ay, bx, by, u0, v0, rows, p)
    for r, line in ipairs(rows) do
        local c = 1
        while c <= #line do
            if line:sub(c, c) == "#" then
                local e = c
                while e < #line and line:sub(e + 1, e + 1) == "#" do e = e + 1 end
                band_rect(bb, ox, oy, ax, ay, bx, by,
                    u0 + (c - 1) * p, v0 + (r - 1) * p, (e - c + 1) * p, p)
                c = e + 1
            else
                c = c + 1
            end
        end
    end
end

local function flipped(rows)
    local out = {}
    for i = #rows, 1, -1 do out[#out + 1] = rows[i] end
    return out
end

-- Centers a smaller bitmap inside an n x n empty one.
local function padded(rows, n)
    local out = {}
    local dy = math.floor((n - #rows) / 2)
    local dx = math.floor((n - #rows[1]) / 2)
    for y = 1, n do
        local src = rows[y - dy]
        if src then
            out[y] = string.rep(".", dx) .. src .. string.rep(".", n - dx - #src)
        else
            out[y] = string.rep(".", n)
        end
    end
    return out
end

-- Bitmap with the same 4-fold symmetry as a flower, a sun or a bubble:
-- `petals` lobes, an empty center of radius `hole`, optional thin `ring`.
local function emblem(n, petals, hole, ring, base)
    base = base or 0.55
    local rows, c = {}, (n - 1) / 2
    for y = 0, n - 1 do
        local line = {}
        for x = 0, n - 1 do
            local dx, dy = x - c, y - c
            local d = math.sqrt(dx * dx + dy * dy)
            local reach = c * (base + (1 - base) * math.cos(petals * atan2(dy, dx))) + 0.4
            local on = d <= reach and d >= hole
            if ring and d < reach - ring then on = false end
            line[#line + 1] = on and "#" or "."
        end
        rows[#rows + 1] = table.concat(line)
    end
    return rows
end

local function rnd(x) return math.floor(x + 0.5 + 1e-7) end

-- Column offset and width (in cells) of the part of a bitmap that is not empty.
local function visible(rows)
    local first, last = math.huge, 0
    for _idx, line in ipairs(rows) do
        local a = line:find("#", 1, true)
        if a then
            first = math.min(first, a)
            last = math.max(last, #line - line:reverse():find("#", 1, true) + 1)
        end
    end
    return first - 1, last - first + 1
end

-- A row of figures (cycled in order) around the page. The gap is measured
-- between the VISIBLE edges: the same before the first figure (next to the
-- corner), between all of them and after the last one, even when big and
-- small figures alternate. `height` is in cells of `p` pixels.
-- With `mirror` the figure depends on the distance to the middle, so the
-- second half of every side is the exact reflection of the first one.
local function draw_figures(bb, left, top, right, bottom, p, height, figures, corner, mirror)
    local band = height * p
    local w = right - left
    local h = bottom - top
    if w < band * 4 or h < band * 4 then return end

    local info = {}
    for i, rows in ipairs(figures) do
        local off, width = visible(rows)
        info[i] = { rows = rows, off = off * p, w = width * p }
    end

    each_corner(left, top, right, bottom, band, function(x, y)
        sprite(bb, x, y, 1, 0, 0, 1, 0, 0, corner, p)
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local function figure(k, n)
            local idx = mirror and math.abs(k - (n - 1) / 2) or k
            return info[(idx % #info) + 1]
        end

        -- the largest odd count that fits with at least 3 cells of gap
        local min_gap = 3 * p
        local count, total = 0, 0
        for n = 1, 999, 2 do
            local sum = 0
            for k = 0, n - 1 do sum = sum + figure(k, n).w end
            if sum + (n + 1) * min_gap > length then break end
            count, total = n, sum
        end
        if count < 1 then return end

        local gap = (length - total) / (count + 1)
        local from = gap
        for k = 0, count - 1 do
            local f = figure(k, count)
            local u = place(from + f.w / 2, f.w, length)
            sprite(bb, ox, oy, ax, ay, bx, by, u - f.off, 0, f.rows, p)
            from = from + f.w + gap
        end
    end)
end

local INVADER = {
    "..#.....#..", "...#...#...", "..#######..", ".##.###.##.",
    "###########", "#.#######.#", "#.#.....#.#", "...##.##...",
}
local SQUID = {
    "...##...", "..####..", ".######.", "##.##.##",
    "########", "..#..#..", ".#.##.#.", "#.#..#.#",
}

local function draw_invaders(bb, left, top, right, bottom, thickness)
    local p = math.max(2, thickness)
    local band = p * 8
    local w = right - left
    local h = bottom - top
    if w < band * 4 or h < band * 4 then return end

    -- heads always point away from the page, so the bottom corners are flipped
    each_corner(left, top, right, bottom, band, function(x, y)
        if y > top then
            sprite(bb, x, y + band, 1, 0, 0, -1, 0, 0, SQUID, p)
        else
            sprite(bb, x, y, 1, 0, 0, 1, 0, 0, SQUID, p)
        end
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        spread(length, p * 11, p * 3, false, function(u)
            sprite(bb, ox, oy, ax, ay, bx, by, u, 0, INVADER, p)
        end)
    end)
end

local function draw_ruler(bb, left, top, right, bottom, thickness)
    local s = math.max(2, thickness + 1)
    local band = s * 6
    local w = right - left
    local h = bottom - top
    if w < band * 4 or h < band * 4 then return end
    local tw = math.max(1, round(s / 2))

    each_corner(left, top, right, bottom, band, function(x, y)
        corner_dot(bb, x, y, band, s)
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local function br(u, v, du, dv)
            band_rect(bb, ox, oy, ax, ay, bx, by, u, v, du, dv)
        end
        br(0, 0, length, s)

        -- a multiple of 10 ticks, so both ends of every side carry a long tick
        local n = 10 * math.max(1, round(length / (20 * s)))
        for k = 0, n do
            local len = 2 * s
            if k % 10 == 0 then
                len = 5 * s
            elseif k % 5 == 0 then
                len = round(3.5 * s)
            end
            br(place(tw / 2 + k * (length - tw) / n, tw, length), s, tw, len)
        end
    end)
end

local function draw_piano(bb, left, top, right, bottom, thickness)
    local s = math.max(2, thickness + 1)
    local band = s * 7
    local w = right - left
    local h = bottom - top
    if w < band * 4 or h < band * 4 then return end

    each_corner(left, top, right, bottom, band, function(x, y)
        corner_dot(bb, x, y, band, s)
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local function br(u, v, du, dv)
            band_rect(bb, ox, oy, ax, ay, bx, by, u, v, du, dv)
        end
        br(0, 0, length, s)
        br(0, 6 * s, length, s)

        local keys = 7 * math.max(1, round(length / (21 * s)))
        local sep = math.max(1, round(s / 2))
        local bw = math.max(2, round(length / keys * 0.55))
        local black = { [1] = true, [2] = true, [4] = true, [5] = true, [6] = true }

        for j = 0, keys do
            local c = sep / 2 + j * (length - sep) / keys
            br(place(c, sep, length), 0, sep, 7 * s)
            -- the key pattern is mirrored around the center of the side
            if j >= 1 and j <= keys - 1 and black[math.min(j, keys - j) % 7] then
                br(place(c, bw, length), s, bw, 4 * s)
            end
        end
    end)
end

local function draw_scallops(bb, left, top, right, bottom, thickness)
    local s = math.max(2, thickness + 1)
    local t = math.max(1, s - 1)
    local band = s * 4
    local w = right - left
    local h = bottom - top
    if w < band * 4 or h < band * 4 then return end

    each_corner(left, top, right, bottom, band, function(x, y)
        corner_dot(bb, x, y, band, s)
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local function br(u, v, du, dv)
            band_rect(bb, ox, oy, ax, ay, bx, by, u, v, du, dv)
        end
        br(0, 0, length, s)

        -- half circles hanging from the rail, edge to edge
        local n = math.max(1, round(length / (6 * s)))
        local r = length / n / 2
        local pip = math.max(1, s - 1)
        for k = 0, n - 1 do
            local cx = (k + 0.5) * length / n
            for row = 0, math.ceil(r) - 1 do
                local x1 = math.sqrt(math.max(0, r * r - row * row))
                local x2 = math.sqrt(math.max(0, r * r - (row + 1) * (row + 1)))
                local inner = math.min(x1 - t, x2)
                local a, b = msym(cx - x1, length), msym(cx - inner, length)
                local c, d = msym(cx + inner, length), msym(cx + x1, length)
                if b > a then br(a, s + row, b - a, 1) end
                if d > c then br(c, s + row, d - c, 1) end
            end
            br(place(cx, pip, length), s + round(r * 0.45), pip, pip)
        end
    end)
end

local function draw_stitch(bb, left, top, right, bottom, thickness)
    local s = math.max(2, thickness + 1)
    local band = s * 5
    local w = right - left
    local h = bottom - top
    if w < band * 4 or h < band * 4 then return end

    -- a boxed cross stitch in every corner
    each_corner(left, top, right, bottom, band, function(x, y)
        outline(bb, x, y, band, band, s)
        for i = 0, 2 do
            rect(bb, x + s + i * s, y + s + i * s, s, s)
            rect(bb, x + s + (2 - i) * s, y + s + i * s, s, s)
        end
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local function br(u, v, du, dv)
            band_rect(bb, ox, oy, ax, ay, bx, by, u, v, du, dv)
        end
        br(0, 0, length, s)
        br(0, 4 * s, length, s)

        spread(length, 4 * s, 2 * s, false, function(u)
            br(u, 2 * s, 4 * s, s)
        end)
    end)
end

local function draw_braid(bb, left, top, right, bottom, thickness)
    local s = math.max(2, thickness + 1)
    local band = s * 8
    local w = right - left
    local h = bottom - top
    if w < band * 4 or h < band * 4 then return end

    each_corner(left, top, right, bottom, band, function(x, y)
        corner_ring(bb, x, y, band, s)
        bulb(bb, x + math.floor(band / 2), y + math.floor(band / 2), 2 * s)
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local amp, center = 2.5 * s, band / 2
        local cols = 24 * math.max(1, round(length / (24 * s)))
        local cw = length / cols

        local function strand_top(phase, sign)
            return center + sign * amp * math.sin(2 * math.pi * phase / 24) - s / 2
        end

        for k = 0, cols - 1 do
            local u1 = msym(k * cw, length)
            local u2 = msym((k + 1) * cw, length)
            local ph = k % 24
            for _idx, sign in ipairs({ 1, -1 }) do
                local a, b = strand_top(ph, sign), strand_top(ph + 1, sign)
                local v1 = rnd(math.min(a, b))
                local v2 = rnd(math.max(a, b)) + s
                band_rect(bb, ox, oy, ax, ay, bx, by, u1, v1, u2 - u1, v2 - v1)
            end
        end
    end)
end

local function draw_bunting(bb, left, top, right, bottom, thickness)
    local s = math.max(2, thickness + 1)
    local t = math.max(1, s - 1)
    local band = s * 5
    local w = right - left
    local h = bottom - top
    if w < band * 4 or h < band * 4 then return end

    each_corner(left, top, right, bottom, band, function(x, y)
        corner_dot(bb, x, y, band, s)
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local function br(u, v, du, dv)
            band_rect(bb, ox, oy, ax, ay, bx, by, u, v, du, dv)
        end
        br(0, 0, length, s)

        -- an odd number of pennants with identical gaps, solid at both ends
        local n = 2 * math.max(1, round(length / (10 * s))) + 1
        local pw = (length - (n + 1) * s) / n
        if pw < 2 then return end
        local rows = 4 * s
        for k = 0, n - 1 do
            local cx = s * (k + 1) + pw * (k + 0.5)
            for row = 0, rows - 1 do
                local hw = pw / 2 * (1 - row / rows)
                local hw2 = pw / 2 * (1 - (row + 1) / rows)
                if k % 2 == 0 then
                    local a, b = msym(cx - hw, length), msym(cx + hw, length)
                    if b > a then br(a, s + row, b - a, 1) end
                else
                    local inner = math.min(hw - t, hw2)
                    local a, b = msym(cx - hw, length), msym(cx - inner, length)
                    local c, d = msym(cx + inner, length), msym(cx + hw, length)
                    if b > a then br(a, s + row, b - a, 1) end
                    if d > c then br(c, s + row, d - c, 1) end
                end
            end
        end
    end)
end

-- Every value is symmetric on both axes, so mirrored tiles are exact mirrors.
local PIPS = {
    [0] = {},
    [1] = { { 2, 2 } },
    [2] = { { 2, 1 }, { 2, 3 } },
    [3] = { { 2, 1 }, { 2, 2 }, { 2, 3 } },
    [4] = { { 1, 1 }, { 3, 1 }, { 1, 3 }, { 3, 3 } },
    [5] = { { 1, 1 }, { 3, 1 }, { 2, 2 }, { 1, 3 }, { 3, 3 } },
    [6] = { { 1, 1 }, { 3, 1 }, { 1, 2 }, { 3, 2 }, { 1, 3 }, { 3, 3 } },
}
local DOMINOES = {
    { 1, 4 }, { 3, 5 }, { 0, 2 }, { 5, 5 }, { 2, 6 }, { 4, 1 }, { 0, 3 },
}

local function draw_dominoes(bb, left, top, right, bottom, thickness)
    local s = math.max(2, thickness + 1)
    local t = math.max(1, s - 1)
    local p = t
    -- cell size chosen so pips and divider are centered to the pixel
    local cell = 3 * s + 2
    cell = cell + (cell - p) % 2
    local band = cell + 2 * t
    local tile = 3 * t + 2 * cell
    local w = right - left
    local h = bottom - top
    if w < band * 4 or h < band * 4 then return end

    -- value pips in a cell whose top-left corner is (cu, cv); emit(u, v, size)
    local function pips(emit, cu, cv, value)
        local d = math.max(p + 1, math.floor((cell - p) / 2) - 1)
        local o = (cell - p) / 2
        for _idx, c in ipairs(PIPS[value]) do
            emit(cu + o + (c[1] - 2) * d, cv + o + (c[2] - 2) * d, p)
        end
    end

    each_corner(left, top, right, bottom, band, function(x, y)
        outline(bb, x, y, band, band, t)
        pips(function(u, v, size) rect(bb, x + u, y + v, size, size) end, t, t, 5)
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local function br(u, v, du, dv)
            band_rect(bb, ox, oy, ax, ay, bx, by, u, v, du, dv)
        end
        spread(length, tile, 2 * s, true, function(u0, k, n)
            -- a double in the middle; the second half mirrors the first one
            local mid = (n - 1) / 2
            local d = math.abs(k - mid)
            local pair = { 6, 6 }
            if d > 0 then
                pair = DOMINOES[(d - 1) % #DOMINOES + 1]
                if k > mid then pair = { pair[2], pair[1] } end
            end
            br(u0, 0, tile, t)
            br(u0, band - t, tile, t)
            br(u0, 0, t, band)
            br(u0 + tile - t, 0, t, band)
            br(u0 + t + cell, 0, t, band)
            pips(function(u, v, size) br(u0 + u, v, size, size) end, t, t, pair[1])
            pips(function(u, v, size) br(u0 + u, v, size, size) end, 2 * t + cell, t, pair[2])
        end)
    end)
end

-- Plants stand on the outer edge and grow towards the page (rows are listed
-- from the top of the plant, `flipped` puts the ground row at the edge).
local TULIP = flipped({
    "..#.#.#..", "..#####..", "..#####..", "..#####..", "...###...", "....#....",
    "....#....", "#...#...#", "##..#..##", ".##.#.##.", "....#....",
})
local SUNFLOWER = flipped({
    "..#.#.#..", ".#######.", "###...###", ".#######.", "..#.#.#..", "....#....",
    "....#....", "##..#..##", ".##.#.##.", "....#....", "....#....",
})
local FLOWER_CORNER = emblem(11, 4, 1.4)
local SUN_CORNER = emblem(11, 8, 1.4)

local function draw_garden(bb, left, top, right, bottom, thickness)
    draw_figures(bb, left, top, right, bottom, math.max(2, thickness), 11,
        { TULIP, SUNFLOWER }, FLOWER_CORNER)
end

-- Butterflies look right in any orientation, so they can fly around the page.
local BUTTERFLY = {
    "..#.....#..", "...#.#.#...", ".#########.", "###########", "##.#####.##",
    "###########", ".#########.", "..#######..", "..##.#.##..",
}
local BUTTERFLY_CORNER = emblem(9, 4, 1.2, nil, 0.7)

local function draw_butterflies(bb, left, top, right, bottom, thickness)
    draw_figures(bb, left, top, right, bottom, math.max(2, thickness), 9,
        { BUTTERFLY }, BUTTERFLY_CORNER)
end

local LEAF = { ".#.", "###", ".#." }
local LEAF_UP_R = { "..##", ".###", "##.." }
local LEAF_UP_L = { "##..", "###.", "..##" }
local LEAF_DN_R = { "##..", ".###", "..##" }
local LEAF_DN_L = { "..##", "###.", "##.." }

local function draw_vine(bb, left, top, right, bottom, thickness)
    local s = math.max(2, thickness + 1)
    local t = math.max(1, s - 1)
    local band = s * 11
    local w = right - left
    local h = bottom - top
    if w < band * 4 or h < band * 4 then return end

    -- a round ring in every corner (same stroke as the vine), with a leaf in the middle
    each_corner(left, top, right, bottom, band, function(x, y)
        local r = band / 2
        local r_in = r - t
        for row = 0, band - 1 do
            local dy = row + 0.5 - r
            local outer = math.sqrt(math.max(0, r * r - dy * dy))
            local inner = math.abs(dy) < r_in and math.sqrt(r_in * r_in - dy * dy) or 0
            local a, b = msym(r - outer, band), msym(r - inner, band)
            local c, d = msym(r + inner, band), msym(r + outer, band)
            if b > a then rect(bb, x + a, y + row, b - a, 1) end
            if d > c then rect(bb, x + c, y + row, d - c, 1) end
        end
        local o = math.floor(band / 2) - math.floor(3 * s / 2)
        sprite(bb, x + o, y + o, 1, 0, 0, 1, 0, 0, LEAF, s)
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local amp, center = 1.5 * s, band / 2
        local per = 16
        local cols = per * math.max(1, round(length / (per * s * 1.5)))
        local cw = length / cols

        -- the wave starts and ends on a crest, so it is symmetric around the middle
        local function line_top(phase)
            return center - amp * math.cos(2 * math.pi * phase / per) - t / 2
        end

        for k = 0, cols - 1 do
            local u1 = msym(k * cw, length)
            local u2 = msym((k + 1) * cw, length)
            local a, b = line_top(k % per), line_top(k % per + 1)
            local v1 = rnd(math.min(a, b))
            local v2 = rnd(math.max(a, b)) + t
            band_rect(bb, ox, oy, ax, ay, bx, by, u1, v1, u2 - u1, v2 - v1)
        end

        -- a leaf on every crest (outward) and trough (inward), none on the ends;
        -- leaves lean towards the middle of the side so both halves mirror
        for k = 1, cols - 1 do
            local c = k * cw
            local crest = k % per == 0
            if crest or k % per == per / 2 then
                local rows, size, cc
                local middle = math.abs(c - length / 2) < 0.01
                if middle then
                    rows, size, cc = LEAF, 3 * s, c
                elseif c < length / 2 then
                    rows = crest and LEAF_UP_R or LEAF_DN_R
                    size, cc = 4 * s, c + 1.5 * s
                else
                    rows = crest and LEAF_UP_L or LEAF_DN_L
                    size, cc = 4 * s, c - 1.5 * s
                end
                local v0 = crest and (rnd(line_top(0)) - 3 * s) or (rnd(line_top(per / 2)) + t)
                sprite(bb, ox, oy, ax, ay, bx, by, place(cc, size, length), v0, rows, s)
            end
        end
    end)
end

-- Merges the horizontal runs of every row and stacks identical consecutive
-- rows into one rectangle, which keeps big moons cheap to draw.
local function emit_rows(br, v0, rows)
    local function key(runs)
        local parts = {}
        for _idx, run in ipairs(runs) do parts[#parts + 1] = run[1] .. "-" .. run[2] end
        return table.concat(parts, ",")
    end
    local j = 1
    while j <= #rows do
        local k = key(rows[j])
        local last = j
        while last < #rows and key(rows[last + 1]) == k do last = last + 1 end
        for _idx, run in ipairs(rows[j]) do
            br(run[1], v0 + j - 1, run[2] - run[1], last - j + 1)
        end
        j = last + 1
    end
end

local function merge_runs(runs)
    table.sort(runs, function(x, y) return x[1] < y[1] end)
    local out = {}
    for _idx, run in ipairs(runs) do
        if run[2] > run[1] then
            local prev = out[#out]
            if prev and run[1] <= prev[2] then
                if run[2] > prev[2] then prev[2] = run[2] end
            else
                out[#out + 1] = { run[1], run[2] }
            end
        end
    end
    return out
end

local function draw_moons(bb, left, top, right, bottom, thickness)
    local s = math.max(2, thickness + 1)
    local t = math.max(1, s - 1)
    local r = 3 * s
    local band = 7 * s
    local w = right - left
    local h = bottom - top
    if w < band * 4 or h < band * 4 then return end

    local sun = emblem(7, 8, 0)
    each_corner(left, top, right, bottom, band, function(x, y)
        sprite(bb, x, y, 1, 0, 0, 1, 0, 0, sun, s)
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local function br(u, v, du, dv)
            band_rect(bb, ox, oy, ax, ay, bx, by, u, v, du, dv)
        end
        local function half_width(j)
            local y = j + 0.5 - r
            return math.sqrt(math.max(0, r * r - y * y))
        end

        -- an odd count: new moon, waxing, full moon in the middle, waning, new moon
        spread(length, 2 * r, 3 * s, true, function(_u, k, n, c)
            local mid = (n - 1) / 2
            local beta = n > 1 and math.pi * (1 - math.abs(k - mid) / mid) or math.pi
            local cb = math.cos(beta)
            local rows = {}
            for j = 0, 2 * r - 1 do
                local hw = half_width(j)
                local away = half_width(j < r and j - 1 or j + 1)
                local inner = math.min(hw - t, away)
                local runs = {
                    { msym(c - hw, length), msym(c - inner, length) },
                    { msym(c + inner, length), msym(c + hw, length) },
                }
                -- lit part: right side while waxing, left side while waning
                if k <= mid then
                    runs[3] = { msym(c + hw * cb, length), msym(c + hw, length) }
                else
                    runs[3] = { msym(c - hw, length), msym(c - hw * cb, length) }
                end
                rows[#rows + 1] = merge_runs(runs)
            end
            emit_rows(br, round((band - 2 * r) / 2), rows)
        end)
    end)
end

local PINE = flipped({
    "....#....", "...###...", "..#####..", "...###...", "..#####..", ".#######.",
    "..#####..", ".#######.", "#########", "....#....", "....#....",
})
local PINE_SMALL = flipped({
    ".........", ".........", ".........", ".........", "....#....", "...###...",
    "..#####..", "...###...", "..#####..", ".#######.", "....#....",
})

local function draw_pines(bb, left, top, right, bottom, thickness)
    draw_figures(bb, left, top, right, bottom, math.max(2, thickness), 11,
        { PINE, PINE_SMALL }, SUN_CORNER)
end

-- Cog with `teeth` teeth and a round hole; it looks right in any orientation.
local function cog(n, teeth, hole, valley)
    local c = (n - 1) / 2
    local rows = {}
    for y = 0, n - 1 do
        local line = {}
        for x = 0, n - 1 do
            local dx, dy = x - c, y - c
            local d = math.sqrt(dx * dx + dy * dy)
            local tooth = math.cos(teeth * atan2(dy, dx)) > -0.2
            local reach = tooth and (c + 0.4) or (c - valley)
            line[#line + 1] = (d <= reach and d >= hole) and "#" or "."
        end
        rows[#rows + 1] = table.concat(line)
    end
    return rows
end

local COG_BIG = cog(11, 8, 1.6, 1.7)
local COG_SMALL = padded(cog(9, 8, 1.4, 1.5), 11)

local function draw_gears(bb, left, top, right, bottom, thickness)
    draw_figures(bb, left, top, right, bottom, math.max(2, thickness), 11,
        { COG_BIG, COG_SMALL }, COG_BIG)
end

local SPADE = {
    "...#...", "..###..", ".#####.", "#######", "#######", "...#...", "..###..",
}
local HEART = {
    ".##.##.", "#######", "#######", "#######", ".#####.", "..###..", "...#...",
}
local CLUB = {
    "..###..", "..###..", "#######", "#######", "..###..", "...#...", "..###..",
}
local DIAMOND = {
    "...#...", "..###..", ".#####.", "#######", ".#####.", "..###..", "...#...",
}
local SUIT_CORNER = emblem(7, 8, 0)

-- Every suit is symmetric, and `mirror` indexes by the distance to the middle.
local function draw_suits(bb, left, top, right, bottom, thickness)
    draw_figures(bb, left, top, right, bottom, math.max(2, thickness), 7,
        { SPADE, HEART, CLUB, DIAMOND }, SUIT_CORNER, true)
end

local function draw_laurel(bb, left, top, right, bottom, thickness)
    local s = math.max(2, thickness + 1)
    local t = math.max(1, s - 1)
    local band = s * 7
    local w = right - left
    local h = bottom - top
    if w < band * 4 or h < band * 4 then return end

    each_corner(left, top, right, bottom, band, function(x, y)
        corner_ring(bb, x, y, band, t)
        local o = math.floor(band / 2) - math.floor(3 * s / 2)
        sprite(bb, x + o, y + o, 1, 0, 0, 1, 0, 0, LEAF, s)
    end)

    each_side(left, top, right, bottom, band, function(ox, oy, ax, ay, bx, by, length)
        local stem = math.floor((band - t) / 2)
        band_rect(bb, ox, oy, ax, ay, bx, by, 0, stem, length, t)

        -- pairs of leaves whose tips point to the middle, like a laurel wreath
        spread(length, 4 * s, s, true, function(u, k, n, c)
            if k == (n - 1) / 2 then
                local lu = place(c, 3 * s, length)
                sprite(bb, ox, oy, ax, ay, bx, by, lu, stem - 3 * s, LEAF, s)
                sprite(bb, ox, oy, ax, ay, bx, by, lu, stem + t, LEAF, s)
            else
                local second_half = c > length / 2
                sprite(bb, ox, oy, ax, ay, bx, by, u, stem - 3 * s,
                    second_half and LEAF_UP_L or LEAF_UP_R, s)
                sprite(bb, ox, oy, ax, ay, bx, by, u, stem + t,
                    second_half and LEAF_DN_L or LEAF_DN_R, s)
            end
        end)
    end)
end

-- 8-armed crystal: axes, diagonals and (optionally) a tick on every arm.
local function crystal(n, ticks)
    local c = (n - 1) / 2
    local rows = {}
    for y = 0, n - 1 do
        local line = {}
        for x = 0, n - 1 do
            local dx, dy = math.abs(x - c), math.abs(y - c)
            local hi, lo = math.max(dx, dy), math.min(dx, dy)
            local on = lo == 0 or (lo == hi and hi <= c - (ticks and 1 or 0))
            if ticks and lo == 1 and hi == c - 1 then on = true end
            line[#line + 1] = on and "#" or "."
        end
        rows[#rows + 1] = table.concat(line)
    end
    return rows
end

local SNOW_BIG = crystal(9, true)
local SNOW_SMALL = padded(crystal(7, false), 9)

local function draw_snowflakes(bb, left, top, right, bottom, thickness)
    draw_figures(bb, left, top, right, bottom, math.max(2, thickness), 9,
        { SNOW_BIG, SNOW_SMALL }, SNOW_BIG, true)
end

local DRAW_STYLE = {
    greek = draw_greek,
    aztec = draw_aztec,
    film = draw_film,
    circuit = draw_circuit,
    brick = draw_brick,
    checker = draw_checker,
    marquee = draw_marquee,
    chain = draw_chain,
    halftone = draw_halftone,
    battlements = draw_battlements,
    chevron = draw_chevron,
    ogham = draw_ogham,
    plus = draw_plus,
    invaders = draw_invaders,
    ruler = draw_ruler,
    piano = draw_piano,
    scallops = draw_scallops,
    stitch = draw_stitch,
    braid = draw_braid,
    bunting = draw_bunting,
    dominoes = draw_dominoes,
    garden = draw_garden,
    butterflies = draw_butterflies,
    vine = draw_vine,
    moons = draw_moons,
    pines = draw_pines,
    gears = draw_gears,
    suits = draw_suits,
    laurel = draw_laurel,
    snowflakes = draw_snowflakes,
}

---------------------------------------------------------------------------
-- Geometry cache: the frame is stored as a short list of merged rectangles
---------------------------------------------------------------------------

local function compress_rows(rows)
    local row_numbers = {}
    for y in pairs(rows) do
        row_numbers[#row_numbers + 1] = y
    end
    table.sort(row_numbers)

    local commands = {}
    local active = {}
    local previous_y = nil

    for _idx, y in ipairs(row_numbers) do
        if previous_y and y ~= previous_y + 1 then
            active = {}
        end

        local spans = rows[y]
        table.sort(spans, function(a, b) return a[1] < b[1] end)

        local merged = {}
        for _i, span in ipairs(spans) do
            local last = merged[#merged]
            if last and span[1] <= last[2] + 1 then
                if span[2] > last[2] then last[2] = span[2] end
            else
                merged[#merged + 1] = { span[1], span[2] }
            end
        end

        local next_active = {}
        for _i, span in ipairs(merged) do
            local key = span[1] * 65536 + span[2]
            local command = active[key]
            if command then
                command[4] = command[4] + 1
            else
                command = { span[1], y, span[2] - span[1] + 1, 1 }
                commands[#commands + 1] = command
            end
            next_active[key] = command
        end
        active = next_active
        previous_y = y
    end

    return commands
end

local function build_geometry(sw, sh, style, thickness, inset_x, inset_top, inset_bottom)
    local rows = {}
    local count = 0
    local canvas = {}

    function canvas:paintRect(x, y, w, h)
        if count >= MAX_DRAW_COMMANDS then return end

        -- Edge-aligned styles can extend a few pixels beyond the canvas (for
        -- example, centered dots or thick outlines). Clip once while building
        -- the cached geometry so paintTo never sends out-of-bounds rectangles
        -- to the screen buffer. This work is not repeated on page refreshes.
        x = math.floor(x)
        y = math.floor(y)
        w = math.floor(w)
        h = math.floor(h)
        if w <= 0 or h <= 0 then return end

        local right = math.min(sw, x + w)
        local bottom = math.min(sh, y + h)
        x = math.max(0, x)
        y = math.max(0, y)
        if right <= x or bottom <= y then return end

        count = count + 1
        for row_y = y, bottom - 1 do
            local row = rows[row_y]
            if not row then
                row = {}
                rows[row_y] = row
            end
            row[#row + 1] = { x, right - 1 }
        end
    end

    local draw = DRAW_STYLE[style] or draw_greek
    draw(canvas, inset_x, inset_top, sw - inset_x, sh - inset_bottom, thickness)
    return compress_rows(rows)
end

local cfg = {}
local MAX_CACHED_SIZES = 3

local geometry_by_size = {}
local geometry_count = 0
local cached_style, cached_thickness = nil, nil
local cached_inset_x, cached_inset_top, cached_inset_bottom = nil, nil, nil

-- Returns the merged rectangles for this screen size, or false when the screen
-- is too small for a frame. Geometry is kept per size, so rotating back to a
-- size used before costs nothing.
local function get_geometry(sw, sh)
    local style, thickness = cfg.style, cfg.thickness
    local requested_x = cfg.inset
    local requested_top, requested_bottom = cfg.top_inset, cfg.bottom_inset
    if style ~= cached_style or thickness ~= cached_thickness
        or requested_x ~= cached_inset_x
        or requested_top ~= cached_inset_top
        or requested_bottom ~= cached_inset_bottom then
        cached_style, cached_thickness = style, thickness
        cached_inset_x = requested_x
        cached_inset_top, cached_inset_bottom = requested_top, requested_bottom
        geometry_by_size, geometry_count = {}, 0
    end

    local key = sw * 65536 + sh
    local rects = geometry_by_size[key]
    if rects == nil then
        if geometry_count >= MAX_CACHED_SIZES then
            geometry_by_size, geometry_count = {}, 0
        end
        local max_inset = math.floor(math.min(sw, sh) * 0.20)
        local inset_x = math.min(requested_x, max_inset)
        local inset_top = math.min(requested_top, max_inset)
        local inset_bottom = math.min(requested_bottom, max_inset)
        if sw - inset_x * 2 >= 60 and sh - inset_top - inset_bottom >= 60 then
            rects = build_geometry(sw, sh, style, thickness, inset_x, inset_top, inset_bottom)
        else
            rects = false
        end
        geometry_by_size[key] = rects
        geometry_count = geometry_count + 1
    end
    return rects
end

local function parse_hex(value)
    if type(value) ~= "string" then return nil end
    local hex = value:match("^#(%x%x%x%x%x%x)$")
    if not hex then return nil end
    return tonumber(hex:sub(1, 2), 16), tonumber(hex:sub(3, 4), 16), tonumber(hex:sub(5, 6), 16)
end

local function clamp(value, fallback, min_value, max_value)
    value = tonumber(value) or fallback
    return math.max(min_value, math.min(max_value, math.floor(value + 0.5)))
end

local settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/marginstyles.lua")

do
    local enabled = settings:readSetting("enabled")
    if enabled == nil then enabled = DEFAULTS.enabled end
    cfg.enabled = enabled and true or false

    local style = settings:readSetting("style")
    cfg.style = VALID_STYLES[style] and style or DEFAULTS.style

    cfg.thickness = clamp(settings:readSetting("thickness"), DEFAULTS.thickness, 1, 8)
    cfg.inset = clamp(settings:readSetting("inset"), DEFAULTS.inset, 0, 50)

    -- Migrate the previous shared top/bottom value once. Older installations
    -- stored a single `top_bottom_inset`; use it for both new settings so the
    -- frame keeps its current appearance until the user changes either edge.
    local legacy_top_bottom = settings:readSetting("top_bottom_inset")
    local saved_top = settings:readSetting("top_inset")
    local saved_bottom = settings:readSetting("bottom_inset")
    local migrated_spacing = false
    if saved_top == nil then
        saved_top = legacy_top_bottom
        if saved_top == nil then saved_top = cfg.inset end
        settings:saveSetting("top_inset", saved_top)
        migrated_spacing = true
    end
    if saved_bottom == nil then
        saved_bottom = legacy_top_bottom
        if saved_bottom == nil then saved_bottom = cfg.inset end
        settings:saveSetting("bottom_inset", saved_bottom)
        migrated_spacing = true
    end
    cfg.top_inset = clamp(saved_top, DEFAULTS.top_inset, 0, 50)
    cfg.bottom_inset = clamp(saved_bottom, DEFAULTS.bottom_inset, 0, 50)
    if migrated_spacing then settings:flush() end

    local color = settings:readSetting("color")
    cfg.color = parse_hex(color) and color or DEFAULTS.color
end

-- nil means plain black (the original gray path). Otherwise the chosen color.
-- It is painted as is in night mode too, so the frame looks exactly like the
-- swatch shown in the color dialog (same as the paper dots tint).
local frame_rgb = nil

local function rebuild_color()
    frame_rgb = nil
    if not HAS_COLOR or cfg.color == DEFAULTS.color then return end
    local r, g, b = parse_hex(cfg.color)
    if r then
        frame_rgb = Blitbuffer.ColorRGB32(r, g, b, 0xFF)
    end
end
rebuild_color()

local attached_view = nil

local function refresh()
    local view = attached_view
    if view and view.dialog then
        UIManager:setDirty(view.dialog, "partial")
    end
end

local function set_value(key, value)
    cfg[key] = value
    settings:saveSetting(key, value)
    settings:flush()
    if key == "color" then rebuild_color() end
    refresh()
end

local function reset_defaults()
    for key, value in pairs(DEFAULTS) do
        cfg[key] = value
        settings:saveSetting(key, value)
    end
    settings:flush()
    rebuild_color()
    refresh()
end

-- Set when the ink module already painted the frame into its page copy:
-- the next regular paint is skipped.
local painted_externally = false

-- Registered as a ReaderView module: it is painted with the page, before
-- menus and dialogs, so it can never cover them.
local layer = {}

function layer:paintTo(bb, x, y)
    if painted_externally then
        painted_externally = false
        return
    end
    if not cfg.enabled then return end

    local sw = Screen:getWidth()
    local sh = Screen:getHeight()
    if not sw or not sh or sw < 100 or sh < 100 then return end

    local rects = get_geometry(sw, sh)
    if not rects then return end

        if frame_rgb then
        for i = 1, #rects do
            local r = rects[i]
            bb:paintRectRGB32(x + r[1], y + r[2], r[3], r[4], frame_rgb)
        end
    else
        local black = Blitbuffer.COLOR_BLACK
        for i = 1, #rects do
            local r = rects[i]
            bb:paintRect(x + r[1], y + r[2], r[3], r[4], black)
        end
    end
end

local function choice_items(key, options)
    local items = {}
    for _idx, option in ipairs(options) do
        local value = option.value
        items[#items + 1] = {
            text = option.label,
            radio = true,
            checked_func = function() return cfg[key] == value end,
            callback = function() set_value(key, value) end,
        }
    end
    return items
end

local function color_label()
    if cfg.color == DEFAULTS.color then return _("Black") end
    for _idx, color in ipairs(COLORS) do
        if color.hex == cfg.color then return T(_("Custom: %1"), color.label) end
    end
    return _("Custom color")
end

local function show_color_dialog(touchmenu_instance)
    local buttons = {}
    local row = {}
    local dialog

    for index, color in ipairs(COLORS) do
        local entry = color
        local r, g, b = parse_hex(entry.hex)
        row[#row + 1] = {
            text = entry.label,
            background = Blitbuffer.ColorRGB32(r, g, b, 0xFF),
            callback = function()
                UIManager:close(dialog)
                set_value("color", entry.hex)
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end,
        }
        if #row == 4 or index == #COLORS then
            buttons[#buttons + 1] = row
            row = {}
        end
    end

    buttons[#buttons + 1] = {
        {
            text = _("Cancel"),
            callback = function() UIManager:close(dialog) end,
        },
    }

    dialog = ButtonDialog:new{
        title = _("Choose a frame color"),
        width_factor = 0.92,
        colorful = true,
        buttons = buttons,
    }
    UIManager:show(dialog)
end

local function color_item()
    return {
        text_func = function() return T(_("Color: %1"), color_label()) end,
        sub_item_table = {
            {
                text = _("Black"),
                radio = true,
                keep_menu_open = true,
                checked_func = function() return cfg.color == DEFAULTS.color end,
                callback = function(inst)
                    set_value("color", DEFAULTS.color)
                    if inst then inst:updateItems() end
                end,
            },
            {
                text_func = function()
                    if cfg.color ~= DEFAULTS.color then return color_label() end
                    return _("Choose custom color…")
                end,
                radio = true,
                keep_menu_open = true,
                checked_func = function() return cfg.color ~= DEFAULTS.color end,
                callback = function(inst) show_color_dialog(inst) end,
            },
        },
    }
end

local Margins = {}

function Margins.attach(view)
    if not view then return end
    attached_view = view
    view:registerViewModule("paperdots_margins", layer)
end

function Margins.release()
    attached_view = nil
end

function Margins.toggle()
    set_value("enabled", not cfg.enabled)
    return cfg.enabled
end

-- true only while a book is open and the frame is enabled
function Margins.isActive()
    return cfg.enabled and attached_view ~= nil
end

function Margins.menuItem()
    local items = {
        {
            text = _("Enable"),
            checked_func = function() return cfg.enabled end,
            callback = function() set_value("enabled", not cfg.enabled) end,
            separator = true,
        },
        { text = _("Style"), sub_item_table = choice_items("style", STYLES) },
        { text = _("Line thickness"), sub_item_table = choice_items("thickness", THICKNESS_OPTIONS) },
        {
            text = _("Left/right spacing"),
            help_text = _("Distance from the left and right screen edges."),
            sub_item_table = choice_items("inset", INSET_OPTIONS),
        },
        {
            text = _("Top spacing"),
            help_text = _("Distance from the top screen edge. Leave room for status information, such as battery or time."),
            sub_item_table = choice_items("top_inset", INSET_OPTIONS),
        },
        {
            text = _("Bottom spacing"),
            help_text = _("Distance from the bottom screen edge. Leave room for status information, such as battery or time."),
            sub_item_table = choice_items("bottom_inset", INSET_OPTIONS),
        },
    }
    if HAS_COLOR then items[#items + 1] = color_item() end
    items[#items + 1] = { text = _("Reset defaults"), callback = reset_defaults }
    return { text = _("Margin styles"), sub_item_table = items }
end

-- Used by paperdots_ink: paints the frame into `bb`, an off-screen copy of the
-- page that starts at the screen origin. Returns true if the frame is enabled.
function Margins.paintInto(bb)
    if not cfg.enabled or attached_view == nil then return false end
    painted_externally = false
    layer:paintTo(bb, 0, 0)
    return true
end

function Margins.markPainted() painted_externally = true end
function Margins.clearPainted() painted_externally = false end

return Margins