local task = require "src.core.task"
local utils = require "src.utils"
local db = require "src.db"
local bangumi_api = require "src.bangumi_api"
local episode_cache = require "src.services.episode_cache"
local config = require "src.config"
local storage_gate = require "src.core.storage_gate"
local match_identity = require "src.match_identity"

local M = {}

local pending_episode_ids = {}

local function is_auto_complete_enabled()
  return config.options and config.options.enable_auto_complete == true
end

local function response_succeeded(res)
  local code = res and tonumber(res.status_code) or 0
  return code ~= nil and code >= 200 and code < 300 and res.detached ~= true
end

local function get_subject_eps(subject)
  local eps = type(subject) == "table" and tonumber(subject.eps) or nil
  if eps and eps > 0 and eps < math.huge and eps == math.floor(eps) then
    return eps
  end
  return nil
end

local function maybe_complete_subject(subject_id, synced_ids, collection_status, subject_eps)
  if not is_auto_complete_enabled() then return false end

  -- 必须读取远端完整列表，不能将本地尚未提交的格子视为已看。
  local res = bangumi_api.get_user_episodes(subject_id)
  local body = res and res.body
  if not response_succeeded(res) or type(body) ~= "table" or type(body.data) ~= "table" then
    mp.msg.warn("无法检查番剧是否全部看过: " .. tostring(subject_id))
    return false
  end
  local episodes = body.data
  if #episodes == 0 or tonumber(body.total) ~= #episodes then return false end
  local last_episode, last_sort, seen = nil, -math.huge, {}
  for _, item in ipairs(episodes) do
    local episode = item.episode
    local id = episode and tonumber(episode.id)
    local sort = episode and tonumber(episode.sort)
    if tonumber(item.type) ~= 2 or not id or seen[id] or not sort
      or tonumber(episode.type) ~= 0 then
      return false
    end
    seen[id] = true
    if sort > last_sort then last_episode, last_sort = id, sort end
  end
  local includes_last = false
  for _, id in ipairs(synced_ids) do
    if tonumber(id) == last_episode then includes_last = true end
  end
  if not includes_last then return false end

  -- 立即同步复用本轮检查结果；延迟提交/重试没有该结果时再查询。
  if collection_status == nil then
    local collection = bangumi_api.get_user_collection(subject_id)
    if not response_succeeded(collection) or type(collection.body) ~= "table" then return false end
    collection_status = collection.body.type
    subject_eps = get_subject_eps(collection.body.subject)
  end
  if tonumber(collection_status) == 2 then return false end

  -- 收藏信息已带总话数时复用；字段缺失或无效才查询条目详情。
  -- 列表可能只录入了已播出的集数，不能将列表长度当成总话数。
  if subject_eps == nil then
    local subject = bangumi_api.get_subject(subject_id)
    if not response_succeeded(subject) then return false end
    subject_eps = get_subject_eps(subject.body)
  end
  if subject_eps ~= #episodes then return false end

  local updated = bangumi_api.update_user_collection_status(subject_id, 2)
  if not response_succeeded(updated) then
    mp.msg.warn("单集已同步，但番剧自动标记看过失败: " .. tostring(subject_id))
    return false
  end
  mp.msg.info("番剧全部正片已看，条目状态更新为看过: " .. tostring(subject_id))
  return true
end

local function is_auto_mark_enabled(opts)
  opts = opts or {}
  if opts.auto_mark_enabled ~= nil then
    return opts.auto_mark_enabled == true
  end
  local config_opts = config and config.options or {}
  return config_opts.enable_auto_mark ~= false
end

local function normalize_batch_threshold(value, default_value)
  local threshold = tonumber(value)
  if threshold == nil then
    threshold = default_value or 0
  end
  if threshold < 0 then
    threshold = 0
  end
  return math.floor(threshold)
end

local function resolve_storage_config(opts)
  opts = opts or {}
  if opts.storage and opts.storage.key then
    return opts.storage
  end
  local file_path = mp.get_property("path")
  if file_path then
    file_path = mp.command_native({"normalize-path", file_path})
  end
  return storage_gate.resolve_storage(file_path) or {
    key = "storage1",
    batch_sync_threshold = 1,
  }
