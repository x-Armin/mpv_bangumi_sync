local parser = require "src.filename_parser"
local utils = require "src.utils"
local sha256 = require "src.sha256"
local storage_gate = require "src.core.storage_gate"

local M = {}

local GENERIC_DIRECTORIES = {
  anime = true, animation = true, animations = true, bangumi = true,
  download = true, downloads = true, video = true, videos = true,
  tv = true, media = true, temp = true, tmp = true,
  ["动漫"] = true, ["动画"] = true, ["番剧"] = true, ["下载"] = true,
  ["新番"] = true, ["临时"] = true,
  ["合集"] = true, ["混放"] = true, ["全集"] = true,
}

local function normalize_path(path)
  path = path:gsub("\\", "/"):gsub("/+$", "")
  if mp.get_property_native("platform") == "windows" then
    path = path:lower()
  end
  return path
end

local function split_path(path)
  return path:match("^(.*)/([^/]+)$")
end

-- 只有缺失的字段才从目录补全。不同来源的明确标记互相矛盾时禁止共享。
local function supplement(info, parent)
  info.conflict = info.conflict or parent.conflict or false
  info.unsafe = info.unsafe or parent.unsafe
  for _, field in ipairs({"normalized_title", "season", "part", "year"}) do
    if info[field] and parent[field] and info[field] ~= parent[field] then
      info.conflict = true
    end
    info[field] = info[field] or parent[field]
  end
  info.title = info.title or parent.title
end

local function parse_directory(path, storage_root)
  local parent, name = split_path(path)
  if not name or (storage_root and normalize_path(path) == normalize_path(storage_root)) then
    return {}
  end
  local info = parser.parse(name, true)
  if GENERIC_DIRECTORIES[info.normalized_title] then
    info.title, info.normalized_title = nil, nil
  elseif not info.title and (info.season or info.part) and parent and parent ~= "" then
    supplement(info, parse_directory(parent, storage_root))
  end
  return info
end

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
    identity.cache_key = "directory:" .. sha256(directory) .. "|" .. identity.normalized_title .. suffix
  else
    identity.scope = "file"
    identity.cache_key = "file:" .. sha256(path)
  end
  return identity
end

function M.for_local_path(path, storage_root)
  local directory, filename = split_path(path:gsub("\\", "/"))
  if not filename then
    return {}
  end
  local stem = filename:match("^(.+)%.[^%.]+$") or filename
  local identity = parser.parse(stem, false)
  local folder = parse_directory(directory, storage_root)
  identity.title_source = identity.title and "filename" or (folder.title and "directory" or nil)
  supplement(identity, folder)
  directory = normalize_path(directory)
  -- 同一季不同目录的发布版本可能分别采用季内和累计编号。
  if identity.episode_format then
    identity.numbering_key = directory .. "|" .. identity.episode_format
  end
  return apply_cache_policy(identity, normalize_path(path), directory)
end

-- 自动匹配、手动绑定与刷新共用此入口，避免各处自行推导缓存键。
function M.get_current()
  local path = mp.get_property("path")
  if not path or path == "" then
    return {}
  end
  if utils.is_protocol(path) then
    -- 流媒体继续使用原有标题解析；网络完整文件不从 URL 目录猜番剧名。
    local info = require("src.title_guess").get_current_title_info() or {}
    local normalized = utils.normalize_search_title(info.title)
    if normalized and normalized:match("^%d+$") then normalized = nil end
    return apply_cache_policy({
      title = info.title, normalized_title = normalized,
      season = info.season_explicit and info.season or nil,
      episode_no = info.episode_no, title_source = info.source,
    }, path)
  end
  path = mp.command_native({"normalize-path", path})
  local storage = storage_gate.resolve_storage(path)
  return M.for_local_path(path, storage and storage.matched_storage)
end

function M.is_cache_key(key)
  if type(key) ~= "string" then return false end
  local base = key:gsub("|y%d%d%d%d$", ""):gsub("|p%d+$", "")
  return base:match("^.+|s%d+$") ~= nil or key:match("^directory:%x+|.+$") ~= nil
    or key:match("^file:%x+$") ~= nil
end

return M
