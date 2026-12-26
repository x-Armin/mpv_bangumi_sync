local mp_utils = require "mp.utils"
local paths = require "src.paths"
local json_store = require "src.core.json_store"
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
  if normalized:match("^url:%x+$") then return nil, normalized end
  local dir = normalized:match("^(.+)/[^/]+$")
  local filename = normalized:match("([^/]+)$")
  return dir, filename
end

local function resolve_folder_and_filename(path_or_dir)
  if not path_or_dir or path_or_dir == "" then
    return nil, nil, nil
  end
  local normalized = normalize_path(path_or_dir)
  if normalized:match("^url:%x+$") then return nil, normalized, normalized end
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

-- 旧目录记录随下一次正常保存迁移。新旧键并存时优先保留新记录。
local function find_folder(db, cache_key)
  if db[cache_key] == nil and next(db) then
    local old_key = match_identity.legacy_directory_key(cache_key)
    if old_key and type(db[old_key]) == "table" then
      db[cache_key], db[old_key] = db[old_key], nil
      return db[cache_key], true
    end
  end
  return db[cache_key]
end

local function ensure_folder(db, cache_key)
  if not is_cache_key(cache_key) then
    return nil, nil
  end
  local folder = find_folder(db, cache_key)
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
  if previous and previous.path and path then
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

local function load_db()
  local data = json_store.read(DB_PATH)
  if type(data) == "table" then return data end
  if mp_utils.file_info(DB_PATH) then
    mp.msg.error("缓存无法读取，保留原文件: " .. DB_PATH)
    return nil
  end
  return {}
end

local function save_db(data)
  if not json_store.write(DB_PATH, data) then
    mp.msg.error("缓存保存失败: " .. DB_PATH)
    return false
  end
  return true
end

local function cache_info(folder)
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

function M.get_cache_info(cache_key)
  if not is_cache_key(cache_key) then return nil end
  local db = load_db()
  return db and cache_info(find_folder(db, cache_key))
end

-- 主干以裸目录为键。每个旧目录只扫描一次，按各文件自己的番名及季度恢复手选正片。
local function restore_bindings(db, query)
  if not query.restore_binding then return false end
  local dir = split_path(query.path)
  local old = dir and db[dir]
  if not old or not old.manual or old.bindings_migrated then return false end
  for filename, legacy in pairs(old.entries or {}) do
    local path = legacy.path or (dir .. "/" .. filename)
    local parent, name = split_path(path)
    if parent == dir and name == filename then
      local key, subject, numbering = query.restore_binding(path)
      if key and subject and numbering then
        local folder = ensure_folder(db, key)
        if not folder.entries[entry_key(folder, filename, path)] then
          local entry = ensure_entry(folder, filename, path)
          entry.bgm_id, entry.manual_bgm, entry.bgm_numbering = subject, true, numbering
          folder.last_seen = os.time()
        end
      end
    end
  end
  old.bindings_migrated = true
  return true
end

-- 单次读取同时返回文件记录和同番剧的编号依据。最近使用时间每天最多单独写一次。
function M.get(query)
  if not query or not is_cache_key(query.cache_key) then return nil end
  local db = load_db()
  if not db then return nil end
  local restored = restore_bindings(db, query)
  local folder, migrated = find_folder(db, query.cache_key)
  if type(folder) ~= "table" then
    if restored then save_db(db) end
    return nil
  end

  local entries = folder.entries or {}
  local entry
  if query.path then
    local _, filename = split_path(query.path)
    if filename then entry = entries[entry_key(folder, filename, query.path)] end
  else
    for _, item in pairs(entries) do
      if (not query.bgm_id or (item.bgm_id or folder.bgm_id) == query.bgm_id)
        and (not query.dandanplay_id or item.dandanplay_id == query.dandanplay_id) then
        entry = item
        break
      end
    end
  end

  local now = os.time()
  if migrated or restored or (entry and now - (folder.last_seen or 0) >= 86400) then
    folder.last_seen = now
    save_db(db)
  end
  local cache = cache_info(folder)
  if not entry then return nil, cache end
  return {
    path = query.path or entry.path,
    bgm_id = entry.bgm_id or folder.bgm_id,
    dandanplay_id = entry.dandanplay_id,
    inferred = entry.inferred,
    file_episode = entry.file_episode,
    bgm_numbering = entry.bgm_numbering,
    anime_id = cache.anime_id,
    manual = cache.manual,
    manual_bgm = entry.manual_bgm == true or (entry.manual_bgm == nil and cache.manual_bgm),
  }, cache
end

local function set_subject(folder, entry, id, numbering, manual)
  if manual then
    entry.dandanplay_id, entry.inferred = nil, nil
    entry.file_episode, entry.numbering_key = nil, nil
    folder.anime_id = derive_unique_anime_id(folder.entries)
  end
  entry.bgm_numbering = numbering
  entry.bgm_id = id
  entry.manual_bgm = manual == true
  if not folder.manual or folder.manual_source == "dandanplay" then folder.bgm_id = id end
end

function M.set_bgm_id(path, id, cache_key, numbering, manual)
  local db = load_db()
  if not db then return false end
  local _, filename = split_path(path)
  local folder = ensure_folder(db, cache_key)
  local entry = ensure_entry(folder, filename, path)
  if not entry then return false end
  set_subject(folder, entry, id, numbering, manual)
  folder.last_seen = os.time()
  return save_db(db)
end

-- 一次写入匹配结果和条目。手选弹弹play只替换当前文件，其他季度的绑定保留。
function M.set_dandanplay_id(path, id_, cache_key, source, identity, bgm_id)
  local db = load_db()
  if not db then return false end
  local _, filename = split_path(path)
  local folder = ensure_folder(db, cache_key)
  local entry = ensure_entry(folder, filename, path)
  if not entry then return false end
  entry.dandanplay_id = id_
  entry.inferred = source == "autoload" or nil
  local confirmed = source == "match" or source == "force"
  entry.file_episode = confirmed and identity and identity.episode_no or nil
  entry.numbering_key = entry.file_episode and identity.numbering_key or nil
  if source == "force" then
    if entry.bgm_numbering and folder.bgm_id == entry.bgm_id then
      -- 撤销最后一个手选起点时，不能让原条目变成无范围限制的默认值。
      folder.manual, folder.manual_source = nil, nil
    end
    entry.bgm_numbering, entry.manual_bgm = nil, false
  end
  if bgm_id then set_subject(folder, entry, bgm_id) end
  folder.last_seen = os.time()
  folder.anime_id = derive_unique_anime_id(folder.entries)
  return save_db(db)
end

function M.set_manual_bgm_id(path_or_dir, bgm_id, cache_key)
  local id_ = tonumber(bgm_id)
  if not id_ then
    return false
  end
  local db = load_db()
  if not db then return false end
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

  return save_db(db)
end

function M.get_episode_info(episode_id)
  return json_store.read(M.get_path(episode_id, "metadata"))
end

function M.set_episode_info(episode_id, data)
  return json_store.write(M.get_path(episode_id, "metadata"), data)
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
  if not db then return 0 end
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
