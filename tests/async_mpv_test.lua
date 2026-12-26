-- mpv --no-config --load-scripts=no --idle=yes --vo=null --ao=null --script=tests/async_mpv_test.lua
-- 不访问外网。使用本机 curl 和真实的 mpv 子进程回调，包含 shutdown 后的队列。
local dir = debug.getinfo(1, "S").source:match("^@(.+)[/\\][^/\\]+$") or "tests"
package.path = dir .. "/../?.lua;" .. package.path
local task = require "src.core.task"
local function subprocess()
  local result = task.command({
    name = "subprocess", args = {"curl", "--version"},
    playback_only = false, capture_stdout = true,
  })
  assert(result.status == 0 and result.stdout:find("curl"), "curl --version failed")
  return true
end

-- 可选 --script-opts=test-port=端口，使用本机延迟返回 {"ok":true} 的 HTTP 服务。
local port = tonumber(mp.get_opt("test-port"))
local fired, completed = false, false
local timeout_test = mp.get_opt("test-timeout") == "yes"
mp.register_script_message("async-test-menu", function()
  fired = true
end)
local function fail()
  mp.msg.error("FAIL: 异步子进程或事件调度异常")
  mp.commandv("quit", 1)
end

local disk = {}
package.loaded["src.core.sync_store"] = {
  scope = function() return "test" end,
  load_pending = function() return {} end,
  save_pending = function(entries)
    disk = {}
    for _, entry in ipairs(entries) do disk[entry.episode_id] = entry end
    return true
  end,
  snapshot = function() return disk, 0 end,
  lock_subject = function() return function() end end,
}
package.loaded["src.services.bangumi_service"] = {
  submit = function(batch)
    if batch[1].episode_id == 1 then
      completed = subprocess()
    else
      assert(completed, "退出时先前的任务尚未完成")
      if timeout_test then
        -- 模拟子进程无响应，退出必须在 5 秒后完成。
        coroutine.yield(function() end)
      end
      subprocess()
      mp.msg.info("PASS: 实际子进程、菜单消息、退出时队列")
    end
    return {success = true}
  end,
  complete = function() return false end,
}
local queue = require "src.services.sync_queue"
queue.start(true)
mp.register_event("shutdown", queue.shutdown)
local watchdog = mp.add_timeout(5, fail)
task.run(function()
  local function send_message() mp.commandv("script-message", "async-test-menu") end
  if port then
    mp.add_timeout(0.03, send_message)
    local res = require("src.http").request("http://127.0.0.1:" .. port .. "/slow", {timeout = 3})
    assert(res.status_code == 200 and res.body.ok, "HTTP 请求失败")
    mp.msg.info("HTTP " .. res.status_code .. "，响应返回前收到菜单消息: " .. tostring(fired))
  else
    send_message()
    subprocess()
  end
  return fired
end, {
  resp = function(result)
    if not result then return fail() end
    watchdog:kill()
    queue.update({subject_id = 1, episode_id = 1, status = 2})
    queue.update({subject_id = 1, episode_id = 2, status = 2, auto = true,
      storage = {key = "test", batch_sync_threshold = 0}})
    mp.commandv("quit", 0)
  end,
  err = fail,
})
