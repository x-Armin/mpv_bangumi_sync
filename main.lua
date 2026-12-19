local SCRIPT_NAME = "mpv_bangumi_sync"
local SCRIPT_VERSION = "1.1.1"

local config = require "src.config"
local sync_context = require "src.services.sync_context"
local stream_context = require "src.services.stream_context"
local bangumi_api = require "src.bangumi_api"
local db = require "src.db"
local utils = require "src.utils"
local mp_utils = require "mp.utils"
local json_store = require "src.core.json_store"
local episode_status = require "src.services.episode_status"
local match_identity = require "src.match_identity"
local ui_menu = require "src.UI.uosc_menu"
local ui_info = require "src.UI.draw_menu"
local manual_binding = require "src.services.manual_binding"
local manual_match = require "src.UI.manual_match"
local task = require "src.core.task"
local sync_queue = require "src.services.sync_queue"
local episode_cache = require "src.services.episode_cache"
local Options = config.options

mp.msg.info(string.format("%s v%s loaded", SCRIPT_NAME, SCRIPT_VERSION))

local CurrentEpContext
local UpdateEpisodeTimer
local UoscAvailable = false
local AutoMarkEnabled = Options.enable_auto_mark ~= false
local AutoMarkText = AutoMarkEnabled and "开启" or "禁用"
local CurrentNetworkMode
local NetworkModeOverride
local NetworkModeText = ""
local MatchMessage
local MATCHING = "正在匹配番剧…"
local match_task = task.slot()
local refresh_task = task.slot()
local update_episode_status_from_cache
local mark_current_episode_status
local EpisodeListRequest = 0
local CancelEpisodeList = nil
local NotInStorage = false

local function cancel_episode_list()
  EpisodeListRequest = EpisodeListRequest + 1
  if CancelEpisodeList then
    CancelEpisodeList()
    CancelEpisodeList = nil
  end
end

local function prune_db_on_start()
  local removed = db.prune({max_age_days = 30, remove_missing = false})
  if removed and removed > 0 then
    mp.msg.verbose("Pruned db records: " .. tostring(removed))
  end
end

prune_db_on_start()

mp.register_script_message("uosc-version", function()
  UoscAvailable = true
end)

local function reset_playback()
  match_task.cancel()
  refresh_task.cancel()
  manual_match.reset()
  cancel_episode_list()
  episode_cache.reset()
  ui_menu.close_info_menu()
  ui_info.reset()
  CurrentEpContext = nil
  MatchMessage = nil
  NotInStorage = false
  CurrentNetworkMode = nil
  NetworkModeText = ""
  if UpdateEpisodeTimer then
    UpdateEpisodeTimer:kill()
    UpdateEpisodeTimer = nil
  end
end

local function resolve_auto_mark_enabled(value)
  if value ~= nil then
    return value == true
  end
  return Options.enable_auto_mark ~= false
end

local function update_auto_mark_text()
  AutoMarkText = AutoMarkEnabled and "开启" or "禁用"
end

local function log_auto_mark_mode()
  if AutoMarkEnabled then
    mp.msg.info("自动点格子：开启")
  else
    mp.msg.info("自动点格子：禁用（仅展示，不同步）")
  end
end

local function stop_update_timer(reason)
  if UpdateEpisodeTimer then
    UpdateEpisodeTimer:kill()
    UpdateEpisodeTimer = nil
    if reason and reason ~= "" then
      mp.msg.verbose("停止进度检测定时器: " .. reason)
    end
  end
end

local function should_start_update_timer()
  local context = CurrentEpContext
  return AutoMarkEnabled
    and context ~= nil
    and context.matched == true
    and context.episodes_ready == true
    and not context.updating
    and context.watched ~= true
    and context.anime_info ~= nil
end

