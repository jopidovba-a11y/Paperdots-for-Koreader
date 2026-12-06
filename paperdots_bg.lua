--[[--
@module koplugin.paperdots_bg

PaperBG - a screen-sized background image for reflowable crengine documents.

The background is also applied immediately after ReaderRolling reads document
settings, before the normal reader-ready redraw. This mirrors KOReader's
document-background user patch timing.

The image is prepared once when it is selected or when its settings change.
The optional Warm light feature is a separate color-screen overlay applied
while the reader page is drawn, so it also works without a background image.

The crengine binding tiles background images. PaperBG therefore writes a
screen-sized lossless PNG so that a single tile covers the visible screen.
--]]

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local PathChooser = require("ui/widget/pathchooser")
local RenderImage = require("ui/renderimage")
local SpinWidget = require("ui/widget/spinwidget")
local LuaSettings = require("luasettings")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ReaderRolling = require("apps/reader/modules/readerrolling")
local ReaderStyleTweak = require("apps/reader/modules/readerstyletweak")
local CreDocument = require("document/credocument")
local ConfigDialog = require("ui/widget/configdialog")
local ffi = require("ffi")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local T = require("ffi/util").template
local _ = require("gettext")

local Screen = Device.screen

-- Do not assume that a missing capability method means a color screen.
local HAS_COLOR = false
do
    -- Check both hardware capability APIs: some device backends expose only
    -- one of them, and a false result from one must not mask a true result from
    -- the other.
    if type(Screen.isColorScreen) == "function" then
        local ok, result = pcall(Screen.isColorScreen, Screen)
        HAS_COLOR = ok and result == true
    end
    if not HAS_COLOR and type(Device.hasColorScreen) == "function" then
        local ok, result = pcall(Device.hasColorScreen, Device)
        HAS_COLOR = ok and result == true
    end
end
local SETTING_IMAGE = "paperbg_image"
-- Kept only so Remove background image can clean up settings from the old
-- selectable color-only image implementation.
local LEGACY_SETTING_COLOR_IMAGE = "paperbg_color_image"

-- Optional smartphone-style image supplied alongside this module by the
-- plugin author. It is opt-in and only available on color-screen devices.
local module_source = debug and debug.getinfo and debug.getinfo(1, "S").source
local plugin_directory = type(module_source) == "string"
    and module_source:match("^@(.+)/[^/]+$") or nil
local COLOR_STYLE_IMAGE_PATH = plugin_directory
    and (plugin_directory .. "/smartphone_custom_style.jpg") or nil

local NIGHT_MODE_BLACK = "black"
local NIGHT_MODE_INVERT = "invert"

-- Appended after the EPUB stylesheets through ReaderStyleTweak:getCssText().
-- This removes CSS-painted backgrounds from document elements so the
-- crengine background image set by PaperBG can show through. Normal <img>
-- content remains untouched. Some books may use colored boxes as decoration.
local PAPERBG_CSS_BACKGROUND_OVERRIDE = [[
/* PaperBG: let the selected document background show through. */
html, body, body * {
    background: transparent !important;
    background-color: transparent !important;
    background-image: none !important;
}
]]

local DEFAULTS = {
    opacity = HAS_COLOR and 90 or 50, -- color: 90; monochrome: 50
    blur = 5,      -- box-blur radius in pixels
    warmth = 0,    -- color-only Warm light strength
    night_mode = NIGHT_MODE_INVERT,
    warm_light = false,
    override_book_backgrounds = false,
}

local LIMITS = {
    opacity = { 0, 100 },
    blur = { 0, 12 },
    warmth = { 0, 50 },
}

local SUPPORTED_EXTENSIONS = {
    bmp = true,
    gif = true,
    jpg = true,
    jpeg = true,
    png = true,
    webp = true,
}

-- Formats accepted by crengine's LVCreateStreamImageSource. WebP can be
-- decoded by KOReader's frontend renderer but is not consistently available
-- in crengine builds, so it is never used as the fallback source.
local CRE_FALLBACK_EXTENSIONS = {
    bmp = true, gif = true, jpg = true, jpeg = true, png = true,
}


local settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/paperbg.lua")
local SETTINGS_VERSION = 15
local previous_settings_version = settings:readSetting("settings_version") or 0
local saved_opacity = settings:readSetting("opacity")
local saved_blur = settings:readSetting("blur")
-- The bundled smartphone-style image is opt-in. It must never become active
-- merely because the JPG is present in the plugin directory.
local color_style_image_enabled = settings:readSetting("color_style_image_enabled") == true
local cfg = {}

local function clamp(value, minimum, maximum, fallback)
    if type(value) ~= "number" then
        value = fallback
    end
    value = math.floor(value + 0.5)
    if value < minimum then return minimum end
    if value > maximum then return maximum end
    return value
end

for key, default in pairs(DEFAULTS) do
    local limits = LIMITS[key]
    if limits then
        cfg[key] = clamp(settings:readSetting(key), limits[1], limits[2], default)
    end
end

-- Upgrade each former default independently. A setting that still has its
-- old default receives the new device-specific default; customized values stay.
if previous_settings_version < SETTINGS_VERSION then
    if saved_opacity == 100 then cfg.opacity = DEFAULTS.opacity end
    if saved_blur == 0 then cfg.blur = DEFAULTS.blur end
end

cfg.night_mode = settings:readSetting("night_mode")
-- Earlier builds defaulted to Force black and could persist that default when
-- saving unrelated settings. Migrate those old settings to the expected
-- normal-inversion behavior once; Force black remains available as an option.
if previous_settings_version < 13 then
    cfg.night_mode = NIGHT_MODE_INVERT
end
if cfg.night_mode ~= NIGHT_MODE_BLACK and cfg.night_mode ~= NIGHT_MODE_INVERT then
    cfg.night_mode = DEFAULTS.night_mode
end

-- Merge the old menu-only switch into the new unified Warm light switch.
-- Keep the legacy value readable so existing users retain their preference.
local saved_warm_light = settings:readSetting("warm_light")
if saved_warm_light == nil then
    saved_warm_light = settings:readSetting("menu_warmth")
end
cfg.warm_light = saved_warm_light == true
local saved_css_override = settings:readSetting("override_book_backgrounds")
cfg.override_book_backgrounds = saved_css_override == nil and DEFAULTS.override_book_backgrounds
    or saved_css_override == true
if not HAS_COLOR then
    cfg.warmth = 0
    cfg.warm_light = false
end

local function saveSettings()
    settings:saveSetting("opacity", cfg.opacity)
    settings:saveSetting("blur", cfg.blur)
    settings:saveSetting("warmth", cfg.warmth)
    settings:saveSetting("night_mode", cfg.night_mode)
    settings:saveSetting("warm_light", cfg.warm_light)
    settings:saveSetting("override_book_backgrounds", cfg.override_book_backgrounds)
    settings:saveSetting("color_style_image_enabled", color_style_image_enabled)
    settings:saveSetting("settings_version", SETTINGS_VERSION)
    settings:flush()
end

-- Commit the one-time night-mode migration immediately, even before the user
-- opens the PaperBG settings menu.
if previous_settings_version < SETTINGS_VERSION then
    if previous_settings_version < 13 then
        settings:saveSetting("night_mode", cfg.night_mode)
    end
    if saved_opacity == 100 then settings:saveSetting("opacity", cfg.opacity) end
    if saved_blur == 0 then settings:saveSetting("blur", cfg.blur) end
    settings:saveSetting("warm_light", cfg.warm_light)
    settings:saveSetting("settings_version", SETTINGS_VERSION)
    settings:flush()
