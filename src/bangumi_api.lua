local task = require "src.core.task"
local http = require "src.http"
local mp_utils = require "mp.utils"
local paths = require "src.paths"
local json_store = require "src.core.json_store"
local sync_store = require "src.core.sync_store"
local config = require "src.config"

local M = {}

local DEFAULT_API_URL = "https://api.bgm.tv"
local API_ERROR_MESSAGE = "Bangumi API 请求失败，请检查 Bangumi 状态或 bangumi_api 配置"
local USERNAME_FILE = mp_utils.join_path(paths.DATA_PATH, "username.json")

local function get_api_url()
  return (config.config and config.config.bangumi_api) or DEFAULT_API_URL
end

local function warn_api_error(res, silent)
  local status_code = res and tonumber(res.status_code or 0) or 0
  if not res or status_code == 0 or status_code >= 500 then
    mp.msg.error(API_ERROR_MESSAGE .. ": " .. tostring(status_code))
    if not silent then mp.osd_message(API_ERROR_MESSAGE, 4) end
  end
end

-- 获取默认headers
local function get_headers()
  return {
    ["accept"] = "application/json",
    ["User-Agent"] = "mpv_bangumi_sync/private",
    ["Authorization"] = "Bearer " .. (config.config.access_token or ""),
  }
end

local function request(method, uri, data, silent)
  local proxy = config.config.bgm_proxy
  local res = http.request(get_api_url() .. uri, {
    method = method,
    headers = get_headers(),
    proxy = proxy,
    skip_cert_verify = proxy and proxy ~= "" and config.config.bgm_proxy_skip_cert_verify == true,
    params = method == "GET" and data or nil,
    data = method ~= "GET" and data or nil,
  })
  warn_api_error(res, silent)
  return res
end

-- 队列根据当前播放的单集统一提示失败，后台补交只记录日志。
local function sync_request(method, uri, data)
  return request(method, uri, data, true)
end

local username, username_scope
local function get_username()
  local scope = sync_store.scope()
  if username and username_scope == scope then return username end
  local token = config.config.access_token
  if not token or token == "" then return nil, 401 end

  local usernames = json_store.read(USERNAME_FILE) or {}
  username_scope, username = scope, usernames[scope]
  if username then return username end
  local res = sync_request("GET", "/v0/me")
  if not res or res.status_code ~= 200 then return nil, res and res.status_code or 0 end
  local name = res.body and res.body.username
  if not name or sync_store.scope() ~= scope then return nil, 0 end
  username, usernames[scope] = name, name
  json_store.write(USERNAME_FILE, usernames)
  return username
end

-- 获取用户收藏
function M.get_user_collection(subject_id)
  local u, code = get_username()
  if not u then
    -- /me 的 404 不能误判为条目未收藏，断网也不能误报为认证失败。
    return {status_code = code == 404 and 0 or code or 401, body = {error = "Username not available"}}
  end
  return sync_request("GET", string.format("/v0/users/%s/collections/%d", u, subject_id))
end

-- 更新用户收藏
function M.update_user_collection(subject_id, status, private)
  status = status or 3
  private = private or false
  return sync_request("POST",
    string.format("/v0/users/-/collections/%d", subject_id),
    {type = status, private = private}
  )
end

-- 仅更新已有收藏的状态。
function M.update_user_collection_status(subject_id, status)
  -- 只修改状态，保留隐私、评分、标签和短评。
  return sync_request("PATCH", string.format("/v0/users/-/collections/%d", subject_id), {type = status})
end

-- 拉取所有分页；任一页失败时不返回不完整列表。
local function get_all_pages(uri, params)
  local data = {}
  params.offset = 0
  params.limit = 100
  while true do
    local res = request("GET", uri, params)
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

-- 更新剧集状态
function M.update_episode_status(episode_id, status)
  status = status or 2
  return sync_request("PUT",
    string.format("/v0/users/-/collections/-/episodes/%d", episode_id),
    {type = status}
  )
end

-- 批量更新剧集状态
function M.update_episodes_status(subject_id, episode_ids, status)
  status = status or 2
  return sync_request("PATCH",
    string.format("/v0/users/-/collections/%d/episodes", subject_id),
    {episode_id = episode_ids, type = status}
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

  return request("POST", "/v0/search/subjects", {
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
  return request("GET", string.format("/v0/subjects/%d", subject_id))
end

return M
