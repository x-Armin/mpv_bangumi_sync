-- 本地标题只依赖文件名和所在目录，供搜索和缓存共用。
local parser = require "src.filename_parser"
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
  identity.directory = normalize_path(directory)
  identity.path = normalize_path(path)
  return identity
end

function M.get_current()
  local path = mp.command_native({"normalize-path", mp.get_property("path")})
  local storage = storage_gate.resolve_storage(path)
  return M.for_local_path(path, storage and storage.matched_storage)
end

return M
