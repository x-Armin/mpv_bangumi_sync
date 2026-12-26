local mp_utils = require "mp.utils"
local config = require "src.config"

local M = {}
local windows_fs = nil

local function get_windows_fs()
  if windows_fs ~= nil then
    return windows_fs
  end

  local ok, ffi = pcall(require, "ffi")
  if not ok then
    windows_fs = false
    return nil
  end

  ffi.cdef[[
    typedef int BOOL;
    typedef unsigned int UINT;
    int MultiByteToWideChar(UINT CodePage, unsigned long dwFlags, const char* lpMultiByteStr,
      int cbMultiByte, uint16_t* lpWideCharStr, int cchWideChar);
    BOOL CreateDirectoryW(const uint16_t* lpPathName, void* lpSecurityAttributes);
    BOOL DeleteFileW(const uint16_t* lpFileName);
    BOOL MoveFileExW(const uint16_t* src, const uint16_t* dst, unsigned long flags);
    BOOL RemoveDirectoryW(const uint16_t* lpPathName);
    void* CreateFileW(const uint16_t* path, unsigned long access, unsigned long share,
      void* security, unsigned long disposition, unsigned long flags, void* template_file);
    BOOL CloseHandle(void* handle);
    unsigned long GetLastError(void);
  ]]

  windows_fs = {
    ffi = ffi,
    kernel32 = ffi.load("kernel32"),
  }
  return windows_fs
end

local function utf8_to_wide(text)
  local fs = get_windows_fs()
  if not fs then
    return nil
  end

  local size = fs.kernel32.MultiByteToWideChar(65001, 0, text, -1, nil, 0)
  if size <= 0 then
    return nil
  end

  local buffer = fs.ffi.new("uint16_t[?]", size)
  if fs.kernel32.MultiByteToWideChar(65001, 0, text, -1, buffer, size) <= 0 then
    return nil
  end
  return buffer
end

-- 临时文件和目标在同一目录。替换失败时保留原文件。
function M.replace_file(src, dst)
  if mp.get_property_native("platform") == "windows" then
    local fs = get_windows_fs()
    if fs then
      local from = utf8_to_wide(src:gsub("/", "\\"))
      local to = utf8_to_wide(dst:gsub("/", "\\"))
      return from and to and fs.kernel32.MoveFileExW(from, to, 1) ~= 0
    end
  end
  return os.rename(src, dst)
end

local function create_windows_dir(path)
  local fs = get_windows_fs()
  if not fs then
    return false
  end

  local wide = utf8_to_wide(path:gsub("/", "\\"))
  if not wide then
    return false
  end

  if fs.kernel32.CreateDirectoryW(wide, nil) ~= 0 then
    return true
  end

  return fs.kernel32.GetLastError() == 183
end

local function delete_windows_file(path)
  local fs = get_windows_fs()
  if not fs then
    return false
  end

  local wide = utf8_to_wide(path:gsub("/", "\\"))
  if not wide then
    return false
  end

  if fs.kernel32.DeleteFileW(wide) ~= 0 then
    return true
  end

  local err = fs.kernel32.GetLastError()
  return err == 2 or err == 3
end

local function remove_windows_dir(path)
  local fs = get_windows_fs()
  if not fs then
    return false
  end

  local wide = utf8_to_wide(path:gsub("/", "\\"))
  if not wide then
    return false
  end

  if fs.kernel32.RemoveDirectoryW(wide) ~= 0 then
    return true
  end

  local err = fs.kernel32.GetLastError()
  return err == 2 or err == 3
end

