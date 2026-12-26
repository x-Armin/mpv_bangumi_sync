-- 待提交的目标状态和已确认的剧集缓存分开。所有写请求串行执行，切集不取消。
local task = require "src.core.task"
local sync_store = require "src.core.sync_store"
local service = require "src.services.bangumi_service"

local M = {}
local delays = {10, 30, 60, 300}
local entries = {}
local persisted = {}
local listener, retry_timer, running, scope
local save_timer
local enabled, closing, dirty = true, false, false
local pump

-- 修改目标时会创建新的 entry，重试只改变同一对象的调度状态。
local function remember_persisted()
  persisted = {}
  for _, entry in ipairs(entries) do persisted[entry.episode_id] = entry end
end

local function persist(attempt)
  if save_timer then save_timer:kill(); save_timer = nil end
  local saved, reason = sync_store.save_pending(entries, persisted)
  dirty = not saved
  if saved then
    remember_persisted()
  elseif reason == "busy" and (attempt or 0) < 20 then
    -- 不在 mpv 事件循环里等待其他实例释放文件。重试时合并最新的本地变更。
    save_timer = mp.add_timeout(0.05, function()
      save_timer = nil
      persist((attempt or 0) + 1)
      if closing and not running and not save_timer then mp.keep_running = false end
    end)
  else
    mp.msg.error("无法保存待同步队列")
    mp.osd_message("待同步队列保存失败，退出后可能丢失进度", 4)
  end
end

local function notify(batch, result)
  if listener and #batch > 0 then
    local ok, err = pcall(listener, batch, result)
    if not ok then mp.msg.error("刷新同步状态失败: " .. tostring(err)) end
  end
end

function M.get(subject_id, episode_id)
  for index, entry in ipairs(entries) do
    if entry.subject_id == tonumber(subject_id) and entry.episode_id == tonumber(episode_id) then
      return entry, index
    end
  end
end

function M.for_subject(subject_id)
  local states = {}
  for _, entry in ipairs(entries) do
    if entry.subject_id == tonumber(subject_id) then states[entry.episode_id] = entry end
  end
  return states
end

local function completion_revision(subject_id)
  if dirty then return nil end
  local rows, revision = sync_store.snapshot(subject_id)
  if not rows then return nil end
  for _, row in pairs(rows) do
    if row.status == 0 then return nil end
  end
  return revision
end

