local bangumi_api = require "src.bangumi_api"
local config = require "src.config"

local M = {}

local function is_auto_complete_enabled()
  return config.options and config.options.enable_auto_complete == true
end

local function response_succeeded(res)
  local code = res and tonumber(res.status_code) or 0
  return code >= 200 and code < 300
end

local function get_subject_eps(subject)
  local eps = type(subject) == "table" and tonumber(subject.eps) or nil
  if eps and eps > 0 and eps < math.huge and eps == math.floor(eps) then
    return eps
  end
  return nil
end

local function maybe_complete_subject(subject_id, synced_ids, collection_status, subject_eps, can_complete)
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

  if tonumber(collection_status) == 2 then return false end

  -- 收藏信息已带总话数时复用；字段缺失或无效才查询条目详情。
  -- 列表可能只录入了已播出的集数，不能将列表长度当成总话数。
  if subject_eps == nil then
    local subject = bangumi_api.get_subject(subject_id)
    if not response_succeeded(subject) then return false end
    subject_eps = get_subject_eps(subject.body)
  end
  if subject_eps ~= #episodes then return false end

  -- 列表和总话数查询都会让出执行权。提交前检查整部番剧，避免抢在撤销请求前标记看过。
  if not can_complete(subject_id) then return false end
  local updated = bangumi_api.update_user_collection_status(subject_id, 2)
  if not response_succeeded(updated) then
    mp.msg.warn("单集已同步，但番剧自动标记看过失败: " .. tostring(subject_id))
    return false
  end
  mp.msg.info("番剧全部正片已看，条目状态更新为看过: " .. tostring(subject_id))
  return true
end

-- 网络失败和限流可重试，认证错误及其他确定的客户端错误需要用户处理。
local function failure(res)
  local code = res and tonumber(res.status_code) or 0
  local transient = code == 0 or code == 408 or code == 429 or code >= 500
  return {success = false, code = code, retryable = transient}
end

-- 队列负责分批和重试。每次提交都重新检查收藏，避免重试跳过未完成的前置操作。
function M.submit(batch, before_write)
  local first = batch[1]
  local subject_id, status = first.subject_id, first.status
  local res = bangumi_api.get_user_collection(subject_id)
  -- 等待收藏查询或更新时，用户可能已经反向标记，过滤尚未发出的旧操作。
  local function active_ids()
    local ids = {}
    for _, entry in ipairs(batch) do
      if not entry.superseded then ids[#ids + 1] = entry.episode_id end
    end
    return ids
  end
  if not before_write() then return {retryable = true} end
  local ids = active_ids()
  if #ids == 0 then return {cancelled = true} end
  local missing = res and res.status_code == 404
  if not missing and not response_succeeded(res) then return failure(res) end
  if missing and status == 0 then
    return {success = false, uncollected = true}
  end

  local current = not missing and type(res.body) == "table" and tonumber(res.body.type) or nil
  if not missing and not current then return failure(nil) end
  local subject_eps = not missing and get_subject_eps(res.body.subject) or nil
  local labels = {[1] = "想看", [4] = "搁置", [5] = "抛弃"}
  local previous = missing and "未看" or labels[current]
  local message
  if status == 2 and previous then
    local update = bangumi_api.update_user_collection(subject_id, 3)
    if not response_succeeded(update) then return failure(update) end
    if not before_write() then return {retryable = true} end
    ids = active_ids()
    if #ids == 0 then return {cancelled = true} end
    current = 3
    message = "条目状态更新：" .. previous .. " -> 在看"
  end

  local update
  if first.auto then
    update = bangumi_api.update_episodes_status(subject_id, ids, status)
  else
    update = bangumi_api.update_episode_status(first.episode_id, status)
  end
  if not response_succeeded(update) then return failure(update) end
  return {
    success = true, ids = ids, collection_status = current,
    subject_eps = subject_eps, collection_update_message = message,
  }
end

-- 单集确认后才检查自动完结。完结查询失败不能让已成功的单集再次入队。
function M.complete(subject_id, result, can_complete)
  return maybe_complete_subject(subject_id, result.ids, result.collection_status, result.subject_eps, can_complete)
end

return M
