local api = require "src.bangumi_api"
local db = require "src.db"
local store = require "src.core.json_store"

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
  if updates.completed and updates.completed > since then
    episodes.collection = episodes.collection or {}
    episodes.collection.type = 2
    changed = true
  end
  return changed
end

function M.mark(context, episode_id, status, completed, active)
  local subject_id = tonumber(context.bgm_id)
  local updates = changes[subject_id] or {}
  changes[subject_id] = updates
  revision = revision + 1
  updates[tonumber(episode_id)] = {status = status, revision = revision}
  if completed then updates.completed = revision end

  -- 切集后共享同一文件的列表可能已经更新，只修改目标集。
  local episodes = store.read(context.episodes_path, {validate = M.valid}) or context.episodes
  local saved = M.merge(episodes, subject_id, revision - 1)
    and store.write(context.episodes_path, episodes)
  local updated = active and tonumber(active.bgm_id) == subject_id
    and M.merge(active.episodes, subject_id, revision - 1)
  return saved, updated
end

function M.load(episode_id, subject_id, opts)
  if not subject_id then return nil end
  opts = opts or {}
  local path = db.get_path(episode_id, opts.all_types and "episodes_all" or "episodes")
  local since = revision
  local episodes
  if not opts.force_refresh then
    episodes = store.read(path, {max_age = MAX_AGE, validate = M.valid})
  end
  local fetched = not episodes
  if fetched then
    local res = api.get_user_episodes(subject_id, {all_types = opts.all_types == true})
    if not res or tonumber(res.status_code) ~= 200 or not M.valid(res.body) then return nil end
    episodes = res.body
  end
  local collection = api.get_user_collection(subject_id)
  if collection and tonumber(collection.status_code) == 200 and type(collection.body) == "table" then
    episodes.collection = collection.body
  elseif collection and tonumber(collection.status_code) == 404 then
    episodes.collection = nil
  end
  M.merge(episodes, subject_id, since)
  if fetched then store.write(path, episodes) end
  return episodes
end

return M
