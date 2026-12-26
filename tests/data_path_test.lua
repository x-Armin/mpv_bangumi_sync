-- mpv --no-config --load-scripts=no --idle=yes --vo=null --ao=null --script=tests/data_path_test.lua
-- 使用独立临时目录和假账号，不加载用户配置或访问网络。
local utils = require "mp.utils"
local dir = debug.getinfo(1, "S").source:match("^@(.+)[/\\][^/\\]+$") or "tests"
package.path = dir .. "/../?.lua;" .. package.path
local join = utils.join_path
local temp = os.getenv("TEMP") or os.getenv("TMPDIR") or "/tmp"
local root = join(temp, string.format("bgm-path-test-%d-%d", mp.get_property_number("pid"), os.time()))
local opts = {}
local cfg = {options = opts, config = {access_token = "test", bangumi_api = "https://example.test"}}
package.loaded["src.config"] = cfg
local function load_paths(value)
  opts.data_path = value
  return assert(loadfile(dir .. "/../src/paths.lua"))()
end
local function run()
  assert(not utils.file_info(root), "临时目录已存在")
  local paths = load_paths(join(root, "数据 目录/nested"))
  package.loaded["src.paths"] = paths
  local path = paths.DATA_PATH
  assert(utils.file_info(path).is_dir and #utils.readdir(path, "files") == 0)
  opts.data_path = "changed"
  assert(paths.get_data_path() == path, "运行期间数据根目录发生变化")
  local store = require "src.core.sync_store"
  local entry = {subject_id = 7, episode_id = 8, storage_key = "storage1", auto = true, status = 2}
  assert(store.save_pending({entry}, {}))
  local rows, rev = store.snapshot(7)
  assert(rows[8].change_id == entry.change_id and #store.load_pending() == 1)
  local release = assert(store.lock_subject(7))
  local second, reason = store.lock_subject(7)
  assert(not second and reason == "busy", "条目锁未互斥")
  release()
  assert(store.save_pending({}, {[8] = entry}))
  local empty, updated = store.snapshot(7)
  assert(not next(empty) and updated > rev, "清空后丢失版本")
  local file = join(root, "file")
  local handle = assert(io.open(file, "w"))
  handle:write("keep")
  handle:close()
  assert(not pcall(load_paths, file), "普通文件不应作为数据目录")
  local verify = assert(io.open(file, "r"))
  assert(verify:read("*a") == "keep")
  verify:close()
  assert(paths.remove_dir(root))
end
local ok, err = xpcall(run, debug.traceback)
if ok then mp.msg.info("PASS: 自定义目录、文件锁、版本保留及无效目录") else mp.msg.error(err) end
mp.add_timeout(0.15, function() mp.commandv("quit", ok and 0 or 1) end)
