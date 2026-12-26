-- mpv --no-config --load-scripts=no --idle=yes --vo=null --ao=null --script=tests/stream_match_test.lua
-- 运行真实的配置、播放事件处理、菜单和同步服务。匹配结果、磁盘和 Bangumi 响应均在内存中模拟。
local real_mp = mp
local utils = require "mp.utils"
local dir = debug.getinfo(1, "S").source:match("^@(.+)[/\\][^/\\]+$") or "tests"
package.path = dir .. "/../?.lua;" .. package.path

local function run()
  local props = {duration = 100, platform = "windows"}
  local events, messages, files, matches, writes = {}, {}, {}, {}, {}
  local timer, menu, reload, osd
  local threshold = 1
  local function noop() end
  local function property(name) return props[name] end
  mp = setmetatable({
    get_property = property, get_property_number = property, get_property_native = property,
    register_event = function(name, cb) events[name] = cb end,
    register_script_message = function(name, cb) messages[name] = cb end,
    add_key_binding = noop, osd_message = function(text) osd = text end,
    add_timeout = function() return {kill = noop} end, -- 纯文本提示的关闭计时器
    add_periodic_timer = function(_, tick)
      assert(not timer, "进度检测定时器重复启动")
      timer = {tick = tick, kill = function() timer = nil end}
      return timer
    end,
    commandv = function(_, _, action, json)
      if action == "open-menu" or action == "update-menu" then menu = utils.parse_json(json) end
    end,
  }, {__index = real_mp})
  package.loaded["mp.options"] = {read_options = function(opts, _, cb)
    opts.network_file_hosts = "dav.test"
    opts.bgm_access_token = "test"
    reload = cb
  end}
  package.loaded["mp.input"] = {}
  package.loaded["src.paths"] = {DATA_PATH = "memory", with_file_lock = function(_, fn) return fn() end,
    acquire_lock = function() return noop end}
  package.loaded["src.db"] = {prune = noop, get_path = function() return "episodes" end}
  package.loaded["src.core.json_store"] = {
    read = function(path) return files[path] end,
    write = function(path, data) files[path] = data; return true end,
  }
  package.loaded["src.UI.draw_menu"] = {notify_match = noop, reset = noop}
  package.loaded["src.title_guess"] = {get_default_search_query = noop}
  package.loaded["src.services.dandanplay_service"] = {}
  package.loaded["src.bangumi_api"] = {
    get_user_collection = function() return {status_code = 200, body = {type = 3}} end,
    get_subject_episodes = function()
      return {status_code = 200, body = {data = {{id = 777, type = 0, ep = 1}}}}
    end,
    update_episodes_status = function(subject, ids, status)
      writes[#writes + 1] = {subject = subject, id = ids[1], status = status}
      return {status_code = 204}
    end,
    update_episode_status = function() error("未匹配时不应手动标记上一集") end,
  }
  local function service(stream)
    return {bind_current_subject = noop, sync_context = function(opts)
      matches[#matches + 1] = stream and "stream" or opts.remote_url and "file" or "local"
      local binding = opts.manual_bgm_id and require("src.services.manual_binding").get()
      local id = binding and binding.episode.id or 101
      return {status = "ok", context = {
          bgm_id = opts.manual_bgm_id or 99, anime_info = {animeId = 9},
          episode_info = {episodeId = 90001, bgmEpisodeId = id, animeTitle = "Example", episodeEp = 1},
          episodes = {data = {{episode = {id = id, type = 0, ep = 1}, type = 0}}},
          storage = {key = "storage1", batch_sync_threshold = threshold},
      }}
    end}
  end
  package.loaded["src.services.sync_context"] = service(false)
  package.loaded["src.services.stream_context"] = service(true)
  assert(loadfile(dir .. "/../main.lua"))()
  local function play(path)
    if props.path then events["end-file"]({reason = "stop"}) end
    props.path, props["time-pos"] = path, 0
    events["file-loaded"]()
  end
  local stream = "https://video.test/live.m3u8"
  play(stream)
  assert(matches[1] == "stream", "默认应自动匹配流媒体")
  require("src.config").options.enable_stream_match = "no"
  reload()
  play("https://video.test/show.MKV?part=1")
  play("https://dav.test/download/12")
  play("D:/Anime/Example.mkv")
  assert(table.concat(matches, ",") == "stream,file,file,local", "完整文件和本地视频应照常匹配")
  assert(timer and matches[4] == "local", "本地视频未启动进度检测")

  play(stream)
  assert(#matches == 4, "关闭开关后仍自动匹配流媒体")
  props["time-pos"] = 95
  if timer then timer.tick() end
  assert(#writes == 0, "流媒体进度将上一个视频误标为已看")
  assert(not timer, "跳过匹配后仍保留上一集的播放状态")
  messages["bgm-set-episode-status"]("2")
  messages["open-bangumi-info"]()
  assert(osd:find("未获取") and not osd:find("Example"), "无 uosc 时仍显示上一集")
  messages["uosc-version"]()
  messages["open-bangumi-info"]()
  assert(menu.title ~= "Example" and menu.items[2].title:find("未获取"), "菜单仍显示上一集")
  assert(menu.items[#menu.items - 1].title:find("流媒体"), "跳过匹配后应保留当前网络模式")

  messages["bgm-select-subject"]("77", "Manual")
  local choice = menu.items[1].value
  messages[choice[3]](choice[4], choice[5])
  assert(matches[5] == "stream" and timer, "应允许手动选集并恢复进度检测")
  timer.tick()
  assert(#writes == 1 and writes[1].subject == 77 and writes[1].id == 777 and writes[1].status == 2,
    "手动绑定后应只同步选中的单集")
  messages["bgm-toggle-network-mode"]()
  messages["bgm-toggle-network-mode"]()
  assert(matches[6] == "file" and matches[7] == "stream", "关闭自动匹配不应阻止手动切换模式")
  play("https://video.test/live2.m3u8")
  assert(#matches == 7 and not timer, "手动切换不应影响下个流媒体视频")
  threshold = 0
  play("D:/Anime/Next.mkv")
  assert(matches[8] == "local" and timer, "切回本地文件后应恢复自动匹配和进度检测")
  props["time-pos"] = 95
  timer.tick()
  play(stream)
  assert(#writes == 1, "跳过流媒体匹配时不应提前提交待同步记录")
  events.shutdown()
  assert(#writes == 2 and writes[2].id == 101, "清理播放状态不应丢失之前的待同步记录")
end

local ok, err = xpcall(run, debug.traceback)
mp = real_mp
if ok then mp.msg.info("PASS: 流媒体自动匹配开关、切换视频和手动选集") else mp.msg.error(err) end
mp.commandv("quit", ok and 0 or 1)
