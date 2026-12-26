local api = require "src.bangumi_api"
local db = require "src.db"
local store = require "src.core.json_store"
local sync_store = require "src.core.sync_store"

local M = {}
local MAX_AGE = 4 * 3600
local revision = 0
local changes = {}

function M.revision() return revision end

-- 切集时读取任务已全部取消，无需保留上一轮的变更记录。
function M.reset()
  changes = {}
end

function M.valid(data)
  return type(data) == "table" and type(data.data) == "table"
end

-- 仅合并读取期间完成的写入。下一次主动刷新仍以服务器状态为准。
function M.merge(episodes, subject_id, since)
  local updates = changes[tonumber(subject_id)]
  if not updates or not M.valid(episodes) then return false end
  local changed = false
  for _, item in ipairs(episodes.data) do
    local update = item.episode and updates[tonumber(item.episode.id)]
    if update and update.revision > since then
      item.type = update.status
      changed = true
    end
  end
  return changed
end

-- 缓存路径由本地匹配结果决定。切换账号或改绑条目后，不能复用另一份观看进度。
function M.read(path, subject_id, max_age)
  return store.read(path, {
    max_age = max_age,
    validate = function(data)
      return M.valid(data) and data.sync_scope == sync_store.scope()
        and data.sync_subject == tonumber(subject_id)
    end,
  })
end

function M.save(path, subject_id, episodes)
  episodes.sync_scope = sync_store.scope()
  episodes.sync_subject = tonumber(subject_id)
  if not store.write(path, episodes) then
    mp.msg.warn("写入单集缓存失败: " .. path)
    return false
  end
  return true
end

-- 一次确认整批单集。即使已经切集，仍要更新原文件的正片和全类型缓存。
function M.confirm(batch, active)
  local subject_id = batch[1].subject_id
  local updates = changes[subject_id] or {}
  changes[subject_id] = updates
  revision = revision + 1
  local paths = {}
  local function add_paths(id)
    if not id then return end
    paths[db.get_path(id, "episodes")] = true
    paths[db.get_path(id, "episodes_all")] = true
  end
  for _, entry in ipairs(batch) do
    updates[entry.episode_id] = {status = entry.status, revision = revision}
    add_paths(entry.runtime_id)
  end
  if active and tonumber(active.bgm_id) == subject_id then
    M.merge(active.episodes, subject_id, revision - 1)
    add_paths(active.episode_id)
  end
  for path in pairs(paths) do
    local episodes = M.read(path, subject_id)
    if M.merge(episodes, subject_id, revision - 1) then
      M.save(path, subject_id, episodes)
    end
  end
end

function M.load(episode_id, subject_id, opts)
  if not subject_id then return nil end
  opts = opts or {}
  local path = db.get_path(episode_id, opts.all_types and "episodes_all" or "episodes")
  if not opts.force_refresh then
    local cached = M.read(path, subject_id, MAX_AGE)
    if cached then return cached end
  end
  local since = revision
  local res = api.get_user_episodes(subject_id, {all_types = opts.all_types == true})
  if not res or tonumber(res.status_code) ~= 200 or not M.valid(res.body) then return nil end
  local episodes = res.body
  M.merge(episodes, subject_id, since)
  M.save(path, subject_id, episodes)
  return episodes
end

return M
