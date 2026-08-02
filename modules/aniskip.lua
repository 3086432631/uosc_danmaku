local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")

local M = {}
local state = {}
local cache = {}
local labels = {op = "片头", ed = "片尾"}

local function expand(path)
    return mp.command_native({"expand-path", path})
end

local function read_cache()
    local file = io.open(expand(options.aniskip_cache_path), "rb")
    if not file then return {} end
    local parsed = utils.parse_json(file:read("*a"))
    file:close()
    return type(parsed) == "table" and parsed or {}
end

local function write_cache()
    local file, err = io.open(expand(options.aniskip_cache_path), "wb")
    if not file then
        msg.warn("[AniSkip] 无法写入缓存：" .. tostring(err))
        return
    end
    file:write(utils.format_json(cache))
    file:close()
end

local function request_json(url, callback)
    local args = make_danmaku_request_args("GET", url)
    local target = table.remove(args)
    args[#args + 1] = "--connect-timeout"
    args[#args + 1] = "10"
    args[#args + 1] = "--max-time"
    args[#args + 1] = "30"
    args[#args + 1] = "--retry"
    args[#args + 1] = "2"
    args[#args + 1] = "--retry-all-errors"
    if options.aniskip_proxy ~= "" then
        args[#args + 1] = "-x"
        args[#args + 1] = options.aniskip_proxy
    end
    args[#args + 1] = target
    call_cmd_async(args, function(err, stdout)
        if err then
            callback(nil, err)
            return
        end
        local data = utils.parse_json(stdout or "")
        if type(data) ~= "table" then
            callback(nil, "返回内容不是合法 JSON")
            return
        end
        callback(data)
    end)
end

local function reset()
    state = {
        generation = (state.generation or 0) + 1,
        anime_id = nil,
        episode = nil,
        anime_title = "",
        match_server = "",
        mapping = nil,
        intervals = {},
        skipped = {},
        fetching = false,
        countdown = nil,
        disabled_for_episode = false,
        after_ed_notified = false,
        result = "等待弹幕识别本集",
    }
end

local function interval_text(interval)
    if not interval then return "无数据" end
    return string.format("%.2f-%.2f 秒", interval.start, interval.finish)
end

local function option_value(value)
    if type(value) == "boolean" then return value and "yes" or "no" end
    return tostring(value)
end

local function write_config_option(key, value)
    local path = expand("~~/script-opts/" .. mp.get_script_name() .. ".conf")
    local file = io.open(path, "rb")
    local content = ""
    if file then
        content = file:read("*a")
        file:close()
    end
    local normalized = content:gsub("\r\n", "\n"):gsub("\r", "\n")
    local lines, replaced = {}, false
    for line in (normalized .. "\n"):gmatch("(.-)\n") do
        if line:match("^%s*" .. key .. "%s*=") then
            lines[#lines + 1] = key .. "=" .. option_value(value)
            replaced = true
        elseif line ~= "" or #lines > 0 then
            lines[#lines + 1] = line
        end
    end
    if not replaced then lines[#lines + 1] = key .. "=" .. option_value(value) end
    file = io.open(path, "wb")
    if not file then return false end
    file:write(table.concat(lines, "\r\n"), "\r\n")
    file:close()
    return true
end

local function apply_skip_result(data, mapping)
    state.mapping = mapping
    state.intervals = {}
    for _, item in ipairs(data.results or {}) do
        local interval = item.interval or {}
        local kind = item.skipType
        local start_time = tonumber(interval.startTime)
        local end_time = tonumber(interval.endTime)
        if (kind == "op" or kind == "ed") and start_time and end_time and end_time > start_time then
            state.intervals[kind] = {start = start_time, finish = end_time}
        end
    end
    if next(state.intervals) then
        state.result = "已匹配 OP/ED"
        mp.osd_message("AniSkip：已匹配本集片头/片尾", 2)
    else
        state.result = "本集暂无 OP/ED 数据"
        msg.info("[AniSkip] 本集暂无 OP/ED 数据")
    end
end

local function fetch_skip_times(mal_id, generation, callback)
    local duration = mp.get_property_number("duration", 0)
    if duration <= 0 or not state.episode then
        callback(nil, "尚未取得视频时长或集数")
        return
    end
    local url = string.format(
        "https://api.aniskip.com/v2/skip-times/%d/%d?types=op&types=ed&episodeLength=%.3f",
        tonumber(mal_id), tonumber(state.episode), duration
    )
    request_json(url, function(data, err)
        if generation ~= state.generation then return end
        if not data then callback(nil, err) return end
        callback(data)
    end)
end

local function as_list(value)
    if value == nil then return {} end
    if type(value) == "table" then return value end
    return {value}
end

local function resolve_mapping(generation)
    state.fetching = true
    state.result = "正在映射 AniDB → MyAnimeList"
    local url = "https://animap.id/api/map/anidb/" .. tostring(state.anime_id)
    request_json(url, function(data, err)
        if generation ~= state.generation then return end
        if not data then
            state.fetching = false
            state.result = "作品映射失败"
            msg.warn("[AniSkip] AniMap 请求失败：" .. tostring(err))
            return
        end

        local mappings = data.mal_id and {data} or data
        local candidates = {}
        for _, mapping in ipairs(mappings) do
            for _, mal_id in ipairs(as_list(mapping.mal_id)) do
                if tonumber(mal_id) then
                    candidates[#candidates + 1] = {mal_id = tonumber(mal_id), title = mapping.title}
                end
            end
        end

        local index = 1
        local last_error = nil
        local function try_next()
            if generation ~= state.generation then return end
            local mapping = candidates[index]
            if not mapping then
                state.fetching = false
                state.result = last_error and "AniSkip 请求失败" or "AniSkip 未收录本集"
                if last_error then
                    msg.warn("[AniSkip] 所有候选请求均失败：" .. tostring(last_error))
                else
                    msg.info("[AniSkip] 所有候选作品均无本集 OP/ED 数据")
                end
                return
            end
            fetch_skip_times(mapping.mal_id, generation, function(result, fetch_err)
                if not result then
                    last_error = fetch_err
                    msg.debug("[AniSkip] 候选请求失败：" .. tostring(fetch_err))
                    index = index + 1
                    try_next()
                    return
                end
                if result.found and #(result.results or {}) > 0 then
                    state.fetching = false
                    cache[tostring(state.anime_id)] = mapping
                    write_cache()
                    apply_skip_result(result, mapping)
                else
                    index = index + 1
                    try_next()
                end
            end)
        end
        try_next()
    end)
end

local function update_metadata()
    local prefix = string.format("user-data/%s/", mp.get_script_name())
    state.anime_id = mp.get_property_number(prefix .. "anime-id")
    state.episode = mp.get_property_number(prefix .. "episode-number")
    state.anime_title = mp.get_property(prefix .. "anime-title", "")
    state.match_server = mp.get_property(prefix .. "match-server", "")
    if not state.anime_id or not state.episode then return end

    local generation = state.generation
    if not state.match_server:find("api%.dandanplay%.") then
        state.result = "自建服务未提供可信 AniDB ID"
        msg.info("[AniSkip] 跳过映射：当前结果不是来自弹弹play官方服务")
        return
    end

    local mapping = cache[tostring(state.anime_id)]
    if mapping and tonumber(mapping.mal_id) then
        state.fetching = true
        state.result = "正在查询 AniSkip"
        fetch_skip_times(mapping.mal_id, generation, function(data, err)
            if generation ~= state.generation then return end
            state.fetching = false
            if not data then
                state.result = "AniSkip 请求失败"
                msg.warn("[AniSkip] 请求失败：" .. tostring(err))
                return
            end
            if data.found then
                apply_skip_result(data, mapping)
            else
                state.result = "本集暂无 OP/ED 数据"
            end
        end)
    else
        resolve_mapping(generation)
    end
end

local function cancel_countdown(silent)
    if not state.countdown then
        if not silent then mp.osd_message("AniSkip：当前没有等待中的跳过", 2) end
        return
    end
    local kind = state.countdown.kind
    state.skipped[kind] = true
    state.countdown = nil
    if not silent then mp.osd_message("已取消本集" .. labels[kind] .. "自动跳过", 2) end
end

local function begin_countdown(kind, interval)
    state.countdown = {
        kind = kind,
        interval = interval,
        deadline = mp.get_time() + math.max(0, options.aniskip_countdown),
        shown = -1,
    }
    if kind == "ed" and options.aniskip_notify_after_ed and not state.after_ed_notified then
        local remaining = mp.get_property_number("duration", 0) - interval.finish
        if remaining >= options.aniskip_after_ed_threshold then
            state.after_ed_notified = true
            mp.osd_message(string.format(
                "片尾结束后还有约 %d 秒内容（可能含预告或彩蛋）",
                math.floor(remaining + 0.5)
            ), 4)
        end
    end
end

local function check_position()
    if state.disabled_for_episode then return end
    local pos = mp.get_property_number("time-pos", -1)
    if pos < 0 then return end

    if state.countdown then
        local current = state.countdown
        if pos < current.interval.start - 1 or pos >= current.interval.finish - 0.2 then
            state.countdown = nil
            return
        end
        local remaining = math.max(0, math.ceil(current.deadline - mp.get_time()))
        if remaining ~= current.shown then
            current.shown = remaining
            mp.osd_message(string.format("检测到%s，%d 秒后自动跳过", labels[current.kind], remaining), 1.1)
        end
        if mp.get_time() >= current.deadline then
            state.skipped[current.kind] = true
            state.countdown = nil
            mp.commandv("seek", current.interval.finish, "absolute+exact")
            mp.osd_message("已跳过" .. labels[current.kind], 1.5)
        end
        return
    end

    if not options.aniskip_auto_skip then return end
    for _, kind in ipairs({"op", "ed"}) do
        local enabled = (kind == "op" and options.aniskip_skip_op)
            or (kind == "ed" and options.aniskip_skip_ed)
        local interval = state.intervals[kind]
        if enabled and interval and not state.skipped[kind]
            and pos >= interval.start and pos < interval.finish - 0.5 then
            begin_countdown(kind, interval)
            return
        end
    end
end

local function show_status()
    local text = string.format(
        "AniSkip\n作品：%s\nAniDB：%s / MAL：%s / 第%s集\nOP：%s\nED：%s\n状态：%s",
        state.anime_title ~= "" and state.anime_title or "未识别",
        tostring(state.anime_id or "?"),
        tostring(state.mapping and state.mapping.mal_id or "?"),
        tostring(state.episode or "?"),
        interval_text(state.intervals.op), interval_text(state.intervals.ed),
        state.disabled_for_episode and "本集已禁用" or state.result
    )
    msg.info("[AniSkip] " .. text:gsub("\n", "；"))
    mp.osd_message(text, 6)
end

local function toggle_episode()
    state.disabled_for_episode = not state.disabled_for_episode
    if state.disabled_for_episode then cancel_countdown(true) end
    mp.osd_message(
        state.disabled_for_episode and "AniSkip：本集已禁用" or "AniSkip：本集已恢复",
        3
    )
end

local function enabled_text(value)
    return value and "已开启" or "已关闭"
end

local function menu_data()
    local countdown_items = {}
    for _, seconds in ipairs({0, 3, 5, 10}) do
        countdown_items[#countdown_items + 1] = {
            title = seconds == 0 and "立即跳过" or tostring(seconds) .. " 秒",
            active = tonumber(options.aniskip_countdown) == seconds,
            value = {"script-message-to", mp.get_script_name(), "aniskip-set-countdown", tostring(seconds)},
        }
    end
    return {
        type = "aniskip-settings",
        title = "AniSkip 自动跳过设置",
        search_style = "disabled",
        items = {
            {
                title = "自动跳过",
                hint = enabled_text(options.aniskip_auto_skip),
                active = options.aniskip_auto_skip,
                value = {"script-message-to", mp.get_script_name(), "aniskip-toggle-option", "aniskip_auto_skip"},
            },
            {
                title = "跳过片头 OP",
                hint = enabled_text(options.aniskip_skip_op),
                active = options.aniskip_skip_op,
                value = {"script-message-to", mp.get_script_name(), "aniskip-toggle-option", "aniskip_skip_op"},
            },
            {
                title = "跳过片尾 ED",
                hint = enabled_text(options.aniskip_skip_ed),
                active = options.aniskip_skip_ed,
                value = {"script-message-to", mp.get_script_name(), "aniskip-toggle-option", "aniskip_skip_ed"},
            },
            {title = "跳过倒计时", hint = tostring(options.aniskip_countdown) .. " 秒", items = countdown_items},
            {
                title = "片尾后内容提醒",
                hint = enabled_text(options.aniskip_notify_after_ed),
                active = options.aniskip_notify_after_ed,
                value = {"script-message-to", mp.get_script_name(), "aniskip-toggle-option", "aniskip_notify_after_ed"},
            },
            {
                title = "本集禁用/恢复",
                hint = state.disabled_for_episode and "本集已禁用" or "本集正常",
                active = state.disabled_for_episode,
                value = {"script-message-to", mp.get_script_name(), "aniskip-toggle-episode"},
            },
            {
                title = "取消当前倒计时",
                hint = state.countdown and (labels[state.countdown.kind] .. "等待中") or "当前没有倒计时",
                value = {"script-message-to", mp.get_script_name(), "aniskip-cancel"},
            },
            {
                title = "查看匹配状态",
                hint = state.result,
                value = {"script-message-to", mp.get_script_name(), "aniskip-status"},
            },
        },
    }
end

local function send_menu(action)
    mp.commandv("script-message-to", "uosc", action, utils.format_json(menu_data()))
end

local function open_menu()
    if uosc_available then send_menu("open-menu") else show_status() end
end

local configurable_options = {
    aniskip_auto_skip = "自动跳过",
    aniskip_skip_op = "跳过片头 OP",
    aniskip_skip_ed = "跳过片尾 ED",
    aniskip_notify_after_ed = "片尾后内容提醒",
}

local function toggle_option(name)
    local label = configurable_options[name]
    if not label then return end
    local value = not options[name]
    if not write_config_option(name, value) then
        mp.osd_message("AniSkip：配置保存失败", 3)
        return
    end
    options[name] = value
    if not value and state.countdown then cancel_countdown(true) end
    mp.osd_message(label .. "：" .. enabled_text(value), 2)
    send_menu("update-menu")
end

local function set_countdown(raw_value)
    local value = tonumber(raw_value)
    if not value or value < 0 or value > 60 then return end
    value = math.floor(value + 0.5)
    if not write_config_option("aniskip_countdown", value) then
        mp.osd_message("AniSkip：配置保存失败", 3)
        return
    end
    options.aniskip_countdown = value
    if state.countdown then
        state.countdown.deadline = mp.get_time() + value
        state.countdown.shown = -1
    end
    mp.osd_message("AniSkip 倒计时：" .. tostring(value) .. " 秒", 2)
    send_menu("update-menu")
end

function M.setup()
    cache = read_cache()
    reset()
    local episode_property = string.format("user-data/%s/episode-id", mp.get_script_name())
    mp.register_event("start-file", reset)
    mp.observe_property(episode_property, "native", function(_, value)
        if value ~= nil then update_metadata() end
    end)
    mp.add_periodic_timer(0.25, check_position)
    mp.add_key_binding(options.aniskip_status_key, "aniskip-status", show_status)
    mp.add_key_binding(options.aniskip_cancel_key, "aniskip-cancel", function() cancel_countdown(false) end)
    mp.register_script_message("aniskip-status", show_status)
    mp.register_script_message("aniskip-cancel", function() cancel_countdown(false) end)
    mp.register_script_message("aniskip-toggle-episode", toggle_episode)
    mp.register_script_message("aniskip-open-menu", open_menu)
    mp.register_script_message("aniskip-toggle-option", toggle_option)
    mp.register_script_message("aniskip-set-countdown", set_countdown)
    msg.info("[AniSkip] 自动跳过已开启")
end

return M