-- 非阻塞获取。网络写锁和队列文件锁使用不同的路径。
function M.acquire_lock(path, stale_after)
  if mp.get_property_native("platform") == "windows" then
    local fs = get_windows_fs()
    local wide = fs and utf8_to_wide(path:gsub("/", "\\"))
    if not wide then return nil end
    -- OPEN_ALWAYS，禁止共享。进程异常退出时系统也会释放句柄。
    local invalid = fs.ffi.cast("void*", -1)
    local handle = fs.kernel32.CreateFileW(wide, 0x40000000, 0, nil, 4, 0x80, nil)
    if handle == invalid then
      return nil, fs.kernel32.GetLastError() == 32 and "busy" or nil
    end
    return function() fs.kernel32.CloseHandle(handle) end
  else
    -- 非 LuaJIT 的 mpv 也可用。mkdir 不带 -p，只有创建者可进入。
    local info = mp_utils.file_info(path)
    if info and info.is_dir and os.time() - info.mtime > (stale_after or 60) then
      os.remove(path) -- 仅回收异常退出遗留的空目录
    end
    local result = mp.command_native({
      name = "subprocess", args = {"mkdir", path}, playback_only = false, capture_stderr = true,
    })
    if result and result.status == 0 then
      return function() os.remove(path) end
    end
    return nil, mp_utils.file_info(path) and "busy" or nil
  end
end

function M.with_file_lock(path, fn)
  local release, reason = M.acquire_lock(path .. ".lock")
  if not release then return false, reason end
  local ok, result = pcall(fn)
  release()
  if not ok then mp.msg.error("更新文件失败: " .. tostring(result)) end
  return ok and result
end

local function is_windows_root(path)
  return path:match("^%a:/?$") ~= nil or path == "/" or path == ""
end

local function remove_windows_tree(path)
  local info = mp_utils.file_info(path)
  if not info then
    return true
  end
  if not info.is_dir then
    return delete_windows_file(path)
  end

  local entries = mp_utils.readdir(path, "all") or {}
  for _, name in ipairs(entries) do
    if name ~= "." and name ~= ".." then
      local child = mp_utils.join_path(path, name)
      if not remove_windows_tree(child) then
        return false
      end
    end
  end

  return remove_windows_dir(path)
end

-- 获取mpv配置目录（portable_config或标准配置目录）
local function get_mpv_config_dir()
  -- 检查是否有portable_config
  local script_dir = mp.get_script_directory()
  if script_dir then
    -- 规范化路径
    script_dir = mp.command_native({"normalize-path", script_dir})
    -- 规范化路径分隔符为统一格式
    script_dir = script_dir:gsub("\\", "/")
    -- 获取scripts目录（支持正斜杠和反斜杠）
    local scripts_dir = script_dir:match("^(.+)[/\\][^/\\]+$")
    mp.msg.verbose("get_mpv_config_dir: scripts_dir is " .. tostring(scripts_dir))
    if scripts_dir then
      local portable_config = scripts_dir:match("^(.+)[/\\][^/\\]+$")
      portable_config = mp.command_native({"normalize-path", portable_config})
      local info = mp_utils.file_info(portable_config)
      if info and info.is_dir then
        return portable_config
      end
    end
  end
  
  -- 使用标准配置目录
  local platform = mp.get_property_native("platform")
  local home = os.getenv("HOME") or os.getenv("USERPROFILE") or ""
  
  if not home or home == "" then
    mp.msg.error("无法确定用户主目录")
    return nil
  end
  
  if platform == "windows" then
    local p = mp_utils.join_path(home, "AppData")
    p = mp_utils.join_path(p, "Roaming")
    p = mp_utils.join_path(p, "mpv")
    return p
  else
    local p = mp_utils.join_path(home, ".config")
    p = mp_utils.join_path(p, "mpv")
    return p
  end
end

-- 读取用户配置的数据目录（config.options.data_path），未配置返回 nil
local function get_custom_data_path()
  local value = config.options and config.options.data_path
  if type(value) ~= "string" then
    return nil
  end
  value = value:match("^%s*(.-)%s*$")
  return value ~= "" and value or nil
end

-- 展开 mpv 路径说明符（~~/ ~~home/ ~/ 等），其余值原样返回
local function expand_mpv_path(value)
  if value:sub(1, 1) ~= "~" then
    return value
  end
  local ok, expanded = pcall(mp.command_native, { "normalize-path", value })
  if ok and type(expanded) == "string" and expanded ~= "" then
    return expanded
  end
  mp.msg.error("无法展开数据目录路径: " .. value)
  return nil
end

local function is_absolute_path(path)
  return path:match("^/") ~= nil
    or path:match("^%a:[/\\]") ~= nil
    or path:match("^\\\\") ~= nil
end

