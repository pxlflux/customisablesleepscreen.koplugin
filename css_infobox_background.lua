-- Builds the background widget (cover, image, or solid colour) and dimming overlay.

local _plugin_dir = (debug.getinfo(1, "S").source:match("^@(.+)/[^/]+$") or ".") .. "/"

local ffi            = require("ffi")
local Blitbuffer     = require("ffi/blitbuffer")
local util           = require("util")
local Device         = require("device")
local RenderImage    = require("ui/renderimage")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget    = require("ui/widget/imagewidget")

local render     = require("css_infobox_render")
local getSetting = render.getSetting

require("random")

local Screen = Device.screen

local COVER_EXCLUDE_KEY = "customisable_ss_exclude_cover"

local function isCoverExcluded(ui, book_data)
    if ui and ui.doc_settings then
        return ui.doc_settings:isTrue(COVER_EXCLUDE_KEY)
    end
    if book_data then
        return book_data.exclude_cover == true
    end
    return false
end

-- True when the book's sections (book, chapter, its highlights) should be hidden
-- too, i.e. the book is cover-excluded and the global option is switched on.
local function isBookInfoHidden(ui, book_data)
    if getSetting("EXCLUDED_HIDE_BOOK_INFO") ~= true then return false end
    return isCoverExcluded(ui, book_data)
end

-- Blitbuffer lifetime tracking

local _active_blitbuffers = {}

local _last_built_bb = nil

local function trackBB(bb)
    if bb then table.insert(_active_blitbuffers, bb) end
    return bb
end

local function freeTrackedBBs()
    _last_built_bb = nil
    for _, bb in ipairs(_active_blitbuffers) do
        if bb and bb.free then pcall(bb.free, bb) end
    end
    _active_blitbuffers = {}
end

local function beginTrackingScope()
    local saved = _active_blitbuffers
    _active_blitbuffers = {}
    return saved
end

local function endTrackingScope(saved)
    freeTrackedBBs()
    _active_blitbuffers = saved
end

-- Image scaling & rendering

local function scaleImageToFit(bb, target_w, target_h, stretch, fill_color, align)
    if not bb then return nil end
    local src_w, src_h = bb:getWidth(), bb:getHeight()
    if src_w <= 0 or src_h <= 0 then
        if bb.free then pcall(bb.free, bb) end
        return nil
    end

    if src_w == target_w and src_h == target_h then
        return trackBB(bb)
    end

    local final_bb

    if stretch then
        final_bb = RenderImage:scaleBlitBuffer(bb, target_w, target_h, true)
    else
        local scale    = math.min(target_w / src_w, target_h / src_h)
        local scaled_w = math.floor(src_w * scale)
        local scaled_h = math.floor(src_h * scale)
        local scaled   = RenderImage:scaleBlitBuffer(bb, scaled_w, scaled_h, false)

        fill_color = fill_color or "#000000"
        if fill_color == "black" then fill_color = "#000000" end
        if fill_color == "white" then fill_color = "#ffffff" end
        local r = tonumber(fill_color:sub(2, 3), 16) or 0
        local g = tonumber(fill_color:sub(4, 5), 16) or 0
        local b = tonumber(fill_color:sub(6, 7), 16) or 0
        local tiny_bb = Blitbuffer.new(1, 1, Blitbuffer.TYPE_BBRGB24)
        local color = ffi.new("ColorRGB24", r, g, b)
        tiny_bb:setPixel(0, 0, color)
        local canvas = RenderImage:scaleBlitBuffer(tiny_bb, target_w, target_h, true)
        tiny_bb:free()

        local x_off
        if align == "left" then
            x_off = 0
        elseif align == "right" then
            x_off = target_w - scaled_w
        else
            x_off = math.floor((target_w - scaled_w) / 2)
        end
        local y_off = math.floor((target_h - scaled_h) / 2)
        canvas:blitFrom(scaled, x_off, y_off, 0, 0, scaled_w, scaled_h)
        if scaled ~= bb and scaled.free then pcall(scaled.free, scaled) end
        final_bb = canvas
    end

    if final_bb ~= bb and bb.free then pcall(bb.free, bb) end
    return trackBB(final_bb)