local function start_update_timer_if_needed()
  if UpdateEpisodeTimer then
    return
  end
  if not should_start_update_timer() then
    return
  end

  UpdateEpisodeTimer = mp.add_periodic_timer(5, function()
    if not AutoMarkEnabled then
      stop_update_timer("自动点格子已禁用")
      return
    end
    if not CurrentEpContext or CurrentEpContext.watched then
      stop_update_timer("当前集已看过")
      return
    end
    if not CurrentEpContext.episodes_ready then
      mp.msg.verbose("Bangumi 剧集未更新或更新失败，跳过更新")
      return
    end

    local current_time = mp.get_property_number("time-pos")
    local total_time = mp.get_property_number("duration")
    if not current_time or not total_time then
      return
    end
    local ratio = current_time / total_time
    local threshold = Options.progress_mark_threshold or 0.9
    if ratio < threshold then
      return
    end

    stop_update_timer("到达进度阈值，开始同步")
    mark_current_episode_status({status = 2, source = "auto", batch = true})
  end)
end

local function reconcile_update_timer()
  if should_start_update_timer() then
    start_update_timer_if_needed()
    return
  end
  stop_update_timer("当前模式无需进度检测")
end

local function get_current_db_path()
  local file_path = mp.get_property("path")
  if not file_path or file_path == "" then
    return nil
  end
  if utils.is_protocol(file_path) then
    return utils.stable_url_key(file_path)
  end
  return mp.command_native({"normalize-path", file_path})
end

local function get_current_cache_key()
  return match_identity.get_current().cache_key
end

local function is_current_stream()
  local path = mp.get_property("path")
  return utils.is_protocol(path)
end

local VIDEO_EXTENSIONS = {
  mp4 = true,
  mkv = true,
  webm = true,
  avi = true,
  mov = true,
  flv = true,
  ts = true,
  m2ts = true,
  mts = true,
  m4v = true,
  wmv = true,
}

local function get_url_host(path)
  if not path then
    return nil
  end
  local host = tostring(path):match("^%a[%w.+-]-://([^/:?#]+)")
  return host and host:lower() or nil
end

local function get_url_path(path)
  if not path then
    return ""
  end
  return tostring(path):match("^%a[%w.+-]-://[^/?#]+([^?#]*)") or ""
end

local function has_network_file_extension(path)
  local url_path = get_url_path(path):lower()
  local ext = url_path:match("%.([%w%d]+)$")
  return ext and VIDEO_EXTENSIONS[ext] == true
end

local function is_network_file_host(path)
  local host = get_url_host(path)
  if not host then
    return false
  end
  for _, configured in ipairs(config.config.network_file_hosts or {}) do
    if host == configured then
      return true
    end
  end
  return false
end

local function resolve_network_mode(path)
  if not utils.is_protocol(path) then
    return nil
  end
  if NetworkModeOverride then
    return NetworkModeOverride
  end
  if has_network_file_extension(path) or is_network_file_host(path) then
    return "file"
  end
  return "stream"
end

local function update_network_mode_text()
  if CurrentNetworkMode == "file" then
    NetworkModeText = "完整文件"
  elseif CurrentNetworkMode == "stream" then
    NetworkModeText = "流媒体"
  else
    NetworkModeText = ""
  end
end

local function is_current_stream_mode()
  return resolve_network_mode(mp.get_property("path")) == "stream"
end

local function get_info_menu_state()
  local context = CurrentEpContext or {}
  return {
    MatchMessage = MatchMessage,
    NotInStorage = NotInStorage,
    EpisodesData = context.episodes,
    UoscAvailable = UoscAvailable,
    CurrentEpisodeInfo = context.episode_info,
    EpisodeStatusText = context.status_text,
    EpisodeProgressText = context.progress_text,
    AutoMarkText = AutoMarkText,
    IsNetworkPath = is_current_stream(),
    NetworkModeText = NetworkModeText,
  }
end

local function update_info_menu_view()
  ui_menu.update_info_menu(get_info_menu_state())
end

local function compose_sync_message(collection_update_message, sync_message)
  if collection_update_message and collection_update_message ~= "" then
    return collection_update_message .. "\n" .. sync_message
  end
  return sync_message
end

local function set_current_ep_context(context)
  CurrentEpContext = context
  local info = context.episode_info
  context.episode_id = context.episode_id or (info and info.episodeId)
  context.bgm_id = context.bgm_id or (context.anime_info and context.anime_info.bgm_id)
  context.episodes_path = context.episode_id and db.get_path(context.episode_id,
    info and info.manualEpisode and "episodes_all" or "episodes")
  update_episode_status_from_cache(context.episodes)
  ui_info.notify_match(context)