-- 另一个实例可能已经确认或替换了本实例缓冲的操作。失效的记录只从
-- 内存移除，不能触发远端写入、修改已确认缓存或删除别人的新目标。
local function validate(batch)
  if dirty then return false end
  local rows = sync_store.snapshot(batch[1].subject_id)
  if not rows then return false end
  local stale = {}
  for _, entry in ipairs(batch) do
    local row = rows[entry.episode_id]
    local current, index = M.get(entry.subject_id, entry.episode_id)
    if current == entry and (not row or row.change_id ~= entry.change_id or row.status ~= entry.status) then
      entry.superseded = true
      persisted[entry.episode_id] = nil
      table.remove(entries, index)
      stale[#stale + 1] = entry
    end
  end
  notify(stale, {stale = true})
  return true
end

local function same_batch(a, b)
  return a.auto and b.auto and a.storage_key == b.storage_key and a.subject_id == b.subject_id
end

local function stop_retry_timer()
  if retry_timer then retry_timer:kill(); retry_timer = nil end
end

local function next_batch()
  local batch, earliest = {}, nil
  local now = mp.get_time()
  for _, entry in ipairs(entries) do
    if entry.phase == "retry" and not closing then
      if entry.retry_at <= now then
        entry.phase = "queued"
      else
        earliest = math.min(earliest or entry.retry_at, entry.retry_at)
      end
    end
    if entry.phase == "queued" and (#batch == 0 or same_batch(batch[1], entry)) then
      batch[#batch + 1] = entry
    end
  end
  if #batch == 0 and earliest then
    retry_timer = mp.add_timeout(earliest - now, function()
      retry_timer = nil
      pump()
    end)
  end
  return batch
end

local function finish_batch(batch, result)
  local changed = {}
  for _, entry in ipairs(batch) do
    local current, index = M.get(entry.subject_id, entry.episode_id)
    -- 请求期间用户可能已经撤销或反向标记。旧回调不能删除或覆盖新目标。
    if current == entry then
      changed[#changed + 1] = entry
      if result.success or result.uncollected then
        table.remove(entries, index)
      elseif not result.retryable then
        entry.phase = "blocked"
        entry.code = result.code
      elseif entry.auto and not enabled then
        entry.phase = "paused"
      else
        entry.attempts = math.min((entry.attempts or 0) + 1, #delays)
        entry.phase = "retry"
        entry.retry_at = mp.get_time() + delays[entry.attempts]
      end
    end
  end
  if dirty or result.success or result.uncollected then persist() end
  notify(changed, result)
  return changed
end

pump = function()
  if running then return end
  stop_retry_timer()
  local batch = next_batch()
  if #batch == 0 then
    if closing and not save_timer then mp.keep_running = false end
    return
  end

  local job = {}
  local subject_id = batch[1].subject_id
  local function lock()
    if not job.release then job.release = sync_store.lock_subject(subject_id) end
    return job.release ~= nil
  end
  local function unlock()
    if job.release then job.release(); job.release = nil end
  end
  running = job
  for _, entry in ipairs(batch) do entry.phase = "syncing" end
  notify(batch)
  local function done()
    unlock()
    if running ~= job then return end
    running = nil
    pump()
  end
  job.cancel = task.run(function()
    if not validate(batch) then
      finish_batch(batch, {retryable = true})
      return true
    end
    local active = {}
    for _, entry in ipairs(batch) do
      if not entry.superseded then active[#active + 1] = entry end
    end
    if #active == 0 then return true end
    batch = active
    local result = service.submit(batch, function() return lock() and validate(batch) end)
    if result.success then validate(batch) end
    local changed = finish_batch(batch, result)
    unlock()
    job.settled = true
    if result.success and batch[1].status == 2 and #changed == #batch then
      local revision = completion_revision(subject_id)
      local function can_complete()
        return lock() and completion_revision(subject_id) == revision
      end
      if revision and service.complete(subject_id, result, can_complete) then
        notify(changed, {collection_completed = true})
      end
    end
    return true
  end, {
    resp = done,
    err = function()
      if not job.settled then finish_batch(batch, {retryable = true}) end
      done()
    end,
  })
end

function M.start(auto_enabled, on_change)
  if running and running.cancel then running.cancel() end
  if running and running.release then running.release() end
  if save_timer then save_timer:kill(); save_timer = nil end
  running = nil
  enabled, listener, scope = auto_enabled, on_change, sync_store.scope()
  entries, dirty = sync_store.load_pending(), false
  remember_persisted()
  for _, entry in ipairs(entries) do
    entry.phase = entry.auto and not enabled and "paused" or "queued"
  end
  pump()
end

function M.update(opts)
  if closing or (opts.auto and not enabled) then return end
  local old, index = M.get(opts.subject_id, opts.episode_id)
  if old then
    if opts.auto or (old.status == opts.status and old.phase == "syncing") then return end
    old.superseded = true
    table.remove(entries, index)
    if opts.status == 0 and old.phase == "deferred" then
      persist()
      notify({old}, {cancelled = true})
      return
    end
  end

  local storage = opts.storage or {}
  local entry = {
    subject_id = tonumber(opts.subject_id), episode_id = tonumber(opts.episode_id),
    runtime_id = tonumber(opts.runtime_id), status = opts.status, auto = opts.auto == true,
    storage_key = storage.key or "storage1", phase = opts.auto and "deferred" or "queued",
  }
  entries[#entries + 1] = entry
  persist() -- 在收藏检查及任何网络等待之前保存，包括尚未达到批量阈值的记录。
  if entry.auto then
    local threshold = tonumber(storage.batch_sync_threshold) or 1
    local waiting = {}
    for _, item in ipairs(entries) do
      if item.phase == "deferred" and same_batch(item, entry) then waiting[#waiting + 1] = item end
    end
    if threshold > 0 and #waiting >= threshold then
      for _, item in ipairs(waiting) do item.phase = "queued" end
    end
  end
  if running or entry.phase == "deferred" then notify({entry}) end
  pump()
end

local function flush()
  for _, entry in ipairs(entries) do
    if entry.phase == "deferred" or entry.phase == "retry" then entry.phase = "queued" end
  end
  pump()
end

function M.set_enabled(value)
  if enabled == value then return end
  enabled = value
  if enabled then
    for _, entry in ipairs(entries) do
      if entry.phase == "paused" then entry.phase = "queued" end
    end
    pump()
  else
    flush()
  end
end

function M.account_changed()
  return scope ~= sync_store.scope()
end

function M.shutdown()
  if closing then return end
  closing = true
  stop_retry_timer()
  if dirty then persist() end
  -- 保留事件循环等待 HTTP 确认，超时后未确认的记录留到下次启动。
  mp.keep_running = true
  flush()
  if running or save_timer then
    mp.add_timeout(5, function()
      if #entries > 0 then
        mp.msg.warn("退出时仍有未确认的同步记录，下次启动时重试")
      else
        mp.msg.warn("单集同步已完成，退出时未等到番剧完结检查结果")
      end
      mp.keep_running = false
      if running and running.release then running.release(); running.release = nil end
      mp.add_timeout(0, function() end)
    end)
  end
end

return M
