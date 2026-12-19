-- 每个任务只挂起一个操作。取消时先令回调失效，再中止子进程或定时器。
local M = {}

function M.command(command)
  return coroutine.yield(function(resume)
    local started, id = pcall(mp.command_native_async, command, function(ok, result, err)
      resume(ok and result or {status = -1, stderr = err or "command failed"})
    end)
    if not started then
      resume({status = -1, stderr = tostring(id)})
      return
    end
    return function()
      if id then mp.abort_async_command(id) end
    end
  end)
end

-- 长时间的本地计算分片处理，让 mpv 有机会处理菜单和切集事件。
function M.pause(on_cancel)
  coroutine.yield(function(resume)
    local timer = mp.add_timeout(0, resume)
    return function()
      timer:kill()
      if on_cancel then on_cancel() end
    end
  end)
end

function M.run(work, callbacks)
  callbacks = callbacks or {}
  local thread = coroutine.create(work)
  local pending
  local function step(...)
    local ok, value = coroutine.resume(thread, ...)
    if not ok then
      mp.msg.error(debug.traceback(thread, tostring(value)))
      if callbacks.err then callbacks.err({error = "TaskError", reason = tostring(value)}) end
    elseif coroutine.status(thread) == "dead" then
      if value == nil or (type(value) == "table" and value.status == "error") then
        if callbacks.err then callbacks.err(value) end
      elseif callbacks.resp then
        callbacks.resp(value)
      end
    else
      local wait = {}
      pending = wait
      wait.cancel = value(function(...)
        if pending ~= wait then return end
        pending = nil
        step(...)
      end)
    end
  end
  step()
  return function()
    local wait = pending
    pending = nil
    if wait and wait.cancel then wait.cancel() end
  end
end

-- 服务只定义一份流程。execute 在已有任务内复用，async 是事件入口。
function M.operation(work)
  return {
    execute = work,
    async = function(callbacks) return M.run(work, callbacks) end,
  }
end

-- 同一位置只保留最近一次读取，彼此独立的菜单不互相取消。
function M.slot()
  local cancel
  local slot = {}
  function slot.cancel()
    if cancel then cancel() end
    cancel = nil
  end
  function slot.start(operation, callbacks)
    slot.cancel()
    cancel = operation.async(callbacks)
  end
  return slot
end

return M
