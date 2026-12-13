local mp_utils = require "mp.utils"
local paths = require "src.paths"
local utils = require "src.utils"
local match_identity = require "src.match_identity"

local M = {}

local DB_PATH = mp_utils.join_path(paths.DATA_PATH, "data.json")
local METADATA_PATH = mp_utils.join_path(paths.DATA_PATH, "metadata")

-- 确保metadata目录存在
local function ensure_metadata_dir()
  local info = mp_utils.file_info(METADATA_PATH)
  if not info or not info.is_dir then
    paths.ensure_dir(METADATA_PATH)
  end
end

ensure_metadata_dir()

local function normalize_path(path)
  if not path or path == "" then
    return path
  end
  return path:gsub("\\", "/")
end

local is_cache_key = match_identity.is_cache_key

local function split_path(path)
  if not path or path == "" then
    return nil, nil
  end
  local normalized = normalize_path(path)
  local dir = normalized:match("^(.+)/[^/]+$")
  local filename = normalized:match("([^/]+)$")
  return dir, filename
end

local function resolve_folder_and_filename(path_or_dir)
  if not path_or_dir or path_or_dir == "" then
    return nil, nil, nil
  end
  local normalized = normalize_path(path_or_dir)
  local info = mp_utils.file_info(path_or_dir)
  if info and info.is_dir then
    return normalized, nil, normalized
  end
  local dir, filename = split_path(normalized)
  if dir and filename then
    return dir, filename, normalized
  end
  return normalized, nil, normalized
end

local function ensure_folder(db, cache_key)
  if not is_cache_key(cache_key) then
    return nil, nil
  end
  local folder = db[cache_key]
  if type(folder) ~= "table" then
    folder = {}
    db[cache_key] = folder
  end
  if type(folder.entries) ~= "table" then
    folder.entries = {}
  end
  return folder, cache_key
end

-- 保留旧的文件名索引。同季不同目录的同名文件可能使用不同的编号方式。
local function entry_key(folder, filename, path)
  local previous = folder.entries and folder.entries[filename]
  if previous and previous.path and path and not utils.is_protocol(path) then
    local a, b = normalize_path(previous.path), normalize_path(path)
    if mp.get_property_native("platform") == "windows" then a, b = a:lower(), b:lower() end
    if a ~= b then return b end
  end
  return filename
end

local function ensure_entry(folder, filename, full_path)
  if not folder or not filename or filename == "" then
    return nil
  end
  local key = entry_key(folder, filename, full_path)
  local entry = folder.entries[key]
  if type(entry) ~= "table" then
    entry = {}
    folder.entries[key] = entry
  end
  if full_path and full_path ~= "" then
    entry.path = full_path
  end
  return entry
end

-- 历史记录可能在出现第二个 anime_id 后仍保留第一个值，读取时也要校验。
local function derive_unique_anime_id(entries)
  local anime_id
  for _, entry in pairs(entries or {}) do
    if entry.dandanplay_id then
      local current = math.floor(entry.dandanplay_id / 10000)
      if anime_id and anime_id ~= current then return nil, true end
      anime_id = current
    end
  end
  return anime_id, false
end

-- 加载数据库
local function load_db()
  local info = mp_utils.file_info(DB_PATH)
  if not info or not info.is_file then
    return {}
  end
  
  local file = io.open(DB_PATH, "r")
  if not file then
    return {}
  end
  
  local content = file:read("*all")
  file:close()
  
  local data = mp_utils.parse_json(content)
  return data or {}
end

-- 保存数据库
local function save_db(data)
  local file = io.open(DB_PATH, "w")
  if not file then
    mp.msg.error("无法打开数据库文件: " .. DB_PATH)
    return false
  end
  
  local json = mp_utils.format_json(data)
  if not json then
    -- 简单的JSON序列化
    json = "{}"
  end
  
  file:write(json)
  file:close()
  return true
end