end

local function log_context_loaded_summary()
  local info = CurrentEpContext.episode_info or {}
  local anime_title = info.animeTitle or "未知番剧"
  local episode_title = info.episodeTitle or "未知单集"
  local episode_ep = tonumber(info.episodeEp)
  local episode_part = episode_ep and ("第" .. tostring(episode_ep) .. "话 ") or ""

  local result_text = CurrentEpContext.episodes_ready and "番剧信息加载成功" or "番剧信息加载完成（剧集状态未就绪）"
  mp.msg.info(
    string.format(
      "%s-%s%s %s",
      anime_title,
      episode_part,
      episode_title,
      result_text
    )
  )
end

update_episode_status_from_cache = function(episodes_data)
  local context = CurrentEpContext
  if not context then return false end
  local result = episode_status.compute(context.episode_info, episodes_data)
  if not result then
    context.matched = false
    context.episode_item, context.bgm_episode_id = nil, nil
    context.progress_text, context.status_text = nil, nil
    context.episodes = episodes_data or context.episodes
    context.episodes_ready = false
    context.watched = false
    return false
  end

  local progress = result.progress or {}
  context.episodes = episodes_data
  context.episodes_ready = episodes_data ~= nil and episodes_data.data ~= nil
  context.status_text = episode_status.map_status(result.status_value)
  context.progress_text = string.format("%d / %d", progress.watched or 0, progress.total or 0)
  context.watched = tonumber(result.status_value) == 2
  context.episode_info = result.episode_info or context.episode_info
  context.episode_item = result.episode_item
  context.bgm_episode_id = result.bgm_episode_id or (context.episode_info and tonumber(context.episode_info.bgmEpisodeId))
  context.matched = context.bgm_episode_id ~= nil
  return true
end

local function init(episode_id, opts)
  opts = opts or {}
  if episode_id and not manual_binding.clear() then
    mp.osd_message("清除旧的单集绑定失败，请重试", 3)
    return
  end
  local force_refresh = opts == true or (type(opts) == "table" and opts.force_refresh)
  reset_playback()
  MatchMessage = MATCHING
  ui_info.notify_match(nil, MATCHING)
  local source = (type(opts) == "table" and opts.source) or (episode_id and "manual" or "auto")
  local current_path = mp.get_property("path")
  local network_mode = type(opts) == "table" and opts.network_mode or nil
  if type(opts) == "table" and opts.stream == true then
    network_mode = "stream"
  end
  if not network_mode then
    network_mode = resolve_network_mode(current_path)
  end
  CurrentNetworkMode = network_mode
  update_network_mode_text()
  local context_service = network_mode == "stream" and stream_context or sync_context
  local since = episode_cache.revision()
  match_task.start(context_service.sync_context({
    episode_id = episode_id,
    manual_bgm_id = type(opts) == "table" and opts.manual_bgm_id or nil,
    force_refresh = force_refresh,
    source = source,
    remote_url = network_mode == "file" and current_path or nil,
  }), {
    resp = function(result)
      if result.status == "select_subject" then
        MatchMessage = "流媒体未绑定 Bangumi 条目，请手动匹配"
      elseif result.status == "select" then
        manual_match.matches = result.matches
        MatchMessage = "匹配结果不唯一，请手动选择"
      elseif result.status == "ok" and result.context then
        MatchMessage = nil
        episode_cache.merge(result.context.episodes, result.context.bgm_id, since)
        set_current_ep_context(result.context)
        log_context_loaded_summary()
        reconcile_update_timer()
      else
        MatchMessage = "获取番剧元信息失败"
      end
      update_info_menu_view()
      if MatchMessage then
        ui_info.notify_match(nil, MatchMessage)
        mp.osd_message(MatchMessage, 3)
      end
    end,
    err = function(err)
      err = err or {}
      NotInStorage = err.reason == "NotInStorage"
      MatchMessage = "匹配失败，请手动匹配"
      if NotInStorage then
        MatchMessage = nil
      elseif err.error == "EpisodeNumberNotFound" then
        MatchMessage = "无法从文件名解析集数，请检查命名"
      elseif err.reason == "AmbiguousEpisodeNumber" then
        MatchMessage = "季内集数和累计集数对应不同剧集，请手动选集确认"
      end
      ui_info.notify_match(nil, MatchMessage or "视频不在工作目录")
      update_info_menu_view()
      if MatchMessage then
        mp.msg.error(MatchMessage, err.error, err.reason)
        if err.error == "EpisodeNumberNotFound" or err.reason == "AmbiguousEpisodeNumber" then
          mp.osd_message(MatchMessage, 4)
        end
      end
    end,
  })
