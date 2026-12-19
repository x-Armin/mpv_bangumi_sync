local utils = require "mp.utils"
local paths = require "src.paths"
local store = require "src.core.json_store"
local config = require "src.config"
local sha256 = require "src.sha256"

local M = {}
local token, endpoint, scope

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

function M.load_pending()
  local saved = store.read(path())
  local entries, seen = {}, {}
  if type(saved) ~= "table" or type(saved.entries) ~= "table" then return entries end
  for _, row in ipairs(saved.entries) do
    if type(row) == "table" and valid_id(row.subject_id) and valid_id(row.episode_id)
      and type(row.storage_key) == "string" and type(row.auto) == "boolean"
      and (row.status == 2 or (not row.auto and row.status == 0)) and not seen[row.episode_id] then
      seen[row.episode_id] = true
      entries[#entries + 1] = {
        subject_id = row.subject_id, episode_id = row.episode_id, status = row.status,
        storage_key = row.storage_key, auto = row.auto,
        runtime_id = valid_id(row.runtime_id) and row.runtime_id or nil,
      }
    else
      mp.msg.warn("跳过无效或重复的待同步记录")
    end
  end
  return entries
end

function M.save_pending(entries)
  local rows = {}
  for i, entry in ipairs(entries) do
    rows[i] = {
      subject_id = entry.subject_id, episode_id = entry.episode_id, status = entry.status,
      storage_key = entry.storage_key, auto = entry.auto, runtime_id = entry.runtime_id,
    }
  end
  -- 空队列也通过 json_store 原子替换，避免重启时再次读取已经提交的记录。
  return store.write(path(), {entries = rows})
end

return M
