-- mpv --no-config --load-scripts=no --idle=yes --vo=null --ao=null --script=tests/async_network_test.lua
-- 运行真实的 main、匹配服务、菜单和 HTTP 解析，只替换 mpv 事件、子进程和存储。
local real_mp = mp
local utils = require "mp.utils"
local dir = debug.getinfo(1, "S").source:match("^@(.+)[/\\][^/\\]+$") or "tests"
package.path = dir .. "/../?.lua;" .. package.path
local passed = 0
local function check(condition, message)
  assert(condition, message)
  passed = passed + 1
end

local function run()
  local messages, events, requests, menus, osd, files = {}, {}, {}, {}, {}, {}
  local props = {platform = "windows", duration = 100, width = 1920, height = 1080}
  local config = {
    config = {access_token = "test", bangumi_api = "https://example.test", bgm_proxy = "proxy",
      bgm_proxy_skip_cert_verify = true, storage_groups = {}},
    options = {enable_auto_mark = true},
    on_options_changed = function() end,
  }
  package.loaded["src.config"] = config
  local lock_busy, save_timer
  local writers = {}
  package.loaded["src.paths"] = {
    DATA_PATH = "memory", ensure_dir = function() end,
    acquire_lock = function(key)
      if writers[key] then return nil, "busy" end
      writers[key] = true
      return function() writers[key] = nil end
    end,
    with_file_lock = function(_, fn)
      if lock_busy then return false, "busy" end
      return fn()
    end,
  }
  package.loaded["src.paths"].get_data_path = function() return "memory" end
  config.panel = {res_x = 1700, res_y = 1000, dim_alpha = "90"}
  package.loaded["src.core.json_store"] = {
    read = function(path, opts)
      local data = files[path] and utils.parse_json(files[path])
      if opts and opts.validate and not opts.validate(data) then return nil end
      return data
    end,
    write = function(path, data)
      files[path] = utils.format_json(data)
      return true
    end,
  }

  local function property(name) return props[name] end
  local timer, overlay, retry_timer
  local now = 0
  mp = setmetatable({
    register_event = function(name, fn) events[name] = fn end,
    register_script_message = function(name, fn) messages[name] = fn end,
    add_key_binding = function() end,
    add_forced_key_binding = function() end,
    remove_key_binding = function() end,
    observe_property = function() end,
    create_osd_overlay = function()
      return {update = function(self) overlay = self.data end, remove = function() overlay = nil end}
    end,
    get_property = property, get_property_number = property, get_property_native = property,
    add_periodic_timer = function(_, fn)
      timer = {tick = fn, kill = function() timer = nil end}
      return timer
    end,
    get_time = function() return now end,
    add_timeout = function(delay, tick)
      local t = {delay = delay, tick = tick}
      t.kill = function()
        if retry_timer == t then retry_timer = nil end
        if save_timer == t then save_timer = nil end
      end
      if delay >= 10 then retry_timer = t end
      if delay == 0.05 then save_timer = t end
      return t
    end,
    osd_message = function(msg) osd[#osd + 1] = msg end,
    commandv = function(_, _, action, json)
      if action == "update-menu" or action == "open-menu" then
        menus[#menus + 1] = utils.parse_json(json)
      end
    end,
    command_native = function(cmd)
      if cmd[1] == "expand-path" or cmd[1] == "overlay-remove" then return cmd[2] end
      assert(cmd[1] == "normalize-path", "不允许同步子进程")
      return cmd[2]
    end,
    command_native_async = function(cmd, cb)
      local req = {cmd = cmd, reply = cb, args = table.concat(cmd.args, " ")}
      requests[#requests + 1] = req
      return req
    end,
    abort_async_command = function(req) req.aborted = true end,
  }, {__index = real_mp})

  local function fire_retry(delay)
    local t = retry_timer
    check(t and t.delay == delay, "重试间隔应为 " .. delay .. " 秒")
    now, retry_timer = now + delay, nil
    t.tick()
  end
  local function saved() return require("src.core.sync_store").load_pending() end
  local function request(pattern)
    local req = requests[#requests]
    check(req and req.args:find(pattern, 1, true), "期望 " .. pattern .. "，实际 " .. tostring(req and req.args))
    return req
  end
  local function respond(req, body, code)
    req.reply(true, {status = 0, stdout = utils.format_json(body) .. "\n__HTTP_STATUS__:" .. (code or 200)})
  end
  local function load(filename)
    props.path = "https://video.test/" .. filename
    props["media-title"], props.filename = filename, filename
    events["file-loaded"]()
  end
  local function episode(id, n, status)
    return {type = status or 0, episode = {id = id, type = 0, ep = n, sort = n, name = "ep" .. n}}
  end

  package.loaded["mp"] = mp
  assert(loadfile(dir .. "/../main.lua"))()
  load("Old.S01E01.mkv")
  local old = request("--range")
  messages["open-bangumi-info"]()
  check(osd[#osd]:find("正在匹配"), "普通 OSD 应立即响应")
  events["end-file"]()
  messages["uosc-version"]()
  load("Example.S01E02.mkv")
  local range = request("--range")
  messages["open-bangumi-info"]()
  check(menus[#menus].items[1].title:find("正在匹配"), "uosc 应立即响应")
  messages["bgm-info-panel"]("show")
  check(overlay and overlay:find("正在匹配"), "详情面板必须先显示加载状态")
  local count = #requests
  old.reply(true, {status = 0, stdout = "abc\n__MPV_BGM_HTTP_CODE__:206"})
  check(old.aborted and #requests == count, "旧请求继续执行")
  range.reply(true, {status = 0, stdout = "abc\n__MPV_BGM_HTTP_CODE__:206"})
  request("-I").reply(true, {status = 0, stdout = "Content-Length: 12345\r\n"})
  local match = request("/match")
  check(match.args:find("12345") and match.args:find("--max-time", 1, true), "视频信息或超时参数缺失")
  respond(match, {success = true, matches = {
    {animeId = 10, episodeId = 100002, animeTitle = "Example", episodeTitle = "two"},
  }})
  respond(request("/bangumi/10"), {success = true, bangumi = {
    animeId = 10, animeTitle = "Example", bangumiUrl = "https://bgm.tv/subject/99",
    episodes = {{episodeId = 100002, episodeTitle = "two"}},
  }})
  local first = request("/collections/99/episodes")
  check(first.args:find("episode_type=0") and first.args:find("--proxy proxy --insecure", 1, true), "代理或正片过滤丢失")
  respond(first, {total = 2, data = {episode(101, 1)}})
  respond(request("offset=1"), {total = 2, data = {episode(102, 2)}})
  check(menus[#menus].items[1].title:find("ep2") and timer, "完成后没有更新菜单或启动定时器")

  check(overlay and overlay:find("Example"), "详情面板未更新")
  config.panel.auto_show = true
  -- 复用网络视频匹配记录，不再下载 16 MB 的文件头。
  count = #requests
  load("Example.S01E02.mkv")
  messages["bgm-info-panel"]("show")
  messages["bgm-info-panel"]("hide")
  check(#requests == count, "重播请求数异常")
  check(timer, "重播后没有恢复进度检测")
  check(not overlay, "已关闭的面板又被打开")

  local path = require("src.db").get_path(100002, "episodes")
  local function cached() return utils.parse_json(files[path]) end
  local cache = require "src.services.episode_cache"
  check(not cache.read(path, 77), "手动改绑后误用了其他条目的缓存")
  messages["open-bangumi-info"]()
  props["time-pos"] = 95
  timer.tick()
  check(not timer and saved()[1].episode_id == 102, "查询收藏前未保存待同步记录")
  respond(request("/v0/me"), {}, 503)
  local function check_failure()
    local items = menus[#menus].items
    check(items[2].title:find("同步失败，待重试") and items[3].title:find("0 / 2"), "失败时误报已看")
    check(cached().data[2].type == 0 and #saved() == 1, "失败污染缓存或丢失队列")
  end
  check_failure()
  config.config.access_token = "another"
  check(#saved() == 0 and not cache.read(path, 99), "不同令牌读到了相同队列或进度")
  config.config.access_token = "test"
  fire_retry(10)
  respond(request("/v0/me"), {username = "tester"})
  respond(request("/users/tester/collections/99"), {type = 3})
  respond(request("-X PATCH"), {}, 503)
  check_failure()
  messages["bgm-open-episode-list"]()
  check(menus[#menus].items[3].items[3].hint:find("同步失败"), "单集列表没有提示失败")
  check(retry_timer.delay == 30, "重试没有退避")
  events.shutdown()
  respond(request("/users/tester/collections/99"), {type = 3})
  respond(request("-X PATCH"), {}, 503)
  check(not mp.keep_running and #saved() == 1, "退出失败丢失待同步记录")

  -- 重建脚本和所有模块，只复用配置、路径和模拟磁盘。恢复任务无需再次达到阈值。
  for key in pairs(package.loaded) do
    if key:match("^src%.") and key ~= "src.core.json_store" and key ~= "src.paths" and key ~= "src.config" then
      package.loaded[key] = nil
    end
  end
  requests, messages, events, menus, osd = {}, {}, {}, {}, {}
  mp.keep_running, props["time-pos"] = true, nil
  assert(loadfile(dir .. "/../main.lua"))()
  local restored = request("/users/tester/collections/99")
  messages["uosc-version"]()
  load("Example.S01E02.mkv")
  messages["open-bangumi-info"]()
  check(menus[#menus].items[2].title:find("同步中") and not timer, "重启未显示恢复进度")
  respond(restored, {type = 3})
  respond(request("-X PATCH"), {}, 503)
  check_failure()
  messages["bgm-set-episode-status"]("2")
  respond(request("/users/tester/collections/99"), {type = 3})
  respond(request("-X PUT"), {}, 204)
  check(not retry_timer and #saved() == 0 and cached().data[2].type == 2, "手动重试成功后未确认状态")
  check(menus[#menus].items[3].title:find("1 / 2") and not timer, "确认成功后进度错误")
  messages["bgm-set-episode-status"]("0")
  respond(request("/users/tester/collections/99"), {type = 3})
  respond(request("-X PUT"), {}, 204)
  check(not timer and cached().data[2].type == 0, "撤销后不应立即触发自动同步")
  load("Example.S01E02.mkv")
  check(timer, "重新播放未恢复自动点格子")

  -- 收藏检查期间撤销，不再执行过时的“加入在看”或点亮操作。
  messages["bgm-set-episode-status"]("2")
  local preflight = request("/users/tester/collections/99")
  messages["bgm-set-episode-status"]("0")
  respond(preflight, {}, 404)
  local undo = request("/users/tester/collections/99")
  check(undo ~= preflight and undo.args:find("-X GET", 1, true), "已撤销的自动收藏仍在执行")
  respond(undo, {}, 404)
  check(#saved() == 0, "未收藏时撤销没有清理队列")
  load("Example.S01E02.mkv")

  -- 自动标记已经发出，此时撤销，迟到的成功回调不能覆盖新目标。
  props["time-pos"] = 95
  timer.tick()
  respond(request("/users/tester/collections/99"), {type = 3})
  local stale = request("-X PATCH")
  messages["bgm-set-episode-status"]("0")
  check(saved()[1].status == 0 and requests[#requests] == stale, "撤销没有串行等待旧请求")
  respond(stale, {}, 204)
  check(saved()[1].status == 0 and cached().data[2].type == 0, "旧响应覆盖新目标")
  respond(request("/users/tester/collections/99"), {type = 3})
  respond(request("-X PUT"), {}, 204)
  check(not timer and #saved() == 0, "撤销后自动重新点格子")
  props["time-pos"] = nil
  load("Example.S01E02.mkv")

  -- 认证失败暂停定时重试，允许用户立即再次提交。
  messages["bgm-set-episode-status"]("2")
  respond(request("/users/tester/collections/99"), {}, 401)
  check(not retry_timer and #saved() == 1 and menus[#menus].items[2].title:find("令牌"), "认证错误应提示修复配置")

  -- 同时刷新和标记，先完成写入，再收到旧列表。
  messages["bgm-info-menu-event"]('{"type":"activate","action":"refresh"}')
  local refresh = request("/collections/99/episodes")
  messages["bgm-set-episode-status"]("2")
  local writing = request("/users/tester/collections/99")
  messages["bgm-set-episode-status"]("2")
  check(requests[#requests] == writing and not timer, "重复提交或定时器仍在运行")
  respond(writing, {type = 3})
  respond(request("/episodes/102"), {}, 204)
  respond(refresh, {total = 2, data = {episode(101, 1), episode(102, 2)}})
  check(menus[#menus].items[2].title:find("已看") and not timer, "旧刷新结果覆盖了刚提交的状态")

  messages["bgm-search-subjects"]("old")
  local previous = request("/search/subjects")
  messages["bgm-search-subjects"]("new")
  local latest = request("/search/subjects")
  respond(latest, {data = {{id = 1, name = "new"}}})
  respond(previous, {data = {{id = 2, name = "old"}}})
  check(previous.aborted and menus[#menus].items[1].title == "new", "迟到的搜索结果覆盖新搜索")
  messages["bgm-select-subject"]("1", "new")
  respond(request("subject_id=1"), {total = 2, data = {{id = 1, name = "one"}}})
  respond(request("offset=1"), {total = 2, data = {}})
  check(menus[#menus].items[1].title:find("失败"), "缺页的列表被显示为完整结果")
  messages["bgm-search-anime"]("test")
  local search = request("search/anime")
  search.reply(false, nil, "模拟断网")
  check(menus[#menus].items[1].title:find("失败"), "网络错误被当成空结果")

  -- 切集取消读取，已提交的写操作继续执行，不能用旧上下文更新新菜单。
  messages["bgm-set-episode-status"]("0")
  local update = request("/users/tester/collections/99")
  events["end-file"]()
  load("Other.S01E03.mkv")
  local next_file = request("--range")
  count = #menus
  respond(update, {type = 3})
  respond(request("/episodes/102"), {}, 204)
  check(not update.aborted and #menus == count, "切集干扰了旧写入或更新了新菜单")
  messages["bgm-toggle-network-mode"]()
  check(next_file.aborted, "切换网络模式未中止之前的读取")
  local stream = request("/search/subjects")
  events["end-file"]()
  check(stream.aborted, "结束播放未中止流媒体搜索")

  -- 在自动匹配尚未返回时，手动绑定流媒体特别篇。原搜索不得再写入绑定。
  load("Manual.S01E01")
  local background = request("/search/subjects")
  messages["bgm-select-subject"]("77", "Manual")
  local special = {id = 777, ep = 1, sort = 1, type = 1, name = "special"}
  respond(request("subject_id=77"), {total = 1, data = {special}})
  local choice = menus[#menus].items[1].value
  messages[choice[3]](choice[4], choice[5])
  local all = request("/collections/77/episodes")
  check(background.aborted and not all.args:find("episode_type"), "手动选集未取消旧匹配或遗漏特别篇")
  count = #requests
  respond(background, {data = {{id = 55, name = "wrong"}}})
  check(count == #requests, "过时的流媒体搜索仍在获取详情")
  respond(all, {total = 1, data = {{type = 0, episode = special}}})
  respond(request("/subjects/77"), {id = 77, name = "Manual"})
  check(timer and overlay and overlay:find("special"), "手动绑定后没有显示选中的特别篇")
  props["time-pos"] = 95
  timer.tick()
  respond(request("/users/tester/collections/77"), {type = 3})
  local auto = request("-X PATCH")
  check(auto.args:find("777") and not timer, "自动同步目标错误")
  respond(auto, {}, 204)
  check(menus[#menus].items[2].title:find("已看"), "自动同步没有刷新状态")
  events["end-file"]()

  -- 取消计算时应关闭文件，已经排入事件循环的定时器不得再恢复任务。
  local task = require "src.core.task"
  local original_open, original_time, original_timeout = io.open, mp.get_time, mp.add_timeout
  local elapsed, closed, killed, tick, finished = 0, false, false, nil, false
  io.open = function()
    return {
      read = function() return "abc" end,
      close = function() closed = true end,
    }
  end
  mp.get_time = function() elapsed = elapsed + 1; return elapsed end
  mp.add_timeout = function(_, callback)
    tick = callback
    return {kill = function() killed = true end}
  end
  local cancel = task.run(function()
    return require("src.video_info").get_hash("dummy.mkv")
  end, {resp = function() finished = true end})
  check(tick and not finished and not closed, "本地哈希计算没有分片")
  cancel()
  tick()
  check(closed and killed and not finished, "取消计算后未释放资源或仍执行回调")
  io.open, mp.get_time, mp.add_timeout = original_open, original_time, original_timeout

  local queue = require "src.services.sync_queue"
  -- 两个实例先后启动，共用磁盘，内存队列彼此独立。
  local function new_queue()
    return assert(loadfile(dir .. "/../src/services/sync_queue.lua"))()
  end
  -- B 恢复并提交 A 的缓冲记录，随后撤销成功。A 退出不能再次点亮。
  local stale, second = new_queue(), new_queue()
  stale.start(true)
  stale.update({subject_id = 99, episode_id = 101, status = 2, auto = true,
    storage = {batch_sync_threshold = 0}})
  second.start(true)
  respond(request("/users/tester/collections/99"), {type = 3})
  respond(request("-X PATCH"), {}, 204)
  second.update({subject_id = 99, episode_id = 101, status = 0})
  respond(request("/users/tester/collections/99"), {type = 3})
  respond(request("-X PUT"), {}, 204)
  check(#saved() == 0, "撤销未完成")
  count = #requests
  stale.shutdown()
  check(#requests == count and not stale.get(99, 101), "退出时重放了另一实例已撤销的目标")
  -- 两个播放器已同时查收藏，只有拿到写锁的一个可以提交。
  local first = new_queue()
  first.start(true)
  first.update({subject_id = 99, episode_id = 101, status = 2})
  local slow = request("/users/tester/collections/99")
  second.start(true)
  respond(request("/users/tester/collections/99"), {type = 3})
  local in_flight = request("-X PUT")
  respond(slow, {type = 3})
  check(requests[#requests] == in_flight and first.get(99, 101).phase == "retry", "同一条目并发写入")
  respond(in_flight, {}, 204)
  count = #requests
  fire_retry(10)
  check(#requests == count and not first.get(99, 101), "锁竞争后重复提交了已确认的记录")
  -- 另一实例在收藏查询期间完成撤销，写前必须再检查磁盘。
  first.update({subject_id = 99, episode_id = 101, status = 2})
  slow = request("/users/tester/collections/99")
  second.update({subject_id = 99, episode_id = 101, status = 0})
  respond(request("/users/tester/collections/99"), {type = 3})
  respond(request("-X PUT"), {}, 204)
  count = #requests
  respond(slow, {type = 3})
  check(#requests == count and #saved() == 0, "收藏查询期间已被撤销的操作仍在执行")
  -- 旧文件没有 change_id。一个实例确认后，另一个实例保存其他集数时不应重新写回。
  local file = utils.join_path("memory", "pending_syncs_" .. require("src.core.sync_store").scope() .. ".json")
  files[file] = utils.format_json({entries = {
    {subject_id = 99, episode_id = 103, storage_key = "test", status = 2, auto = true},
  }})
  local paused, recovering = new_queue(), new_queue()
  paused.start(false)
  recovering.start(true)
  respond(request("/users/tester/collections/99"), {type = 3})
  respond(request("-X PATCH"), {}, 204)
  check(#saved() == 0, "旧格式队列确认后未清除")
  paused.update({subject_id = 99, episode_id = 104, status = 2})
  check(#saved() == 1 and saved()[1].episode_id == 104, "旧快照恢复了已经确认的记录")
  respond(request("/users/tester/collections/99"), {type = 3})
  respond(request("-X PUT"), {}, 204)

  local other = new_queue()
  other.start(true)
  lock_busy = true
  queue.update({subject_id = 99, episode_id = 101, status = 2, auto = true,
    storage = {batch_sync_threshold = 0}})
  check(save_timer and #saved() == 0, "锁占用期间应等待重试")
  lock_busy = false
  other.update({subject_id = 99, episode_id = 102, status = 2})
  save_timer.tick()
  check(#saved() == 2, "另一实例覆盖了待提交的集数")
  respond(request("/users/tester/collections/99"), {type = 3})
  respond(request("-X PUT"), {}, 204)
  check(#saved() == 1 and saved()[1].episode_id == 101, "另一实例清空了未确认的进度")

  -- 从同一条待提交记录恢复的旧请求，不能清掉其他实例的新目标。
  local restored_queue = new_queue()
  restored_queue.start(true)
  local old_lookup = request("/users/tester/collections/99")
  respond(old_lookup, {type = 3})
  local old_write = request("-X PATCH")
  other.update({subject_id = 99, episode_id = 101, status = 0})
  local newer = request("/users/tester/collections/99")
  respond(old_write, {}, 204)
  check(#saved() == 1 and saved()[1].status == 0, "迟到的确认删除了新目标")
  queue.update({subject_id = 99, episode_id = 101, status = 0})
  check(#saved() == 1, "旧实例撤销时误删了新记录")
  respond(newer, {type = 3})
  respond(request("-X PUT"), {}, 204)
  check(#saved() == 0, "新目标确认后未删除")

  -- 完结检查的两次网络等待中都有机会撤销。检查结束后不应发出条目 PATCH。
  config.options.enable_auto_complete = true
  for _, undo_id in ipairs({102, 101}) do
    queue.update({subject_id = 99, episode_id = 102, status = 2})
    respond(request("/users/tester/collections/99"), {type = 3, subject = undo_id == 102 and {eps = 2} or nil})
    respond(request("-X PUT"), {}, 204)
    local listing = request("/collections/99/episodes")
    local function undo_episode()
      queue.update({subject_id = 99, episode_id = undo_id, status = 0})
    end
    if undo_id == 102 then undo_episode() end
    respond(listing, {total = 2, data = {episode(101, 1, 2), episode(102, 2, 2)}})
    if undo_id == 101 then
      local subject = request("/subjects/99")
      undo_episode()
      respond(subject, {eps = 2})
    end
    local correction = request("/users/tester/collections/99")
    respond(correction, {type = 3})
    respond(request("-X PUT"), {}, 204)
    check(#saved() == 0, "撤销后没有完成更正")
  end
  -- 其他播放器仍有待撤销的记录时，也不能使用之前的列表自动完结。
  queue.update({subject_id = 99, episode_id = 102, status = 2})
  respond(request("/users/tester/collections/99"), {type = 3, subject = {eps = 2}})
  respond(request("-X PUT"), {}, 204)
  local last_list = request("/collections/99/episodes")
  other.update({subject_id = 99, episode_id = 101, status = 0})
  local other_undo = request("/users/tester/collections/99")
  respond(last_list, {total = 2, data = {episode(101, 1, 2), episode(102, 2, 2)}})
  check(requests[#requests] == other_undo, "未识别另一播放器的撤销")
  respond(other_undo, {type = 3})
  respond(request("-X PUT"), {}, 204)
  -- 撤销比旧列表先返回，此时磁盘已没有待办，仍不能完结。
  queue.update({subject_id = 99, episode_id = 102, status = 2})
  respond(request("/users/tester/collections/99"), {type = 3, subject = {eps = 2}})
  respond(request("-X PUT"), {}, 204)
  local outdated = request("/collections/99/episodes")
  other.update({subject_id = 99, episode_id = 101, status = 0})
  respond(request("/users/tester/collections/99"), {type = 3})
  respond(request("-X PUT"), {}, 204)
  count = #requests
  respond(outdated, {total = 2, data = {episode(101, 1, 2), episode(102, 2, 2)}})
  check(#saved() == 0 and #requests == count, "旧列表导致已撤销的番剧被自动完结")
  config.options.enable_auto_complete = false
  local function enqueue(id)
    queue.update({subject_id = 99, episode_id = id, runtime_id = 100002, auto = true, status = 2,
      storage = {key = "test", batch_sync_threshold = 2}})
  end
  count = #requests
  enqueue(101)
  check(queue.get(99, 101).phase == "deferred" and #saved() == 1, "批量等待未持久化")
  queue.update({subject_id = 99, episode_id = 101, status = 0})
  check(#saved() == 0 and #requests == count, "取消未提交的标记应无需请求")
  enqueue(101)
  queue.set_enabled(false)
  respond(request("/users/tester/collections/99"), {}, 503)
  check(not retry_timer and queue.get(99, 101).phase == "paused", "禁用后仍在重试")
  queue.set_enabled(true)
  respond(request("/users/tester/collections/99"), {type = 3})
  respond(request("-X PATCH"), {}, 204)
  check(#saved() == 0, "重新启用后未补交")

  queue.update({subject_id = 99, episode_id = 101, runtime_id = 100002, status = 0})
  respond(request("/users/tester/collections/99"), {type = 3})
  respond(request("-X PUT"), {}, 204)
  enqueue(101)
  enqueue(102)
  respond(request("/users/tester/collections/99"), {type = 3})
  local batch = request("-X PATCH")
  check(batch.args:find("101") and batch.args:find("102"), "丢失待同步集数")
  respond(batch, {}, 503)
  check(cached().data[1].type == 0 and cached().data[2].type == 0, "失败批次被记为已看")
  check(#saved() == 2 and queue.get(99, 101).phase == "retry", "批量失败没有保留重试状态")
  for _, delay in ipairs({10, 30, 60, 300, 300}) do
    fire_retry(delay)
    respond(request("/users/tester/collections/99"), {}, 429)
  end
  config.options.enable_auto_complete = true
  events.shutdown()
  respond(request("/users/tester/collections/99"), {type = 3, subject = {eps = 2}})
  local retry = request("-X PATCH")
  check(retry ~= batch and not retry.cmd.detach and mp.keep_running, "退出时未等待重试")
  respond(retry, {}, 204)
  check(#saved() == 0 and cached().data[1].type == 2 and cached().data[2].type == 2, "批量确认遗漏单集")
  respond(request("/collections/99/episodes"), {total = 2, data = {episode(101, 1, 2), episode(102, 2, 2)}})
  respond(request("-X PATCH"), {}, 204)
  check(not mp.keep_running, "同步结束后没有退出事件循环")

  -- 退出时确认已经到达，但另一实例还在写文件，清除队列也必须等待落盘。
  other.update({subject_id = 99, episode_id = 101, status = 0})
  respond(request("/users/tester/collections/99"), {type = 3})
  other.shutdown()
  lock_busy = true
  respond(request("-X PUT"), {}, 204)
  check(mp.keep_running and save_timer and #saved() == 1, "退出时没有等待文件锁")
  lock_busy = false
  save_timer.tick()
  check(not mp.keep_running and #saved() == 0, "退出前没有清除已确认的记录")
end

local ok, err = xpcall(run, debug.traceback)
mp = real_mp
if ok then mp.msg.info("PASS: " .. passed .. " assertions") else mp.msg.error(err) end
mp.commandv("quit", ok and 0 or 1)
