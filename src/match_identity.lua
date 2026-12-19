local local_title = require "src.local_title"
local title_guess = require "src.title_guess"
local utils = require "src.utils"
local sha256 = require "src.sha256"

local M = {}

local function apply_cache_policy(identity, path, directory)
  local suffix = (identity.part and "|p" .. identity.part or "")
    .. (identity.year and "|y" .. identity.year or "")
  if not identity.normalized_title or identity.conflict or identity.unsafe
    or identity.season == 0 or identity.part == 0 then
    identity.scope = "file"
    identity.cache_key = "file:" .. sha256(path)
  elseif identity.season ~= nil then
    identity.scope = "series"
    identity.cache_key = identity.normalized_title .. "|s" .. tostring(identity.season) .. suffix
  elseif directory then
    identity.scope = "directory"
    local folder = directory ~= "" and directory or "/"
    identity.cache_key = "directory:" .. folder .. "|" .. identity.normalized_title .. suffix
  else
    identity.scope = "file"
    identity.cache_key = "file:" .. sha256(path)
  end
  return identity
end

local function local_identity(info)
  if not info.path then return {} end
  if info.episode_format then
    info.numbering_key = info.directory .. "|" .. info.episode_format
    if info.release then info.numbering_key = info.numbering_key .. "|" .. info.release end
  end
  return apply_cache_policy(info, info.path, info.directory)
end

function M.for_local_path(path, storage_root)
  return local_identity(local_title.for_local_path(path, storage_root))
end

-- 自动匹配、手动绑定与刷新共用此入口，避免各处自行推导缓存键。
function M.get_current()
  local path = mp.get_property("path")
  if not path or path == "" then return {} end
  local info = title_guess.get_current_title_info() or {}
  if not utils.is_protocol(path) then return local_identity(info) end

  local normalized = utils.normalize_cache_title(info.title)
  if normalized and normalized:match("^%d+$") then normalized = nil end
  return apply_cache_policy({
    title = info.title, normalized_title = normalized,
    season = info.season_explicit and info.season or nil,
    episode_no = info.episode_no, title_source = info.source,
  }, path)
end

local function without_suffix(key)
  return (key:gsub("(|[^|]+)|y%d%d%d%d$", "%1"):gsub("(|[^|]+)|p%d+$", "%1"))
end

-- 仅在新键未命中时查找旧版目录哈希。先剥离分部和年份，再从右侧分隔路径与番名。
function M.legacy_directory_key(key)
  if not key:match("^directory:") then return nil end
  local base = without_suffix(key)
  local directory, title = base:match("^directory:(.*)|([^|]+)$")
  if not directory or (#directory == 64 and directory:match("^%x+$")) then return nil end
  local hash = sha256(directory == "/" and "" or directory)
  return "directory:" .. hash .. "|" .. title .. key:sub(#base + 1)
end

function M.is_cache_key(key)
  if type(key) ~= "string" then return false end
  return without_suffix(key):match("^.+|s%d+$") ~= nil or key:match("^directory:.+|[^|]+$") ~= nil
    or key:match("^file:%x+$") ~= nil
end

return M
