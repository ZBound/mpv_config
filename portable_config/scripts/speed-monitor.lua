-- speed-monitor.lua
-- 使用 mp.set_osd_ass() 在右上角显示网络速度（基于 cache-speed）。
-- 默认不绑定快捷键，请在 input.conf 中自行绑定：
--   KEY script-message toggle_net_speed

local mp      = require("mp")
local assdraw = require("mp.assdraw")
local options = require("mp.options")
local utils   = require("mp.utils")

-----------------------------------------------------------------------------
-- 读取配置项（从 speed-monitor.conf 文件中）
-----------------------------------------------------------------------------
local opts = {
    state_file           = "~~/script-opts/speed-monitor-state.txt",  -- 状态保存文件路径
    refresh_interval     = 0.5,    -- 刷新间隔（秒）
    margin_right         = 20,     -- 右上角距离右边界的边距（像素）
    margin_top           = 20,     -- 右上角距离上边界的边距（像素）
    font_percentage      = 3,      -- 字体大小（占窗口高度的百分比）
    text_color           = "FFFFFF", -- 文字颜色（ASS格式，无需#号）
    outline_color        = "000000", -- 描边颜色（ASS格式，无需#号）
    outline_size         = 2,      -- 描边宽度（像素）
    min_window_width     = 320,    -- 最小窗口宽度（像素）
    min_window_height    = 240,    -- 最小窗口高度（像素）
    default_show_overlay = false,  -- 默认是否显示网速（true 显示，false 隐藏）
    fade_duration        = 3,      -- 渐隐效果持续时间（秒），缓存完成后文字将逐渐变为固定透明度
    fade_target_alpha    = 128     -- 渐隐结束后的固定透明度（0~255），0 为完全不透明，255 为全透明
}
options.read_options(opts, "speed-monitor")  -- 读取用户配置

-----------------------------------------------------------------------------
-- 脚本变量
-----------------------------------------------------------------------------
local show_overlay = opts.default_show_overlay
local speed_timer  = nil
local fade_start_time = nil  -- 渐隐开始时间
local osd = mp.create_osd_overlay("ass-events")
local is_windows = package.config:sub(1, 1) == "\\"

local function clear_osd()
    osd:remove()
end

-----------------------------------------------------------------------------
-- 路径处理工具
-----------------------------------------------------------------------------
local function expand_path(path)
    return mp.command_native({"expand-path", path})
end

local function ensure_dir_exists(file_path)
    local dir = utils.split_path(file_path)
    if not dir or dir == "" then return end
    local dir_info = utils.file_info(dir)
    if not dir_info or not dir_info.is_dir then
        if is_windows then
            mp.command_native({
                name = "subprocess",
                args = {"cmd", "/c", "mkdir", dir:gsub("/", "\\")},
                playback_only = false,
            })
        else
            mp.command_native({
                name = "subprocess",
                args = {"mkdir", "-p", dir},
                playback_only = false,
            })
        end
    end
end

-----------------------------------------------------------------------------
-- 状态管理
-----------------------------------------------------------------------------
local function load_state()
    local expanded_path = expand_path(opts.state_file)
    local file = io.open(expanded_path, "r")
    if file then
        local content = file:read("*all"):gsub("%s+", "")
        file:close()
        show_overlay = content == "1"
    else
        show_overlay = opts.default_show_overlay
    end
end

local function save_state()
    local expanded_path = expand_path(opts.state_file)
    ensure_dir_exists(expanded_path)
    local file, err = io.open(expanded_path, "w")
    if file then
        file:write(show_overlay and "1" or "0")
        file:close()
    else
        mp.msg.warn("保存状态失败: " .. (err or "未知错误"))
    end
end

-----------------------------------------------------------------------------
-- 网速逻辑
-----------------------------------------------------------------------------
local function is_network_stream()
    return mp.get_property_native("demuxer-via-network") == true
end

local function get_speed_bps()
    if not is_network_stream() then return 0 end
    local s = mp.get_property_number("cache-speed", 0)
    return s > 0 and s or 0
end

local speed_units = {
    {div = 1024*1024, suffix = "MB/s"},
    {div = 1024,      suffix = "KB/s"}
}

