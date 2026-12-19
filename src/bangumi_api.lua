local task = require "src.core.task"
local http = require "src.http"
local mp_utils = require "mp.utils"
local paths = require "src.paths"
local json_store = require "src.core.json_store"
local config = require "src.config"

local M = {}

local DEFAULT_API_URL = "https://api.bgm.tv"
local API_ERROR_MESSAGE = "Bangumi API 请求失败，请检查 Bangumi 状态或 bangumi_api 配置"
local USERNAME_FILE = mp_utils.join_path(paths.DATA_PATH, "username.json")

local function get_api_url()
  return (config.config and config.config.bangumi_api) or DEFAULT_API_URL
end

local function warn_api_error(res)
  if res and res.detached then
    return
  end
  local status_code = res and tonumber(res.status_code or 0) or 0
  if not res or status_code == 0 or status_code >= 500 then
    mp.msg.error(API_ERROR_MESSAGE .. ": " .. tostring(status_code))
    mp.osd_message(API_ERROR_MESSAGE, 4)
  end
end

-- 获取用户名（延迟初始化）
local username, username_token
local function get_username()
  if username and username_token == config.config.access_token then
    return username
  end
  
  local username_data = json_store.read(USERNAME_FILE) or {}
  
  local access_token = config.config.access_token
  if not access_token or access_token == "" then
    mp.msg.error("BGM_ACCESS_TOKEN not found")
    return nil
  end
  
  username_token, username = access_token, nil
  if username_data[access_token] then
    username = username_data[access_token]
    return username
  end
  
  -- 从API获取用户名
  local res = M.get("/v0/me")
  if not res or res.status_code ~= 200 then
    mp.msg.error("Failed to get username from API")
    return nil
  end
  
  local fetched_username = res.body and res.body.username
  if fetched_username and config.config.access_token == access_token then
    username = fetched_username
    username_data[access_token] = username
    json_store.write(USERNAME_FILE, username_data)
    return username
  end
  
  return nil
end

-- 获取默认headers
local function get_headers()
  return {
    ["accept"] = "application/json",
    ["User-Agent"] = "mpv_bangumi_sync/private",
    ["Authorization"] = "Bearer " .. (config.config.access_token or ""),
  }
end

local function request(method, uri, data, opts)
  local proxy = config.config.bgm_proxy
  local res = http.request(get_api_url() .. uri, {
    method = method,
    headers = get_headers(),
    proxy = proxy,
    skip_cert_verify = proxy and proxy ~= "" and config.config.bgm_proxy_skip_cert_verify == true,
    params = method == "GET" and data or nil,
    data = method ~= "GET" and data or nil,
    detach = opts and opts.detach,
  })
  warn_api_error(res)
  return res
end

function M.get(uri, params) return request("GET", uri, params) end
function M.post(uri, data) return request("POST", uri, data) end
function M.put(uri, data) return request("PUT", uri, data) end
function M.patch(uri, data, opts) return request("PATCH", uri, data, opts) end
function M.delete(uri) return request("DELETE", uri) end

-- 获取用户收藏
function M.get_user_collection(subject_id)
  local u = get_username()
  if not u then
    return {status_code = 401, body = {error = "Username not available"}}
  end
  return M.get(string.format("/v0/users/%s/collections/%d", u, subject_id))
end

-- 更新用户收藏
function M.update_user_collection(subject_id, status, private)
  status = status or 3
  private = private or false
  return M.post(
    string.format("/v0/users/-/collections/%d", subject_id),
    {type = status, private = private}
  )
end

-- 仅更新已有收藏的状态。
function M.update_user_collection_status(subject_id, status)
  -- 只修改状态，保留隐私、评分、标签和短评。
  return M.patch(string.format("/v0/users/-/collections/%d", subject_id), {type = status})
end

-- 拉取所有分页；任一页失败时不返回不完整列表。
local function get_all_pages(uri, params)
  local data = {}
  params.offset = 0
  params.limit = 100
  while true do
    local res = M.get(uri, params)
    if not res or tonumber(res.status_code or 0) ~= 200
      or not res.body or type(res.body.data) ~= "table" then
      return res
    end
    local page = res.body.data
    for _, item in ipairs(page) do
      data[#data + 1] = item
    end
    params.offset = params.offset + #page
    local total = tonumber(res.body.total)
    if #page == 0 and total and params.offset < total then
      return {status_code = 502, body = {error = "incomplete episode list"}}
    end
    if #page == 0 or (total and params.offset >= total) or (not total and #page < params.limit) then
      res.body.data = data
      return res
    end
  end
end

-- 不限定章节类型，让手动选择也能覆盖特别篇、OP、ED 等。
function M.get_subject_episodes(subject_id)
  return get_all_pages("/v0/episodes", {subject_id = subject_id})
end

function M.get_user_episodes(subject_id, opts)
  local params = {}
  if not (opts and opts.all_types) then
    params.episode_type = 0
  end
  return get_all_pages(string.format("/v0/users/-/collections/%d/episodes", subject_id), params)
end

-- 缓存缺失时异步补齐列表，与当前匹配缓存保持相同的数据范围。
function M.get_user_episodes_async(subject_id, callback, opts)
  return task.run(function()
    local res = M.get_user_episodes(subject_id, opts)
    if res.status_code == 200 and type(res.body.data) == "table" then
      return res.body
    end
  end, {resp = callback, err = function() callback(nil) end})
end

-- 获取剧集状态
function M.get_episode_status(episode_id)
  return M.get(string.format("/v0/users/-/collections/-/episodes/%d", episode_id))
end

-- 更新剧集状态
function M.update_episode_status(episode_id, status)
  status = status or 2
  return M.put(
    string.format("/v0/users/-/collections/-/episodes/%d", episode_id),
    {type = status}
  )
end

-- 批量更新剧集状态
function M.update_episodes_status(subject_id, episode_ids, status, opts)
  status = status or 2
  return M.patch(
    string.format("/v0/users/-/collections/%d/episodes", subject_id),
    {episode_id = episode_ids, type = status},
    opts
  )
end

-- 搜索条目
function M.search_subjects(keyword, opts)
  keyword = tostring(keyword or "")
  if keyword == "" then
    return {status_code = 400, body = {error = "keyword is empty"}}
  end
  opts = opts or {}
  local limit = tonumber(opts.limit) or 20
  local offset = tonumber(opts.offset) or 0
  local type_filter = opts.type_filter
  if type_filter == nil then
    type_filter = {2}
  end

  return M.post("/v0/search/subjects", {
    keyword = keyword,
    limit = limit,
    offset = offset,
    sort = opts.sort,
    filter = {
      type = type_filter,
    },
  })
end

-- 获取条目详情
function M.get_subject(subject_id)
  subject_id = tonumber(subject_id)
  if not subject_id then
    return {status_code = 400, body = {error = "invalid subject_id"}}
  end
  return M.get(string.format("/v0/subjects/%d", subject_id))
end

-- 获取用户名（延迟初始化）
function M.get_username()
  return get_username()
end

return M
