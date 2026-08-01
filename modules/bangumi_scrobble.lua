local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")

local M = {}
local state = {}

local function expand(path)
    return mp.command_native({"expand-path", path})
end

local function python_executable()
    if options.bangumi_python_path ~= "" then
        return expand(options.bangumi_python_path)
    end
    local executable = mp.get_property("executable-path", "")
    local directory = utils.split_path(executable)
    local bundled = utils.join_path(directory, "python.exe")
    if utils.file_info(bundled) then return bundled end
    return PLATFORM == "windows" and "python" or "python3"
end

local function reset()
    state = {
        generation = (state.generation or 0) + 1,
        anime_id = nil,
        episode = nil,
        anime_title = "",
        episode_title = "",
        match_server = "",
        syncing = false,
        synced = false,
        result = nil,
    }
end

local function status_text()
    return string.format(
        "Bangumi 自动标记\n作品：%s\n集数：%s\n进度：%.1f%% / %.0f%%\n状态：%s",
        state.anime_title ~= "" and state.anime_title or "未识别",
        tostring(state.episode or "?"),
        mp.get_property_number("percent-pos", 0),
        options.bangumi_watched_percent,
        state.result or (state.syncing and "同步中" or "等待")
    )
end

local function show_status()
    mp.osd_message(status_text(), 6)
end

local function run_sync(force)
    if state.syncing or (state.synced and not force) then return end
    if not state.episode or state.anime_title == "" then
        mp.osd_message("Bangumi：尚未识别本集", 4)
        return
    end
    if options.bangumi_access_token == "" then
        state.result = "未配置 access token"
        mp.osd_message("Bangumi：请先配置 bangumi_access_token", 5)
        return
    end

    local generation = state.generation
    local bridge = utils.join_path(mp.get_script_directory(), "modules", "bangumi_bridge.py")
    local payload = {
        action = "sync",
        access_token = options.bangumi_access_token,
        private = options.bangumi_private,
        auto_complete = options.bangumi_auto_complete,
        proxy = options.bangumi_proxy,
        curl_path = options.bangumi_curl_path,
        cache_path = expand(options.bangumi_cache_path),
        anime_id = state.anime_id,
        anime_title = state.anime_title,
        episode = state.episode,
        use_animap = state.match_server:find("api%.dandanplay%.") ~= nil,
    }

    state.syncing = true
    state.result = "同步中"
    mp.command_native_async({
        name = "subprocess",
        args = {python_executable(), bridge},
        stdin_data = utils.format_json(payload),
        capture_stdout = true,
        capture_stderr = true,
        playback_only = false,
    }, function(success, result, error)
        if generation ~= state.generation then return end
        state.syncing = false
        local parsed = result and utils.parse_json(result.stdout or "")
        if not success or type(parsed) ~= "table" or not parsed.ok then
            local detail = parsed and parsed.error or (result and result.stderr) or error or "未知错误"
            state.result = "失败：" .. tostring(detail)
            msg.error("[Bangumi] " .. state.result)
            mp.osd_message("Bangumi 同步失败：" .. tostring(detail), 5)
            return
        end
        state.synced = true
        if parsed.completed then
            state.result = string.format("已标记第%s话；条目已设为看过", tostring(parsed.episode_sort))
        else
            state.result = string.format("已标记第%s话", tostring(parsed.episode_sort))
        end
        msg.info(string.format("[Bangumi] %s；subject=%s；episode=%s",
            state.result, tostring(parsed.subject_id), tostring(parsed.episode_id)))
        mp.osd_message("Bangumi：" .. state.result, 4)
    end)
end

local function update_metadata()
    local prefix = string.format("user-data/%s/", mp.get_script_name())
    local episode = mp.get_property_number(prefix .. "episode-number")
    local title = mp.get_property(prefix .. "anime-title", "")
    if not episode or title == "" then return end
    state.anime_id = mp.get_property_number(prefix .. "anime-id")
    state.episode = episode
    state.anime_title = title
    state.episode_title = mp.get_property(prefix .. "episode-title", "")
    state.match_server = mp.get_property(prefix .. "match-server", "")
    state.result = nil
    state.synced = false
    msg.info(string.format("[Bangumi] 已识别：%s / 第%s话", title, tostring(episode)))
end

local function check_progress()
    if state.syncing or state.synced or not state.episode then return end
    if mp.get_property_number("duration", 0) < options.bangumi_min_duration then return end
    if mp.get_property_number("percent-pos", 0) >= options.bangumi_watched_percent then
        run_sync(false)
    end
end

function M.setup()
    reset()
    local episode_property = string.format("user-data/%s/episode-id", mp.get_script_name())
    mp.register_event("start-file", reset)
    mp.observe_property(episode_property, "native", function(_, value)
        if value ~= nil then update_metadata() end
    end)
    mp.add_periodic_timer(1, check_progress)
    mp.add_key_binding(options.bangumi_status_key, "bangumi-scrobble-status", show_status)
    mp.register_script_message("bangumi-scrobble-status", show_status)
    mp.register_script_message("bangumi-scrobble-now", function() run_sync(true) end)
    if options.bangumi_access_token == "" then
        msg.warn("[Bangumi] 自动标记已开启，但尚未配置 bangumi_access_token")
    else
        msg.info("[Bangumi] 自动标记已开启")
    end
end

return M
