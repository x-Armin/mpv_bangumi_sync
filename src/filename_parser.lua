-- 本地文件传入去掉扩展名的文件名。目录只提取番名、年份、季和分部。
local utils = require "src.utils"
local M = {}

local function trim(text)
  return text:match("^%s*(.-)%s*$")
end

local function remember(info, field, value)
  value = tonumber(value)
  if info[field] and info[field] ~= value then info.conflict = true end
  info[field] = info[field] or value
  return " "
end

local function normalize(text)
  return text:gsub("【", "["):gsub("】", "]"):gsub("（", "("):gsub("）", ")")
    :gsub("　", " "):gsub(" ", " "):gsub("_", " ")
    -- 先剔除校验码和音频标记，避免将 E5ABCDEF、AC-3 当成集数。
    :gsub("[%[%(]%s*%x%x%x%x%x%x%x%x%s*[%]%)]", " ")
    :gsub("%f[%w]([Ee]?[Aa][Cc])%-(3)%f[%W]", "%1%2")
    :gsub("%f[%w]([hH])%.(26[45])%f[%W]", "%1%2")
    :gsub("([%a%-]+3?)%s*%d%.%d%f[%D]", function(codec)
      local name = codec:lower():gsub("%-", "")
      if name == "ddp" or name == "eac3" or (name ~= "" and utils.is_noise_token(name)) then return " " end
    end)
    :gsub("%f[%d]%d%d%d%d?%s*[xX]%s*%d%d%d%d?%f[%D]", " ")
    :gsub("%f[%d]%d%d%d%d?[pP]%f[%W]", " ")
end

local function extract_markers(text, info)
  local function season(n) return remember(info, "season", n) end
  local function part(n) return remember(info, "part", n) end
  local function year(n) return remember(info, "year", n) end
  local function season_episode(s, e)
    season(s)
    info.season_episode = true
    return " E" .. e
  end

  -- 保留显式集数标记，避免后面的字幕组标签覆盖它。
  text = text:gsub("[sS](%d+)[%.%-%s:]*[eE][pP]?%s*(%d+)", season_episode)
    :gsub("%f[%d](%d%d?)%s*[xX]%s*(%d+)%f[%D]", season_episode)
    :gsub("%f[%w][sS](%d+)%f[%W]", season)
    :gsub("%f[%w](%d+)[nNrRsStT][dDhHtT][%.%s]+[sS][eE][aA][sS][oO][nN]%f[%W]", season)
    :gsub("%f[%w][sS][eE][aA][sS][oO][nN][%.%s]*(%d+)%f[%D]", season)
    :gsub("%f[%w][pP][aA][rR][tT][%.%s%-]*(%d+)%f[%D]", part)
    :gsub("%f[%w][pP][tT][%.%s%-]*(%d+)%f[%D]", part)

  for _, word in ipairs({"季", "部"}) do
    text = text:gsub("第%s*(.-)%s*" .. word, function(number)
      number = trim(number)
      if number:match("^%d+$") then return season(number) end
      if utils.is_chinese_number_text(number) then return season(utils.chinese_to_number(number)) end
      return nil
    end)
  end

  for _, prefix in ipairs({"19", "20"}) do
    text = text:gsub("%f[%w](" .. prefix .. "%d%d)%f[%W]", year)
  end
  return text
end

local function is_special(text)
  local lower = text:lower()
  for _, tag in ipairs({"specials?", "sps?", "ovas?", "oads?", "onas?", "nced", "ncop", "op", "ed", "pv"}) do
    if lower:find("%f[%w]" .. tag .. "%d*%f[%W]") then return true end
  end
  return text:find("特别篇", 1, true) or text:find("特別篇", 1, true)
end

local function is_range_or_fraction(text)
  return text:find("%d+%.%d+$") or text:find("%d+%.%d+[%s%p]")
    or text:find("%d+%.%d+话") or text:find("%d+%.%d+話") or text:find("%d+%.%d+集")
    or text:find("[eE]%d+%s*[eE][pP]?%d+")
    or text:find("%d+%s*[%-%+~&]%s*[eE]?[pP]?%d+")
    or text:find("%d+%s*～%s*%d+")
end