local function format_speed(bps)
    if bps == 0 then return "0 KB/s" end
    for _, unit in ipairs(speed_units) do
        if bps >= unit.div then
            return string.format("%.1f %s", bps/unit.div, unit.suffix)
        end
    end
    return string.format("%.0f B/s", bps)
end

-----------------------------------------------------------------------------
-- OSD 渲染
-----------------------------------------------------------------------------
local function redraw_ass()
    if not show_overlay or mp.get_property("idle-active") == "yes" then
        clear_osd()
        return
    end

    local dim = mp.get_property_native("osd-dimensions")
    if not dim or dim.w < opts.min_window_width or dim.h < opts.min_window_height then
        clear_osd()
        return
    end

    local font_size = math.max(12, math.floor(dim.h * (opts.font_percentage / 100)))
    local cache_state = mp.get_property_native("demuxer-cache-state")
    local display_text = ""
    local fade_alpha = nil
    local fade_done = false

    -- 当缓存完成时（cache_state.eof 为 true）进入渐隐逻辑，否则重置渐隐计时器
    if cache_state and cache_state.eof then
        if not fade_start_time then
            fade_start_time = mp.get_time()
        end
        local elapsed = mp.get_time() - fade_start_time
        fade_done = elapsed >= opts.fade_duration
        local alpha_val = not fade_done and math.floor((elapsed / opts.fade_duration) * opts.fade_target_alpha) or opts.fade_target_alpha
        fade_alpha = string.format("%02X", math.min(alpha_val, 255))
        display_text = "已缓存完成"
    else
        fade_start_time = nil
        if not is_network_stream() then
            display_text = "0 KB/s"
        else
            display_text = format_speed(get_speed_bps())
        end
    end

    local ass = assdraw.ass_new()
    ass:new_event()
    if fade_alpha then
        -- 同时设置文字和描边的透明度，\1a 用于文字透明度，\3a 用于描边透明度
        ass:append(("{\\an9\\pos(%d,%d)\\1c&H%s&\\1a&H%s&\\3c&H%s&\\3a&H%s&\\bord%d\\fs%d}"):format(
            dim.w - opts.margin_right,
            opts.margin_top,
            opts.text_color,
            fade_alpha,
            opts.outline_color,
            fade_alpha,
            opts.outline_size,
            font_size
        ))
    else
        ass:append(("{\\an9\\pos(%d,%d)\\1c&H%s&\\3c&H%s&\\bord%d\\fs%d}"):format(
            dim.w - opts.margin_right,
            opts.margin_top,
            opts.text_color,
            opts.outline_color,
            opts.outline_size,
            font_size
        ))
    end
    ass:append(display_text)
    osd.res_x = dim.w
    osd.res_y = dim.h
    osd.data = ass.text
    osd:update()

    -- 缓存完成且渐隐结束后停止定时器，避免余下播放时长持续空转重绘
    if fade_done and speed_timer then
        speed_timer:kill()
        speed_timer = nil
    end
end

-----------------------------------------------------------------------------
-- 事件处理
-----------------------------------------------------------------------------
local function update_loop()
    redraw_ass()
end

local function start_timer()
    if speed_timer then speed_timer:kill() end
    if show_overlay and is_network_stream() then
        speed_timer = mp.add_periodic_timer(opts.refresh_interval, update_loop)
        update_loop()
    else
        speed_timer = nil
        clear_osd()
    end
end

local function on_file_loaded()
    -- 每次加载新文件时重置渐隐计时器
    fade_start_time = nil
    start_timer()
end

mp.register_script_message("toggle_net_speed", function()
    show_overlay = not show_overlay
    mp.msg.info("网络速度显示: " .. (show_overlay and "ON" or "OFF"))
    fade_start_time = nil
    start_timer()
    save_state()
end)

mp.register_event("file-loaded", on_file_loaded)
mp.register_event("seek", function()
    if show_overlay and is_network_stream() and not speed_timer then
        fade_start_time = nil
        start_timer()
    end
end)
mp.register_event("end-file", function()
    if speed_timer then
        speed_timer:kill()
        speed_timer = nil
    end
    clear_osd()
end)
mp.register_event("shutdown", save_state)

-- 初始化
load_state()
if is_network_stream() then
    on_file_loaded()
end