end

local function get_storage_threshold(storage_config)
  return normalize_batch_threshold(storage_config and storage_config.batch_sync_threshold, 1)
end

local function get_pending_subject_set(storage_key, subject_id)
  local group = pending_episode_ids[storage_key]
  if not group then
    group = {}
    pending_episode_ids[storage_key] = group
  end
  local set = group[subject_id]
  if not set then
    set = {}
    group[subject_id] = set
  end
  return set
end

local function count_pending(set)
  local count = 0
  for _ in pairs(set or {}) do
    count = count + 1
  end
  return count
end

local function queue_pending_episode(storage_config, subject_id, episode_id, opts, collection_status, subject_eps)
  if not subject_id or not episode_id then
    return {queued = false, queued_count = 0, threshold = 0}
  end
  local storage_key = (storage_config and storage_config.key) or "storage1"
  local threshold = get_storage_threshold(storage_config)
  local set = get_pending_subject_set(storage_key, subject_id)
  set[episode_id] = true
  local count = count_pending(set)
  if threshold > 0 and count >= threshold then
    local results = M.flush_pending({
      storage_key = storage_key,
      subject_id = subject_id,
      auto_mark_enabled = opts and opts.auto_mark_enabled,
      collection_status = collection_status,
      subject_eps = subject_eps,
    })
    local flushed = results and #results > 0
    return {
      queued = true,
      queued_count = count,
      threshold = threshold,
      flushed = flushed,
      flush_failed = not flushed,
      flush_results = results,
      collection_completed = flushed and results[1].collection_completed == true,
    }
  end
  return {
    queued = true,
    queued_count = count,
    threshold = threshold,
    deferred = true,
  }
end