end

local PaperBG = WidgetContainer:extend{
    name = "paperbg",
    is_doc_only = true,
}

local function getExtension(path)
    return path and path:match("%.([^%./]+)$") and path:match("%.([^%./]+)$"):lower() or ""
end

local function isSupportedImage(path)
    return SUPPORTED_EXTENSIONS[getExtension(path)] == true
end

local function getParentDirectory(path)
    if not path or path == "" then return nil end
    return path:match("^(.*)/[^/]+$")
end

local function be16(s, i)
    local a, b = s:byte(i, i + 1)
    if not b then return nil end
    return a * 256 + b
end

local function be32(s, i)
    local a, b, c, d = s:byte(i, i + 3)
    if not d then return nil end
    return ((a * 256 + b) * 256 + c) * 256 + d
end

local function le16(s, i)
    local a, b = s:byte(i, i + 1)
    if not b then return nil end
    return a + b * 256
end

local function le24(s, i)
    local a, b, c = s:byte(i, i + 2)
    if not c then return nil end
    return a + b * 256 + c * 65536
end

local function le32(s, i)
    local a, b, c, d = s:byte(i, i + 3)
    if not d then return nil end
    local value = a + b * 256 + c * 65536 + d * 16777216
    if value >= 2147483648 then value = value - 4294967296 end
    return value
end

-- Read intrinsic dimensions from image headers. This lets the renderer request
-- only a screen-sized decode instead of first creating a full-resolution BB.
local function getJpegDimensions(file)
    file:seek("set", 2) -- skip SOI
    local sof = {
        [0xC0] = true, [0xC1] = true, [0xC2] = true, [0xC3] = true,
        [0xC5] = true, [0xC6] = true, [0xC7] = true,
        [0xC9] = true, [0xCA] = true, [0xCB] = true,
        [0xCD] = true, [0xCE] = true, [0xCF] = true,
    }
    while true do
        local byte = file:read(1)
        if not byte then return nil end
        if byte:byte() ~= 0xFF then
            -- Skip stray bytes until the next marker.
        else
            local marker_byte
            repeat
                marker_byte = file:read(1)
            until not marker_byte or marker_byte:byte() ~= 0xFF
            if not marker_byte then return nil end
            local marker = marker_byte:byte()
            if marker == 0xD9 or marker == 0xDA then
                return nil
            elseif marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7) then
                -- Standalone marker: no length field.
            else
                local length_bytes = file:read(2)
                if not length_bytes or #length_bytes ~= 2 then return nil end
                local length = be16(length_bytes, 1)
                if not length or length < 2 then return nil end
                if sof[marker] then
                    local payload = file:read(5)
                    if not payload or #payload < 5 then return nil end
                    local height = be16(payload, 2)
                    local width = be16(payload, 4)
                    if width and height and width > 0 and height > 0 then
                        return width, height
                    end
                    return nil
                end
                file:seek("cur", length - 2)
            end
        end
    end
end

