local utils = require "mp.utils"
local paths = require "src.paths"
local store = require "src.core.json_store"
local config = require "src.config"
local sha256 = require "src.sha256"

local M = {}
local token, endpoint, scope
local serial = 0

-- 按凭证和 API 地址隔离，不在队列中保存令牌、视频地址或文件路径。
function M.scope()
  local cfg = config.config
  if not scope or token ~= cfg.access_token or endpoint ~= cfg.bangumi_api then
    token, endpoint = cfg.access_token, cfg.bangumi_api
    scope = sha256((endpoint or "") .. "\n" .. (token or ""))
  end
  return scope
end

local function path()
  return utils.join_path(paths.DATA_PATH, "pending_syncs_" .. M.scope() .. ".json")
end

local function valid_id(value)
  return type(value) == "number" and value > 0 and value < math.huge and value == math.floor(value)
end

local function read_entries(file)
  local saved = store.read(file)
  local entries, seen = {}, {}
  if not saved and not utils.file_info(file) then return entries, {} end
  if type(saved) ~= "table" or type(saved.entries) ~= "table" then
    mp.msg.error("待同步队列无法读取，保留原文件")
    return nil
  end
  for _, row in ipairs(saved.entries) do
    if type(row) == "table" and valid_id(row.subject_id) and valid_id(row.episode_id)
      and type(row.storage_key) == "string" and type(row.auto) == "boolean"
      and (row.status == 2 or (not row.auto and row.status == 0)) and not seen[row.episode_id] then
      seen[row.episode_id] = true
      entries[#entries + 1] = {
        subject_id = row.subject_id, episode_id = row.episode_id, status = row.status,
        storage_key = row.storage_key, auto = row.auto,
        runtime_id = valid_id(row.runtime_id) and row.runtime_id or nil,
        change_id = row.change_id,
      }
    else
      mp.msg.warn("跳过无效或重复的待同步记录")
    end
  end
  return entries, type(saved.revisions) == "table" and saved.revisions or {}
end

-- 按账号和条目串行化远端修改。锁不阻塞其他实例保存新的用户操作。
function M.lock_subject(subject_id)
  return paths.acquire_lock(path() .. "." .. subject_id .. ".write.lock", 120)
end

function M.snapshot(subject_id)
  local rows, revisions = read_entries(path())
  if not rows then return nil end
  local by_id = {}
  for _, row in ipairs(rows) do
    if row.subject_id == subject_id then by_id[row.episode_id] = row end
  end
  return by_id, revisions[tostring(subject_id)] or 0
end

function M.load_pending()
  return read_entries(path()) or {}
end

local function new_row(entry)
  serial = serial + 1
  local id = string.format("%d-%d-%.6f-%d", mp.get_property_number("pid") or 0, os.time(), mp.get_time(), serial)
  entry.change_id = id
  return {
    subject_id = entry.subject_id, episode_id = entry.episode_id, status = entry.status,
    storage_key = entry.storage_key, auto = entry.auto, runtime_id = entry.runtime_id,
    change_id = id,
  }
end

-- previous 仅包含本实例上次成功保存或加载的记录。其他实例可能已经
-- 增删了别的集数，或为同一集设置了新目标，不能用内存快照覆盖磁盘。
function M.save_pending(entries, previous)
  local file = path()
  return paths.with_file_lock(file, function()
    local disk, revisions = read_entries(file)
    if not disk then return false end
    -- 即使待办已经清空，也要能识别查询期间完成的撤销。
    local function bump(entry)
      local key = tostring(entry.subject_id)
      revisions[key] = (tonumber(revisions[key]) or 0) + 1
    end
    local current, rows = {}, {}
    for _, entry in ipairs(entries) do current[entry.episode_id] = entry end
    for _, row in ipairs(disk) do
      local id = row.episode_id
      local old, now = previous[id], current[id]
      local replaced = now and now ~= old
      -- 旧格式没有 change_id，首次替换后也受版本检查保护。
      local removed = old and not now and old.change_id == row.change_id
      if removed then bump(row) end
      if not replaced and not removed then rows[#rows + 1] = row end
    end
    for _, entry in ipairs(entries) do
      if entry ~= previous[entry.episode_id] then
        rows[#rows + 1] = new_row(entry)
        bump(entry)
      end
    end
    return store.write(file, {entries = rows, revisions = revisions})
  end)
end

return M
