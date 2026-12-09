-- auto_loudnorm.lua – auto‑detect multi‑channel tracks and add a loudness‑normalising filter
-- 2025‑07‑03
--
-- Edit the table below to suit your needs.  The script will:
--   • add the chosen filter whenever the playing track has ≥ min_channels
--   • remove it again when you switch to a stereo / mono track
--   • log what it’s doing when debug = true
--------------------------------------------------------------------------------
local mp = require 'mp'

local o = {
    filter       = "lavfi=[lowshelf=frequency=100:gain=-2.5,dynaudnorm=compress=27.0:gausssize=53]", -- any af‑compatible string
    label        = "autonorm",     -- unique label so we can later remove it
    min_channels = 3,              -- 3 = needs centre or LFE → treat as surround
    debug        = false           -- set true to print debug lines
}

local function log(msg)
    if o.debug then mp.msg.info("[autonorm] " .. msg) end
end

-- check whether our filter (or a manual loudnorm/dynaudnorm filter) is already active
local function has_filter()
    local af = mp.get_property_native("af", {})
    for _, f in ipairs(af) do
        if f["label"] == o.label then return true end
    end
    return false
end

local function has_manual_norm()
    local af = mp.get_property_native("af", {})
    for _, f in ipairs(af) do
        if f["label"] == "loudnorm" or f["label"] == "dynaudnorm" then return true end
    end
    return false
end

local function update_filter(enable)
    if enable and not has_filter() and not has_manual_norm() then
        log("adding filter " .. o.filter)
        mp.commandv("af", "add", "@" .. o.label .. ":" .. o.filter)
    elseif not enable and has_filter() then
        log("removing filter")
        mp.commandv("af", "remove", "@" .. o.label)
    end
end

local function evaluate()
    local ch = mp.get_property_number("audio-params/channel-count", 0)
    if ch == 0 then
        log("no active track – clear filter")
        update_filter(false)
        return
    end
    log("channel count = " .. ch)
    update_filter(ch >= o.min_channels)
end

-- run once at file‑load and keep watching for later changes
mp.register_event("file-loaded", evaluate)
mp.observe_property("aid", "number", evaluate)                   -- track changed
mp.observe_property("audio-params/channel-count", "number", evaluate) -- channel layout changed

log("autonorm script initialised")
