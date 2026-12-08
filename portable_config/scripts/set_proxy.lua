local mp = require 'mp'

-- 异步调用轻量级原生 reg.exe 读取 Windows 系统代理（无 PowerShell 冷启动阻塞）
mp.command_native_async({
    name = "subprocess",
    args = { "reg", "query", "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings" },
    playback_only = false,
    capture_stdout = true,
    capture_stderr = true,
}, function(success, ret, _)
    if not success or not ret or ret.status ~= 0 or not ret.stdout or ret.stdout == "" then
        return
    end

    local out = ret.stdout
    local enabled = out:match("ProxyEnable%s+REG_DWORD%s+0x(%x+)")
    if not enabled or tonumber(enabled, 16) ~= 1 then
        return
    end

    local raw_server = out:match("ProxyServer%s+REG_SZ%s+([^\r\n]+)")
    if not raw_server then return end

    -- 优先匹配 http=host:port，否则匹配首个 host:port（支持含连字符 - 的域名）
    local proxy = raw_server:match("http=([%w%.%-]+:%d+)") or raw_server:match("([%w%.%-]+:%d+)")
    if not proxy or proxy == "" then return end

    proxy = "http://" .. proxy

    -- 设置 http-proxy
    if mp.get_property("http-proxy") == "" then
        mp.set_property("http-proxy", proxy)
        mp.msg.info("Auto set http-proxy: " .. proxy)
    end

    -- 设置 ytdl 代理
    local raw_options = mp.get_property_native("options/ytdl-raw-options")
    if raw_options and (not raw_options["proxy"] or raw_options["proxy"] == "") then
        raw_options["proxy"] = proxy
        mp.set_property_native("options/ytdl-raw-options", raw_options)
    end
end)