end

local function bind_manual_bgm_and_reload(bgm_id, episode, title)
  if not manual_binding.current_key() then
    return false, "PathUnavailable"
  end
  if not manual_binding.save(bgm_id, episode, title) then
    return false, "SaveFailed"
  end
  -- 保留原有的番剧级绑定，具体单集则仅属于当前视频。
  if is_current_stream_mode() then
    stream_context.bind_current_subject(bgm_id)
  else
    db.set_manual_bgm_id(get_current_db_path(), bgm_id, get_current_cache_key())
  end
  init(nil, {
    force_refresh = true,
    source = "manual_bgm",
    manual_bgm_id = bgm_id,
    network_mode = resolve_network_mode(mp.get_property("path")),
  })
  return true, nil
end

manual_match.configure({
  init = init,
  bind = bind_manual_bgm_and_reload,
  is_stream = is_current_stream_mode,
  has_uosc = function() return UoscAvailable end,
})

local function refresh_episodes()
  if MatchMessage == MATCHING then
    mp.osd_message(MatchMessage, 2)
    return
  end
  local context = CurrentEpContext
  if not context or not context.episode_id or not context.bgm_id then
    if not mp.get_property("path") then
      mp.osd_message("无法获取当前文件路径", 2)
      return
    end
    init(nil, {force_refresh = true, source = "refresh"})
    return
  end
  local info = context.episode_info
  refresh_task.start(task.operation(function()
    return episode_cache.load(context.episode_id, context.bgm_id, {
      force_refresh = true, all_types = info and info.manualEpisode,
    })
  end), {
    resp = function(episodes)
      update_episode_status_from_cache(episodes)
      reconcile_update_timer()
      update_info_menu_view()
      mp.osd_message("已刷新", 2)
    end,
    err = function() mp.osd_message("刷新剧集信息失败", 2) end,
  })
end

local function notify_mark(result, status, is_manual)
  local collection_update_message = result.collection_update_message
  if result.flush_failed then
    local message = compose_sync_message(collection_update_message, "同步Bangumi追番进度失败，已保留待重试")
    mp.msg.warn((message:gsub("\n", " | ")))
    mp.osd_message(message, 3)
  elseif result.deferred then
    local message = compose_sync_message(collection_update_message, "已加入待批量同步队列")
    mp.msg.info((message:gsub("\n", " | ")))
    mp.osd_message(message, 3)
  elseif is_manual then
    local status_text = (status == 2) and "已看" or "未看"
    mp.osd_message(compose_sync_message(collection_update_message, "已标记为" .. status_text), 2)
  else
    local message = compose_sync_message(collection_update_message, "同步Bangumi追番进度成功")
    mp.msg.info((message:gsub("\n", " | ")))
    mp.osd_message(message)
  end
  return true
end