-- 获取数据目录（用于存储缓存和数据库）
-- 配置了 data_path 时优先使用（绝对路径直接使用，相对路径基于 mpv 配置目录解析），
-- 未配置时使用默认目录 <mpv配置目录>/script-data/mpv_bangumi_sync
local function resolve_data_path()
  local custom = get_custom_data_path()
  if custom then
    local expanded = expand_mpv_path(custom)
    if not expanded then return nil end
    local normalized = expanded:gsub("\\", "/")
    if is_absolute_path(normalized) then
      return normalized
    end
    local config_dir = get_mpv_config_dir()
    if not config_dir then
      mp.msg.error("get_data_path: data_path 为相对路径但无法确定 mpv 配置目录")
      return nil
    end
    return mp_utils.join_path(config_dir, normalized)
  end

  local config_dir = get_mpv_config_dir()
  mp.msg.verbose("get_data_path: config_dir is " .. tostring(config_dir))
  if not config_dir then
    return nil
  end
  return mp_utils.join_path(
    mp_utils.join_path(config_dir, "script-data"),
    "mpv_bangumi_sync"
  )
end

local function run_fs(args)
  local result = mp.command_native({
    name = "subprocess", args = args, playback_only = false, capture_stderr = true,
  })
  return result and result.status == 0
end

function M.ensure_dir(path)
  if not path or path == "" then
    mp.msg.error("ensure_dir: path is nil or empty")
    return false
  end
  
  -- 规范化路径分隔符
  path = path:gsub("\\", "/")

  local info = mp_utils.file_info(path)
  if info then
    if info.is_dir then return true end
    mp.msg.error("目录路径已被文件占用: " .. path)
    return false
  end
  local platform = mp.get_property_native("platform")
  if platform == "windows" then
    -- UNC 服务器和共享根必须已存在，不尝试创建或回退到本地目录。
    path = path:gsub("/+$", "")
    if is_windows_root(path) or path:match("^//[^/]+/?[^/]*$") then return false end
    local parent = path:match("^(.+)/[^/]+$")
    if parent and not is_windows_root(parent) and not M.ensure_dir(parent) then
      return false
    end
    if not create_windows_dir(path) then return false end
  else
    if not run_fs({"mkdir", "-p", "--", path}) then return false end
  end
  info = mp_utils.file_info(path)
  return info and info.is_dir or false
end

-- 删除目录
function M.remove_dir(path)
  if not path or path == "" then
    mp.msg.error("remove_dir: path is nil or empty")
    return false
  end

  path = path:gsub("\\", "/")
  if is_windows_root(path) then
    mp.msg.error("remove_dir: refuse to remove root path: " .. tostring(path))
    return false
  end

  local info = mp_utils.file_info(path)
  if not info then
    return true
  end
  if not info.is_dir then
    mp.msg.error("remove_dir: path is not a directory: " .. tostring(path))
    return false
  end

  local platform = mp.get_property_native("platform")
  if platform == "windows" then
    if remove_windows_tree(path) then
      return true
    end
    mp.msg.error("remove_dir: failed to remove directory: " .. tostring(path))
    return false
  end

  return run_fs({"rm", "-rf", "--", path})
end

-- 播放期间所有模块共用同一个目录，包括配置热更新后的详情面板。
function M.get_data_path()
  return M.DATA_PATH
end

local function writable(dir)
  if not M.ensure_dir(dir) then return false end
  local name = string.format(".mpv-bgm-%d-%d-%.6f.tmp",
    mp.get_property_number("pid") or 0, os.time(), mp.get_time())
  local probe = mp_utils.join_path(dir, name)
  if mp_utils.file_info(probe) then return false end
  local file = io.open(probe, "wb")
  if not file then return false end
  local written = file:write("1")
  local closed = file:close()
  local removed
  if mp.get_property_native("platform") == "windows" then
    removed = delete_windows_file(probe)
  else
    removed = os.remove(probe)
  end
  return written and closed and removed
end

M.DATA_PATH = resolve_data_path()
if not M.DATA_PATH or not writable(M.DATA_PATH) then
  local message = "Bangumi 数据目录不可用，请检查 data_path 和读写权限后重启 mpv"
  mp.osd_message(message, 8)
  error(message .. ": " .. tostring(M.DATA_PATH), 0)
end

return M