end

local function renderImageFileAsBackground(filepath, screen_size, fit_keys)
    local ok, image_bb = pcall(function()
        return RenderImage:renderImageFile(filepath, screen_size.w, screen_size.h)
    end)
    if not (ok and image_bb) then return nil end

    fit_keys = fit_keys or {}
    local stretch    = getSetting(fit_keys.stretch_key or "BG_STRETCH")
    local fill_color = getSetting(fit_keys.fill_key or "BG_COVER_FILL_COLOR")
    local align      = getSetting(fit_keys.align_key or "BG_COVER_ALIGN")
    local scaled_bb  = scaleImageToFit(image_bb, screen_size.w, screen_size.h, stretch, fill_color, align)
    if not scaled_bb then return nil end

    return ImageWidget:new {
        image  = scaled_bb,
        width  = screen_size.w,
        height = screen_size.h,
        alpha  = true,
    }
end

local function buildBackground(ui)
    if not (ui and ui.document) then return nil end
    local screen_size = Screen:getSize()
    local ok, cover_bb = pcall(function()
        if ui.document.getCoverPageImage then
            local ok2, img = pcall(ui.document.getCoverPageImage, ui.document)
            if ok2 and img then return img end
        end
        return nil
    end)
    if not (ok and cover_bb) then return nil end
    local stretch    = getSetting("BG_STRETCH")
    local fill_color = getSetting("BG_COVER_FILL_COLOR")
    local align      = getSetting("BG_COVER_ALIGN")
    local scaled_bb  = scaleImageToFit(cover_bb, screen_size.w, screen_size.h, stretch, fill_color, align)
    if not scaled_bb then return nil end
    return ImageWidget:new {
        image  = scaled_bb,
        width  = screen_size.w,
        height = screen_size.h,
        alpha  = true,
    }
end

-- Folder image picking

local function isValidImageFile(filepath)
    local f = io.open(filepath, "rb")
    if not f then return false end
    local header = f:read(64)
    f:close()
    if not header or #header < 2 then return false end
    if header:sub(1, 2) == "\xFF\xD8" then return true end
    if header:sub(1, 4) == "\x89PNG"  then return true end
    if header:sub(1, 4) == "RIFF" then
        if header:find("ANIM", 1, true) then return false end
        return true
    end
    return false
end