mark_current_episode_status = function(opts)
  opts = opts or {}
  local status = tonumber(opts.status)
  local source = opts.source or "manual"
  local is_manual = source == "manual"
  if status ~= 0 and status ~= 2 then
    if is_manual then
      mp.osd_message("无效的剧集状态", 2)
    end
    return false
  end

  local context = CurrentEpContext
  if context and context.updating then
    if is_manual then mp.osd_message("正在同步当前集，请稍候", 2) end
    return false
  end
  if context and context.matched == true and context.bgm_episode_id then
    local previous_status = context.episode_item and tonumber(context.episode_item.type) or nil
    if previous_status == nil then
      previous_status = context.watched and 2 or nil
    end
    if previous_status == status then
      if is_manual then
        local current_text = (status == 2) and "已看" or "未看"
        mp.osd_message("当前已经是" .. current_text, 2)
      end
      return true
    end
  end

  if not context or context.matched ~= true or not context.bgm_episode_id then
    if is_manual then
      mp.osd_message("请先手动匹配当前集", 2)
    else
      mp.msg.verbose("自动标记跳过：当前集上下文已失效")
    end
    return false
  end

  local episode_id = context.bgm_episode_id
  context.updating = true
  stop_update_timer("正在同步")
  sync_queue.update({
    subject_id = context.bgm_id,
    episode_id = episode_id,
    status = status,
    storage = context.storage,
    batch = opts.batch == true,
    auto_mark_enabled = AutoMarkEnabled,
  }, function(result)
    context.updating = false
    if not result or not result.success then
      if CurrentEpContext == context then
        if result and result.uncollected then
          mp.osd_message("当前番剧未收藏", 2)
        else
          mp.osd_message(is_manual and "更新剧集状态失败" or "同步Bangumi追番进度失败", 3)
        end
        if is_manual then reconcile_update_timer() end
      end
      return
    end
    local active = CurrentEpContext
    local saved, updated = episode_cache.mark(context, episode_id, status, result.collection_completed, active)
    if updated then
      update_episode_status_from_cache(active.episodes)
      reconcile_update_timer()
      update_info_menu_view()
    end
    if active ~= context then return end
    if not saved then mp.msg.warn("单集状态已更新，但写入本地缓存失败") end
    notify_mark(result, status, is_manual)
  end)
  return true
end

local function apply_auto_mark_mode(opts)
  opts = opts or {}
  local previous = AutoMarkEnabled
  AutoMarkEnabled = resolve_auto_mark_enabled(opts.enabled)
  update_auto_mark_text()

  if opts.force_log or previous == nil or previous ~= AutoMarkEnabled then
    log_auto_mark_mode()
  end

  if previous == true and AutoMarkEnabled == false then
    sync_queue.flush({force = true})
    stop_update_timer("自动点格子已禁用")
  elseif previous == false and AutoMarkEnabled == true then
    reconcile_update_timer()
  elseif not AutoMarkEnabled then
    stop_update_timer("自动点格子已禁用")
  end

  update_info_menu_view()
end

local function toggle_auto_mark_from_panel()
  apply_auto_mark_mode({enabled = not AutoMarkEnabled, force_log = true})
  mp.osd_message("自动点格子：" .. AutoMarkText, 2)
end

local function toggle_network_mode_from_panel()
  local path = mp.get_property("path")
  if not utils.is_protocol(path) then
    return
  end
  local current = resolve_network_mode(path)
  NetworkModeOverride = current == "file" and "stream" or "file"
  init(nil, {force_refresh = true, source = "network_mode_toggle", network_mode = NetworkModeOverride})
  mp.osd_message("网络模式：" .. (NetworkModeOverride == "file" and "完整文件" or "流媒体"), 2)
end

config.on_options_changed(function()
  apply_auto_mark_mode()
end)
apply_auto_mark_mode({force_log = true})

mp.register_event("file-loaded", function()
  NetworkModeOverride = nil
  apply_auto_mark_mode()
  local path = mp.get_property "path"
  local network_mode = resolve_network_mode(path)
  if network_mode then
    mp.msg.verbose("Initializing network playback, mode:", network_mode)
    init(nil, { network_mode = network_mode })
    return
  end
  init()
end)


mp.register_event("end-file", reset_playback)

mp.register_event("shutdown", function()
  reset_playback()
  sync_queue.shutdown()
end)

-- key bindings

local key_bindings = {
  ["Alt+o"] = { "open-bangumi-info" },
}

for key, binding in pairs(key_bindings) do
  table.insert(binding, 1, "script-message")
  local desc = table.concat(binding, "", 2)
  mp.msg.verbose("key:", key, "binding:", binding[2], "desc:", desc)
  mp.add_key_binding(key, desc, function()
    mp.command_native(binding)
  end)
end

-- script messages

mp.register_script_message("open-bangumi-url", function()
  local url = CurrentEpContext and CurrentEpContext.bgm_url
  if not url then
    mp.msg.error "未匹配到番剧信息"
    return
  end
  utils.open_url(url)
end)

mp.register_script_message("open-bangumi-info", function()
  ui_menu.open_info_menu(get_info_menu_state())
end)

