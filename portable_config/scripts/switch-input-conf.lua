-- switch-input-conf.lua  (single input.conf, toggle MBTN_RIGHT menu only)
local mp = require"mp"
local opt = { quiet_startup = false }
require"mp.options".read_options(opt, "switch_input_conf")

---------------- 可自定义 ----------------
local MODES = {
  { name = "Windows 原生菜单", rule = "MBTN_RIGHT context-menu" },
  { name = "uosc 菜单",        rule = "MBTN_RIGHT script-message-to uosc menu" },
}
local STATE  = "~~/files/switch_input_state.txt"       -- 状态文件
local HOTKEY = "F9"                                    -- 切换键
------------------------------------------

local function ex(p) return mp.command_native({ "expand-path", p }) end

local idx = 1 do
  local f = io.open(ex(STATE), "r")
  idx = tonumber(f and f:read"*l") or 1
  if f then f:close() end
  if not MODES[idx] then idx = 1 end
end

local function save()
  local ok, err = pcall(function()
    local f = assert(io.open(ex(STATE), "w"))
    f:write(idx); f:close()
  end)
  if not ok then mp.msg.error("写状态失败: " .. (err or "")) end
end

local function apply_mode(show_success)
  local mode = MODES[idx]
  local ok, err = pcall(mp.command_native, { "load-input-conf", "memory://" .. mode.rule })
  if ok then
    if show_success then mp.osd_message("✔ 右键菜单已切换为: " .. mode.name, 2) end
    save()
  else
    mp.osd_message("❌ 右键菜单切换失败", 3)
    mp.msg.error("load-input-conf 失败: " .. tostring(err))
  end
end

mp.add_key_binding(HOTKEY, "toggle-input-conf", function()
  idx = idx % #MODES + 1
  apply_mode(true)          -- 热键切换时总是提示
end)

apply_mode(not opt.quiet_startup) -- 启动时，根据选项决定是否提示
