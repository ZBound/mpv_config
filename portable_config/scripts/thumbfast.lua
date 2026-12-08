-- thumbfast.lua
--
-- High-performance on-the-fly thumbnailer
--
-- Built for easy integration in third-party UIs.

--[[
This Source Code Form is subject to the terms of the Mozilla Public
License, v. 2.0. If a copy of the MPL was not distributed with this
file, You can obtain one at https://mozilla.org/MPL/2.0/.
]]

local options = {
    -- Socket path (leave empty for auto)
    socket = "",

    -- Thumbnail path (leave empty for auto)
    thumbnail = "",

    -- Maximum thumbnail size in pixels (scaled down to fit)
    -- Values are scaled when hidpi is enabled
    max_height = 200,
    max_width = 200,

    -- Overlay id
    overlay_id = 42,

    -- Spawn thumbnailer on file load for faster initial thumbnails
    spawn_first = false,

    -- Close thumbnailer process after an inactivity period in seconds, 0 to disable
    quit_after_inactivity = 0,

    -- Enable on network playback
    network = false,

    -- Only render thumbnails within cached seekable ranges on network streams
    network_cached_only = false,

    -- Skip second exact seek on network streams (keyframe-only)
    network_fast_seek_only = true,

    -- Auto-fallback to keyframe-only fast seek for current session after slow network seeks or stalls
    network_adaptive_fast_seek = false,

    -- Seek debounce interval in milliseconds for network streams
    network_seek_debounce_ms = 120,

    -- Silently prewarm thumbnailer subprocess on network streams once enough data is cached
    network_prewarm = true,

    -- Minimum cached range duration (seconds) required to trigger network prewarm
    network_prewarm_min_cache_secs = 1.5,

    -- Dwell delay (milliseconds) before triggering on_demand fetch in uncached ranges
    network_uncached_dwell_ms = 600,

    -- Enable local per-video BGRA frame LRU cache for instant scrubbing (<5ms)
    frame_cache_enabled = true,

    -- Time quantization step (seconds) per frame cache slot
    frame_cache_step = 2,

    -- Maximum number of cached BGRA frames per video
    frame_cache_max = 64,

    -- Enable on audio playback
    audio = false,

    -- Enable hardware decoding
    hwdec = false,

    -- Windows only: use native Windows API to write to pipe (requires LuaJIT)
    direct_io = false,

    -- Custom path to the mpv executable
    mpv_path = "mpv",

    -- Specifies a blacklist of video extensions to ignore
    blacklist_ext = "bdmv,ifo",

    -- excluded directories for shared, #windows: ["X:", "Z:", "F:/Download/", "Download"]
    excluded_dir = [[
        []
    ]],
}

mp.utils = require "mp.utils"
mp.options = require "mp.options"
mp.options.read_options(options, "thumbfast")

local properties = {}
local pre_0_30_0 = mp.command_native_async == nil
local pre_0_33_0 = true

local is_windows = package.config:sub(1, 1) == "\\" -- detect path separator, windows uses backslashes

