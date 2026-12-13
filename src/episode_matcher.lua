local M = {}

local function to_int(value)
  local n = tonumber(value)
  if not n then
    return nil
  end
  if n ~= math.floor(n) then
    return nil
  end
  return n
end

local function get_episode(ep_info)
  if not ep_info or type(ep_info) ~= "table" then
    return nil
  end
  if type(ep_info.episode) ~= "table" then
    return nil
  end
  return ep_info.episode
end

local NUMBER_FIELDS = {"ep", "sort"}

-- 仅从实际匹配的文件推断编号。例：文件 13 命中第 1 话，14 应对应第 2 话。
function M.autoload_id(identity, cache)
  if not cache or not cache.anime_id or cache.conflict or identity.scope == "file"
    or not identity.numbering_key or not identity.episode_no then
    return nil
  end
  local offset
  for _, entry in pairs(cache.entries or {}) do
    if entry.numbering_key == identity.numbering_key and entry.file_episode and entry.dandanplay_id then
      local actual = entry.dandanplay_id % 10000
      local difference = entry.file_episode - actual
      if actual < 1 or difference < 0 or (offset and offset ~= difference) then return nil end
      offset = difference
    end
  end
  -- SxxExx 已明确季内编号，其他格式首次进入新目录时先验证该版本的编号。
  if not offset and identity.episode_format == "season" then offset = 0 end
  if not offset then return nil end
  local episode = identity.episode_no - offset
  if episode < 1 or episode >= 10000 then return nil end
  return cache.anime_id * 10000 + episode
end

-- 用手选正片确定文件编号与季内编号的关系。特殊篇和无集数文件不建立范围。
function M.confirm_numbering(identity, episode)
  local n = identity.episode_no
  if not identity.numbering_key or not n or identity.scope == "file" or tonumber(episode.type) ~= 0 then
    return nil
  end
  local ep, sort = to_int(episode.ep), to_int(episode.sort)
  if not ep or ep < 1 then ep = nil end
  if not sort or sort < 1 then sort = nil end
  if not ep and not sort then return nil end
  local use_sort = not ep or (n == sort and n ~= ep)
  return {
    key = identity.numbering_key,
    field = use_sort and "sort" or "ep",
    offset = n - (use_sort and sort or ep),
    first = ep and math.max(1, n - ep + 1) or n,
  }
end

-- 同一目录可能合并了多季。按文件编号选择最近的起点，后一季的起点截断前一季。
function M.manual_subject(identity, cache)
  if not cache or not cache.manual_bgm then return nil end
  local n = identity.episode_no
  local selected, subject, conflict
  local scoped = false
  for _, entry in pairs(cache.entries or {}) do
    local mapping = entry.bgm_numbering
    if mapping and entry.bgm_id then
      local same_key = mapping.key == identity.numbering_key
      -- 自定义偏移不能跨目录或编号格式传播，也不能覆盖起点之前的文件。
      if same_key or (mapping.offset or 0) ~= 0 or entry.bgm_id ~= cache.bgm_id then scoped = true end
      local first = mapping.first or 1
      if same_key and n and first <= n then
        if not selected or first > (selected.first or 1) then
          selected, subject, conflict = mapping, entry.bgm_id, false
        elseif first == (selected.first or 1) and (subject ~= entry.bgm_id
          or selected.field ~= mapping.field or (selected.offset or 0) ~= (mapping.offset or 0)) then
          conflict = true
        end
      end
    end
  end
  if conflict then return nil, nil, true end
  if selected then return subject, selected end
  -- 多个弹弹play ID 会使默认条目不可靠，但不影响已明确选定的 Bangumi 区间。
  if not scoped and not cache.conflict then return tonumber(cache.bgm_id) end
end

function M.match_by_number(episodes, parsed_no, opts)
  opts = opts or {}
  local parsed = to_int(parsed_no)
  if not parsed then
    return {
      target = nil,
      mode = nil,
      reason = nil,
      stats = {
        parsed_no = parsed_no,
        max_main_ep = nil,
        max_main_sort = nil,
        main_count = 0,
        total_count = type(episodes) == "table" and #episodes or 0,
      },
    }
  end

  local stats = {parsed_no = parsed, main_count = 0, total_count = #(episodes or {})}
  local main, other = {}, {}
  local found, ambiguous
  for _, item in ipairs(episodes or {}) do
    local episode = get_episode(item)
    if episode then
      local mainline = to_int(episode.type) == 0
      if mainline then stats.main_count = stats.main_count + 1 end
      local matches = mainline and main or other
      for _, field in ipairs(NUMBER_FIELDS) do
        local value = to_int(episode[field])
        if mainline and value then
          local key = "max_main_" .. field
          stats[key] = math.max(stats[key] or value, value)
        end
        if value == parsed and (not opts.require_unique or not opts.field or opts.field == field) then
          matches[field] = matches[field] or item
          if mainline then
            if found and found ~= item then ambiguous = true end
            found = item
          end
        end
      end
    end
  end

  -- 本地番剧级绑定只接受唯一正片。其他调用保留正片优先、ep 优先的匹配顺序。
  if opts.require_unique and ambiguous then
    return {reason = "ambiguous_number", stats = stats}
  end
  local matches = main
  if not opts.require_unique and not main.ep and not main.sort then matches = other end
  if matches.ep then
    return {target = matches.ep, mode = "ep", reason = "ep_exact", stats = stats}
  end
  if matches.sort then
    local beyond = stats.max_main_ep and parsed > stats.max_main_ep
    return {
      target = matches.sort,
      mode = "sort",
      reason = beyond and "sort_fallback_parsed_gt_max_ep" or "sort_fallback",
      stats = stats,
    }
  end
  return {stats = stats}
end

return M