local function flush_subject(storage_key, subject_id, set, opts)
  local ids = {}
  for episode_id in pairs(set) do ids[#ids + 1] = episode_id end
  if #ids == 0 then return nil end
  table.sort(ids)
  -- 自动完结需要确认批次提交成功，不能把启动子进程当成已同步。
  local detach = opts.detach == true and not is_auto_complete_enabled()
  local res = bangumi_api.update_episodes_status(subject_id, ids, 2, {detach = detach})
  local detached = res and res.detached == true
  if not detached and not response_succeeded(res) then
    mp.msg.error("Batch update episode status failed:", storage_key, subject_id)
    return nil
  end

  local same = tonumber(opts.subject_id) == tonumber(subject_id)
  local completed = not detached and maybe_complete_subject(subject_id, ids,
    same and opts.collection_status or nil, same and opts.subject_eps or nil)
  return {
    storage_key = storage_key, subject_id = subject_id, count = #ids,
    collection_completed = completed == true,
  }
end

function M.flush_pending(opts)
  opts = opts or {}
  if not is_auto_mark_enabled(opts) and opts.force ~= true then return {} end

  local results = {}
  for storage_key, subjects in pairs(pending_episode_ids) do
    if not opts.storage_key or opts.storage_key == storage_key then
      for subject_id, set in pairs(subjects) do
        if not opts.subject_id or tonumber(opts.subject_id) == tonumber(subject_id) then
          local result = flush_subject(storage_key, subject_id, set, opts)
          if result then results[#results + 1] = result end
          if result or not next(set) then subjects[subject_id] = nil end
        end
      end
      if not next(subjects) then pending_episode_ids[storage_key] = nil end
    end
  end
  return results
end

local function get_current_file_path()
  local file_path = mp.get_property("path")
  if not file_path then
    return nil
  end
  if utils.is_protocol(file_path) then
    return utils.stable_url_key(file_path)
  end
  return mp.command_native({"normalize-path", file_path})
end

-- 详情面板和刷新共用播放时的单集 ID，缺失时再从缓存或已解析的集数恢复。
function M.resolve_runtime_episode_id(bgm_id, record, identity)
  if record and not record.manual_bgm and record.dandanplay_id then
    return record.dandanplay_id
  end
  if bgm_id and identity.episode_no then
    return tonumber(bgm_id) * 10000 + identity.episode_no
  end
end

-- 只在确认未收藏或处于想看、搁置、抛弃时更新收藏，网络失败不能视作未收藏。
local function prepare_update(subject_id, status)
  local res = bangumi_api.get_user_collection(subject_id)
  local missing = res and res.status_code == 404
  if not missing and (not response_succeeded(res) or type(res.body) ~= "table" or not tonumber(res.body.type)) then
    mp.msg.error("收藏状态检测失败，停止更新单集状态")
    return nil
  end
  if status == 0 then return {uncollected = missing} end

  local current = not missing and tonumber(res.body.type) or nil
  local result = {
    collection_status = current,
    subject_eps = not missing and get_subject_eps(res.body.subject) or nil,
  }
  local labels = {[1] = "想看", [4] = "搁置", [5] = "抛弃"}
  local previous = missing and "未看" or labels[current]
  if previous then
    if not response_succeeded(bangumi_api.update_user_collection(subject_id, 3)) then
      mp.msg.error("更新用户收藏失败")
      return nil
    end
    result.collection_status = 3
    result.collection_update_message = "条目状态更新：" .. previous .. " -> 在看"
  end
  return result
end

function M.fetch_episodes(opts, anime_info)
  return task.operation(function()
    if not anime_info or not anime_info.bgm_id then return nil end
    local file_path = get_current_file_path()
    local identity = match_identity.get_current()
    local record = file_path and db.get({path = file_path, cache_key = identity.cache_key})
    local id = M.resolve_runtime_episode_id(anime_info.bgm_id, record, identity)
    if not id then return nil end
    local episodes = episode_cache.load(id, anime_info.bgm_id, {
      force_refresh = opts == true or (type(opts) == "table" and opts.force_refresh),
    })
    if episodes then return {success = true, episodes = episodes} end
  end)
end

local function update_episode(opts)
  local batch = opts.batch == true
  local status = tonumber(opts.status) or 2
  if batch and not is_auto_mark_enabled(opts) then return {disabled = true, skipped = true} end

  local subject_id = tonumber(opts.subject_id or (opts.anime_info and opts.anime_info.bgm_id))
  local episode_id = tonumber(opts.episode_id)
  local storage_config = resolve_storage_config(opts)
  if not subject_id or not episode_id then
    mp.msg.error("缺少Bangumi条目或剧集ID，更新剧集失败")
    return nil
  end

  local collection_resp = prepare_update(subject_id, status)
  if not collection_resp or collection_resp.uncollected then return collection_resp end

  local queue_result = nil
  if batch and status == 2 then
    queue_result = queue_pending_episode(
      storage_config, subject_id, episode_id, opts, collection_resp.collection_status, collection_resp.subject_eps
    )
  else
    local update_res = bangumi_api.update_episode_status(episode_id, status)
    if not response_succeeded(update_res) then
      mp.msg.error("更新剧集状态失败: " .. tostring(episode_id))
      return nil
    end
    -- 已手动指定状态的集数不能再由旧批次覆盖。
    for _, subjects in pairs(pending_episode_ids) do
      local pending = subjects[subject_id]
      if pending then pending[episode_id] = nil end
    end
    queue_result = {
      queued = false,
      queued_count = 0,
      threshold = get_storage_threshold(storage_config),
      collection_completed = status == 2 and maybe_complete_subject(
        subject_id, {episode_id}, collection_resp.collection_status, collection_resp.subject_eps
      ),
    }
  end

  return {
    success = true,
    deferred = queue_result.deferred == true,
    flushed = queue_result.flushed == true,
    flush_failed = queue_result.flush_failed == true,
    queued_count = queue_result.queued_count,
    batch_sync_threshold = queue_result.threshold,
    storage_key = storage_config and storage_config.key,
    collection_completed = queue_result.collection_completed == true,
    collection_update_message = queue_result.collection_completed and "条目状态更新：看过"
      or collection_resp.collection_update_message,
    collection_updated = queue_result.collection_completed == true or collection_resp.collection_update_message ~= nil,
  }
end

function M.update_episode(opts)
  return task.operation(function() return update_episode(opts or {}) end)
end

return M