local function getRandomImageFromFolder(folder, fit_keys)
    if not folder or folder == "" then return nil end
    folder = folder:gsub("/$", "")

    local screen_size  = Screen:getSize()
    local valid_images = {}

    util.findFiles(folder, function(filepath, filename)
        local lower = filename:lower()
        if (lower:match("%.png$") or lower:match("%.jpg$") or lower:match("%.jpeg$") or lower:match("%.webp$"))
           and isValidImageFile(filepath) then
            valid_images[#valid_images + 1] = filepath
        end
    end, false)

    if #valid_images == 0 then return nil end

    local is_landscape = screen_size.w > screen_size.h
    if is_landscape then
        local landscape_images = {}
        for _, fp in ipairs(valid_images) do
            if fp:lower():match("%.landscape%.") then
                landscape_images[#landscape_images + 1] = fp
            end
        end
        if #landscape_images > 0 then valid_images = landscape_images end
    else
        local portrait_images = {}
        for _, fp in ipairs(valid_images) do
            if not fp:lower():match("%.landscape%.") then
                portrait_images[#portrait_images + 1] = fp
            end
        end
        if #portrait_images > 0 then valid_images = portrait_images end
    end

    local tried = {}
    for _ = 1, math.min(3, #valid_images) do
        local idx
        repeat
            idx = math.random(#valid_images)
        until not tried[idx]
        tried[idx] = true

        local random_file = valid_images[idx]
        local widget = renderImageFileAsBackground(random_file, screen_size, fit_keys)
        if widget then return widget end
    end

    return nil
end

-- Background type renderers

local function renderSolidBackground(screen_size, color_key)
    local solid_color = getSetting(color_key or "BG_SOLID_COLOR")
    local r = tonumber(solid_color:sub(2, 3), 16) or 44
    local g = tonumber(solid_color:sub(4, 5), 16) or 62
    local b = tonumber(solid_color:sub(6, 7), 16) or 80
    local tiny_bb = Blitbuffer.new(1, 1, Blitbuffer.TYPE_BBRGB24)
    local color   = ffi.new("ColorRGB24", r, g, b)
    tiny_bb:setPixel(0, 0, color)
    local scaled_bb = trackBB(RenderImage:scaleBlitBuffer(tiny_bb, screen_size.w, screen_size.h, true))
    tiny_bb:free()
    return ImageWidget:new {
        image  = scaled_bb,
        width  = screen_size.w,
        height = screen_size.h,
    }
end

local function renderFolderBackground(_screen_size, folder_key, fit_keys)
    local folder = getSetting(folder_key or "BG_FOLDER")
    if folder and folder:match("^@plugin/") then
        folder = _plugin_dir .. folder:sub(9)
    end
    return getRandomImageFromFolder(folder, fit_keys)
end

local function renderCustomBackground(screen_size, path_key, fit_keys)
    local path = getSetting(path_key or "BG_IMAGE_PATH")
    if not path or path == "" or not util.fileExists(path) or not isValidImageFile(path) then
        return nil
    end
    return renderImageFileAsBackground(path, screen_size, fit_keys)
end

local function renderByType(bg_type, screen_size, keys)
    keys = keys or {}
    local fit_keys = {
        stretch_key = keys.stretch_key,
        fill_key    = keys.fill_key,
        align_key   = keys.align_key,
    }
    if bg_type == "solid"  then return renderSolidBackground(screen_size, keys.color_key) end
    if bg_type == "folder" then return renderFolderBackground(screen_size, keys.folder_key, fit_keys) end
    if bg_type == "custom" then return renderCustomBackground(screen_size, keys.path_key, fit_keys) end
    return nil
end

local function renderExcludedCoverFallback(screen_size)
    return renderByType(getSetting("EXCLUDED_COVER_BG_TYPE"), screen_size)
end

local function renderFileManagerBackground(screen_size)
    return renderByType(getSetting("FM_BG_TYPE"), screen_size, {
        color_key   = "FM_BG_SOLID_COLOR",
        path_key    = "FM_BG_IMAGE_PATH",
        folder_key  = "FM_BG_FOLDER",
        stretch_key = "FM_BG_STRETCH",
        fill_key    = "FM_BG_COVER_FILL_COLOR",
        align_key   = "FM_BG_COVER_ALIGN",
    })
end

-- Entry points

local function renderSleepBackground(ui, book_data)
    local screen_size = Screen:getSize()
    local bg_type     = getSetting("BG_TYPE")

    if bg_type == "transparent" then return nil end

    if bg_type == "solid" then
        return renderSolidBackground(screen_size)
    end

    if bg_type == "folder" then
        return renderFolderBackground(screen_size)
    end

    if bg_type == "custom" then
        return renderCustomBackground(screen_size)
    end

    if isCoverExcluded(ui, book_data) then
        return renderExcludedCoverFallback(screen_size)
    end

    if ui and ui.document then
        return buildBackground(ui)
    end

    if book_data and book_data.cover_path then
        local cover_path = book_data.cover_path
        if util.fileExists(cover_path) then
            local ok, cover_bb = pcall(function()
                local DocumentRegistry = require("document/documentregistry")
                local doc = DocumentRegistry:openDocument(cover_path)
                if not doc then return nil end
                local ok_cover, img = pcall(doc.getCoverPageImage, doc)
                doc:close()
                return ok_cover and img or nil
            end)
            if ok and cover_bb then
                local stretch    = getSetting("BG_STRETCH")
                local fill_color = getSetting("BG_COVER_FILL_COLOR")
                local align      = getSetting("BG_COVER_ALIGN")
                local scaled_bb  = scaleImageToFit(cover_bb, screen_size.w, screen_size.h, stretch, fill_color, align)
                return ImageWidget:new {
                    image  = scaled_bb,
                    width  = screen_size.w,
                    height = screen_size.h,
                    alpha  = true,
                }
            end
        end
    end

    return nil
end

-- Lock screen support: the lock screen reuses the sleep screen's background.

local _kept_sleep_bb  = nil

local function buildBackgroundWidget(ui, book_data)
    local widget = renderSleepBackground(ui, book_data)
    _last_built_bb = widget and widget.image or nil
    return widget
end

local function freeKeptSleepBackground()
    if _kept_sleep_bb then
        pcall(_kept_sleep_bb.free, _kept_sleep_bb)
        _kept_sleep_bb = nil
    end
end

local function keepSleepBackground()
    freeKeptSleepBackground()
    local config = require("css_config")
    local PluginStore = require("css_settings").plugin()
    if not (PluginStore:isTrue(config.SETTINGS.LOCK_ENABLED) and getSetting("LOCK_BG_TYPE") == "sleep") then
        return
    end
    local src = _last_built_bb
    if src and src.copy then
        local ok, copy = pcall(src.copy, src)
        if ok then _kept_sleep_bb = copy end
    end
end

-- Returns a screen-sized buffer the caller owns and frees, or nil if there is no background.

local function getLockBackground(ui, book_data, use_kept)
    local sz = Screen:getSize()
    if use_kept and _kept_sleep_bb
       and _kept_sleep_bb:getWidth() == sz.w and _kept_sleep_bb:getHeight() == sz.h then
        local ok, copy = pcall(_kept_sleep_bb.copy, _kept_sleep_bb)
        if ok and copy then return copy end
    end

    local saved = beginTrackingScope()
    local ok, widget = pcall(renderSleepBackground, ui, book_data)
    local scoped = _active_blitbuffers
    _active_blitbuffers = saved

    local final = ok and widget and widget.image or nil
    for _, bb in ipairs(scoped) do
        if bb ~= final and bb.free then pcall(bb.free, bb) end
    end
    return final
end

local function buildDimmingLayer()
    local screen_size = Screen:getSize()
    local dim_val     = getSetting("BG_DIMMING")

    if dim_val > 0 then

        local dim_color_hex = getSetting("BG_DIMMING_COLOR")
        local r = tonumber(dim_color_hex:sub(2, 3), 16) or 0
        local g = tonumber(dim_color_hex:sub(4, 5), 16) or 0
        local b = tonumber(dim_color_hex:sub(6, 7), 16) or 0

        local tiny_bb = Blitbuffer.new(1, 1, Blitbuffer.TYPE_BBRGB24)
        local color   = ffi.new("ColorRGB24", r, g, b)
        tiny_bb:setPixel(0, 0, color)

        local dim_bb = trackBB(RenderImage:scaleBlitBuffer(tiny_bb, screen_size.w, screen_size.h, true))

        local dim_image = ImageWidget:new {
            image  = dim_bb,
            width  = screen_size.w,
            height = screen_size.h,
        }

        local AlphaContainer = require("ui/widget/container/alphacontainer")
        local dimming_layer = AlphaContainer:new {
            alpha = dim_val / 255,
            dim_image,
        }

        tiny_bb:free()
        return dimming_layer
    else
        return HorizontalSpan:new { width = 0 }
    end
end

return {
    trackBB                    = trackBB,
    freeTrackedBBs             = freeTrackedBBs,
    beginTrackingScope         = beginTrackingScope,
    endTrackingScope           = endTrackingScope,
    scaleImageToFit            = scaleImageToFit,
    buildBackgroundWidget      = buildBackgroundWidget,
    buildDimmingLayer          = buildDimmingLayer,
    isCoverExcluded            = isCoverExcluded,
    isBookInfoHidden           = isBookInfoHidden,
    COVER_EXCLUDE_KEY          = COVER_EXCLUDE_KEY,
    renderFileManagerBackground = renderFileManagerBackground,
    keepSleepBackground        = keepSleepBackground,
    getLockBackground          = getLockBackground,
}