mp.register_script_message("bgm-toggle-auto-mark", function()
  toggle_auto_mark_from_panel()
end)

mp.register_script_message("bgm-toggle-network-mode", function()
  toggle_network_mode_from_panel()
end)

mp.register_script_message("bgm-noop", function() end)

local function get_episode_list_cached(context)
  if episode_cache.valid(context.episodes) then
    return context.episodes
  end
  if context.episodes_path then
    -- 列表展示复用匹配缓存；过期检查与主动刷新仍由匹配流程负责。
    local cached = json_store.read(context.episodes_path, {validate = episode_cache.valid})
    if cached then
      context.episodes = cached
      return cached
    end
  end
end

mp.register_script_message("bgm-open-episode-list", function()
  if not UoscAvailable then return end
  cancel_episode_list()
  local request = EpisodeListRequest
  local context = CurrentEpContext
  local state = get_info_menu_state()
  if MatchMessage == MATCHING then return end
  if not context or not context.bgm_id then
    ui_menu.show_episode_list(state, nil, "尚未匹配番剧，请返回后手动匹配")
    return
  end
  local cached = get_episode_list_cached(context)
  if cached then
    state.EpisodesData = cached
    ui_menu.show_episode_list(state, cached)
    return
  end
  state.EpisodeListRequest = request
  ui_menu.show_episode_list(state, nil, "正在加载单集…")
  CancelEpisodeList = bangumi_api.get_user_episodes_async(context.bgm_id, function(episodes)
    if CurrentEpContext ~= context or EpisodeListRequest ~= request then return end
    CancelEpisodeList = nil
    EpisodeListRequest = EpisodeListRequest + 1
    -- 请求期间匹配或标记流程可能已更新缓存，优先保留本地最新状态。
    local latest = get_episode_list_cached(context)
    if latest then
      episodes = latest
    elseif episodes then
      context.episodes = episodes
      if context.episodes_path then
        json_store.write(context.episodes_path, episodes)
      end
    end
    state = get_info_menu_state()
    state.EpisodesData = episodes
    state.EpisodeListFailed = episodes == nil
    ui_menu.show_episode_list(state, episodes, "加载失败，请重试", true)
  end, {all_types = context.episode_info and context.episode_info.manualEpisode == true})
end)

mp.register_script_message("bgm-cancel-episode-list", function(request)
  if tonumber(request) == EpisodeListRequest then cancel_episode_list() end
end)

mp.register_script_message("bgm-info-menu-event", function(payload)
  local event = mp_utils.parse_json(payload or "")
  if not event or event.type ~= "activate" then
    return
  end

  if event.action == "refresh" then
    refresh_episodes()
    return
  end
  if event.action == "edit_status" then
    if MatchMessage == MATCHING then return end
    mp.commandv("script-message-to", "uosc", "close-menu", "menu_bgm_info")
    ui_menu.open_episode_status_menu(get_info_menu_state())
    return
  end
  if event.action == "toggle_network_mode" then
    mp.commandv("script-message-to", "uosc", "close-menu", "menu_bgm_info")
    toggle_network_mode_from_panel()
    return
  end
  if event.action == "toggle_auto_mark" then
    toggle_auto_mark_from_panel()
    return
  end
  if event.action then
    return
  end

  local modifiers = event.modifiers
  if modifiers and modifiers ~= "alt" then
    return
  end

  local value = event.value
  if value == nil then
    return
  end

  if type(value) == "table" then
    mp.commandv(unpack(value))
  else
    mp.command(tostring(value))
  end

  if not event.keep_open and not modifiers then
    mp.commandv("script-message-to", "uosc", "close-menu", "menu_bgm_info")
  end
end)

mp.register_script_message("bgm-back-info-menu", function()
  cancel_episode_list()
  mp.commandv("script-message-to", "uosc", "close-menu", "menu_bgm_status")
  ui_menu.open_info_menu(get_info_menu_state())
end)

mp.register_script_message("bgm-set-episode-status", function(status)
  mp.commandv("script-message-to", "uosc", "close-menu", "menu_bgm_status")
  mark_current_episode_status({status = status, source = "manual", batch = false})
end)
