-- Run from the repository root:
-- mpv --no-config --load-scripts=no --idle=yes --vo=null --ao=null --script=tests/match_identity_test.lua
local real_mp = mp
local mp_utils = require "mp.utils"
local script_dir = debug.getinfo(1, "S").source:match("^@(.+)[/\\][^/\\]+$") or "tests"
package.path = script_dir .. "/../?.lua;" .. package.path

local passed = 0
local function check(condition, message)
  assert(condition, message)
  passed = passed + 1
end

local function run()
  local function check_syntax(dir)
    for _, name in ipairs(mp_utils.readdir(dir, "files") or {}) do
      if name:match("%.lua$") then
        local chunk, err = loadfile(dir .. "/" .. name)
        check(chunk ~= nil, err)
      end
    end
    for _, name in ipairs(mp_utils.readdir(dir, "dirs") or {}) do
      check_syntax(dir .. "/" .. name)
    end
  end
  check_syntax(script_dir .. "/../src")
  local main_chunk, main_err = loadfile(script_dir .. "/../main.lua")
  check(main_chunk ~= nil, main_err)

  -- 所有文件、配置、API 和绑定均隔离在内存中，不读取真实追番数据。
  local files = {}
  local props = {platform = "windows"}
  package.loaded["src.config"] = {config = {storage_groups = {
    {key = "storage1", storages = {"D:/Anime/"}, batch_sync_threshold = 1},
  }}}
  local reads, writes = 0, 0
  local function replace_file(tmp, path)
    if path == "test-memory/data.json" then writes = writes + 1 end
    files[path], files[tmp] = files[tmp], nil
    return true
  end
  package.loaded["src.paths"] = {
    DATA_PATH = "test-memory", ensure_dir = function() return true end, replace_file = replace_file,
  }
  local original_file_info, original_open = mp_utils.file_info, io.open
  mp_utils.file_info = function(path)
    if files[path] or path:match("^[DE]:/Anime/") then return {is_file = true, mtime = os.time()} end
    if path == "test-memory/metadata" then return {is_dir = true} end
    return nil
  end
  io.open = function(path, mode)
    assert(path:match("^test%-memory/"), "unexpected IO: " .. path)
    if mode == "r" and not files[path] then return nil end
    if mode == "r" and path == "test-memory/data.json" then reads = reads + 1 end
    local value = mode == "w" and "" or files[path]
    return {
      read = function() return value end,
      write = function(_, data) value = value .. data; return true end,
      close = function() files[path] = value; return true end,
    }
  end
  mp = setmetatable({
    get_property = function(name) return props[name] end,
    get_property_native = function(name) return props[name] end,
    get_property_number = function(name) return props[name] end,
    command_native = function(args)
      assert(args[1] == "normalize-path", "unexpected command")
      return args[2]:gsub("\\", "/")
    end,
  }, {__index = real_mp})

  local identity = require "src.match_identity"
  local db = require "src.db"
  local store = require "src.core.json_store"
  local target = "test-memory/state.json"
  check(store.write(target, {id = 1}), "首次写入失败")
  local format, remove = mp_utils.format_json, os.remove
  mp_utils.format_json = function() error("serialization failed") end
  check(not store.write(target, {id = 2}), "序列化错误未返回失败")
  mp_utils.format_json = format
  os.remove = function(path) files[path] = nil; return true end
  package.loaded["src.paths"].replace_file = function() return false end
  check(not store.write(target, {id = 3}) and store.read(target).id == 1, "替换失败破坏旧文件")
  package.loaded["src.paths"].replace_file, os.remove = replace_file, remove
  check(store.write(target, {id = 4}) and store.read(target).id == 4, "重新写入失败")
  local function current(path, metadata_title)
    local filename = path:match("([^/\\]+)$")
    props.path = path
    props["filename/no-ext"] = filename:gsub("%.[^.]+$", "")
    props["media-title"] = metadata_title or filename
    return identity.get_current()
  end
  local function reset()
    files = {}
    files["test-memory/data.json"] = "{}"
  end
  local cases = {
    {"D:/Anime/Example/Example [02][E5ABCDEF].mkv", "example", nil, 2, "directory"},
    {"D:/Anime/Example/Example [02][E1234567].mkv", "example", nil, 2, "directory"},
    {"D:/Anime/Example/Example 2nd Season 01.mkv", "example", 2, 1, "series"},
    {"D:/Anime/Example/Example 2ND Season 02.mkv", "example", 2, 2, "series"},
    {"D:/Anime/Example/Example 01 AC-3.mkv", "example", nil, 1, "directory"},
    {"D:/Anime/Downloads/2.5次元的诱惑 01.mkv", "2.5次元的诱惑", nil, 1, "directory"},
    {"D:/Anime/Example/Example E01 EP03.mkv", "example", nil, nil, "file"},
    {"D:/Anime/混放/【番剧甲】01.mp4", "番剧甲", nil, 1, "directory"},
    {"D:/Anime/混放/【字幕组】【番剧乙】02.mp4", "番剧乙", nil, 2, "directory"},
    {"D:/Anime/Downloads/[Group] [Show A] 01 [1080p].mkv", "showa", nil, 1, "directory"},
    {"D:/Anime/混放/[Group][Show A][简体] 01.mkv", "showa", nil, 1, "directory"},
    {"D:/Anime/混放/[Unknown][Show A] 01.mkv", "showa", nil, 1, "file"},
    {"D:/Anime/Mix/【番剧甲】01.mp4", "番剧甲", nil, 1, "file"},
    {"D:/Anime/Downloads/[Show B] [02].mkv", "showb", nil, 2, "directory"},
    {"D:/Anime/Downloads/（番剧丙）03.mp4", "番剧丙", nil, 3, "directory"},
    {"D:/Anime/合集/1.mp4", nil, nil, 1, "file"},
    {"D:/Anime/Example/Season 2 Part 1/1.mp4", "example", 2, 1, "series"},
    {"D:/Anime/Example/S02/Part 2/1.mp4", "example", 2, 1, "series"},
    {"D:/Anime/Example/Example 2x03.mkv", "example", 2, 3, "series"},
    {"D:/Anime/Example/Season 2/Example 01.mp4", "example", 2, 1, "series"},
    {"D:/Anime/Example/Season 2/Example 02v2.mp4", "example", 2, 2, "series"},
    {"D:/Anime/Example/Season 2/Example S02E01 [1920x1080].mkv", "example", 2, 1, "series"},
    {"D:/Anime/Example/Season 2/01 [1920x1080].mkv", "example", 2, 1, "series"},
    {"D:/Anime/Example/Season 2/01 [AC-3].mp4", "example", 2, 1, "series"},
    {"D:/Anime/Example/Season 2/Example [01] [HEVC-10bit].mp4", "example", 2, 1, "series"},
    {"D:/Anime/Example/ExampleS02E01 [EAC3 5.1].mp4", "example", 2, 1, "series"},
    {"D:/Anime/Example/Example S02E01E02.mkv", "example", 2, nil, "file"},
    {"D:/Anime/Example/Example - 01 - Title.mkv", "example", nil, 1, "directory"},
    {"D:/Anime/Example/Season 2/Example S02E02 [13].mkv", "example", 2, 2, "file"},
    {"D:/Anime/Example/Example [02] [05].mkv", "example", nil, 2, "file"},
    {"D:/Anime/Example/Season 2/Example S02EP03.mkv", "example", 2, 3, "series"},
    {"D:/Anime/Example/Season 2/Example - 12.5.mp4", "example", 2, nil, "file"},
    {"D:/Anime/Example/Season 2/Example - 2.5.mp4", "example", 2, nil, "file"},
    {"D:/Anime/Example/Season 2/12.5.mp4", "example", 2, nil, "file"},
    {"D:/Anime/Example/Season 2/[SP] 01.mp4", "example", 2, nil, "file"},
    {"D:/Anime/Example/Season 2/Example S02E01-E02.mp4", "example", 2, nil, "file"},
    {"D:/Anime/Example/Season 1/Example - 01.mkv", "example", 1, 1, "series"},
    {"D:/Anime/Example/Season 2/Example - 01.mkv", "example", 2, 1, "series"},
    {"D:/Anime/Example/Season 2/01.mkv", "example", 2, 1, "series"},
    {"D:/Anime/Example/S02/EP02.mkv", "example", 2, 2, "series"},
    {"D:/Anime/Example/第2季/[03].mkv", "example", 2, 3, "series"},
    {"D:/Anime/Example/第二季/第4话.mkv", "example", 2, 4, "series"},
    {"D:/Anime/Example 第二季/01.mkv", "example", 2, 1, "series"},
    {"D:/Anime/Example S02/01.mkv", "example", 2, 1, "series"},
    {"D:/Anime/Example 2nd Season/01.mkv", "example", 2, 1, "series"},
    {"D:/Anime/Example/SEASON02/01.mkv", "example", 2, 1, "series"},
    {"D:/Anime/Example/第十二季/01.mkv", "example", 12, 1, "series"},
    {"D:/Anime/Example/Season 2/S02E01.mkv", "example", 2, 1, "series"},
    {"D:/Anime/Example/Season 2/[Group] [01] [1080p].mkv", "example", 2, 1, "series"},
    {"D:/Anime/Example/Season 2/[Group] Example [01] [1080p].mkv", "example", 2, 1, "series"},
    {"D:/Anime/Example/Example S02E01.mkv", "example", 2, 1, "series"},
    {"D:/Anime/Example/Example.Season.2.-.01.mkv", "example", 2, 1, "series"},
    {"D:/Anime/Example/Example 第二季 第01话.mkv", "example", 2, 1, "series"},
    {"D:/Anime/Example/Example S02 E01.mkv", "example", 2, 1, "series"},
    {"D:/Anime/Example/Example - 01.mkv", "example", nil, 1, "directory"},
    {"D:/Anime/Show A/01.mkv", "showa", nil, 1, "directory"},
    {"D:/Anime/Show A/02.mkv", "showa", nil, 2, "directory"},
    {"D:/Anime/Show B/01.mkv", "showb", nil, 1, "directory"},
    {"D:/Anime/01.mkv", nil, nil, 1, "file"},
    {"D:/Anime/Season 2/01.mkv", nil, 2, 1, "file"},
    {"D:/Anime/Downloads/01.mkv", nil, nil, 1, "file"},
    {"D:/Anime/Example/Season 1/Example S02E01.mkv", "example", 2, 1, "file"},
    {"D:/Anime/Example/Season 0/01.mkv", "example", 0, 1, "file"},
    {"D:/Anime/Example/Specials/01.mkv", "specials", nil, 1, "file"},
    {"D:/Anime/Other/Example S02E01.mkv", "example", 2, 1, "file"},
  }
  for _, case in ipairs(cases) do
    local result = current(case[1])
    local diagnostic = case[1] .. ": " .. mp_utils.format_json(result)
    check(result.normalized_title == case[2] and result.season == case[3]
      and result.episode_no == case[4] and result.scope == case[5], diagnostic)
    check(identity.is_cache_key(result.cache_key), "invalid key: " .. diagnostic)
  end
  local function key(path) return current("D:/Anime/" .. path).cache_key end
  files["test-memory/data.json"] = "{broken"
  check(not db.set_bgm_id("D:/Anime/Example/01.mp4", 123, key("Example/01.mp4"))
    and files["test-memory/data.json"] == "{broken", "损坏的数据库不能被空数据覆盖")
  reset()
  check(key("Downloads/Amagami SS [01].mkv") ~= key("Downloads/Amagami SS+ [02].mkv"), "续作符号被清除")
  check(key("Downloads/Amagami SS+ [01].mkv") == key("Downloads/Amagami SS＋ [02].mkv"), "全角加号不一致")
  check(key("Example/Season 2 Part 1/1.mp4") == "example|s2|p1", "missing part or parent title")
  check(key("Example/Season 2 (Part 2)/1.mp4") == key("Example/S02/Part 2/1.mp4"), "part spelling")
  check(key("Example/Season 2 (Part 1)/1.mp4") ~= key("Example/Season 2 (Part 2)/1.mp4"), "part collision")
  check(key("Example (2005)/Season 2/1.mp4") ~= key("Example (2026)/Season 2/1.mp4"), "remake collision")
  check(key("Example/Season 2/1.mp4") == "example|s2", "ordinary series keys must stay compatible")
  current("D:/Anime/Example/S02/EP03.mp4")
  check(require("src.title_guess").get_default_search_query() == "Example", "search must use the series title")
  local first = current("D:/Anime/Show A/01.mkv").cache_key
  check(first == "directory:d:/anime/show a|showa", "目录键应保留规范化后的路径")
  check(current([[\\NAS\Anime\Show A\01.mkv]]).cache_key == "directory://nas/anime/show a|showa",
    "UNC 路径必须保留双斜杠")
  check(first == current("D:/Anime/Show A/02.mkv").cache_key, "numeric episodes must share a series")
  check(first ~= current("D:/Anime/Show B/01.mkv").cache_key, "different shows must not share a key")
  check(first ~= current("E:/Anime/Show A/01.mkv").cache_key, "unknown season must remain directory scoped")
  check(first == current("D:\\Anime\\Show A\\01.mkv", "Changing embedded episode title").cache_key,
    "local key must not depend on embedded media title")
  check(current("D:/Anime/Example/Season 2/01.mkv").cache_key
    == current("E:/Anime/Example/S02/02.mkv").cache_key, "known seasons should share across directories")
  check(current("D:/Anime/Downloads/Show A - 01.mkv").cache_key
    ~= current("D:/Anime/Downloads/Show B - 01.mkv").cache_key, "shared directories still need title isolation")
  check(current("D:/Anime/Downloads/01.mkv").cache_key
    ~= current("D:/Anime/Downloads/02.mkv").cache_key, "unknown titles need per-file isolation")
  check(first == current("d:/anime/show a/01.mkv").cache_key, "Windows path casing should not change identity")
  props.platform = "linux"
  check(identity.for_local_path("/Example 01.mkv").cache_key == "directory:/|example", "根目录路径丢失")
  check(identity.legacy_directory_key("directory:/Anime/A|B|example|p2|y2026")
    == "directory:" .. require("src.sha256")("/Anime/A|B") .. "|example|p2|y2026", "目录或分部、年份迁移错误")
  check(identity.for_local_path("/Anime/Example/01.mkv").cache_key
    ~= identity.for_local_path("/anime/Example/01.mkv").cache_key, "POSIX paths must remain case sensitive")
  props.platform = "windows"

  -- 旧版目录哈希缓存应在下次保存时原样迁移，保留单集和手动绑定。
  reset()
  local directory = "Z:/02_动画/待/圣诞之吻/[VCB-Studio] Amagami/[VCB-Studio] Amagami SS [Ma10p_1080p]"
  local filename = "[VCB-Studio] Amagami SS [04][Ma10p_1080p][x265_flac_aac].mkv"
  local path = directory .. "/" .. filename
  local old_key = "directory:8b614c91e88f224ff430e70e9bff10c48f19667ef1bf62c7c393fba41aabc1d5|amagamiss"
  local new_key = current(path).cache_key
  check(new_key == "directory:" .. directory:lower() .. "|amagamiss", "实际文件的目录键不正确")
  db.set_dandanplay_id(path, 75060004, old_key, "match", current(path))
  db.set_manual_bgm_id(path, 5656, old_key)
  local cached = db.get_cache_info(new_key)
  check(cached and cached.manual_bgm and cached.bgm_id == 5656, "旧目录手动绑定丢失")
  local record = db.get({path = path, cache_key = new_key})
  check(record and record.dandanplay_id == 75060004, "旧单集缓存未命中")
  local migrated = mp_utils.parse_json(files["test-memory/data.json"])
  check(not migrated[old_key] and migrated[new_key].entries[filename].file_episode == 4, "未迁移旧目录键")
  reset()
  db.set_dandanplay_id(path, 75060004, old_key, "match", current(path))
  db.set_bgm_id(path, 5656, new_key)
  check(db.get_cache_info(new_key).anime_id == 7506, "直接写入新键时丢失旧记录")

  reset()
  local s1 = "D:/Anime/Example/Season 1/Example - 01.mkv"
  local s2 = "D:/Anime/Example/Season 2/Example - 01.mkv"
  local key1, key2 = current(s1).cache_key, current(s2).cache_key
  db.set_dandanplay_id(s1, 1010001, key1)
  db.set_manual_bgm_id(s1, 1001, key1)
  check(db.get({path = s2, cache_key = key2}) == nil and db.get_cache_info(key2) == nil,
    "season two must not read season one's episode or binding")
  local a1, a2, b1 = "D:/Anime/Show A/01.mkv", "D:/Anime/Show A/02.mkv", "D:/Anime/Show B/01.mkv"
  local ak = current(a1).cache_key
  db.set_manual_bgm_id(a1, 2002, ak)
  check(db.get_cache_info(current(a2).cache_key).bgm_id == 2002, "next numeric episode should inherit binding")
  check(db.get({path = b1, cache_key = current(b1).cache_key}) == nil, "unrelated show inherited binding")

  package.loaded["src.bangumi_api"] = {
    get_user_episodes = function(id, opts)
      local data = {}
      for ep = 1, 24 do
        local sort = id == 3003 and ep + 12 or ep
        data[ep] = {type = 0, episode = {id = id * 100 + ep, ep = ep, sort = sort, type = 0}}
      end
      if opts.all_types then data[#data + 1] = {type = 0, episode = {id = id * 100 + 99, ep = 1, sort = 1, type = 1}} end
      return {status_code = 200, body = {data = data}}
    end,
    get_user_collection = function() return {status_code = 200, body = {type = 3}} end,
    get_subject = function(id) return {status_code = 200, body = {id = id, name = "Show A"}} end,
  }
  package.loaded["src.video_info"] = {get_info = function(path) return {filename = path} end}
  local match_calls, match_id = 0, 1010001
  package.loaded["src.dandanplay_api"] = {
    match = function()
      match_calls = match_calls + 1
      return {{episodeId = match_id, animeId = math.floor(match_id / 10000), animeTitle = "Show A", episodeTitle = "One"}}
    end,
    get_anime_info = function(id)
      local episodes = {}
      for ep = 1, 24 do
        episodes[ep] = {episodeId = id * 10000 + ep, episodeTitle = tostring(ep)}
      end
      return {animeId = id, animeTitle = "Show A", bangumiUrl = "https://bgm.tv/subject/2002", episodes = episodes}
    end,
  }
  local binding = require "src.services.manual_binding"
  local sync = require "src.services.sync_context"
  local function execute(path, opts)
    current(path)
    local result = sync.sync_context(opts or {}).execute()
    check(result.status == "ok", path .. ": " .. mp_utils.format_json(result))
    return result.context
  end

  current(a1)
  binding.save(2002, {id = 200299, ep = 1, sort = 1, type = 1}, "Show A")
  check(execute(a1).episode_info.bgmEpisodeId == 200299, "manual episode must take priority")
  check(execute(a1, {force_refresh = true}).episode_info.bgmEpisodeId == 200299, "refresh lost manual episode")
  check(execute(a2).episode_info.bgmEpisodeId == 200202, "next file must inherit only the subject")
  local service = require "src.services.bangumi_service"
  check(service.fetch_episodes(true, {bgm_id = 2002}).execute().success,
    "refresh must read the same directory-scoped binding")

  reset()
  match_calls = 0
  execute(a1)
  check(execute(a2).episode_id == 1010002 and match_calls == 1, "numeric autoload should reuse matched series")
  reads, writes = 0, 0
  check(execute(a1).episode_id == 1010001 and match_calls == 1, "replay should reuse exact file record")
  check(reads == 1 and writes == 0, "重播缓存应只读一次，不重复写入")
  execute(b1)
  check(match_calls == 2, "different show should request a fresh match")

  reset()
  match_calls = 0
  execute(s1)
  execute(s2)
  check(match_calls == 2, "a different season must request a fresh match")

  reset()
  match_calls = 0
  execute("D:/Anime/Downloads/01.mkv")
  execute("D:/Anime/Downloads/02.mkv")
  check(match_calls == 2, "unknown files must not autoload another file's episode")
  execute("D:/Anime/Downloads/01.mkv")
  check(match_calls == 2, "unknown file should retain its own matching cache")

  reset()
  match_calls = 0
  execute("D:/Anime/Example/Season 1/Example S02E01.mkv")
  execute("D:/Anime/Example/Season 1/Example S02E02.mkv")
  check(match_calls == 2, "conflicting seasons must not share autoload records")

  reset()
  match_calls = 0
  for n = 1, 4 do
    check(execute("D:/Anime/Example/" .. n .. ".mp4").episode_id == 1010000 + n, "wrong numeric episode")
  end
  check(match_calls == 1, "1.mp4 to 4.mp4 must only match once")
  execute("D:/Anime/Example/[SP] 01.mp4")
  execute("D:/Anime/Example/12.5.mp4")
  execute("D:/Anime/Example/01-02.mp4")
  check(match_calls == 4, "specials, fractions and ranges must match separately")

  reset()
  match_calls = 0
  execute("D:/Anime/Example/Season 2 Part 1/1.mp4")
  execute("D:/Anime/Other/Season 2 Part 1/1.mp4")
  execute("D:/Anime/Example/Season 2 (Part 2)/1.mp4")
  check(match_calls == 3, "part folders must not share another series or part")

  reset()
  match_calls = 0
  local series = "D:/Anime/Example/Season 2/"
  local alternate = "D:/Anime/Example/S02/"
  execute(series .. "13.mp4")
  check(execute(series .. "14.mp4").episode_id == 1010002 and match_calls == 1, "cumulative episode mismatch")
  match_id = 1010013
  check(execute(alternate .. "13.mp4").episode_id == 1010013, "same name in another release used an offset")
  check(execute(alternate .. "14.mp4").episode_id == 1010014, "incorrect second release mapping")
  check(execute(series .. "14.mp4").episode_id == 1010002 and match_calls == 2, "offset leaked across directories")
  match_id = 1010001
  execute(series .. "Example S02E01 [1920x1080].mkv")
  check(execute(series .. "Example S02E02.mkv").episode_id == 1010002 and match_calls == 3,
    "新编号格式应只在首次播放时匹配")
  match_id = 1010002
  check(execute(series .. "Example S02E02 [13].mkv").episode_id == 1010002, "bracket overrode explicit EP")
  check(match_calls == 4, "冲突的编号标记必须单独匹配")
  match_id = 1010001

  reset()
  match_calls = 0
  execute(a1)
  match_id = 1020001
  execute("D:/Anime/Show A/25.mkv")
  local cache = db.get_cache_info(ak)
  check(cache.conflict and not cache.anime_id, "conflicting IDs must clear the shared anime_id")
  execute(a2)
  check(match_calls == 3, "invalid predicted ID or conflicting series must trigger file matching")

  reset()
  match_calls, match_id = 0, 1010001
  local old = series .. "Example S02E02 [13].mkv"
  db.set_dandanplay_id(old, 1010013, current(old).cache_key)
  match_id = 1010002
  check(execute(old).episode_id == 1010002 and match_calls == 1, "stale legacy entry must trigger a fresh match")

  reset()
  match_calls, match_id = 0, 1010001
  execute(series .. "13.mp4", {episode_id = 1010001, source = "manual"})
  check(execute(series .. "14.mp4").episode_id == 1010002 and match_calls == 0,
    "manual Dandanplay selections must not switch to Bangumi numbering")
  execute(series .. "15.mp4", {episode_id = 1010004, source = "manual"})
  match_id = 1010005
  check(execute(series .. "16.mp4").episode_id == 1010005 and match_calls == 1,
    "conflicting offsets must disable inference")
  match_id = 1010003
  check(execute(series .. "14.mp4").episode_id == 1010003 and match_calls == 2,
    "an old prediction cannot bypass a numbering conflict")

  reset()
  match_calls, match_id = 0, 1010001
  execute(series .. "Example S02E13.mkv")
  match_id = 1010002
  check(execute(alternate .. "Example S02E14.mkv").episode_id == 1010002 and match_calls == 2,
    "SxxExx 新目录不能假定零偏移")
  check(execute(alternate .. "Example S02E15.mkv").episode_id == 1010003 and match_calls == 2,
    "确认本目录偏移后应复用")
  match_id = 1010014
  check(execute(alternate .. "[Other] Example S02E14.mkv").episode_id == 1010014 and match_calls == 3,
    "不同发布组需要独立确认集数")
  check(execute(alternate .. "[Other] Example S02E15.mkv").episode_id == 1010015 and match_calls == 3,
    "同一发布组应复用已确认的编号")

  reset()
  match_calls, match_id = 0, 1010001
  execute(series .. "Example [01][E1ABCDEF].mkv")
  check(execute(series .. "Example [02][E5ABCDEF].mkv").episode_id == 1010002 and match_calls == 1,
    "CRC 不应覆盖集数")

  reset()
  local anchor = series .. "13.mp4"
  local manual_key = current(anchor).cache_key
  db.set_manual_bgm_id(anchor, 3003, manual_key)
  local ambiguous = sync.sync_context({}).execute()
  check(ambiguous.reason == "AmbiguousEpisodeNumber", "ambiguous episode should require a choice")
  binding.save(3003, {id = 300301, ep = 1, sort = 13, type = 0}, "Example")
  check(execute(anchor).episode_info.bgmEpisodeId == 300301, "manual binding lost")
  check(execute(series .. "14.mp4").episode_info.bgmEpisodeId == 300302, "confirmed sort numbering ignored")
  match_id = 1010014
  check(execute(alternate .. "14.mp4").episode_id == 1010014, "其他目录必须独立确认编号")
  binding.save(3003, {id = 300314, ep = 14, sort = 26, type = 0}, "Example")
  execute(alternate .. "14.mp4")
  check(execute(alternate .. "15.mp4").episode_info.bgmEpisodeId == 300315, "confirmed ep numbering ignored")

  -- #10 / #26：括号内的标题要参与缓存隔离，自动和手动绑定都不能串番。
  for _, prefix in ipairs({"", "【字幕组】", "[Group]"}) do
    reset()
    match_calls, match_id = 0, 1010001
    local a = "D:/Anime/混放/" .. prefix .. "【番剧甲】01.mp4"
    local b = "D:/Anime/混放/" .. prefix .. "【番剧乙】02.mp4"
    execute(a)
    match_id = 2020002
    check(execute(b).episode_id == 2020002 and match_calls == 2, "不同番名复用了同一部番")
    reset()
    db.set_manual_bgm_id(a, 4004, current(a).cache_key)
    binding.save(4004, {id = 400401, ep = 1, sort = 1, type = 0}, "番剧甲")
    execute(a)
    check(execute(b).bgm_id == 2002, "不同番名继承了手动条目")
  end

  -- #31：同一目录多季连号，第二季的 ep 和 sort 均从 1 开始。
  local function bind_main(path, id, ep)
    db.set_manual_bgm_id(path, id, current(path).cache_key)
    binding.save(id, {id = id * 100 + ep, ep = ep, sort = ep, type = 0}, "Example")
    check(execute(path).episode_info.bgmEpisodeId == id * 100 + ep, "当前单集绑定丢失")
  end
  for _, prefix in ipairs({"D:/Anime/Example/Example ", "D:/Anime/Example/"}) do
    reset()
    match_calls, match_id = 0, 1010001
    execute(prefix .. "01.mp4")
    bind_main(prefix .. "13.mp4", 4004, 1)
    check(execute(prefix .. "14.mp4").episode_info.bgmEpisodeId == 400402, "第二季未应用偏移")
    check(execute(prefix .. "01.mp4").bgm_id == 2002, "第一季已匹配的文件被覆盖")
    check(execute(prefix .. "02.mp4").episode_id == 1010002, "第二季绑定影响了之前的文件")
    check(execute(prefix .. "15.mp4").episode_info.bgmEpisodeId == 400403, "重播第一季改变了第二季映射")
    bind_main(prefix .. "25.mp4", 5005, 1)
    check(execute(prefix .. "26.mp4").episode_info.bgmEpisodeId == 500502, "第三季未应用新偏移")
    check(execute(prefix .. "24.mp4").episode_info.bgmEpisodeId == 400412, "第二季边界被覆盖")
    check(execute(prefix .. "13.mp4").episode_info.bgmEpisodeId == 400401, "重播时手动绑定丢失")
    check(execute(prefix .. "27.mp4").episode_info.bgmEpisodeId == 500503, "重播第二季改变了第三季映射")
    check(match_calls == 1, "已确认的范围内不应重复匹配")
  end

  reset()
  match_calls, match_id = 0, 1010001
  bind_main(series .. "01.mp4", 2002, 1)
  bind_main(series .. "13.mp4", 4004, 1)
  check(execute(series .. "02.mp4").episode_info.bgmEpisodeId == 200202, "第一季手动绑定被覆盖")
  check(execute(alternate .. "14.mp4").episode_id == 1010001 and match_calls == 1, "自定义偏移跨目录传播")
  check(execute(series .. "36.mp4").episode_info.bgmEpisodeId == 400424, "第二季最后一集编号错误")
  local dandanplay = require "src.dandanplay_api"
  local original_match = dandanplay.match
  dandanplay.match = function()
    return {{episodeId = 1010001}, {episodeId = 2020001}}
  end
  current(series .. "37.mp4")
  check(sync.sync_context({}).execute().status == "select", "手动选过 Bangumi 不应自动选中旧的弹弹play候选")
  dandanplay.match = original_match
  match_id = 2020001
  check(execute(series .. "37.mp4").episode_id == 2020001 and match_calls == 2, "越界时未重新匹配")
  check(execute(series .. "14.mp4").episode_info.bgmEpisodeId == 400402, "其他季的匹配使手动范围失效")

  -- 手选弹弹play 只能改变当前文件，不应清除第二季的绑定。
  reset()
  local home = "D:/Anime/Example/"
  bind_main(home .. "13.mp4", 4004, 1)
  check(execute(home .. "14.mp4").episode_info.bgmEpisodeId == 400402, "缺少手动编号")
  execute(home .. "01.mp4", {episode_id = 1010001, source = "manual"})
  check(execute(home .. "14.mp4").episode_info.bgmEpisodeId == 400402, "弹弹play 手选覆盖了其他季度")
  check(execute(home .. "02.mp4").episode_id == 1010002, "手选弹弹play 后第一季应继续匹配")
  reads, writes = 0, 0
  check(execute(home .. "13.mp4").episode_info.bgmEpisodeId == 400401, "手选起点重播错误")
  check(reads == 1 and writes == 0, "相同手动编号不应重复写入")
  binding.clear()
  execute(home .. "13.mp4", {episode_id = 1010013, source = "manual"})
  check(execute(home .. "14.mp4").episode_id == 1010014, "改选同一文件后仍保留旧手动范围")

  -- 主干只有目录记录，必须利用已保存的精确单集绑定，不能整目录继承。
  reset()
  local function legacy(dir, name)
    local path = dir .. "/" .. name
    current(path)
    binding.save(4004, {id = 400401, ep = 1, sort = 1, type = 0}, "Example")
    files["test-memory/data.json"] = mp_utils.format_json({
      [dir] = {manual = true, bgm_id = 4004, entries = {[name] = {path = path}}},
    })
  end
  legacy("D:/Anime/Example", "13.mp4")
  check(execute(home .. "14.mp4").episode_info.bgmEpisodeId == 400402, "升级后未恢复手动绑定的偏移")
  check(execute(home .. "13.mp4").episode_info.bgmEpisodeId == 400401, "旧单集绑定丢失")
  reset()
  legacy("D:/Anime/Downloads", "Show A 01.mp4")
  match_id = 1010002
  check(execute("D:/Anime/Downloads/Show B 02.mp4").bgm_id == 2002, "升级时混放目录串番")
  check(execute("D:/Anime/Downloads/Show A 02.mp4").bgm_id == 4004, "旧手动绑定未按标题继承")
  reset()
  files["test-memory/data.json"] = mp_utils.format_json({
    ["D:/Anime/Example"] = {manual = true, bgm_id = 4004, entries = {["01.mp4"] = {path = home .. "01.mp4"}}},
  })
  check(execute(home .. "02.mp4").bgm_id == 2002, "仅凭旧目录条目不能推断绑定")

  reset()
  match_calls = 0
  local function remote(url, ep)
    match_id = 1010000 + ep
    current(url, "Example S02E0" .. ep)
    local r = sync.sync_context({remote_url = url, remote_video_info = {filename = "play.mp4"}}).execute()
    check(r.context and r.context.episode_id == match_id, "同名网络文件串集 " .. ep)
    local state = require("src.services.episode_status").compute(r.context.episode_info, r.context.episodes)
    check(state.bgm_episode_id == 200200 + ep, "网络视频最终点格子目标不正确")
  end
  remote("https://example.test/a/play.mp4", 1)
  remote("https://example.test/b/play.mp4", 2)
  remote("https://example.test/c/play.mp4?token=secret1", 3)
  remote("https://example.test/c/play.mp4?token=secret2", 4)
  remote("https://example.test/a/play.mp4", 1)
  check(match_calls == 4 and not files["test-memory/data.json"]:find("secret"), "URL 未隔离或泄露参数")
  remote("https://example.test/a/play.mp4", 5)
  check(match_calls == 5, "同一地址切换集数后应重新匹配")

  -- #30：原生菜单和 uosc 使用统一的条目名称。
  check(binding.subject_label({id = 123, name_cn = "", name = "Test name"}) == "Test name", "空中文名未回退")
  check(binding.subject_label({id = 123, name_cn = " 原名 ", name = "Test"}) == "原名", "中文名优先")
  check(binding.subject_label({id = 123, name_cn = " ", name = ""}) == "#123", "缺少标题时应显示 ID")

  -- 网络标题解析保持原有行为；缺少可靠季数的完整文件按完整 URL 隔离。
  local network1 = current("https://example.test/play?id=1").cache_key
  local network2 = current("https://example.test/play?id=2").cache_key
  check(network1 == "file:" .. require("src.sha256")("https://example.test/play?id=1"), "URL 应继续使用完整哈希")
  check(network1 ~= network2, "different URL queries must not share file cache")
  local streamed = current("https://example.test/Example.S02E01.mkv")
  check(streamed.cache_key == "example|s2", "explicit network title should keep its series identity")
  local stream_title = require("src.title_guess").get_current_title_info()
  check(stream_title.season == 2 and stream_title.episode_no == 1, "stream title parsing changed")
  props.path = nil
  check(identity.get_current().cache_key == nil, "no video must not create a key")

  io.open, mp_utils.file_info = original_open, original_file_info
end

local ok, err = xpcall(run, debug.traceback)
mp = real_mp
if ok then
  mp.msg.info(string.format("PASS: %d assertions", passed))
else
  mp.msg.error(err)
end
mp.commandv("quit", ok and 0 or 1)