local function clean_title(text)
  local parts = {}
  -- 番名内部的小数点有意义，例如 2.5次元的诱惑。
  text = text:gsub("(%d)%.(%d)", "%1．%2"):gsub("[%.%[%]%(%)]+", " "):gsub("．", ".")
  for token in text:gmatch("%S+") do
    if not utils.is_noise_token(token) then parts[#parts + 1] = token end
  end
  return trim(table.concat(parts, " "):gsub("[%s%-#]+$", ""))
end

-- [番名] 01 或 [字幕组][番名] 01。只检查集数前的标签，集数后的发布信息不参与命名。
local function wrapped_title(prefix, info)
  local candidates = {}
  for raw in prefix:gmatch("[%[%(]([^%]%)]+)[%]%)]") do
    local tag = clean_title(raw)
    local group = tag:lower() == "group" or tag:find("字幕组", 1, true) or tag:find("字幕組", 1, true)
    local subtitle = tag == "简体" or tag == "繁体" or tag == "简中" or tag == "繁中"
    if tag ~= "" and not group and not subtitle and not tag:match("^%d+$") then
      candidates[#candidates + 1] = tag
    end
  end
  -- 多个未识别的标签只用于提供搜索建议，不据此共享缓存。
  if #candidates > 1 then info.conflict = true end
  return candidates[2] or candidates[1] or ""
end

local BRACKET_EPISODE = "[%[%(]%s*(%d+)[vV]?%d*%s*[%]%)]"
local EXPLICIT_EPISODE = "%f[%w][eE][pP]?%s*(%d+)[vV]?%d*%f[%W]"

local function extract_episode(text, info)
  local function capture(start, number, format)
    local n = tonumber(number)
    if n > 0 and n < 10000 and (format ~= "plain" or n <= 500) then
      info.episode_no, info.episode_format = n, format
      -- 显式集数仍可用于显示。其他标记与之冲突时仅匹配当前文件。
      for other in text:gmatch(BRACKET_EPISODE) do
        if tonumber(other) ~= n then info.conflict = true end
      end
    else
      info.unsafe = true
    end
    return text:sub(1, start - 1)
  end

  -- 明确的 E/EP 和第 N 话优先于方括号及尾部裸数字。
  local start, finish, number = text:find(EXPLICIT_EPISODE)
  if start then
    if text:find(EXPLICIT_EPISODE, finish + 1) then info.unsafe = true end
    return capture(start, number, info.season_episode and "season" or "explicit")
  end
  for _, word in ipairs({"话", "話", "集", "回"}) do
    start, _, number = text:find("第%s*(%d+)%s*" .. word)
    if not start then start, _, number = text:find("%f[%d](%d+)%s*" .. word) end
    if start then return capture(start, number, "explicit") end
  end
  -- 只在标签外识别连字符，避免把 AC-3、HEVC-10bit 等编码信息当作集数。
  local function mask(tag) return string.rep(" ", #tag) end
  local untagged = text:gsub("%b[]", mask):gsub("%b()", mask)
  start, _, number = untagged:find("[%-#]%s*(%d+)[vV]?%d*%f[%W]")
  if start then return capture(start, number, "plain") end
  start, _, number = text:find(BRACKET_EPISODE)
  if start then return capture(start, number, "bracket") end
  -- 遮盖标签时保留字节位置，从原文截取标题，避免裸数字前的括号番名丢失。
  untagged = untagged:gsub("[^%s%.]+", function(token)
    if utils.is_noise_token(token) then return mask(token) end
  end)
  start, _, number = untagged:find("%f[%d](%d+)[vV]?%d*[%s%.]*$")
  if start and (start == 1 or untagged:sub(start - 1, start - 1):match("[%s%.#%-]")) then
    return capture(start, number, "plain")
  end
  return text
end

function M.parse(name, is_directory)
  local info = {conflict = false}
  local text = normalize(name or "")
  local special = is_special(text)
  text = extract_markers(text, info)
  if not is_directory then
    info.unsafe = (special or is_range_or_fraction(text)) and true or nil
    if info.unsafe then
      text = text:gsub("(%d+)[%.~+&]%d+", "%1"):gsub("([Ee]%d+)[Ee][Pp]?%d+", "%1")
    end
    text = extract_episode(text, info)
    if info.unsafe then info.episode_no, info.episode_format = nil, nil end
  elseif special then
    info.unsafe = true
  end

  local title = clean_title(text:gsub("%b[]", " "):gsub("%b()", " "))
  -- 同一目录的不同发布组可能分别使用季内编号和累计编号。
  if not is_directory and title ~= "" then
    local release = text:match("^%s*%[([^%]]+)%]")
    info.release = utils.normalize_cache_title(release)
  end
  if title == "" and not special then
    title = wrapped_title(text, info)
  end
  local normalized = utils.normalize_cache_title(title)
  if normalized and not normalized:match("^%d+$") then
    info.title, info.normalized_title = title, normalized
  end
  return info
end

return M