local function getImageDimensions(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local header = file:read(32) or ""
    local ext = getExtension(path)
    local width, height

    if ext == "png" and #header >= 24 and header:sub(1, 8) == "\137PNG\r\n\26\n" then
        width, height = be32(header, 17), be32(header, 21)
    elseif ext == "gif" and #header >= 10 and (header:sub(1, 6) == "GIF87a" or header:sub(1, 6) == "GIF89a") then
        width, height = le16(header, 7), le16(header, 9)
    elseif ext == "bmp" and #header >= 26 and header:sub(1, 2) == "BM" then
        width, height = le32(header, 19), math.abs(le32(header, 23) or 0)
        if width and width < 0 then width = math.abs(width) end
    elseif ext == "webp" and #header >= 30 and header:sub(1, 4) == "RIFF" and header:sub(9, 12) == "WEBP" then
        local chunk = header:sub(13, 16)
        if chunk == "VP8X" and #header >= 30 then
            width = (le24(header, 25) or -1) + 1
            height = (le24(header, 28) or -1) + 1
        elseif chunk == "VP8L" and #header >= 25 and header:byte(21) == 0x2F then
            local b1, b2, b3, b4 = header:byte(22, 25)
            width = (((b2 % 64) * 256) + b1) + 1
            height = (((b4 % 16) * 1024) + b3 * 4 + math.floor(b2 / 64)) + 1
        elseif chunk == "VP8 " and #header >= 30 and header:byte(24) == 0x9D
            and header:byte(25) == 0x01 and header:byte(26) == 0x2A then
            width = (le16(header, 27) or 0) % 16384
            height = (le16(header, 29) or 0) % 16384
        end
    elseif (ext == "jpg" or ext == "jpeg") and #header >= 2 and header:byte(1) == 0xFF and header:byte(2) == 0xD8 then
        width, height = getJpegDimensions(file)
    end

    file:close()
    if width and height and width > 0 and height > 0 then
        return width, height
    end
    return nil
end

local function hashString(value)
    local hash = 5381
    for i = 1, #value do
        hash = (hash * 33 + value:byte(i)) % 4294967296
    end
    return string.format("%08x", hash)
end

local function safeFree(bb)
    if bb then
        pcall(function() bb:free() end)
    end
end

-- Keep processed PaperBG images in a dedicated child directory. KOReader's
-- DocCache indexes regular files in the top-level cache directory, so PaperBG
-- must never store its own files there.
local PAPERBG_CACHE_SUBDIR = "paperbg"

local function ensurePaperBGCacheDirectory()
    local cache_root = DataStorage:getDataDir() .. "/cache"
    if lfs.attributes(cache_root, "mode") ~= "directory" then
        local made, err = lfs.mkdir(cache_root)
        if not made and lfs.attributes(cache_root, "mode") ~= "directory" then
            return nil, err or "could not create KOReader cache directory"
        end
    end

    local cache_dir = cache_root .. "/" .. PAPERBG_CACHE_SUBDIR
    if lfs.attributes(cache_dir, "mode") ~= "directory" then
        local made, err = lfs.mkdir(cache_dir)
        if not made and lfs.attributes(cache_dir, "mode") ~= "directory" then
            return nil, err or "could not create PaperBG cache directory"
        end
    end
    return cache_dir
end

local function getBGRMode(source_extension)
    -- PNG and BMP are decoded by MuPDF in RenderImage. JPEG uses TurboJPEG,
    -- while GIF/WebP use their own decoders, so don't apply MuPDF's BGR flag
    -- indiscriminately to those formats.
    if source_extension ~= "png" and source_extension ~= "bmp" then
        return false
    end
    -- require() caches this module under its exact slash-separated name.
    local mupdf = package.loaded["ffi/mupdf"]
    return type(mupdf) == "table" and mupdf.bgr == true
end

-- Process only the cached background BB. The document/page buffer is never
-- passed here, so none of these operations can affect text or illustrations.
local function processImagePixels(bb, opacity, radius, warmth, invert, bgr)
    if not HAS_COLOR then warmth = 0 end
    if opacity >= 100 and radius <= 0 and warmth <= 0 and not invert then
        return true
    end

    local bb_type = bb:getType()
    local pixel_bytes, channels
    if bb_type == Blitbuffer.TYPE_BB8 then
        pixel_bytes, channels = 1, 1
    elseif bb_type == Blitbuffer.TYPE_BBRGB24 then
        pixel_bytes, channels = 3, 3
    elseif bb_type == Blitbuffer.TYPE_BBRGB32 then
        pixel_bytes, channels = 4, 3
    else
        return false, "unsupported processed image pixel format: " .. tostring(bb_type)
    end

    local width, height = bb:getWidth(), bb:getHeight()
    if width <= 0 or height <= 0 then
        return false, "invalid processed image dimensions"
    end

    local data = ffi.cast("uint8_t*", bb.data)
    local stride = tonumber(bb.stride)
    bgr = channels == 3 and bgr == true
    local red_index = bgr and 2 or 0
    local green_index = 1
    local blue_index = bgr and 0 or 2
    local keep = opacity
    local fade = 100 - opacity

    if radius > 0 then
        -- Separable box blur. The intermediate buffer stores only color
        -- channels (never alpha) and is reused only during this one build.
        local temp = ffi.new("uint8_t[?]", width * height * channels)
        local window = radius * 2 + 1
        local half = math.floor(window / 2)

        for y = 0, height - 1 do
            local source_row = y * stride
            local temp_row = y * width * channels
            for c = 0, channels - 1 do
                local sum = 0
                for k = -radius, radius do
                    local sx = k
                    if sx < 0 then sx = 0 elseif sx >= width then sx = width - 1 end
                    sum = sum + data[source_row + sx * pixel_bytes + c]
                end
                for x = 0, width - 1 do
                    temp[temp_row + x * channels + c] = math.floor((sum + half) / window)
                    local remove_x = x - radius
                    local add_x = x + radius + 1
                    if remove_x < 0 then remove_x = 0 end
                    if add_x >= width then add_x = width - 1 end
                    sum = sum - data[source_row + remove_x * pixel_bytes + c]
                        + data[source_row + add_x * pixel_bytes + c]
                end
            end
        end

        for x = 0, width - 1 do
            for c = 0, channels - 1 do
                local sum = 0
                for k = -radius, radius do
                    local sy = k
                    if sy < 0 then sy = 0 elseif sy >= height then sy = height - 1 end
                    sum = sum + temp[(sy * width + x) * channels + c]
                end
                for y = 0, height - 1 do
                    local value = math.floor((sum + half) / window)
                    if opacity < 100 then
                        value = math.floor((value * keep + 255 * fade + 50) / 100)
                    end
                    data[y * stride + x * pixel_bytes + c] = value
                    local remove_y = y - radius
                    local add_y = y + radius + 1
                    if remove_y < 0 then remove_y = 0 end
                    if add_y >= height then add_y = height - 1 end
                    sum = sum - temp[(remove_y * width + x) * channels + c]
                        + temp[(add_y * width + x) * channels + c]
                end
            end
        end
    end

    -- Apply fade when blur is disabled, then warmth and/or image-only negative.
    for y = 0, height - 1 do
        local row = y * stride
        for x = 0, width - 1 do
            local offset = row + x * pixel_bytes
            if radius <= 0 and opacity < 100 then
                for c = 0, channels - 1 do
                    data[offset + c] = math.floor((data[offset + c] * keep + 255 * fade + 50) / 100)
                end
            end
            if warmth > 0 and channels == 3 then
                local warm_keep = 100 - warmth
                data[offset + red_index] = math.floor((data[offset + red_index] * warm_keep + 255 * warmth + 50) / 100)
                data[offset + green_index] = math.floor((data[offset + green_index] * warm_keep + 226 * warmth + 50) / 100)
                data[offset + blue_index] = math.floor((data[offset + blue_index] * warm_keep + 190 * warmth + 50) / 100)
            end
            if invert then
                for c = 0, channels - 1 do
                    data[offset + c] = 255 - data[offset + c]
                end
            end
        end
    end
    return true
end

-- Blend a warm tint into an already-painted color area. The helper clips the
-- rectangle to the destination buffer and never changes KOReader widget classes.
local function applyWarmTint(bb, x, y, width, height)
    if not HAS_COLOR or not cfg.warm_light or cfg.warmth <= 0 or not bb then
        return
    end

    local ok_method, blend_method = pcall(function() return bb.blendRectRGB32 end)
    if not ok_method or type(blend_method) ~= "function" then
        if not PaperBG._warm_light_unavailable_warned then
            logger.warn("PaperBG: RGB32 blending is unavailable; Warm light was skipped")
            PaperBG._warm_light_unavailable_warned = true
        end
        return
    end

    local ok_size, dst_w, dst_h = pcall(function()
        return bb:getWidth(), bb:getHeight()
    end)
    if not ok_size or type(dst_w) ~= "number" or type(dst_h) ~= "number" then
        return
    end

    local left = math.max(0, math.floor(tonumber(x) or 0))
    local top = math.max(0, math.floor(tonumber(y) or 0))
    local right = math.min(dst_w, math.floor((tonumber(x) or 0) + (tonumber(width) or 0)))
    local bottom = math.min(dst_h, math.floor((tonumber(y) or 0) + (tonumber(height) or 0)))
    local w, h = right - left, bottom - top
    if w <= 0 or h <= 0 then return end

    -- KOReader applies its night-mode inversion after drawing. Use the
    -- complementary pre-inversion tint so the visible result remains warm.
    local red, green, blue = 255, 226, 190
    if Screen.night_mode then
        red, green, blue = 0, 29, 65
    end
    local alpha = math.floor(255 * cfg.warmth / 100 + 0.5)
    local tint = Blitbuffer.ColorRGB32(red, green, blue, alpha)
    local ok, err = pcall(blend_method, bb, left, top, w, h, tint)
    if not ok and not PaperBG._warm_light_failed_warned then
        logger.warn("PaperBG: could not apply Warm light:", err)
        PaperBG._warm_light_failed_warned = true
    end
end

function PaperBG:markMenuDirty()
    local reader_menu = self.ui and self.ui.menu
    if reader_menu and reader_menu.menu_container then
        UIManager:setDirty(reader_menu.menu_container, "ui")
    end
    local bottom_menu = self._paperbg_bottom_dialog
    if bottom_menu then
        UIManager:setDirty(bottom_menu, "ui")
    end
end

function PaperBG:restoreDecoratedReaderMenu()
    local main_menu = self._paperbg_main_menu
    if main_menu and main_menu._paperbg_original_paintTo then
        rawset(main_menu, "paintTo", main_menu._paperbg_restore_paintTo)
        rawset(main_menu, "_paperbg_original_paintTo", nil)
        rawset(main_menu, "_paperbg_restore_paintTo", nil)
    end
    self._paperbg_main_menu = nil
end

-- The top menu is a TouchMenu tree. Tint its completed paint surface instead
-- of recoloring each widget, which avoids global FrameContainer/TextBox hooks.
function PaperBG:decorateReaderMenu(reader_menu)
    if not HAS_COLOR or not reader_menu or not reader_menu.menu_container then return end
    local main_menu = reader_menu.menu_container[1]
    if not main_menu or type(main_menu.paintTo) ~= "function" then return end

    if main_menu._paperbg_original_paintTo then
        self._paperbg_main_menu = main_menu
        return
    end

    local original_paintTo = main_menu.paintTo
    local restore_paintTo = rawget(main_menu, "paintTo")
    local plugin = self
    main_menu._paperbg_original_paintTo = original_paintTo
    main_menu._paperbg_restore_paintTo = restore_paintTo
    self._paperbg_main_menu = main_menu

    main_menu.paintTo = function(menu_widget, bb, x, y)
        local result = original_paintTo(menu_widget, bb, x, y)
        local size = menu_widget:getSize()
        applyWarmTint(bb, x, y, size.w, size.h)
        return result
    end
end

function PaperBG:restoreBottomMenuFrame(dialog)
    if not dialog then return end
    local frame = dialog._paperbg_bottom_frame
    if frame and frame._paperbg_original_paintTo then
        rawset(frame, "paintTo", frame._paperbg_restore_paintTo)
        rawset(frame, "_paperbg_original_paintTo", nil)
        rawset(frame, "_paperbg_restore_paintTo", nil)
    end
    dialog._paperbg_bottom_frame = nil
end

function PaperBG:restoreDecoratedBottomMenu(dialog)
    dialog = dialog or self._paperbg_bottom_dialog
    if not dialog then return end
    self:restoreBottomMenuFrame(dialog)

    if dialog._paperbg_original_update then
        rawset(dialog, "update", dialog._paperbg_restore_update)
        rawset(dialog, "_paperbg_original_update", nil)
        rawset(dialog, "_paperbg_restore_update", nil)
    end
    if dialog._paperbg_original_close_callback then
        rawset(dialog, "close_callback", dialog._paperbg_restore_close_callback)
        rawset(dialog, "_paperbg_original_close_callback", nil)
        rawset(dialog, "_paperbg_restore_close_callback", nil)
    end
    if self._paperbg_bottom_dialog == dialog then
        self._paperbg_bottom_dialog = nil
    end
end

-- The lower reader menu is a ConfigDialog. Only wrap its frame paint method;
-- no widget construction, transparency mutation, or full-screen image blits.
function PaperBG:decorateBottomMenuFrame(dialog)
    local frame = dialog and dialog.dialog_frame
    if not frame or type(frame.paintTo) ~= "function" then return end
    if dialog._paperbg_bottom_frame == frame then return end

    self:restoreBottomMenuFrame(dialog)
    local original_paintTo = frame.paintTo
    local restore_paintTo = rawget(frame, "paintTo")
    frame._paperbg_original_paintTo = original_paintTo
    frame._paperbg_restore_paintTo = restore_paintTo
    dialog._paperbg_bottom_frame = frame

    frame.paintTo = function(menu_frame, bb, x, y)
        local result = original_paintTo(menu_frame, bb, x, y)
        local size = menu_frame:getSize()
        applyWarmTint(bb, x, y, size.w, size.h)
        return result
    end
end

function PaperBG:decorateBottomMenu(dialog)
    if not HAS_COLOR or not dialog or not dialog.dialog_frame then return end
    if self._paperbg_bottom_dialog and self._paperbg_bottom_dialog ~= dialog then
        self:restoreDecoratedBottomMenu(self._paperbg_bottom_dialog)
    end
    self._paperbg_bottom_dialog = dialog
    local plugin = self

    -- ConfigDialog:update() replaces dialog_frame; re-wrap the replacement.
    if not dialog._paperbg_original_update and type(dialog.update) == "function" then
        local original_update = dialog.update
        dialog._paperbg_original_update = original_update
        dialog._paperbg_restore_update = rawget(dialog, "update")
        dialog.update = function(menu, ...)
            plugin:restoreBottomMenuFrame(menu)
            local result = original_update(menu, ...)
            plugin:decorateBottomMenu(menu)
            return result
        end
    end

    if not dialog._paperbg_original_close_callback and type(dialog.close_callback) == "function" then
        local original_close_callback = dialog.close_callback
        dialog._paperbg_original_close_callback = original_close_callback
        dialog._paperbg_restore_close_callback = rawget(dialog, "close_callback")
        dialog.close_callback = function(...)
            plugin:restoreDecoratedBottomMenu(dialog)
            return original_close_callback(...)
        end
    end

    self:decorateBottomMenuFrame(dialog)
end

function PaperBG:installReaderMenuHook()
    if not HAS_COLOR or not self.ui or not self.ui.menu then return end
    local reader_menu = self.ui.menu
    if self._menu_hook_menu == reader_menu then return end
    self:uninstallReaderMenuHook()

    local original = reader_menu.onShowMenu
    local original_close = reader_menu.onCloseReaderMenu
    if type(original) ~= "function" then return end
    local plugin = self
    local wrapped = function(menu, ...)
        local result = original(menu, ...)
        plugin:decorateReaderMenu(menu)
        return result
    end
    local wrapped_close
    if type(original_close) == "function" then
        wrapped_close = function(menu, ...)
            local result = original_close(menu, ...)
            plugin:restoreDecoratedReaderMenu()
            return result
        end
    end

    local previous_instance_method = rawget(reader_menu, "onShowMenu")
    local previous_close_instance_method = rawget(reader_menu, "onCloseReaderMenu")
    reader_menu.onShowMenu = wrapped
    if wrapped_close then reader_menu.onCloseReaderMenu = wrapped_close end

    self._menu_hook_menu = reader_menu
    self._menu_hook_previous = previous_instance_method
    self._menu_hook_wrapper = wrapped
    self._menu_close_hook_previous = previous_close_instance_method
    self._menu_close_hook_wrapper = wrapped_close
end

function PaperBG:uninstallReaderMenuHook()
    self:restoreDecoratedReaderMenu()
    local reader_menu = self._menu_hook_menu
    if reader_menu and reader_menu.onShowMenu == self._menu_hook_wrapper then
        rawset(reader_menu, "onShowMenu", self._menu_hook_previous)
    end
    if reader_menu and self._menu_close_hook_wrapper
        and reader_menu.onCloseReaderMenu == self._menu_close_hook_wrapper then
        rawset(reader_menu, "onCloseReaderMenu", self._menu_close_hook_previous)
    end
    self._menu_hook_menu = nil
    self._menu_hook_previous = nil
    self._menu_hook_wrapper = nil
    self._menu_close_hook_previous = nil
    self._menu_close_hook_wrapper = nil
end

-- ConfigDialog is shared across reader UIs. Keep a weak map so only the dialog
-- belonging to this open reader receives the tint.
function PaperBG:installReaderConfigMenuHook()
    if not HAS_COLOR then return end
    local instances = ConfigDialog._paperbg_instances
    if not instances then
        instances = setmetatable({}, { __mode = "kv" })
        ConfigDialog._paperbg_instances = instances
    end
    instances[self.ui] = self

    if not ConfigDialog._paperbg_show_panel_hook then
        local original_onShowConfigPanel = ConfigDialog.onShowConfigPanel
        if type(original_onShowConfigPanel) ~= "function" then return end
        ConfigDialog._paperbg_original_onShowConfigPanel = original_onShowConfigPanel
        ConfigDialog.onShowConfigPanel = function(dialog, ...)
            local result = original_onShowConfigPanel(dialog, ...)
            local current_instances = ConfigDialog._paperbg_instances
            local plugin = current_instances and dialog.ui and current_instances[dialog.ui]
            if plugin then
                local ok, err = pcall(plugin.decorateBottomMenu, plugin, dialog)
                if not ok then
                    logger.warn("PaperBG: unable to decorate reader config menu:", err)
                end
            end
            return result
        end
        ConfigDialog._paperbg_show_panel_hook = true
    end
end

-- ReaderTypeset asks ReaderStyleTweak:getCssText() for the CSS snippets to
-- append to the EPUB stylesheet. Appending here is preferable to disabling
-- embedded CSS: it preserves typography and layout while overriding only
-- background painting. The weak map keeps the hook safe across reader UIs.
function PaperBG:shouldOverrideBookCSSBackgrounds()
    if not cfg.override_book_backgrounds or not self:getImagePath() then
        return false
    end
    local document = self.ui and self.ui.document
    return document and type(document.setBackgroundImage) == "function" or false
end

function PaperBG:installStyleTweakCssHook()
    local instances = ReaderStyleTweak._paperbg_instances
    if not instances then
        instances = setmetatable({}, { __mode = "kv" })
        ReaderStyleTweak._paperbg_instances = instances
    end
    instances[self.ui] = self

    if not ReaderStyleTweak._paperbg_css_hook then
        local original_getCssText = ReaderStyleTweak.getCssText
        ReaderStyleTweak._paperbg_original_getCssText = original_getCssText
        ReaderStyleTweak.getCssText = function(style_tweak, ...)
            local css = original_getCssText(style_tweak, ...)
            local current_instances = ReaderStyleTweak._paperbg_instances
            local plugin = current_instances and style_tweak.ui
                and current_instances[style_tweak.ui]
            if not plugin or not plugin:shouldOverrideBookCSSBackgrounds() then
                if plugin then plugin._paperbg_css_injected = false end
                return css
            end
            plugin._paperbg_css_injected = true
            if css and css ~= "" then
                return css .. "\n" .. PAPERBG_CSS_BACKGROUND_OVERRIDE
            end
            return PAPERBG_CSS_BACKGROUND_OVERRIDE
        end
        ReaderStyleTweak._paperbg_css_hook = true
    end
end

-- Rebuild the style-tweak CSS and let ReaderTypeset apply it immediately.
-- This also removes the injected CSS immediately when the image is removed.
function PaperBG:refreshBookCSSBackgroundOverride()
    local style_tweak = self.ui and self.ui.styletweak
    if style_tweak and type(style_tweak.updateCssText) == "function" then
        local ok, err = pcall(style_tweak.updateCssText, style_tweak, true)
        if not ok then
            logger.warn("PaperBG: could not refresh EPUB background CSS:", err)
            return false
        end
    end
    return true
end

-- KOReader's call cache gives each document its own drawCurrentView, which
-- "light draws" (plain blit) on unchanged pages, bypassing the class method.
-- So the tint wraps the instance method instead.
function PaperBG:unregisterWarmLightDocument()
    local document = self._paperbg_warm_document
    local original = document and rawget(document, "_paperbg_original_drawCurrentView")
    if original then
        rawset(document, "drawCurrentView", original)
        rawset(document, "_paperbg_original_drawCurrentView", nil)
    end
    self._paperbg_warm_document = nil
end

function PaperBG:registerWarmLightDocument(document)
    if not HAS_COLOR or not document then return end
    if self._paperbg_warm_document and self._paperbg_warm_document ~= document then
        self:unregisterWarmLightDocument()
    end
    self._paperbg_warm_document = document
    if rawget(document, "_paperbg_original_drawCurrentView") then return end

    local original = document.drawCurrentView
    if type(original) ~= "function" then return end
    local plugin = self
    rawset(document, "_paperbg_original_drawCurrentView", original)
    rawset(document, "drawCurrentView", function(doc, target, x, y, rect, ...)
        local result = original(doc, target, x, y, rect, ...)
        if cfg.warm_light and cfg.warmth > 0 and rect then
            local ok, err = pcall(plugin.applyWarmLightToReader, plugin, target, x, y, rect)
            if not ok and not PaperBG._reader_warm_light_failed_warned then
                logger.warn("PaperBG: could not apply Warm light to reader page:", err)
                PaperBG._reader_warm_light_failed_warned = true
            end
        end
        return result
    end)
end

-- The overlay is applied after crengine paints the page into the target, not
-- to CreDocument.buffer. Cached page pixels therefore remain untouched and
-- page turns cannot accumulate the tint or alter the stored document buffer.
function PaperBG:applyWarmLightToReader(target, x, y, rect)
    if not rect then return end
    applyWarmTint(target, x, y, rect.w, rect.h)
end

-- ReaderRolling reads per-document settings before the normal reader-ready
-- notification. KOReader's known working background-image user patch applies
-- its image immediately after this method, so PaperBG follows that same timing.
-- Keep instances in a weak-key/weak-value table: ReaderRolling is a module-level
-- class, while each ReaderUI gets its own PaperBG instance.
function PaperBG:installReaderRollingReadSettingsHook()
    local instances = ReaderRolling._paperbg_instances
    if not instances then
        instances = setmetatable({}, { __mode = "kv" })
        ReaderRolling._paperbg_instances = instances
    end
    instances[self.ui] = self

    if not ReaderRolling._paperbg_read_settings_hook then
        local original_onReadSettings = ReaderRolling.onReadSettings
        ReaderRolling._paperbg_original_onReadSettings = original_onReadSettings
        ReaderRolling.onReadSettings = function(reader_rolling, config, ...)
            original_onReadSettings(reader_rolling, config, ...)

            local current_instances = ReaderRolling._paperbg_instances
            local plugin = current_instances and reader_rolling.ui
                and current_instances[reader_rolling.ui]
            if plugin then
                -- Apply at the same lifecycle point as KOReader's proven
                -- per-book background-image user patch.
                plugin:registerWarmLightDocument(reader_rolling.ui and reader_rolling.ui.document)
                if plugin:getImagePath() then
                    logger.dbg("PaperBG: applying background from ReaderRolling:onReadSettings")
                    plugin:applySavedBackground(false, false, true)
                end
            end
        end
        ReaderRolling._paperbg_read_settings_hook = true
    end
end

function PaperBG:install()
    if not self.ui or not self.ui.document then return end
    self:installStyleTweakCssHook()
    self:installReaderRollingReadSettingsHook()
    self:installReaderMenuHook()
    self:installReaderConfigMenuHook()
    self:registerWarmLightDocument(self.ui.document)
end

function PaperBG:getConfiguredImagePath()
    local path = G_reader_settings:readSetting(SETTING_IMAGE)
    if type(path) == "string" and path ~= "" then
        return path
    end
    return nil
end

function PaperBG:getImagePath()
    -- When explicitly enabled, the bundled smartphone-style image takes
    -- priority. Turning it off restores any manually selected background.
    if HAS_COLOR and color_style_image_enabled
        and COLOR_STYLE_IMAGE_PATH
        and lfs.attributes(COLOR_STYLE_IMAGE_PATH, "mode") == "file" then
        return COLOR_STYLE_IMAGE_PATH
    end

    local path = self:getConfiguredImagePath()
    if path and lfs.attributes(path, "mode") == "file" then
        return path
    end
    return nil
end

function PaperBG:getStartDirectory(configured_path)
    local current_dir = getParentDirectory(configured_path or self:getConfiguredImagePath())
    if current_dir and lfs.attributes(current_dir, "mode") == "directory" then
        return current_dir
    end
    local home_dir = G_reader_settings:readSetting("home_dir") or Device.home_dir
    if home_dir and lfs.attributes(home_dir, "mode") == "directory" then
        return home_dir
    end
    return "/"
end

function PaperBG:markReaderDirty()
    UIManager:setDirty("all", "full")
end

-- This is the same buffer lifecycle used by CreDocument:updateColorRendering:
-- free the cached page buffer and let the next draw allocate a fresh one.
function PaperBG:invalidateDocumentBuffer(document)
    document = document or (self.ui and self.ui.document)
    if not document then return end
    local buffer = document.buffer
    if buffer then
        document.buffer = nil
        safeFree(buffer)
    end
end

function PaperBG:prepareBackgroundImage(source_path, invert_image)
    local screen_w, screen_h = Screen:getWidth(), Screen:getHeight()
    if not screen_w or not screen_h or screen_w <= 0 or screen_h <= 0 then
        return nil, "invalid screen dimensions"
    end

    local attrs = lfs.attributes(source_path)
    if not attrs or attrs.mode ~= "file" then
        return nil, "source image is unavailable"
    end

    local cache_key = table.concat({
        "paperbg-cache-v19",
        source_path,
        tostring(attrs.size or 0),
        tostring(attrs.modification or 0),
        tostring(screen_w), tostring(screen_h),
        HAS_COLOR and "color" or "bw",
        tostring(cfg.opacity), tostring(cfg.blur),
        invert_image and "negative" or "normal",
    }, "\0")

    local cache_dir, cache_dir_error = ensurePaperBGCacheDirectory()
    if not cache_dir then
        return nil, cache_dir_error or "could not create PaperBG cache directory"
    end

    -- Use lossless PNG on both color and monochrome devices. This preserves
    -- subtle grayscale gradients and avoids JPEG artifacts in e-ink backgrounds.
    local cache_path = string.format("%s/paperbg_v19_%dx%d_%s.png",
        cache_dir, screen_w, screen_h, hashString(cache_key))
    local cached = lfs.attributes(cache_path)
    if cached and cached.mode == "file" and (cached.size or 0) > 0 then
        return cache_path
    elseif cached then
        os.remove(cache_path)
    end

    local image_w, image_h = getImageDimensions(source_path)
    if not image_w or not image_h then
        return nil, "could not read the image dimensions from its header"
    end

    -- Cover, not stretch: keep aspect ratio and crop the excess centrally.
    local scale = math.max(screen_w / image_w, screen_h / image_h)
    local render_w = math.max(screen_w, math.floor(image_w * scale + 0.5))
    local render_h = math.max(screen_h, math.floor(image_h * scale + 0.5))

    local ok_decode, scaled_bb = pcall(RenderImage.renderImageFile, RenderImage,
        source_path, false, render_w, render_h)
    if not ok_decode or not scaled_bb then
        return nil, "could not decode the selected image: " .. tostring(scaled_bb)
    end

    local output_type = HAS_COLOR and Blitbuffer.TYPE_BBRGB32 or Blitbuffer.TYPE_BB8
    local output_bb
    local ok_build, build_error = pcall(function()
        output_bb = Blitbuffer.new(screen_w, screen_h, output_type)
        output_bb:fill(Blitbuffer.COLOR_WHITE)

        local actual_w = scaled_bb:getWidth()
        local actual_h = scaled_bb:getHeight()
        if actual_w < screen_w or actual_h < screen_h then
            error("image decoder returned a smaller bitmap than requested")
        end
        local crop_x = math.floor((actual_w - screen_w) / 2)
        local crop_y = math.floor((actual_h - screen_h) / 2)
        output_bb:blitFrom(scaled_bb, 0, 0, crop_x, crop_y, screen_w, screen_h)
    end)
    safeFree(scaled_bb)
    if not ok_build then
        safeFree(output_bb)
        return nil, "could not fit the image to the screen: " .. tostring(build_error)
    end

    local source_bgr = getBGRMode(getExtension(source_path))
    local ok_process, processed, process_error = pcall(processImagePixels,
        output_bb, cfg.opacity, cfg.blur, 0, invert_image, source_bgr)
    if not ok_process or not processed then
        safeFree(output_bb)
        return nil, "could not process the background image: " .. tostring(process_error or processed)
    end

    local temp_path = cache_path .. ".tmp"
    os.remove(temp_path)
    local ok_write, wrote = pcall(output_bb.writeToFile, output_bb, temp_path, "png")
    safeFree(output_bb)
    if not ok_write or not wrote then
        os.remove(temp_path)
        return nil, "could not write the processed image: " .. tostring(wrote)
    end

    local written = lfs.attributes(temp_path)
    if not written or written.mode ~= "file" or (written.size or 0) <= 0 then
        os.remove(temp_path)
        return nil, "the processed background file is empty"
    end
    local renamed, rename_error = os.rename(temp_path, cache_path)
    if not renamed then
        os.remove(temp_path)
        return nil, "could not finalize the background cache: " .. tostring(rename_error)
    end
    return cache_path
end

function PaperBG:getConfiguredBackgroundColor()
    local color = G_reader_settings:readSetting("cre_background_color")
    if type(color) ~= "number" then
        return 0xFFFFFF
    end
    return color
end

function PaperBG:setDocumentBackground(path, fallback_path, defer_redraw)
    local document = self.ui and self.ui.document
    if not document or type(document.setBackgroundImage) ~= "function" then
        return false, "unsupported"
    end

    local ok, err = pcall(function()
        if type(document.setBackgroundColor) == "function" then
            document:setBackgroundColor(self:getConfiguredBackgroundColor())
        end

        -- crengine's C binding returns no status when a stream or image source
        -- cannot be opened. Install the original file first when its format is
        -- known to be supported. A failed processed-image load then leaves this
        -- valid fallback in place instead of producing a blank page.
        if fallback_path and fallback_path ~= path
            and CRE_FALLBACK_EXTENSIONS[getExtension(fallback_path)]
            and lfs.attributes(fallback_path, "mode") == "file" then
            document:setBackgroundImage(fallback_path)
        end
        document:setBackgroundImage(path)
    end)
    if not ok then return false, err end
    document._paperbg_bg_path = path

    self._paperbg_applied_document = document
    -- During normal settings restoration the first page has not been drawn
    -- yet, so we can skip a redundant refresh. If a buffer already exists
    -- (for example on a same-UI document reload), invalidate it as usual.
    if not defer_redraw or document.buffer then
        self:invalidateDocumentBuffer(document)
        self:markReaderDirty()
    end
    return true
end

function PaperBG:setNightModeBackground(defer_redraw)
    local document = self.ui and self.ui.document
    if not document or type(document.setBackgroundImage) ~= "function"
        or type(document.setBackgroundColor) ~= "function" then
        return false, "unsupported"
    end
    local ok, err = pcall(function()
        -- KOReader inverts the page after crengine renders it. A white page
        -- background therefore appears black; no bitmap processing is needed.
        document:setBackgroundImage(nil)
        document:setBackgroundColor(0xFFFFFF)
    end)
    if not ok then return false, err end

    self._paperbg_applied_document = document
    document._paperbg_bg_path = nil
    if not defer_redraw or document.buffer then
        self:invalidateDocumentBuffer(document)
        self:markReaderDirty()
    end
    return true
end

function PaperBG:applySavedBackground(show_message, warn_unsupported, defer_redraw)
    if warn_unsupported == nil then warn_unsupported = show_message end
    local document = self.ui and self.ui.document
    if not document or type(document.setBackgroundImage) ~= "function" then
        if warn_unsupported then
            UIManager:show(InfoMessage:new{
                text = _("Paper Background works with reflowable documents supported by crengine (such as EPUB, HTML and FB2). It cannot change PDF or comic-page backgrounds."),
                timeout = 6,
            })
        end
        return false
    end

    local source_path = self:getImagePath()
    if not source_path then
        local configured_path = self:getConfiguredImagePath()
        if configured_path and show_message then
            UIManager:show(InfoMessage:new{
                text = _("The selected background image cannot be found on this device.") .. "\n" .. configured_path,
                timeout = 8,
            })
        end
        return false
    end

    if Screen.night_mode and cfg.night_mode == NIGHT_MODE_BLACK then
        local ok, err = self:setNightModeBackground(defer_redraw)
        if not ok and show_message then
            UIManager:show(InfoMessage:new{
                text = _("Could not apply the black night background.") .. "\n" .. tostring(err),
                timeout = 6,
            })
        end
        return ok
    end

    -- On day mode, install a CRengine-readable original as fallback inside the
    -- same native update as the processed image. This avoids two buffer frees
    -- and two full-screen repaints when a book is opened or settings change.
    local fallback_path = not Screen.night_mode
        and CRE_FALLBACK_EXTENSIONS[getExtension(source_path)] and source_path or nil

    local invert_image = Screen.night_mode and cfg.night_mode == NIGHT_MODE_INVERT
    local prepare_ok, prepared_path, prepare_error = pcall(
        self.prepareBackgroundImage, self, source_path, invert_image)
    if not prepare_ok then
        prepare_error = prepared_path
        prepared_path = nil
    end
    if not prepared_path then
        logger.warn("PaperBG: background preparation failed:", prepare_error)
        if show_message then
            UIManager:show(InfoMessage:new{
                text = _("Could not prepare the background image.") .. "\n" .. tostring(prepare_error),
                timeout = 8,
            })
        end
        return false
    end

    local ok, err = self:setDocumentBackground(prepared_path, fallback_path, defer_redraw)
    if not ok then
        logger.warn("PaperBG: setBackgroundImage failed:", err)
        if show_message then
            UIManager:show(InfoMessage:new{
                text = err == "unsupported"
                    and _("Paper Background requires a crengine-based reflowable document.")
                    or (_("Could not apply the background image.") .. "\n" .. tostring(err)),
                timeout = 8,
            })
        end
        return false
    end

    logger.dbg("PaperBG: applied background", prepared_path)
    return true
end

function PaperBG:setWarmLight(enabled, touchmenu_instance)
    if not HAS_COLOR then return end
    cfg.warm_light = enabled == true
    saveSettings()
    if touchmenu_instance then touchmenu_instance:updateItems() end
    self:markMenuDirty()
    self:markReaderDirty()
end

function PaperBG:setBookCSSBackgroundOverride(enabled, touchmenu_instance)
    cfg.override_book_backgrounds = enabled == true
    saveSettings()
    self:refreshBookCSSBackgroundOverride()
    if touchmenu_instance then touchmenu_instance:updateItems() end
end

function PaperBG:setValue(key, value, touchmenu_instance)
    local limits = LIMITS[key]
    if not limits then return end
    cfg[key] = clamp(value, limits[1], limits[2], DEFAULTS[key])
    if key == "warmth" and not HAS_COLOR then cfg.warmth = 0 end
    saveSettings()
    if key == "warmth" then
        self:markReaderDirty()
    else
        self:applySavedBackground(false)
    end
    if touchmenu_instance then touchmenu_instance:updateItems() end
    self:markMenuDirty()
end

function PaperBG:setNightModeStyle(style, touchmenu_instance)
    if style ~= NIGHT_MODE_BLACK and style ~= NIGHT_MODE_INVERT then return end
    if cfg.night_mode == style then return end
    cfg.night_mode = style
    saveSettings()
    self:applySavedBackground(false)
    if touchmenu_instance then touchmenu_instance:updateItems() end
end

function PaperBG:showSpin(touchmenu_instance, key, title, step, hold)
    local limits = LIMITS[key]
    UIManager:show(SpinWidget:new{
        title_text = title,
        value = cfg[key],
        value_min = limits[1],
        value_max = limits[2],
        value_step = step,
        value_hold_step = hold,
        default_value = DEFAULTS[key],
        ok_text = _("Set"),
        callback = function(spin)
            self:setValue(key, spin.value, touchmenu_instance)
        end,
    })
end

function PaperBG:chooseImage(touchmenu_instance)
    local configured_path = self:getConfiguredImagePath()
    UIManager:show(PathChooser:new{
        title = _("Choose a background image"),
        height = Screen:getHeight(),
        path = self:getStartDirectory(configured_path),
        select_directory = false,
        select_file = true,
        file_filter = function(filename)
            return isSupportedImage(filename)
        end,
        onConfirm = function(path)
            if lfs.attributes(path, "mode") ~= "file" then
                UIManager:show(InfoMessage:new{
                    text = _("The selected image file is no longer available."),
                    timeout = 4,
                })
                return
            end
            G_reader_settings:saveSetting(SETTING_IMAGE, path)
            G_reader_settings:flush()
            -- Choosing a custom image explicitly switches off the bundled
            -- smartphone style; the selected image then becomes active.
            if color_style_image_enabled then
                color_style_image_enabled = false
                settings:saveSetting("color_style_image_enabled", false)
                settings:flush()
            end
            self:refreshBookCSSBackgroundOverride()
            self:applySavedBackground(true, true)
            if touchmenu_instance then touchmenu_instance:updateItems() end
            self:markMenuDirty()
        end,
    })
end

function PaperBG:restoreDefaultBackground()
    local document = self.ui and self.ui.document
    if not document or type(document.setBackgroundImage) ~= "function" then
        return false, "unsupported"
    end

    local default_path = G_reader_settings:readSetting("cre_background_image")
    if default_path == "" then default_path = nil end
    local ok, err = pcall(function()
        document:setBackgroundImage(default_path)
        if type(document.setBackgroundColor) == "function" then
            document:setBackgroundColor(self:getConfiguredBackgroundColor())
        end
    end)
    if not ok then return false, err end

    self:invalidateDocumentBuffer(document)
    self:markReaderDirty()
    document._paperbg_bg_path = nil
    return true
end

function PaperBG:setColorStyleImageEnabled(enabled, touchmenu_instance)
    if not HAS_COLOR then return end
    enabled = enabled == true

    if enabled and (not COLOR_STYLE_IMAGE_PATH
        or lfs.attributes(COLOR_STYLE_IMAGE_PATH, "mode") ~= "file") then
        UIManager:show(InfoMessage:new{
            text = T(_("Place %1 in the PaperDots plugin folder to use this background."),
                "smartphone_custom_style.jpg"),
            timeout = 7,
        })
        return
    end

    color_style_image_enabled = enabled
    settings:saveSetting("color_style_image_enabled", color_style_image_enabled)
    settings:flush()
    self:refreshBookCSSBackgroundOverride()

    -- If switching off reveals a user-selected image, reapply it. Otherwise
    -- restore KOReader's configured document background rather than leaving
    -- the previously rendered smartphone-style image on the page.
    local configured_path = self:getConfiguredImagePath()
    local has_configured_image = configured_path
        and lfs.attributes(configured_path, "mode") == "file"
    if enabled or has_configured_image then
        self:applySavedBackground(true, true)
    else
        local ok, err = self:restoreDefaultBackground()
        if not ok and err ~= "unsupported" then
            UIManager:show(InfoMessage:new{
                text = _("Could not restore the default document background.") .. "\n" .. tostring(err),
                timeout = 6,
            })
        end
    end

    if touchmenu_instance then touchmenu_instance:updateItems() end
    self:markMenuDirty()
end

function PaperBG:removeImage(touchmenu_instance)
    -- Remove both the user-selected image and any legacy color-only selection.
    G_reader_settings:saveSetting(SETTING_IMAGE, "")
    G_reader_settings:saveSetting(LEGACY_SETTING_COLOR_IMAGE, "")
    G_reader_settings:flush()

    -- The single Remove action also turns off the optional bundled image.
    color_style_image_enabled = false
    settings:saveSetting("color_style_image_enabled", false)
    settings:flush()

    self:refreshBookCSSBackgroundOverride()

    local ok, err = self:restoreDefaultBackground()
    if not ok and err ~= "unsupported" then
        UIManager:show(InfoMessage:new{
            text = _("Could not restore the default document background.") .. "\n" .. tostring(err),
            timeout = 6,
        })
    end

    if touchmenu_instance then touchmenu_instance:updateItems() end
    self:markMenuDirty()
end

function PaperBG:scheduleApply(show_message)
    if not self._reader_ready_apply then
        self._reader_ready_apply = function()
            if self.ui and self.ui.document
                and self._paperbg_applied_document ~= self.ui.document then
                self:applySavedBackground(show_message, false)
            end
        end
    end
    UIManager:unschedule(self._reader_ready_apply)
    UIManager:nextTick(self._reader_ready_apply)
end

function PaperBG:onReaderReady()
    self:installReaderMenuHook()
    self:installReaderConfigMenuHook()
    self:registerWarmLightDocument(self.ui and self.ui.document)
    -- Normally ReaderTypeset has already requested our appended CSS during
    -- onReadSettings. If module initialization order prevented that, apply it
    -- once now rather than leaving EPUB backgrounds above the PaperBG image.
    if self:shouldOverrideBookCSSBackgrounds() and not self._paperbg_css_injected then
        self:refreshBookCSSBackgroundOverride()
    end
    self:scheduleApply(false)
end

function PaperBG:onCloseDocument()
    self._paperbg_applied_document = nil
    if self._reader_ready_apply then UIManager:unschedule(self._reader_ready_apply) end
    if self._night_mode_refresh then UIManager:unschedule(self._night_mode_refresh) end
    if self._rotation_refresh then UIManager:unschedule(self._rotation_refresh) end
    self:uninstallReaderMenuHook()
    self:restoreDecoratedBottomMenu()
    local config_instances = ConfigDialog._paperbg_instances
    if config_instances then config_instances[self.ui] = nil end
    self:unregisterWarmLightDocument()
end

function PaperBG:scheduleNightModeRefresh()
    if not self._night_mode_refresh then
        self._night_mode_refresh = function()
            if self.ui and self.ui.document then
                self:applySavedBackground(false)
            end
        end
    end
    UIManager:unschedule(self._night_mode_refresh)
    UIManager:nextTick(self._night_mode_refresh)
end

function PaperBG:onToggleNightMode()
    self:scheduleNightModeRefresh()
end

function PaperBG:onSetNightMode()
    self:scheduleNightModeRefresh()
end

function PaperBG:onSetRotationMode()
    if not self._rotation_refresh then
        self._rotation_refresh = function()
            if self.ui and self.ui.document then
                self:applySavedBackground(false)
            end
        end
    end
    UIManager:unschedule(self._rotation_refresh)
    UIManager:nextTick(self._rotation_refresh)
end

function PaperBG:addToMainMenu(menu_items)
    local items = {
        {
            text = _("Choose background image"),
            help_text = _("Choose an image to cover one screen. The image is centered and cropped without stretching."),
            callback = function(touchmenu_instance)
                self:chooseImage(touchmenu_instance)
            end,
        },
        {
            text_func = function()
                local label = cfg.night_mode == NIGHT_MODE_BLACK and _("Force black") or _("Invert image")
                return T(_("Night mode: %1"), label)
            end,
            help_text = _("Force black hides the image and uses a black page. Invert image keeps the background and uses its cached negative; KOReader handles the text normally."),
            sub_item_table = {
                {
                    text = _("Force black background"),
                    radio = true,
                    checked_func = function() return cfg.night_mode == NIGHT_MODE_BLACK end,
                    callback = function(touchmenu_instance)
                        self:setNightModeStyle(NIGHT_MODE_BLACK, touchmenu_instance)
                    end,
                },
                {
                    text = _("Invert image normally"),
                    radio = true,
                    checked_func = function() return cfg.night_mode == NIGHT_MODE_INVERT end,
                    callback = function(touchmenu_instance)
                        self:setNightModeStyle(NIGHT_MODE_INVERT, touchmenu_instance)
                    end,
                },
            },
        },
        {
            text_func = function() return T(_("Image opacity: %1%"), cfg.opacity) end,
            help_text = _("Lower values fade the image toward white paper. 100% keeps the original image."),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self:showSpin(touchmenu_instance, "opacity", _("Image opacity (%)"), 5, 10)
            end,
        },
        {
            text_func = function() return T(_("Image blur: %1 px"), cfg.blur) end,
            help_text = _("Softens the background image. 0 disables blur. Processing is cached and is not repeated while turning pages."),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self:showSpin(touchmenu_instance, "blur", _("Blur radius (px)"), 1, 2)
            end,
        },
    }

    if HAS_COLOR then
        table.insert(items, 2, {
            text = _("Use smartphone-style background"),
            help_text = _("Use smartphone_custom_style.jpg from the PaperDots plugin folder. This option is off by default. It temporarily takes priority over a manually selected image; choosing a custom image turns this option off."),
            checked_func = function() return color_style_image_enabled end,
            callback = function(touchmenu_instance)
                self:setColorStyleImageEnabled(not color_style_image_enabled, touchmenu_instance)
            end,
        })
    end

    items[#items + 1] = {
        text = _("Remove EPUB CSS backgrounds"),
        help_text = _("Makes CSS backgrounds transparent and removes CSS background images on all book elements, so the PaperBG image can show through. Normal inline images remain visible, but colored boxes, table fills and decorative CSS backgrounds may disappear. Applies only while a PaperBG image is selected."),
        checked_func = function() return cfg.override_book_backgrounds end,
        enabled_func = function() return self:getImagePath() ~= nil end,
        callback = function(touchmenu_instance)
            self:setBookCSSBackgroundOverride(not cfg.override_book_backgrounds, touchmenu_instance)
        end,
    }

    if HAS_COLOR then
        items[#items + 1] = {
            text_func = function() return T(_("Warm light intensity: %1%"), cfg.warmth) end,
            help_text = _("Controls the strength of Warm light on the reader page and reader menus. It works independently of the background image."),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self:showSpin(touchmenu_instance, "warmth", _("Warm light intensity (%)"), 5, 10)
            end,
        }
        items[#items + 1] = {
            text = _("Warm light"),
            help_text = _("Applies the warm tint to the reader page and both reader menus. It works even when no background image is selected."),
            checked_func = function() return cfg.warm_light end,
            callback = function(touchmenu_instance)
                self:setWarmLight(not cfg.warm_light, touchmenu_instance)
            end,
        }
    end

    items[#items + 1] = {
        text = _("Remove background image"),
        enabled_func = function()
            local legacy_color_path = G_reader_settings:readSetting(LEGACY_SETTING_COLOR_IMAGE)
            return self:getImagePath() ~= nil
                or self:getConfiguredImagePath() ~= nil
                or color_style_image_enabled
                or (type(legacy_color_path) == "string" and legacy_color_path ~= "")
        end,
        callback = function(touchmenu_instance)
            self:removeImage(touchmenu_instance)
        end,
    }

    menu_items.paperbg = {
        sorting_hint = "typeset",
        text = _("Paper background"),
        checked_func = function() return self:getImagePath() ~= nil end,
        sub_item_table = items,
    }
end

PaperBG.hasColorScreen = HAS_COLOR

return PaperBG