-- 获取记录
function M.get(query)
  query = query or {}
  if not is_cache_key(query.cache_key) then
    return nil
  end

  local db = load_db()
  local folder = db[query.cache_key]
  if type(folder) ~= "table" then
    return nil
  end

  local function record(entry)
    if not entry then return nil end
    folder.last_seen = os.time()
    save_db(db)
    return {
      path = query.path or entry.path,
      bgm_id = entry.bgm_id or folder.bgm_id,
      dandanplay_id = entry.dandanplay_id,
      inferred = entry.inferred,
      file_episode = entry.file_episode,
      anime_id = folder.anime_id,
      manual = folder.manual == true,
      manual_bgm = entry.manual_bgm == true or (entry.manual_bgm == nil
        and folder.manual == true and folder.manual_source ~= "dandanplay"),
    }
  end

  if query.path then
    local _, filename = split_path(query.path)
    if not filename or not folder.entries then return nil end
    return record(folder.entries[entry_key(folder, filename, query.path)])
  end

  for _, entry in pairs(folder.entries or {}) do
    if (not query.bgm_id or (entry.bgm_id or folder.bgm_id) == query.bgm_id)
      and (not query.dandanplay_id or entry.dandanplay_id == query.dandanplay_id) then
      return record(entry)
    end
  end
end

-- 设置bgm_id
function M.set_bgm_id(path, id_, cache_key, numbering, manual)
  local db = load_db()
  local _, filename = split_path(path)
  if not filename then
    return false
  end
  local folder = ensure_folder(db, cache_key)
  local entry = ensure_entry(folder, filename, path)
  if not entry then
    return false
  end
  if numbering ~= nil or entry.bgm_id ~= id_ then entry.bgm_numbering = numbering or nil end
  entry.bgm_id = id_
  entry.manual_bgm = manual == true
  -- 重播旧文件只更新该文件的记录，不能改写用户选择的默认条目。
  if not folder.manual or folder.manual_source == "dandanplay" then folder.bgm_id = id_ end
  folder.last_seen = os.time()
  save_db(db)
  return true
end

-- 设置dandanplay_id
function M.set_dandanplay_id(path, id_, cache_key, source, identity)
  local db = load_db()
  local _, filename = split_path(path)
  if not filename then
    return false
  end
  local folder = ensure_folder(db, cache_key)
  local entry = ensure_entry(folder, filename, path)
  if not entry then
    return false
  end
  entry.dandanplay_id = id_
  entry.inferred = source == "autoload" or nil
  -- 推算结果和旧缓存不能成为新的编号依据。
  local confirmed = source == "match" or source == "force"
  entry.file_episode = confirmed and identity and identity.episode_no or nil
  entry.numbering_key = entry.file_episode and identity.numbering_key or nil
  if source == "force" then
    folder.manual, folder.manual_source = true, "dandanplay"
    entry.bgm_numbering = nil
  end
  folder.last_seen = os.time()
  folder.anime_id = derive_unique_anime_id(folder.entries)
  return save_db(db)
end

function M.get_cache_info(cache_key)
  if not is_cache_key(cache_key) then
    return nil
  end
  local db = load_db()
  local folder = db[cache_key]
  if not folder then
    return nil
  end
  local anime_id, conflict = derive_unique_anime_id(folder.entries)
  return {
    anime_id = anime_id,
    conflict = conflict,
    bgm_id = folder.bgm_id,
    manual = folder.manual == true,
    manual_bgm = folder.manual == true and folder.manual_source ~= "dandanplay",
    entries = folder.entries,
  }
end

function M.set_manual_bgm_id(path_or_dir, bgm_id, cache_key)
  local id_ = tonumber(bgm_id)
  if not id_ then
    return false
  end
  local db = load_db()
  local _, filename, normalized_path = resolve_folder_and_filename(path_or_dir)
  local folder = ensure_folder(db, cache_key)
  if not folder then
    return false
  end

  folder.manual = true
  folder.manual_source = "bangumi"
  folder.bgm_id = id_
  folder.last_seen = os.time()

  if filename then
    local entry = ensure_entry(folder, filename, normalized_path)
    entry.bgm_id, entry.bgm_numbering, entry.manual_bgm = id_, nil, true
  end

  save_db(db)
  return true
end

-- 获取剧集信息
function M.get_episode_info(episode_id)
  local anime_dir = tostring(math.floor(episode_id / 10000))
  local filename = tostring(episode_id) .. ".json"
  local info_path = mp_utils.join_path(mp_utils.join_path(METADATA_PATH, anime_dir), filename)

  local info = mp_utils.file_info(info_path)
  if not info or not info.is_file then
    return nil
  end
  
  local file = io.open(info_path, "r")
  if not file then
    return nil
  end
  
  local content = file:read("*all")
  file:close()
  
  return mp_utils.parse_json(content)
end

