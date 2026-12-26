local config = require "src.config"

local M = {}

local function normalize_path(path)
  if not path or path == "" then
    return path
  end
  path = path:gsub("\\", "/")
  if mp and mp.get_property_native and mp.get_property_native("platform") == "windows" then
    path = path:lower()
  end
  return path
end

local function match_storage_prefix(normalized_path, storage)
  local normalized_storage = normalize_path(storage)
  if not normalized_storage or normalized_storage == "" then
    return nil
  end
  if normalized_storage:match("^/+$") then
    if normalized_path:sub(1, 1) == "/" then
      return 1
    end
    return nil
  end
  local base = normalized_storage:gsub("/+$", "")
  local prefix = base .. "/"
  if normalized_path == base or normalized_path:find(prefix, 1, true) == 1 then
    return #prefix
  end
  return nil
end

function M.is_in_storage_path(file_path, storages)
  if not file_path or file_path == "" then
    return false
  end
  local list = storages or (config.config and config.config.storages) or {}
  local normalized_path = normalize_path(file_path)
  for _, storage in ipairs(list) do
    if match_storage_prefix(normalized_path, storage) then
      return true
    end
  end
  return false
end

function M.resolve_storage(file_path)
  if not file_path or file_path == "" then
    return nil
  end
  local normalized_path = normalize_path(file_path)
  local best = nil
  for _, group in ipairs((config.config and config.config.storage_groups) or {}) do
    for _, storage in ipairs(group.storages or {}) do
      local len = match_storage_prefix(normalized_path, storage)
      if len then
        if not best or len > best.match_length then
          best = {
            key = group.key,
            storages = group.storages,
            batch_sync_threshold = group.batch_sync_threshold,
            matched_storage = storage,
            match_length = len,
          }
        end
      end
    end
  end
  return best
end

return M
