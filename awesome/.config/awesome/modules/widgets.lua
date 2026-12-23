-- Widgets shown on the right side of the bar, plus on-screen popups (OSD)
-- for volume and brightness.
local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local naughty   = require("naughty")
local GLib      = require("lgi").GLib

local dpi = beautiful.xresources.apply_dpi

local colors = beautiful.dracula or {}
local widgets = {}

local function colored(text, color)
    if not color then return text end
    return string.format('<span foreground="%s">%s</span>', color, text)
end

-- "cpu 12%": dimmed name, then the value
local function label(name, value)
    return colored(name, colors.comment) .. " " .. value
end

-- {{{ OSD: one notification per kind that replaces itself, e.g. while holding a volume key
local osd_ids = {}

-- pct = nil shows only the title (e.g. "Microphone muted")
function widgets.osd(kind, title, pct)
    local text = title
    if pct then
        local filled = math.floor(math.min(pct, 100) / 5 + 0.5)
        text = string.format("%s  %d%%\n%s%s", title, pct,
            colored(string.rep("━", filled), colors.purple),
            colored(string.rep("━", 20 - filled), colors.selection))
    end
    local n = naughty.notify({
        text        = text,
        timeout     = 1.5,
        replaces_id = osd_ids[kind],
        position    = "top_middle",
        ignore_suspend = true,  -- you pressed the key, so show it even in do-not-disturb
    })
    if n then osd_ids[kind] = n.id end
end
-- }}}

-- Separator between widgets: a short vertical line with space on both sides,
-- scaled for screen s. Every place in a bar needs its own (bar.lua makes them).
function widgets.new_separator(s)
    return wibox.widget {
        widget       = wibox.widget.separator,
        orientation  = "vertical",
        forced_width = dpi(2 * beautiful.bar_padding + 1, s),
        span_ratio   = 0.5,
        thickness    = dpi(1, s),
        color        = colors.selection,
    }
end

-- {{{ Do not disturb (Mod4+Shift+d): notifications are held back and shown when it
-- is turned off. The bar shows "dnd" while it is on. Battery warnings and the
-- volume/brightness popups still appear.
widgets.dnd = {}
local dnd_indicators = setmetatable({}, { __mode = "k" })  -- one per bar

-- The "dnd" indicator for screen s's bar
function widgets.dnd.new(s)
    local w = wibox.widget {
        {
            markup = colored("dnd", colors.orange),
            widget = wibox.widget.textbox,
        },
        widgets.new_separator(s),
        visible = naughty.is_suspended(),
        layout  = wibox.layout.fixed.horizontal,
    }
    dnd_indicators[w] = true
    return w
end

function widgets.dnd.toggle()
    naughty.toggle()
    for w in pairs(dnd_indicators) do w.visible = naughty.is_suspended() end
end
-- }}}

-- {{{ Clock (German format via LC_TIME) with a month calendar on click
widgets.clock = wibox.widget.textclock(
    colored("%a %d.%m.", colors.comment) .. " <b>%H:%M</b>")
widgets.calendar = awful.widget.calendar_popup.month({
    start_sunday  = false,
    long_weekdays = true,
    spacing       = dpi(4),
    style_month   = { border_color = colors.purple, border_width = dpi(2), padding = dpi(10) },
    style_header  = { fg_color = colors.purple, border_width = 0 },
    style_weekday = { fg_color = colors.comment, border_width = 0 },
    style_normal  = { border_width = 0 },
    style_focus   = { fg_color = colors.bg, bg_color = colors.purple, border_width = 0 },
})
widgets.calendar:attach(widgets.clock, "tr", { on_hover = false })
-- }}}

local function read_line(path)
    local f = io.open(path)
    if not f then return nil end
    local line = f:read("l")
    f:close()
    return line
end

