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
  package.loaded["src.paths"] = {DATA_PATH = "memory", ensure_dir = function() end}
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
  local timer, overlay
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
    add_timeout = function() return {kill = function() end} end,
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
  respond(request("/v0/me"), {username = "tester"})
  respond(request("/users/tester/collections/99"), {type = 3})
  check(menus[#menus].items[1].title:find("ep2") and timer, "完成后没有更新菜单或启动定时器")

  check(overlay and overlay:find("Example"), "详情面板未更新")
  config.panel.auto_show = true
  -- 复用网络视频匹配记录，不再下载 16 MB 的文件头。
  count = #requests
  load("Example.S01E02.mkv")
  messages["bgm-info-panel"]("show")
  messages["bgm-info-panel"]("hide")
  check(#requests == count + 1, "重播请求数异常")
  respond(request("/users/tester/collections/99"), {type = 3})
  check(timer, "重播后没有恢复进度检测")
  check(not overlay, "已关闭的面板又被打开")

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
  respond(request("/users/tester/collections/99"), {type = 3})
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
  respond(request("/users/tester/collections/77"), {type = 3})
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
  local function enqueue(id, done)
    queue.update({subject_id = 99, episode_id = id, batch = true,
      storage = {key = "test", batch_sync_threshold = 2}}, done)
  end
  local results = {}
  local function record(result) results[#results + 1] = result or false end
  enqueue(101, record)
  local one = request("/users/tester/collections/99")
  enqueue(102, record)
  check(requests[#requests] == one, "批量写入未串行")
  respond(one, {type = 3})
  respond(request("/users/tester/collections/99"), {type = 3})
  local batch = request("-X PATCH")
  check(batch.args:find("101") and batch.args:find("102"), "丢失待同步集数")
  respond(batch, {}, 503)
  check(results[1].deferred and results[2].flush_failed, "批量失败没有保留重试状态")
  config.options.enable_auto_complete = true
  events.shutdown()
  local retry = request("-X PATCH")
  check(retry ~= batch and not retry.cmd.detach and mp.keep_running, "退出时未等待重试")
  respond(retry, {}, 204)
  respond(request("/collections/99/episodes"), {total = 2, data = {episode(101, 1, 2), episode(102, 2, 2)}})
  respond(request("/users/tester/collections/99"), {type = 3, subject = {eps = 2}})
  respond(request("-X PATCH"), {}, 204)
  check(not mp.keep_running, "同步结束后没有退出事件循环")
end

local ok, err = xpcall(run, debug.traceback)
mp = real_mp
if ok then mp.msg.info("PASS: " .. passed .. " assertions") else mp.msg.error(err) end
mp.commandv("quit", ok and 0 or 1)