local function split(input)
    local ret = {}
    for str in string.gmatch(input, "([^,]+)") do
        ret[#ret + 1] = str
    end
    return ret
end

local function exclude(extension, tab)
    if #tab > 0 then
        for _, ext in pairs(tab) do
            if extension == ext then
                return true
            end
        end
    else
        return
    end
end

local function need_ignore(tab, val)
    if type(tab) ~= "table" or type(val) ~= "string" then
        return false
    end
    for _, element in ipairs(tab) do
        if type(element) == "string" and element ~= "" and string.find(val, element, 1, true) then
            return true
        end
    end
    return false
end

local function is_protocol(path)
    return type(path) == 'string' and (path:find('^%a[%w.+-]-://') ~= nil or path:find('^%a[%w.+-]-:%?') ~= nil)
end

function subprocess(args, async, callback)
    callback = callback or function() end

    if not pre_0_30_0 then
        if async then
            return mp.command_native_async({name = "subprocess", playback_only = true, args = args}, callback)
        else
            return mp.command_native({name = "subprocess", playback_only = false, capture_stdout = true, args = args})
        end
    else
        if async then
            return mp.utils.subprocess_detached({args = args}, callback)
        else
            return mp.utils.subprocess({args = args})
        end
    end
end

local winapi = {}
if options.direct_io then
    local ffi_loaded, ffi = pcall(require, "ffi")
    if ffi_loaded then
        winapi = {
            ffi = ffi,
            C = ffi.C,
            bit = require("bit"),
            socket_wc = "",

            -- WinAPI constants
            CP_UTF8 = 65001,
            GENERIC_WRITE = 0x40000000,
            OPEN_EXISTING = 3,
            FILE_FLAG_WRITE_THROUGH = 0x80000000,
            FILE_FLAG_NO_BUFFERING = 0x20000000,
            PIPE_NOWAIT = ffi.new("unsigned long[1]", 0x00000001),

            INVALID_HANDLE_VALUE = ffi.cast("void*", -1),

            -- don't care about how many bytes WriteFile wrote, so allocate something to store the result once
            _lpNumberOfBytesWritten = ffi.new("unsigned long[1]"),
        }
        -- cache flags used in run() to avoid bor() call
        winapi._createfile_pipe_flags = winapi.bit.bor(winapi.FILE_FLAG_WRITE_THROUGH, winapi.FILE_FLAG_NO_BUFFERING)

        ffi.cdef[[
            void* __stdcall CreateFileW(const wchar_t *lpFileName, unsigned long dwDesiredAccess, unsigned long dwShareMode, void *lpSecurityAttributes, unsigned long dwCreationDisposition, unsigned long dwFlagsAndAttributes, void *hTemplateFile);
            bool __stdcall WriteFile(void *hFile, const void *lpBuffer, unsigned long nNumberOfBytesToWrite, unsigned long *lpNumberOfBytesWritten, void *lpOverlapped);
            bool __stdcall CloseHandle(void *hObject);
            bool __stdcall SetNamedPipeHandleState(void *hNamedPipe, unsigned long *lpMode, unsigned long *lpMaxCollectionCount, unsigned long *lpCollectDataTimeout);
            int __stdcall MultiByteToWideChar(unsigned int CodePage, unsigned long dwFlags, const char *lpMultiByteStr, int cbMultiByte, wchar_t *lpWideCharStr, int cchWideChar);
        ]]

        winapi.MultiByteToWideChar = function(MultiByteStr)
            if MultiByteStr then
                local utf16_len = winapi.C.MultiByteToWideChar(winapi.CP_UTF8, 0, MultiByteStr, -1, nil, 0)
                if utf16_len > 0 then
                    local utf16_str = winapi.ffi.new("wchar_t[?]", utf16_len)
                    if winapi.C.MultiByteToWideChar(winapi.CP_UTF8, 0, MultiByteStr, -1, utf16_str, utf16_len) > 0 then
                        return utf16_str
                    end
                end
            end
            return ""
        end

    else
        options.direct_io = false
    end
end

local file = nil
local file_bytes = 0
local bitmap_overlay_drawn = false

local function close_ipc_file()
    if file then
        pcall(function() file:close() end)
        file = nil
    end
    file_bytes = 0
end
local spawned = false
local disabled = false
local force_disabled = false
local spawn_waiting = false
local spawn_working = false
local spawn_gen = 0
local script_written = false
local rtx_hdr = false
local dovi_p5 = false
local has_video_colorspace = false

local dirty = false

local x = nil
local y = nil
local last_x = x
local last_y = y

local last_seek_time = nil
local dispatched_seek_time = nil
local last_ready_seek_time = nil
local seek_dispatched_at = nil
local last_seek_call_at = nil
local prewarm_triggered = false
local prewarm_retries = 0
local prewarm_retry_after = 0
local spawned_thumb_url = nil
local network_stall_retries = 0
local slow_seek_streak = 0
local adaptive_fast_seek = false

local status_overlay = mp.create_osd_overlay and mp.create_osd_overlay("ass-events") or nil
local status_overlay_visible = false

local frame_cache_map = {}
local frame_cache_count = 0
local frame_cache_seq = 0

local dwell_time = nil
local dwell_timer = nil

local effective_w = options.max_width
local effective_h = options.max_height
local real_w = nil
local real_h = nil
local last_real_w = nil
local last_real_h = nil

local script_name = nil

local show_thumbnail = false

local filters_reset = {["lavfi-crop"]=true, ["crop"]=true}
local filters_runtime = {["hflip"]=true, ["vflip"]=true}
local filters_all = {["hflip"]=true, ["vflip"]=true, ["lavfi-crop"]=true, ["crop"]=true}

local last_vf_reset = ""
local last_vf_runtime = ""

local last_rotate = 0

local par = ""
local last_par = ""

local last_has_vid = 0
local has_vid = 0

local file_timer = nil
local file_check_period = 1/60

local allow_fast_seek = true

local client_script = [=[
#!/usr/bin/env bash
MPV_IPC_FD=0; MPV_IPC_PATH="%s"
trap "kill 0" EXIT
while [[ $# -ne 0 ]]; do case $1 in --mpv-ipc-fd=*) MPV_IPC_FD=${1/--mpv-ipc-fd=/} ;; esac; shift; done
if echo "print-text thumbfast" >&"$MPV_IPC_FD"; then echo -n > "$MPV_IPC_PATH"; tail -f "$MPV_IPC_PATH" >&"$MPV_IPC_FD" & while read -r -u "$MPV_IPC_FD" 2>/dev/null; do :; done; fi
]=]

local spawn_started_at = nil
local remove_bitmap_overlay
local is_network_stream
local show_status_overlay
local seek_timer
local cached_ranges = {}
local ext_blacklist = split(options.blacklist_ext)
local excluded_dir = mp.utils.parse_json(options.excluded_dir) or {}

local function get_os()
    local raw_os_name = ""

    if jit and jit.os and jit.arch then
        raw_os_name = jit.os
    else
        if package.config:sub(1,1) == "\\" then
            -- Windows
            local env_OS = os.getenv("OS")
            if env_OS then
                raw_os_name = env_OS
            end
        else
            raw_os_name = subprocess({"uname", "-s"}).stdout
        end
    end

    raw_os_name = (raw_os_name):lower()

    local os_patterns = {
        ["windows"] = "windows",
        ["linux"]   = "linux",

        ["osx"]     = "darwin",
        ["mac"]     = "darwin",
        ["darwin"]  = "darwin",

        ["^mingw"]  = "windows",
        ["^cygwin"] = "windows",

        ["bsd$"]    = "darwin",
        ["sunos"]   = "darwin"
    }

    -- Default to linux
    local str_os_name = "linux"

    for pattern, name in pairs(os_patterns) do
        if raw_os_name:match(pattern) then
            str_os_name = name
            break
        end
    end

    return str_os_name
end

local os_name = mp.get_property("platform") or get_os()

local path_separator = os_name == "windows" and "\\" or "/"

if options.socket == "" then
    if os_name == "windows" then
        options.socket = "thumbfast"
    else
        options.socket = "/tmp/thumbfast"
    end
end

if options.thumbnail == "" then
    if os_name == "windows" then
        local temp_dir = os.getenv("TEMP") or os.getenv("TMP") or "."
        options.thumbnail = temp_dir.."\\thumbfast.out"
    else
        options.thumbnail = "/tmp/thumbfast.out"
    end
end

local unique = mp.utils.getpid()

options.socket = options.socket .. unique
local base_socket = options.socket
options.thumbnail = options.thumbnail .. unique

if options.direct_io then
    if os_name == "windows" then
        winapi.socket_wc = winapi.MultiByteToWideChar("\\\\.\\pipe\\" .. options.socket)
    end

    if winapi.socket_wc == "" then
        options.direct_io = false
    end
end

local mpv_path = options.mpv_path

if mpv_path == "mpv" then
    local frontend_name = mp.get_property_native("user-data/frontend/name")
    if frontend_name == "mpv.net" then
        mpv_path = mp.get_property_native("user-data/frontend/process-path")
    end
end

if mpv_path == "mpv" and os_name == "darwin" and unique then
    -- TODO: look into ~~osxbundle/
    mpv_path = string.gsub(subprocess({"ps", "-o", "comm=", "-p", tostring(unique)}).stdout, "[\n\r]", "")
    if mpv_path ~= "mpv" then
        mpv_path = string.gsub(mpv_path, "/mpv%-bundle$", "/mpv")
        local mpv_bin = mp.utils.file_info("/usr/local/mpv")
        if mpv_bin and mpv_bin.is_file then
            mpv_path = "/usr/local/mpv"
        else
            local mpv_app = mp.utils.file_info("/Applications/mpv.app/Contents/MacOS/mpv")
            if mpv_app and mpv_app.is_file then
                mp.msg.warn("symlink mpv to fix Dock icons: `sudo ln -s /Applications/mpv.app/Contents/MacOS/mpv /usr/local/mpv`")
            else
                mp.msg.warn("drag to your Applications folder and symlink mpv to fix Dock icons: `sudo ln -s /Applications/mpv.app/Contents/MacOS/mpv /usr/local/mpv`")
            end
        end
    end
end

local function vf_string(filters, full)
    local vf = ""
    local vf_table = properties["vf"]

    if vf_table and #vf_table > 0 then
        for i = #vf_table, 1, -1 do
            if filters[vf_table[i].name] then
                local args = ""
                for key, value in pairs(vf_table[i].params) do
                    if args ~= "" then
                        args = args .. ":"
                    end
                    args = args .. key .. "=" .. value
                end
                vf = vf .. vf_table[i].name .. "=" .. args .. ","
            end
        end
    end

    if full then
        vf = vf.."scale=w="..effective_w..":h="..effective_h..par..",pad=w="..effective_w..":h="..effective_h..":x=-1:y=-1,format=bgra"
    end

    return vf
end

local function command_has_arg(command_name, arg_name)
    local command_list = mp.get_property_native('command-list', {})
    for _, command in ipairs(command_list) do
        if command.name == command_name then
            for _, arg in ipairs(command.args or {}) do
                if arg.name == arg_name then
                    return true
                end
            end
        end
    end
    return false
end

local function calc_dimensions()
    local width = properties["video-out-params"] and properties["video-out-params"]["dw"]
    local height = properties["video-out-params"] and properties["video-out-params"]["dh"]
    if not width or not height then return end

    local scale = properties["display-hidpi-scale"] or 1

    if width / height > options.max_width / options.max_height then
        effective_w = math.floor(options.max_width * scale + 0.5)
        effective_h = math.floor(height / width * effective_w + 0.5)
    else
        effective_h = math.floor(options.max_height * scale + 0.5)
        effective_w = math.floor(width / height * effective_h + 0.5)
    end

    local v_par = properties["video-out-params"] and properties["video-out-params"]["par"] or 1
    if v_par == 1 then
        par = ":force_original_aspect_ratio=decrease"
    else
        par = ""
    end
end

local info_timer = nil

local function info(w, h)
    local rotate = properties["video-params"] and properties["video-params"]["rotate"]
    local image = properties["current-tracks/video"] and properties["current-tracks/video"]["image"]
    local albumart = image and properties["current-tracks/video"]["albumart"]
    local cache_state = properties["demuxer-cache-state"]
    local dir = properties["path"] and mp.utils.split_path(properties["path"])
    local file_ext = properties["path"] and properties["path"]:match("%.([^%.]+)$")
    dovi_p5 = properties["video-params"] and properties["video-params"]["colormatrix"] == "dolbyvision" and properties["video-params"]["colorlevels"] == "full"
    rtx_hdr = properties["video-params"] and properties["video-params"]["gamma"] == "bt.1886" and properties["video-out-params"] and properties["video-out-params"]["gamma"] ~= "bt.1886"

    if is_windows and dir then dir = dir:gsub("\\", "/") end
    if cache_state then cached_ranges = cache_state["seekable-ranges"] end

    disabled = (w or 0) == 0 or (h or 0) == 0 or
        has_vid == 0 or
        (dir and need_ignore(excluded_dir, dir)) or
        (file_ext and exclude(file_ext:lower(), ext_blacklist)) or
        ((properties["demuxer-via-network"] or is_protocol(properties["path"]) or (properties["cache"] == "auto" and #cached_ranges > 0)) and not options.network) or
        (rtx_hdr and not has_video_colorspace) or
        (albumart and not options.audio) or
        (image and not albumart) or
        force_disabled

    if info_timer then
        info_timer:kill()
        info_timer = nil
    elseif has_vid == 0 or (rotate == nil and not disabled) then
        info_timer = mp.add_timeout(0.05, function() info(w, h) end)
    end

    local json, err = mp.utils.format_json({width=w, height=h, disabled=disabled, available=true, socket=options.socket, thumbnail=options.thumbnail, overlay_id=options.overlay_id})
    if pre_0_30_0 then
        mp.command_native({"script-message", "thumbfast-info", json})
    else
        mp.command_native_async({"script-message", "thumbfast-info", json}, function() end)
    end
end

local function remove_thumbnail_files()
    if file then
        file:close()
        file = nil
        file_bytes = 0
    end
    os.remove(options.thumbnail)
    os.remove(options.thumbnail..".bgra")
end

local activity_timer

local function spawn(time)
    if disabled then return end

    local path = properties["path"]
    if path == nil then return end

    if options.quit_after_inactivity > 0 then
        if show_thumbnail or activity_timer:is_enabled() then
            activity_timer:kill()
        end
        activity_timer:resume()
    end

    local open_filename = properties["stream-open-filename"]
    local proxy_thumb_url = properties["user-data/stream-cache/thumb-url"]
    local using_local_cache_proxy = properties["demuxer-via-network"] and proxy_thumb_url and proxy_thumb_url ~= ""
    local ytdl = open_filename and properties["demuxer-via-network"] and path ~= open_filename
    if using_local_cache_proxy then
        path = proxy_thumb_url
    elseif ytdl then
        path = open_filename
    end

    remove_thumbnail_files()
    close_ipc_file()

    spawn_gen = spawn_gen + 1
    local my_gen = spawn_gen
    if os_name == "windows" then
        -- Allocate a unique named pipe per worker generation to avoid ERROR_ACCESS_DENIED (0x80070005)
        -- when a previous worker is still shutting down during rapid resize/restart.
        options.socket = base_socket .. "_" .. tostring(my_gen)
        if options.direct_io then
            winapi.socket_wc = winapi.MultiByteToWideChar("\\\\.\\pipe\\" .. options.socket)
        end
    end

    local vid = properties["vid"]
    has_vid = vid or 0

    local args = {
        mpv_path, "--no-config", "--msg-level=all=no", "--idle", "--ao=null", "--pause", "--keep-open=always", "--really-quiet", "--no-terminal",
        "--load-scripts=no", "--osc=no", "--ytdl=no", "--load-stats-overlay=no", "--load-auto-profiles=no", "--autoload-files=no",
        "--edition="..(properties["edition"] or "auto"), "--vid="..(vid or "auto"), "--no-sub", "--no-audio",
        "--start="..time, allow_fast_seek and "--hr-seek=no" or "--hr-seek=yes",
        "--gpu-dumb-mode=yes", "--dither-depth=no", "--hdr-compute-peak=no", "--target-colorspace-hint=no", "--profile=fast",
        "--ytdl-format=worst", "--demuxer-readahead-secs=0",
        using_local_cache_proxy and "--demuxer-max-bytes=2MiB" or "--demuxer-max-bytes=128KiB",
        "--vd-lavc-skiploopfilter=all", "--vd-lavc-skipidct=all", "--vd-lavc-software-fallback=1", "--vd-lavc-fast", "--vd-lavc-threads=2",
        "--hwdec="..(options.hwdec and "auto" or "no"),
        "--vf="..vf_string(filters_all, true), "--audio-pitch-correction=no", "--deinterlace=no",
        "--zimg-scaler=bilinear", "--zimg-fast=yes",
        "--video-rotate="..last_rotate,
        "--ovc=rawvideo", "--of=image2", "--ofopts=update=1", "--ocopy-metadata=no", "--o="..options.thumbnail
    }
    if using_local_cache_proxy then
        table.insert(args, "--http-proxy=")
        table.insert(args, "--cache=no")
    end

    if mp.get_property_native("load-console") ~= nil then
        table.insert(args, "--load-console=no")
    elseif mp.get_property_native("load-osd-console") ~= nil then
        table.insert(args, "--load-osd-console=no")
    end

    if mp.get_property_native("load-select") ~= nil then
        table.insert(args, "--load-select=no")
    end

    if mp.get_property_native("load-context-menu") ~= nil then
        table.insert(args, "--load-context-menu=no")
    end

    if mp.get_property_native("load-positioning") ~= nil then
        table.insert(args, "--load-positioning=no")
    end

    if mp.get_property_native("load-commands") ~= nil then
        table.insert(args, "--load-commands=no")
    end

    if mp.get_property_native("clipboard-backends") ~= nil then
        table.insert(args, "--clipboard-backends-clr")
    elseif mp.get_property_native("clipboard-enable") ~= nil then
        table.insert(args, "--clipboard-enable=no")
    end

    if os_name == "darwin" and properties["macos-app-activation-policy"] then
        table.insert(args, "--macos-app-activation-policy=accessory")
    end

    if os_name == "windows" or pre_0_33_0 then
        table.insert(args, "--input-ipc-server="..options.socket)
        local media_controls = mp.get_property_native("media-controls")
        if media_controls ~= nil then
            table.insert(args, "--media-controls=no")
        end
    elseif not script_written then
        local client_script_path = options.socket..".run"
        local script = io.open(client_script_path, "w+")
        if script == nil then
            mp.msg.error("client script write failed")
            return
        else
            script_written = true
            script:write(string.format(client_script, options.socket))
            script:close()
            subprocess({"chmod", "+x", client_script_path}, false)
            table.insert(args, "--scripts="..client_script_path)
        end
    else
        local client_script_path = options.socket..".run"
        table.insert(args, "--scripts="..client_script_path)
    end

    table.insert(args, "--")
    table.insert(args, path)

    spawned = true
    spawn_waiting = true
    spawned_thumb_url = using_local_cache_proxy and proxy_thumb_url or nil
    spawn_started_at = mp.get_time()
    seek_dispatched_at = spawn_started_at
    last_seek_call_at = spawn_started_at
    dispatched_seek_time = time
    last_ready_seek_time = nil

    subprocess(args, true,
        function(success, result)
            local is_current = (my_gen == spawn_gen)
            local was_waiting = spawn_waiting
            if is_current then
                spawned = false
                spawn_waiting = false
                spawned_thumb_url = nil
                seek_dispatched_at = nil
                close_ipc_file()
            end
            if is_current and was_waiting and not show_thumbnail and is_network_stream() then
                if prewarm_retries < 3 then
                    prewarm_retries = prewarm_retries + 1
                    prewarm_retry_after = mp.get_time() + 3.0
                    prewarm_triggered = false
                end
            end
            if is_current and was_waiting and show_thumbnail and is_network_stream() then
                file_timer:kill()
                seek_timer:kill()
                remove_bitmap_overlay()
                show_status_overlay("缩略图暂不可用")
            end
            if is_current and was_waiting and (success == false or (result.status ~= 0 and result.status ~= -2)) then
                mp.msg.error("mpv subprocess create failed")
                if not spawn_working then -- notify users of required configuration
                    if options.mpv_path == "mpv" then
                        if properties["current-vo"] == "libmpv" then
                            if options.mpv_path == mpv_path then -- attempt to locate ImPlay
                                mpv_path = "ImPlay"
                                spawn(time)
                            else -- ImPlay not in path
                                if os_name ~= "darwin" then
                                    force_disabled = true
                                    info(real_w or effective_w, real_h or effective_h)
                                end
                                mp.commandv("show-text", "thumbfast: ERROR! cannot create mpv subprocess", 5000)
                                mp.commandv("script-message-to", "implay", "show-message", "thumbfast initial setup", "Set mpv_path=PATH_TO_ImPlay in thumbfast config:\n" .. string.gsub(mp.command_native({"expand-path", "~~/script-opts/thumbfast.conf"}), "[/\\]", path_separator).."\nand restart ImPlay")
                            end
                        else
                            mp.commandv("show-text", "thumbfast: ERROR! cannot create mpv subprocess", 5000)
                        end
                    else
                        mp.commandv("show-text", "thumbfast: ERROR! cannot create mpv subprocess", 5000)
                        -- found ImPlay but not defined in config
                        mp.commandv("script-message-to", "implay", "show-message", "thumbfast", "Set mpv_path=PATH_TO_ImPlay in thumbfast config:\n" .. string.gsub(mp.command_native({"expand-path", "~~/script-opts/thumbfast.conf"}), "[/\\]", path_separator).."\nand restart ImPlay")
                    end
                end
            elseif success == true and (result.status == 0 or result.status == -2) then
                if not spawn_working and properties["current-vo"] == "libmpv" and options.mpv_path ~= mpv_path then
                    mp.commandv("script-message-to", "implay", "show-message", "thumbfast initial setup", "Set mpv_path=ImPlay in thumbfast config:\n" .. string.gsub(mp.command_native({"expand-path", "~~/script-opts/thumbfast.conf"}), "[/\\]", path_separator).."\nand restart ImPlay")
                end
                spawn_working = true
            end
        end
    )
end

local function run(command)
    if not spawned then return end

    if options.direct_io then
        local hPipe = winapi.C.CreateFileW(winapi.socket_wc, winapi.GENERIC_WRITE, 0, nil, winapi.OPEN_EXISTING, winapi._createfile_pipe_flags, nil)
        if hPipe ~= winapi.INVALID_HANDLE_VALUE then
            local buf = command .. "\n"
            winapi.C.SetNamedPipeHandleState(hPipe, winapi.PIPE_NOWAIT, nil, nil)
            winapi.C.WriteFile(hPipe, buf, #buf + 1, winapi._lpNumberOfBytesWritten, nil)
            winapi.C.CloseHandle(hPipe)
        end

        return
    end

    local command_n = command.."\n"

    if os_name == "windows" then
        if file and file_bytes + #command_n >= 4096 then
            file:close()
            file = nil
            file_bytes = 0
        end
        if not file then
            file = io.open("\\\\.\\pipe\\"..options.socket, "r+b")
        end
    elseif pre_0_33_0 then
        subprocess({"/usr/bin/env", "sh", "-c", 'printf "%s\\n" "$1" | socat - "$2"', "_", command, options.socket})
        return
    elseif not file then
        file = io.open(options.socket, "r+")
    end
    if file then
        file_bytes = file:seek("end") or 0
        local wok = file:write(command_n)
        local fok = wok and file:flush()
        if not wok or not fok then
            close_ipc_file()
        end
    end
end

local function clear_status_overlay()
    if status_overlay and status_overlay_visible then
        status_overlay:remove()
        status_overlay_visible = false
        mp.msg.debug("status-overlay: clear")
    end
end

remove_bitmap_overlay = function(sync)
    if script_name and not bitmap_overlay_drawn then return end
    bitmap_overlay_drawn = false
    if sync or pre_0_30_0 then
        mp.command_native({"overlay-remove", options.overlay_id})
    else
        mp.command_native_async({"overlay-remove", options.overlay_id}, function() end)
    end
end

local function draw(w, h, script, bgra_path)
    if properties["user-data/visual_bookmark/open"] then
        clear_status_overlay()
        remove_bitmap_overlay()
        show_thumbnail = false
        return
    end
    if not w or not show_thumbnail then return end
    clear_status_overlay()
    local path = bgra_path or (options.thumbnail..".bgra")
    if x ~= nil then
        bitmap_overlay_drawn = true
        if pre_0_30_0 then
            mp.command_native({"overlay-add", options.overlay_id, x, y, path, 0, "bgra", w, h, (4*w)})
        elseif has_video_colorspace and not rtx_hdr and not dovi_p5 then
            mp.command_native_async({"overlay-add", options.overlay_id, x, y, path, 0, "bgra", w, h, (4*w), w, h, true}, function() end)
        else
            mp.command_native_async({"overlay-add", options.overlay_id, x, y, path, 0, "bgra", w, h, (4*w)}, function() end)
        end
    elseif script then
        local json, err = mp.utils.format_json({width=w, height=h, x=x, y=y, socket=options.socket, thumbnail=options.thumbnail, overlay_id=options.overlay_id})
        mp.commandv("script-message-to", script, "thumbfast-render", json)
    end
end

local function real_res(req_w, req_h, filesize)
    local count = filesize / 4
    local diff = (req_w * req_h) - count

    if (properties["video-params"] and properties["video-params"]["rotate"] or 0) % 180 == 90 then
        req_w, req_h = req_h, req_w
    end

    if diff == 0 then
        return req_w, req_h
    else
        local threshold = 5 -- throw out results that change too much
        local long_side, short_side = req_w, req_h
        if req_h > req_w then
            long_side, short_side = req_h, req_w
        end
        for a = short_side, short_side - threshold, -1 do
            if count % a == 0 then
                local b = count / a
                if long_side - b < threshold then
                    if req_h < req_w then return b, a else return a, b end
                end
            end
        end
        return nil
    end
end

local function move_file(from, to)
    if os_name == "windows" then
        os.remove(to)
    end
    -- move the file because it can get overwritten while overlay-add is reading it, and crash the player
    os.rename(from, to)
end

is_network_stream = function()
    return properties["demuxer-via-network"] == true or is_protocol(properties["path"])
end

show_status_overlay = function(text)
    if properties["user-data/visual_bookmark/open"] then return end
    if not status_overlay or not is_network_stream() then return end
    if x == nil or y == nil then return end
    local w = real_w or effective_w
    local h = real_h or effective_h
    if not w or not h or w <= 0 or h <= 0 then return end
    local osd = mp.get_property_native("osd-dimensions")
    local res_x = (osd and osd.w and osd.w > 0) and osd.w or 1280
    local res_y = (osd and osd.h and osd.h > 0) and osd.h or 720
    local cx = math.floor(x + w / 2 + 0.5)
    local cy = math.floor(y + h / 2 + 0.5)
    local fs = math.max(14, math.floor(h * 0.14))
    status_overlay.res_x = res_x
    status_overlay.res_y = res_y
    status_overlay.data = string.format(
        "{\\an5\\pos(%d,%d)\\fs%d\\bord1\\shad0\\1c&HCCCCCC&\\1a&H30&\\3c&H000000&\\3a&H60&}%s",
        cx, cy, fs, text
    )
    status_overlay:update()
    status_overlay_visible = true
    mp.msg.debug("status-overlay: show " .. status_overlay.data)
end

local function frame_cache_slot(t)
    local step = options.frame_cache_step
    if not step or step <= 0 then step = 2 end
    return math.floor(t / step)
end

local function frame_cache_path(slot)
    return options.thumbnail .. "_fc_" .. tostring(slot) .. ".bgra"
end

local function copy_file_atomic(src, dst)
    local fin = io.open(src, "rb")
    if not fin then return false end
    local data = fin:read("*a")
    fin:close()
    if not data or #data == 0 then return false end
    local tmp = dst .. ".tmp"
    local fout = io.open(tmp, "wb")
    if not fout then return false end
    local ok = fout:write(data)
    fout:close()
    if not ok then
        os.remove(tmp)
        return false
    end
    move_file(tmp, dst)
    return true
end

local function frame_cache_get(t)
    if not options.frame_cache_enabled then return nil end
    local slot = frame_cache_slot(t)
    local entry = frame_cache_map[slot]
    if not entry then return nil end
    local finfo = mp.utils.file_info(entry.path)
    if not finfo or finfo.size <= 0 then
        frame_cache_map[slot] = nil
        frame_cache_count = math.max(0, frame_cache_count - 1)
        return nil
    end
    frame_cache_seq = frame_cache_seq + 1
    entry.order = frame_cache_seq
    return entry
end

local function frame_cache_put(t, src_path, w, h)
    if not options.frame_cache_enabled or not options.frame_cache_max or options.frame_cache_max <= 0 then
        return
    end
    local slot = frame_cache_slot(t)
    local dst = frame_cache_path(slot)
    if not copy_file_atomic(src_path, dst) then
        return
    end
    local existing = frame_cache_map[slot]
    frame_cache_seq = frame_cache_seq + 1
    if existing then
        existing.path = dst
        existing.w = w
        existing.h = h
        existing.order = frame_cache_seq
    else
        frame_cache_map[slot] = { path = dst, w = w, h = h, order = frame_cache_seq }
        frame_cache_count = frame_cache_count + 1
    end
    while frame_cache_count > options.frame_cache_max do
        local oldest_slot, oldest_order = nil, nil
        for s, e in pairs(frame_cache_map) do
            if oldest_order == nil or e.order < oldest_order then
                oldest_order = e.order
                oldest_slot = s
            end
        end
        if oldest_slot == nil then break end
        local evicted = frame_cache_map[oldest_slot]
        frame_cache_map[oldest_slot] = nil
        frame_cache_count = math.max(0, frame_cache_count - 1)
        if evicted and evicted.path then
            os.remove(evicted.path)
        end
    end
end

local function clear_frame_cache()
    for slot, entry in pairs(frame_cache_map) do
        if entry and entry.path then
            os.remove(entry.path)
            os.remove(entry.path .. ".tmp")
        end
        frame_cache_map[slot] = nil
    end
    frame_cache_count = 0
    frame_cache_seq = 0
end

local function is_time_cached(target_time)
    local cache_state = mp.get_property_native("demuxer-cache-state") or properties["demuxer-cache-state"]
    local ranges = cache_state and cache_state["seekable-ranges"]
    if type(ranges) ~= "table" or #ranges == 0 then
        return false
    end
    for _, r in ipairs(ranges) do
        if r.start and r["end"] then
            local safe_end = math.max(r.start, r["end"] - 0.3)
            if target_time >= r.start and target_time <= safe_end then
                return true
            end
        end
    end
    return false
end

local function is_uncached_on_demand_seek(target_t)
    return is_network_stream()
        and properties["user-data/stream-cache/thumb-policy"] == "on_demand"
        and target_t ~= nil
        and not is_time_cached(target_t)
end

local function seek(fast)
    if last_seek_time then
        local use_fast_network = is_network_stream() and (options.network_fast_seek_only or adaptive_fast_seek)
        local force_fast = fast
            or use_fast_network
            or is_uncached_on_demand_seek(last_seek_time)
        os.remove(options.thumbnail)
        dispatched_seek_time = last_seek_time
        last_ready_seek_time = nil
        local now_t = mp.get_time()
        last_seek_call_at = now_t
        if seek_dispatched_at == nil then
            seek_dispatched_at = now_t
        end
        run("async seek " .. last_seek_time .. (force_fast and " absolute+keyframes" or " absolute+exact"))
    end
end

local seek_period = 3/60
local seek_period_counter = 0
local seek_timer
seek_timer = mp.add_periodic_timer(seek_period, function()
    if seek_period_counter == 0 then
        seek(allow_fast_seek)
        seek_period_counter = 1
    else
        if seek_period_counter == 2 then
            seek_timer:kill()
            local use_fast_network = is_network_stream() and (options.network_fast_seek_only or adaptive_fast_seek)
            local skip_exact = use_fast_network
                or is_uncached_on_demand_seek(last_seek_time)
            if allow_fast_seek and not skip_exact then
                seek()
            elseif options.frame_cache_enabled
                and show_thumbnail
                and dispatched_seek_time ~= nil
                and dispatched_seek_time == last_seek_time
                and last_ready_seek_time == dispatched_seek_time
                and real_w and real_h then
                frame_cache_put(dispatched_seek_time, options.thumbnail..".bgra", real_w, real_h)
            end
        else seek_period_counter = seek_period_counter + 1 end
    end
end)
seek_timer:kill()

local function request_seek()
    local target_period = (is_network_stream() and options.network_seek_debounce_ms > 0)
        and (options.network_seek_debounce_ms / 1000)
        or seek_period
    if seek_timer.timeout ~= target_period then
        seek_timer.timeout = target_period
    end
    if seek_timer:is_enabled() then
        seek_period_counter = 0
    else
        seek_timer:resume()
        seek(allow_fast_seek)
        seek_period_counter = 1
    end
end

local function check_new_thumb()
    -- the slave might start writing to the file after checking existance and
    -- validity but before actually moving the file, so move to a temporary
    -- location before validity check to make sure everything stays consistant
    -- and valid thumbnails don't get overwritten by invalid ones
    local tmp = options.thumbnail..".tmp"
    move_file(options.thumbnail, tmp)
    local finfo = mp.utils.file_info(tmp)
    if not finfo then return false end
    spawn_waiting = false
    local w, h = real_res(effective_w, effective_h, finfo.size)
    if w then -- only accept valid thumbnails
        move_file(tmp, options.thumbnail..".bgra")

        real_w, real_h = w, h
        if real_w and (real_w ~= last_real_w or real_h ~= last_real_h) then
            last_real_w, last_real_h = real_w, real_h
            info(real_w, real_h)
        end
        local fresh_for_cache = (not is_network_stream())
            or (last_seek_call_at ~= nil and (mp.get_time() - last_seek_call_at) >= 0.03)
        if fresh_for_cache then
            if is_network_stream() and options.network_adaptive_fast_seek and not options.network_fast_seek_only and not adaptive_fast_seek and seek_dispatched_at ~= nil then
                local elapsed = mp.get_time() - seek_dispatched_at
                if elapsed > 1.2 then
                    slow_seek_streak = slow_seek_streak + 1
                    if slow_seek_streak >= 2 then
                        adaptive_fast_seek = true
                        mp.msg.info(string.format(
                            "thumbfast: slow network seeks detected (%.2fs), enabling session fast-seek fallback",
                            elapsed
                        ))
                    end
                else
                    slow_seek_streak = 0
                end
            end
            last_ready_seek_time = dispatched_seek_time
            seek_dispatched_at = nil
        end
        if options.frame_cache_enabled
            and fresh_for_cache
            and show_thumbnail
            and dispatched_seek_time ~= nil
            and dispatched_seek_time == last_seek_time
            and not seek_timer:is_enabled() then
            frame_cache_put(dispatched_seek_time, options.thumbnail..".bgra", w, h)
        end
        if not show_thumbnail then
            file_timer:kill()
        end
        return true
    end

    return false
end

file_timer = mp.add_periodic_timer(file_check_period, function()
    if check_new_thumb() then
        network_stall_retries = 0
        draw(real_w, real_h, script_name)
        return
    end
    if show_thumbnail and spawned and is_network_stream() then
        local now_t = mp.get_time()
        local is_on_demand = properties["user-data/stream-cache/thumb-policy"] == "on_demand"
        local initial_limit = is_on_demand and 8.0 or 6.0
        local seek_limit = is_on_demand and 8.0 or 2.5
        local stalled_initial = spawn_waiting and spawn_started_at and (now_t - spawn_started_at) > initial_limit
        local stalled_seek = (not spawn_waiting) and (last_ready_seek_time == nil)
            and seek_dispatched_at and (now_t - seek_dispatched_at) > seek_limit
        if stalled_initial or stalled_seek then
            run("quit")
            close_ipc_file()
            spawned = false
            spawn_waiting = false
            spawned_thumb_url = nil
            seek_dispatched_at = nil
            if network_stall_retries < 1 and last_seek_time ~= nil then
                network_stall_retries = network_stall_retries + 1
                if options.network_adaptive_fast_seek and not options.network_fast_seek_only and not adaptive_fast_seek then
                    adaptive_fast_seek = true
                    mp.msg.info("thumbfast: enabling session fast-seek fallback after network stall")
                end
                mp.msg.warn("thumbfast: network subprocess stalled without output, restarting")
                spawn(last_seek_time)
            else
                mp.msg.warn("thumbfast: network thumbnail timed out without output")
                file_timer:kill()
                seek_timer:kill()
                remove_bitmap_overlay()
                show_status_overlay("缩略图暂不可用")
            end
        end
    end
end)
file_timer:kill()

local function try_network_prewarm()
    if not options.network_prewarm or disabled or spawned or prewarm_triggered then
        return
    end
    if mp.get_time() < prewarm_retry_after then
        return
    end
    if not is_network_stream() then
        return
    end
    -- Wait until video-out-params is ready (and calc_dimensions has run) so we don't spawn
    -- a throwaway worker with stale aspect ratio that watch_changes() immediately kills.
    if not properties["video-out-params"] or dirty then
        return
    end
    local proxy_thumb_url = properties["user-data/stream-cache/thumb-url"]
    if not proxy_thumb_url or proxy_thumb_url == "" then
        return
    end
    if not effective_w or not effective_h or effective_w <= 0 or effective_h <= 0 then
        return
    end
    local cache_state = properties["demuxer-cache-state"] or mp.get_property_native("demuxer-cache-state")
    local ranges = cache_state and cache_state["seekable-ranges"]
    if type(ranges) ~= "table" or #ranges == 0 then
        return
    end
    local min_secs = options.network_prewarm_min_cache_secs or 1.5
    for _, r in ipairs(ranges) do
        if r.start and r["end"] and (r["end"] - r.start) >= min_secs then
            local prewarm_time = math.min(r.start + 0.5, math.max(r.start, r["end"] - 0.3))
            prewarm_triggered = true
            spawn(prewarm_time)
            if spawned and not file_timer:is_enabled() then
                file_timer:resume()
            end
            return
        end
    end
end

local function clear()
    file_timer:kill()
    seek_timer:kill()
    if dwell_timer then dwell_timer:kill() end
    dwell_time = nil
    clear_status_overlay()
    if options.quit_after_inactivity > 0 then
        if show_thumbnail or activity_timer:is_enabled() then
            activity_timer:kill()
        end
        activity_timer:resume()
    end
    last_seek_time = nil
    dispatched_seek_time = nil
    last_ready_seek_time = nil
    seek_dispatched_at = nil
    last_seek_call_at = nil
    network_stall_retries = 0
    show_thumbnail = false
    last_x = nil
    last_y = nil
    remove_bitmap_overlay()
end

local function quit()
    activity_timer:kill()
    if show_thumbnail then
        activity_timer:resume()
        return
    end
    run("quit")
    close_ipc_file()
    spawned = false
    spawn_waiting = false
    spawned_thumb_url = nil
    real_w, real_h = nil, nil
    clear()
end

activity_timer = mp.add_timeout(options.quit_after_inactivity, quit)
activity_timer:kill()

local function on_dwell_timeout()
    local target_time = dwell_time
    dwell_time = nil
    if disabled or target_time == nil then return end
    if properties["user-data/stream-cache/thumb-policy"] ~= "on_demand" then
        if is_network_stream() and options.network_cached_only and not is_time_cached(target_time) then
            show_status_overlay("未缓冲")
            return
        end
    end
    show_thumbnail = true
    last_seek_time = target_time
    if options.quit_after_inactivity > 0 then
        if show_thumbnail or activity_timer:is_enabled() then
            activity_timer:kill()
        end
        activity_timer:resume()
    end
    if spawned and is_network_stream() then
        local now_t = mp.get_time()
        local is_on_demand = properties["user-data/stream-cache/thumb-policy"] == "on_demand"
        local initial_limit = is_on_demand and 8.0 or 6.0
        local seek_limit = is_on_demand and 8.0 or 2.5
        local stalled_initial = spawn_waiting and spawn_started_at and (now_t - spawn_started_at) > initial_limit
        local stalled_seek = (not spawn_waiting) and (last_ready_seek_time == nil)
            and seek_dispatched_at and (now_t - seek_dispatched_at) > seek_limit
        if stalled_initial or stalled_seek then
            mp.msg.warn("thumbfast: network subprocess stalled without output, restarting")
            run("quit")
            close_ipc_file()
            spawned = false
            spawn_waiting = false
            spawned_thumb_url = nil
            seek_dispatched_at = nil
        end
    end
    -- Do not call draw() here so stale .bgra does not cover the "加载中…" status hint
    if not spawned then
        spawn(target_time)
    else
        request_seek()
    end
    if not file_timer:is_enabled() then file_timer:resume() end
end

dwell_timer = mp.add_timeout(math.max(0.05, (options.network_uncached_dwell_ms or 600) / 1000), on_dwell_timeout)
dwell_timer:kill()

local function thumb(time, r_x, r_y, script)
    if disabled then return end
    if properties["user-data/visual_bookmark/open"] then
        clear()
        return
    end

    time = tonumber(time)
    if time == nil then return end

    if r_x == "" or r_y == "" then
        x, y = nil, nil
    else
        x, y = math.floor(r_x + 0.5), math.floor(r_y + 0.5)
    end
    script_name = script

    -- 1. Check local BGRA frame LRU cache first (<5ms zero-decode hit)
    local cached_frame = frame_cache_get(time)
    if cached_frame then
        if dwell_timer then dwell_timer:kill() end
        dwell_time = nil
        seek_timer:kill()
        file_timer:kill()
        show_thumbnail = true
        last_x = x
        last_y = y
        last_seek_time = time
        if options.quit_after_inactivity > 0 then
            if show_thumbnail or activity_timer:is_enabled() then
                activity_timer:kill()
            end
            activity_timer:resume()
        end
        draw(cached_frame.w, cached_frame.h, script, cached_frame.path)
        return
    end

    -- 2. Check uncached network range
    if is_network_stream() and not is_time_cached(time) then
        local policy = properties["user-data/stream-cache/thumb-policy"]
        if policy == "on_demand" then
            -- Keep an already-dispatched on_demand fetch alive if time did not change
            if time == last_seek_time and show_thumbnail and not dwell_timer:is_enabled() then
                local pos_changed = (last_x ~= x or last_y ~= y)
                last_x = x
                last_y = y
                if status_overlay_visible then
                    show_status_overlay("加载中…")
                elseif pos_changed and real_w and real_h then
                    draw(real_w, real_h, script)
                end
                return
            end
            seek_timer:kill()
            file_timer:kill()
            show_thumbnail = false
            remove_bitmap_overlay()
            last_x = x
            last_y = y
            show_status_overlay("加载中…")
            if dwell_time ~= time or not dwell_timer:is_enabled() then
                dwell_time = time
                dwell_timer.timeout = math.max(0.05, (options.network_uncached_dwell_ms or 600) / 1000)
                dwell_timer:kill()
                dwell_timer:resume()
            end
            return
        elseif options.network_cached_only then
            if dwell_timer then dwell_timer:kill() end
            dwell_time = nil
            seek_timer:kill()
            file_timer:kill()
            show_thumbnail = false
            remove_bitmap_overlay()
            last_seek_time = nil
            last_x = x
            last_y = y
            show_status_overlay("未缓冲")
            return
        end
    end

    -- 3. Cached range or local file: cancel any pending uncached dwell & status hint
    if dwell_timer then dwell_timer:kill() end
    dwell_time = nil
    clear_status_overlay()

    if last_x ~= x or last_y ~= y or not show_thumbnail then
        show_thumbnail = true
        last_x = x
        last_y = y
        draw(real_w, real_h, script)
    end

    if options.quit_after_inactivity > 0 then
        if show_thumbnail or activity_timer:is_enabled() then
            activity_timer:kill()
        end
        activity_timer:resume()
    end

    if time == last_seek_time then return end
    last_seek_time = time
    network_stall_retries = 0
    -- Self-heal: restart network subprocess if proxy thumb-url changed or if it stalled
    -- on initial spawn (>3.0s) or on a subsequent seek (>2.5s without output).
    if spawned and is_network_stream() then
        local current_proxy_url = properties["user-data/stream-cache/thumb-url"]
        local proxy_url_changed = current_proxy_url and current_proxy_url ~= ""
            and spawned_thumb_url ~= current_proxy_url
        local now_t = mp.get_time()
        local is_on_demand = properties["user-data/stream-cache/thumb-policy"] == "on_demand"
        local initial_limit = is_on_demand and 8.0 or 6.0
        local seek_limit = is_on_demand and 8.0 or 2.5
        local stalled_initial = spawn_waiting and spawn_started_at and (now_t - spawn_started_at) > initial_limit
        local stalled_seek = (not spawn_waiting) and (last_ready_seek_time == nil)
            and seek_dispatched_at and (now_t - seek_dispatched_at) > seek_limit
        if proxy_url_changed or stalled_initial or stalled_seek then
            mp.msg.warn(proxy_url_changed
                and "thumbfast: proxy thumb-url changed, restarting worker"
                or "thumbfast: network subprocess stalled without output, restarting")
            run("quit")
            close_ipc_file()
            spawned = false
            spawn_waiting = false
            spawned_thumb_url = nil
            seek_dispatched_at = nil
        end
    end
    if not spawned then
        spawn(time)
    else
        request_seek()
    end
    if not file_timer:is_enabled() then file_timer:resume() end
end

local function watch_changes()
    if not dirty or not properties["video-out-params"] then return end
    dirty = false

    local old_w = effective_w
    local old_h = effective_h

    calc_dimensions()

    local vf_reset = vf_string(filters_reset)
    local rotate = properties["video-rotate"] or 0

    local resized = old_w ~= effective_w or
        old_h ~= effective_h or
        last_vf_reset ~= vf_reset or
        (last_rotate % 180) ~= (rotate % 180) or
        par ~= last_par

    if resized or rotate ~= last_rotate then
        clear_frame_cache()
    end

    if resized then
        last_rotate = rotate
        info(effective_w, effective_h)
    elseif last_has_vid ~= has_vid and has_vid ~= 0 then
        info(effective_w, effective_h)
    end

    if spawned then
        if resized then
            -- mpv doesn't allow us to change output size
            local seek_time = last_seek_time
            run("quit")
            clear()
            spawned = false
            spawn(seek_time or mp.get_property_number("time-pos", 0))
            file_timer:resume()
        else
            if rotate ~= last_rotate then
                run("set video-rotate "..rotate)
            end
            local vf_runtime = vf_string(filters_runtime)
            if vf_runtime ~= last_vf_runtime then
                run("vf set "..vf_string(filters_all, true))
                last_vf_runtime = vf_runtime
            end
        end
    else
        last_vf_runtime = vf_string(filters_runtime)
    end

    last_vf_reset = vf_reset
    last_rotate = rotate
    last_par = par
    last_has_vid = has_vid

    if not spawned and not disabled and options.spawn_first and resized then
        spawn(mp.get_property_number("time-pos", 0))
        file_timer:resume()
    end

    try_network_prewarm()
end

local function update_property(name, value)
    properties[name] = value
end

local function update_property_dirty(name, value)
    properties[name] = value
    dirty = true
end

local function update_tracklist(name, value)
    -- current-tracks shim
    for _, track in ipairs(value) do
        if track.type == "video" and track.selected then
            properties["current-tracks/video"] = track
            return
        end
    end
end

local function sync_changes(prop, val)
    update_property(prop, val)
    if val == nil then return end

    if type(val) == "boolean" then
        if prop == "vid" then
            has_vid = 0
            last_has_vid = 0
            info(effective_w, effective_h)
            clear()
            return
        end
        val = val and "yes" or "no"
    end

    if prop == "vid" then
        has_vid = 1
    end

    if not spawned then return end

    run("set "..prop.." "..val)
    dirty = true
end

local function file_load()
    if spawned then
        run("quit")
    end
    close_ipc_file()
    clear()
    remove_bitmap_overlay(true)
    clear_status_overlay()
    clear_frame_cache()
    prewarm_triggered = false
    prewarm_retries = 0
    prewarm_retry_after = 0
    spawned = false
    spawn_waiting = false
    spawned_thumb_url = nil
    network_stall_retries = 0
    slow_seek_streak = 0
    adaptive_fast_seek = false
    real_w, real_h = nil, nil
    last_real_w, last_real_h = nil, nil
    last_seek_time = nil
    dispatched_seek_time = nil
    last_ready_seek_time = nil
    rtx_hdr = false
    dovi_p5 = false
    has_video_colorspace = command_has_arg('overlay-add', 'video_colorspace')
    if info_timer then
        info_timer:kill()
        info_timer = nil
    end

    calc_dimensions()
    info(effective_w, effective_h)
end

local function shutdown()
    clear_status_overlay()
    clear_frame_cache()
    run("quit")
    remove_thumbnail_files()
    close_ipc_file()
    if os_name ~= "windows" then
        os.remove(options.socket)
        os.remove(options.socket..".run")
    end
end

local function on_duration(prop, val)
    allow_fast_seek = (val or 30) >= 30
end

mp.observe_property("current-tracks/video", "native", function(name, value)
    if pre_0_33_0 then
        mp.unobserve_property(update_tracklist)
        pre_0_33_0 = false
    end
    update_property(name, value)
end)

mp.observe_property("track-list", "native", update_tracklist)
mp.observe_property("display-hidpi-scale", "native", update_property_dirty)
mp.observe_property("video-out-params", "native", update_property_dirty)
mp.observe_property("video-params", "native", update_property_dirty)
mp.observe_property("vf", "native", update_property_dirty)
mp.observe_property("cache", "native", update_property)
mp.observe_property("demuxer-via-network", "native", update_property)
mp.observe_property('demuxer-cache-state', 'native', function(name, value)
    update_property(name, value)
    try_network_prewarm()
end)
mp.observe_property("stream-open-filename", "native", update_property)
mp.observe_property("user-data/stream-cache/thumb-url", "native", function(name, value)
    local prev = properties[name]
    update_property(name, value)
    if value ~= prev and value and value ~= "" then
        network_stall_retries = 0
        prewarm_triggered = false
        prewarm_retries = 0
        prewarm_retry_after = 0
        if spawned and spawned_thumb_url ~= value then
            mp.msg.info("thumbfast: proxy thumb-url changed, restarting worker")
            run("quit")
            close_ipc_file()
            spawned = false
            spawn_waiting = false
            spawned_thumb_url = nil
            seek_dispatched_at = nil
            last_ready_seek_time = nil
        end
        if not spawned and show_thumbnail and last_seek_time ~= nil then
            clear_status_overlay()
            spawn(last_seek_time)
            if not file_timer:is_enabled() then file_timer:resume() end
            return
        end
    end
    try_network_prewarm()
end)
mp.observe_property("user-data/stream-cache/thumb-policy", "native", update_property)
mp.observe_property("user-data/visual_bookmark/open", "bool", function(name, value)
    update_property(name, value)
    if value then clear() end
end)
mp.observe_property("macos-app-activation-policy", "native", update_property)
mp.observe_property("current-vo", "native", update_property)
mp.observe_property("video-rotate", "native", update_property)
mp.observe_property("path", "native", update_property)
mp.observe_property("vid", "native", sync_changes)
mp.observe_property("edition", "native", sync_changes)
mp.observe_property("duration", "native", on_duration)

mp.register_script_message("thumb", thumb)
mp.register_script_message("clear", clear)

mp.register_event("file-loaded", file_load)
mp.register_event("shutdown", shutdown)

mp.register_idle(watch_changes)