-- Aggregate CPU usage over the last interval, not since boot.
widgets.cpu = wibox.widget.textbox(label("cpu", "?"))
local last_total, last_idle
local function update_cpu()
    local line = read_line("/proc/stat")
    local counters = line and line:match("^cpu%s+(.+)")
    if not counters then return end

    local total, idle, fields = 0, 0, 0
    for counter in counters:gmatch("%S+") do
        fields = fields + 1
        if fields > 8 then break end  -- guest and guest_nice are already counted
        local ticks = tonumber(counter)
        if not ticks then return end
        total = total + ticks
        if fields == 4 or fields == 5 then idle = idle + ticks end  -- idle and iowait
    end
    if fields < 4 then return end

    if last_total and total > last_total then
        local elapsed = total - last_total
        local busy = elapsed - (idle - last_idle)
        local pct = (100 * busy) // elapsed
        widgets.cpu:set_markup(label("cpu", math.max(0, math.min(100, pct)) .. "%"))
    end
    last_total, last_idle = total, idle
end
gears.timer({ timeout = 2, autostart = true, call_now = true, callback = update_cpu })

-- {{{ Battery: red below 20%, yellow below 50%, green otherwise.
-- "+" = charging, "-" = discharging. Warns once at 10% and once at 5% while discharging;
-- the warnings are re-armed once the charger is plugged in.
-- widgets.battery is nil on machines without a battery (the bar then leaves it out).

-- First system battery in /sys/class/power_supply (BAT0, BAT1, CMB0, ...).
-- Skips device batteries such as a wireless mouse (scope = Device).
local function find_battery()
    local base = "/sys/class/power_supply/"
    local ok, dir = pcall(GLib.Dir.open, base, 0)
    if not ok or not dir then return nil end
    -- No dir:close(): lgi closes it when garbage-collected.
    for name in function() return dir:read_name() end do
        local path = base .. name .. "/"
        if read_line(path .. "type") == "Battery"
            and read_line(path .. "scope") ~= "Device"
            and read_line(path .. "present") ~= "0" then
            return path
        end
    end
end

local battery_path = find_battery()
local battery_warn_levels = { 10, 5 }
local battery_warned = {}

local function battery_number(attr)
    return tonumber(read_line(battery_path .. attr))
end

local function battery_capacity()
    local pct = battery_number("capacity")
    if pct then return pct end
    -- Some drivers only expose raw energy or charge counters.
    for _, kind in ipairs({ "energy", "charge" }) do
        local remaining, full = battery_number(kind .. "_now"), battery_number(kind .. "_full")
        if remaining and full and full > 0 then return 100 * remaining / full end
    end
end

-- Only divide matching units: energy/power or charge/current, both in hours.
local function battery_time_left()
    local remaining, rate = battery_number("energy_now"), battery_number("power_now")
    if not remaining or not rate or rate == 0 then
        remaining, rate = battery_number("charge_now"), battery_number("current_now")
    end
    if not remaining or remaining < 0 or not rate or rate == 0 then return nil end
    local minutes = math.floor(60 * remaining / math.abs(rate))
    return string.format("%02d:%02d", minutes // 60, minutes % 60)
end

local function update_battery()
    local pct = battery_capacity()
    if not pct or read_line(battery_path .. "present") == "0" then
        widgets.battery:set_markup(label("bat", "?"))
        return
    end
    pct = math.floor(math.max(0, math.min(100, pct)))
    local status = read_line(battery_path .. "status")
    local discharging = status == "Discharging"
    local time = discharging and battery_time_left() or nil

    if discharging then
        -- Warn only for the lowest level reached (e.g. one warning, not two, when
        -- waking up at 4%), and count the higher levels as warned too.
        local reached
        for _, level in ipairs(battery_warn_levels) do
            if pct <= level and (not reached or level < reached) then reached = level end
        end
        if reached and not battery_warned[reached] then
            for _, level in ipairs(battery_warn_levels) do
                if level >= reached then battery_warned[level] = true end
            end
            naughty.notify({
                preset = naughty.config.presets.critical,
                ignore_suspend = true,  -- also in do-not-disturb
                title  = "Battery low: " .. pct .. "%",
                text   = "Plug in the charger" .. (time and " (" .. time .. "h left)." or "."),
            })
        end
    elseif status == "Charging" or status == "Full" or status == "Not charging" then
        battery_warned = {}
    end

    local color = (pct < 20 and colors.red) or (pct < 50 and colors.yellow) or colors.green
    local value = (status == "Charging" and "+" or "") .. pct .. "%"
    if time then value = value .. " " .. time .. "h" end
    widgets.battery:set_markup(label("bat", colored(value, color)))
end

if battery_path then
    widgets.battery = wibox.widget.textbox()
    gears.timer({ timeout = 10, autostart = true, call_now = true, callback = update_battery })
end
-- }}}

-- {{{ Volume (PipeWire via wpctl). Click: mute, scroll: change volume.
local volume_box = wibox.widget.textbox()
widgets.volume = { widget = volume_box }

-- Reads the current volume, updates the bar and, with show_osd, shows a popup
function widgets.volume.update(show_osd)
    awful.spawn.easy_async("wpctl get-volume @DEFAULT_AUDIO_SINK@", function(out)
        -- Output: "Volume: 0.40" or "Volume: 0.40 [MUTED]" (decimal may be "," in German locales)
        local int, frac = out:match("(%d+)[.,](%d+)")
        if not int then
            volume_box:set_markup(label("vol", "?"))
            return
        end
        local pct = math.floor(tonumber(int) * 100 + tonumber(frac) * 10 ^ (2 - #frac) + 0.5)
        local muted = out:find("MUTED") ~= nil
        if muted then
            volume_box:set_markup(label("vol", colored("muted", colors.comment)))
        else
            volume_box:set_markup(label("vol", pct .. "%"))
        end
        if show_osd then
            widgets.osd("volume", muted and "Volume (muted)" or "Volume", pct)
        end
    end)
end

-- Runs a wpctl command, then updates the bar and shows the popup
function widgets.volume.run(cmd)
    awful.spawn.easy_async(cmd, function() widgets.volume.update(true) end)
end

widgets.volume.cmd = {
    up        = "wpctl set-volume -l 1.0 @DEFAULT_AUDIO_SINK@ 5%+",
    down      = "wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-",
    mute      = "wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle",
    mic_mute  = "wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle",
}

function widgets.volume.toggle_mic()
    awful.spawn.easy_async(widgets.volume.cmd.mic_mute, function()
        awful.spawn.easy_async("wpctl get-volume @DEFAULT_AUDIO_SOURCE@", function(out)
            widgets.osd("mic", out:find("MUTED") and "Microphone muted" or "Microphone on")
        end)
    end)
end

volume_box:buttons(gears.table.join(
    awful.button({ }, 1, function() widgets.volume.run(widgets.volume.cmd.mute) end),
    awful.button({ }, 4, function() widgets.volume.run(widgets.volume.cmd.up) end),
    awful.button({ }, 5, function() widgets.volume.run(widgets.volume.cmd.down) end)
))

-- Catch changes made elsewhere (e.g. pavucontrol, headphones plugged in):
-- `pactl subscribe` prints a line for every audio event. Events come in bursts,
-- so wait briefly and update once. Restarts itself if PipeWire restarts.
local volume_debounce = gears.timer({
    timeout = 0.1, single_shot = true, callback = function() widgets.volume.update() end,
})
local volume_watch_pid

local function watch_volume()
    volume_watch_pid = awful.spawn.with_line_callback("pactl subscribe", {
        stdout = function(line)
            -- "on sink #" but not "on sink-input #" (individual app streams)
            if line:find("on sink #", 1, true) or line:find("on server", 1, true) then
                volume_debounce:again()
            end
        end,
        exit = function()
            volume_watch_pid = nil
            gears.timer.start_new(3, function() watch_volume() return false end)
        end,
    })
    if type(volume_watch_pid) ~= "number" then volume_watch_pid = nil end
end

watch_volume()
widgets.volume.update()

-- Don't leave the watcher running after an awesome restart
awesome.connect_signal("exit", function()
    if volume_watch_pid then awesome.kill(volume_watch_pid, awesome.unix_signal.SIGTERM) end
end)
-- }}}

-- {{{ Brightness (brightnessctl). -n keeps the screen from going fully dark.
widgets.brightness = {}

function widgets.brightness.change(arg)
    awful.spawn.easy_async({ "brightnessctl", "-m", "-n", "set", arg }, function(out)
        -- Machine-readable output: "device,class,current,45%,max"
        local pct = tonumber(out:match(",(%d+)%%,"))
        if pct then widgets.osd("brightness", "Brightness", pct) end
    end)
end
-- }}}

return widgets
