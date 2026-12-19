-- 写入按提交顺序执行，生命周期独立于当前播放文件。
local service = require "src.services.bangumi_service"
local task = require "src.core.task"
local M = {}
local queue = {}
local closing = false

local function run_next()
  local job = queue[1]
  if not job then
    if closing then mp.keep_running = false end
    return
  end
  local function finish(result)
    if job.done then
      local ok, err = pcall(job.done, result)
      if not ok then mp.msg.error("同步结果处理失败: " .. tostring(err)) end
    end
    table.remove(queue, 1)
    run_next()
  end
  job.operation.async({resp = finish, err = function() finish(nil) end})
end

local function enqueue(operation, done)
  queue[#queue + 1] = {operation = operation, done = done}
  if #queue == 1 then run_next() end
end

function M.update(opts, done)
  if not closing then enqueue(service.update_episode(opts), done) end
end

function M.flush(opts)
  enqueue(task.operation(function() return service.flush_pending(opts) end), function(results)
    local count = 0
    for _, result in ipairs(results or {}) do
      count = count + result.count
    end
    if count > 0 then mp.msg.info("提交批量同步集数: " .. count) end
  end)
end

function M.shutdown()
  if closing then return end
  closing = true
  -- mpv 在 shutdown 时默认退出 Lua 事件循环。保留回调直至队列排空，
  -- 或在超时后放弃等待，避免退出时卡在网络故障上。
  mp.keep_running = true
  M.flush({force = true, detach = true})
  if #queue > 0 then
    mp.add_timeout(5, function()
      mp.msg.warn("退出时仍有同步请求未完成")
      mp.keep_running = false
      -- 让事件循环从本轮计时器处理后立即返回。
      mp.add_timeout(0, function() end)
    end)
  end
end

return M