-- 设置剧集信息
function M.set_episode_info(episode_id, data)
  local dir_path = mp_utils.join_path(
    METADATA_PATH,
    tostring(math.floor(episode_id / 10000))
  )
  
  local info = mp_utils.file_info(dir_path)
  if not info or not info.is_dir then
    paths.ensure_dir(dir_path)
  end

  local info_path = mp_utils.join_path(dir_path, tostring(episode_id) .. ".json")
  local file = io.open(info_path, "w")
  if not file then
    mp.msg.error("无法写入剧集信息: " .. info_path)
    return false
  end
  
  local json = mp_utils.format_json(data)
  if not json then
    json = "{}"
  end
  
  file:write(json)
  file:close()
  return true
end


-- 获取路径
function M.get_path(episode_id, type_)
  local base_path = mp_utils.join_path(
    METADATA_PATH,
    tostring(math.floor(episode_id / 10000))
  )
  
  if type_ == "comment" then
    return mp_utils.join_path(base_path, tostring(episode_id) .. "-comment.json")
  elseif type_ == "ass" then
    return mp_utils.join_path(base_path, tostring(episode_id) .. "-comment.ass")
  elseif type_ == "info" then
    return mp_utils.join_path(base_path, tostring(math.floor(episode_id / 10000)) .. "-info.json")
  elseif type_ == "metadata" then
    return mp_utils.join_path(base_path, tostring(episode_id) .. ".json")
  elseif type_ == "episodes" then
    return mp_utils.join_path(base_path, "episodes.json")
  elseif type_ == "episodes_all" then
    return mp_utils.join_path(base_path, "episodes-all.json")
  else
    error("Unknown type: " .. tostring(type_))
  end
end


local function remove_metadata_dirs(anime_id)
  if type(anime_id) ~= "number" then
    return 0
  end
  local dir_path = mp_utils.join_path(METADATA_PATH, tostring(anime_id))
  local info = mp_utils.file_info(dir_path)
  if info and info.is_dir then
    return paths.remove_dir(dir_path) and 1 or 0
  end
  return 0
end

function M.prune(opts)
  opts = opts or {}
  local max_age_days = opts.max_age_days or 180
  local remove_missing = opts.remove_missing == true
  local max_folders = opts.max_folders or opts.max_records or 0
  local db = load_db()
  local now = os.time()
  local removed = 0
  local dirty = false
  local max_age = max_age_days > 0 and (max_age_days * 24 * 3600) or nil
  local candidates = {}
  local removed_anime_ids = {}

  local function remove_record(cache_key, folder)
    for _ in pairs(folder.entries or {}) do
      removed = removed + 1
    end
    if type(folder.anime_id) == "number" then
      removed_anime_ids[folder.anime_id] = true
    end
    db[cache_key] = nil
    dirty = true
  end

  for cache_key, folder in pairs(db) do
    local entries = folder.entries
    if type(entries) ~= "table" then
      entries = {}
      folder.entries = entries
    end

    local folder_last_seen = folder.last_seen or 0
    if max_age and folder_last_seen == 0 then
      folder.last_seen = now
      folder_last_seen = now
      dirty = true
    end
    local is_expired = max_age and (now - folder_last_seen) > max_age
    local is_missing = false
    if remove_missing and next(entries) then
      is_missing = true
      for _, entry in pairs(entries) do
        local full_path = entry.path
        if not full_path then
          is_missing = false
          break
        end
        local info = mp_utils.file_info(full_path)
        if info and info.is_file then
          is_missing = false
          break
        end
      end
    end

    if is_expired or is_missing then
      remove_record(cache_key, folder)
    else
      if max_folders > 0 then
        candidates[#candidates + 1] = {key = cache_key, last_seen = folder_last_seen}
      end
      if not next(entries) and not folder.manual and not folder.anime_id then
        db[cache_key] = nil
        dirty = true
      end
    end
  end

  if max_folders > 0 and #candidates > max_folders then
    table.sort(candidates, function(a, b)
      return a.last_seen < b.last_seen
    end)
    local excess = #candidates - max_folders
    for i = 1, excess do
      local item = candidates[i]
      local folder = db[item.key]
      if folder then
        remove_record(item.key, folder)
      end
    end
  end

  if next(removed_anime_ids) then
    local referenced_anime_ids = {}
    for _, folder in pairs(db) do
      if type(folder) == "table" and type(folder.anime_id) == "number" then
        referenced_anime_ids[folder.anime_id] = true
      end
    end
    for anime_id in pairs(removed_anime_ids) do
      if not referenced_anime_ids[anime_id] then
        remove_metadata_dirs(anime_id)
      end
    end
  end

  if removed > 0 or dirty then
    save_db(db)
  end

  return removed
end

return M
