local input = require "mp.input"
local task = require "src.core.task"
local ui_menu = require "src.UI.uosc_menu"
local title_guess = require "src.title_guess"
local manual_binding = require "src.services.manual_binding"
local bangumi_api = require "src.bangumi_api"
local dandanplay_service = require "src.services.dandanplay_service"

local M = {}
local actions
local search = task.slot()
local PendingBgmEpisodes
local BgmEpisodeMenuSerial = 0
local generation = 0

function M.configure(callbacks)
  actions = callbacks
end

function M.reset()
  search.cancel()
  PendingBgmEpisodes = nil
  M.matches = nil
  generation = generation + 1
end

-- mp.input 的选择回调可能在切集后才触发。
local function prompt(show, opts)
  local session = generation
  local submit = opts.submit
  opts.submit = function(value)
    if session == generation then submit(value) end
  end
  show(opts)
end

local function search_subjects(query)
  local res = bangumi_api.search_subjects(query)
  if res.status_code == 200 and type(res.body.data) == "table" then return res.body.data end
end

local function select_bgm_episode(session, episode_id)
  if session ~= PendingBgmEpisodes or session.key ~= manual_binding.current_key() then
    mp.osd_message("播放文件已变化，请重新搜索并选择单集", 3)
    return
  end
  local episode = session.episodes[tonumber(episode_id)]
  if not episode then
    mp.osd_message("无效的单集选择，请重试", 3)
    return
  end
  local ok = actions.bind(session.subject_id, episode, session.title)
  if not ok then
    mp.osd_message("保存Bangumi单集绑定失败，请重试", 3)
    return
  end
  PendingBgmEpisodes = nil
  mp.osd_message("已绑定：" .. manual_binding.episode_label(episode), 3)
end

local function open_bgm_episode_selection(subject_id, title)
  subject_id = tonumber(subject_id)
  local key = manual_binding.current_key()
  if not subject_id or not key then
    mp.osd_message("无法获取当前视频或Bangumi条目", 3)
    return
  end
  BgmEpisodeMenuSerial = BgmEpisodeMenuSerial + 1
  local session = {subject_id = subject_id, title = title or ("Bangumi " .. tostring(subject_id)),
    key = key, serial = tostring(BgmEpisodeMenuSerial), episodes = {}}
  PendingBgmEpisodes = session
  local props = {
    type = "menu_bgm_subject_episodes", title = "选择绑定单集: " .. session.title,
    search_style = "on_demand", footnote = "正在加载全部单集...",
    items = {ui_menu.format_menu_item("加载中...")},
  }
  if actions.has_uosc() then
    mp.commandv("script-message-to", "uosc", "close-menu", "menu_bgm_subject")
    ui_menu.open_uosc_menu(props)
  end
  local function show_episodes(data)
    if session ~= PendingBgmEpisodes or session.key ~= manual_binding.current_key() then return end
    local failed = not data
    data = data or {}
    local items, labels = {}, {}
    for _, episode in ipairs(data) do
      local id = tonumber(episode.id)
      if id then
        session.episodes[id] = episode
        labels[#labels + 1] = manual_binding.episode_label(episode)
        items[#items + 1] = {
          title = labels[#labels], hint = "#" .. tostring(id),
          value = {"script-message-to", mp.get_script_name(), "bgm-select-subject-episode", session.serial, tostring(id)},
          keep_open = false, selectable = true,
        }
      end
    end
    if actions.has_uosc() then
      props.footnote = "选择单集后绑定当前视频；使用 / 筛选"
      if #items == 0 then
        items = {ui_menu.format_menu_item(failed and "获取单集失败，请返回重试" or "该条目暂无单集")}
      end
      items[#items + 1] = {title = "返回搜索", value = {
        "script-message-to", mp.get_script_name(), "bgm-open-bgm-subject-search"}, selectable = true}
      props.items = items
      ui_menu.update_uosc_menu(props)
    elseif #items == 0 then
      mp.osd_message(failed and "获取单集失败，请重试" or "该条目暂无单集", 3)
    else
      input.terminate()
      prompt(input.select, {
        prompt = props.title, items = labels,
        submit = function(idx)
          local item = items[idx]
          if item then
            select_bgm_episode(session, item.value[5])
          end
        end,
      })
    end
  end
  search.start(function()
    local res = bangumi_api.get_subject_episodes(subject_id)
    if res.status_code == 200 and type(res.body.data) == "table" then return res.body.data end
  end, {resp = show_episodes, err = function() show_episodes(nil) end})
end

mp.register_script_message("bgm-open-search-from-info", function()
  mp.commandv("script-message-to", "uosc", "close-menu", "menu_bgm_info")
  mp.commandv("script-message", "manual-match")
end)

mp.register_script_message("bgm-open-search-source", function()
  M.reset()
  mp.commandv("script-message-to", "uosc", "close-menu", "menu_bgm_match")
  ui_menu.open_manual_match_source_menu()
end)

mp.register_script_message("bgm-open-search", function()
  mp.commandv("script-message", "bgm-open-dandan-search")
end)

mp.register_script_message("bgm-open-dandan-search", function()
  if actions.is_stream() then
    mp.commandv("script-message", "bgm-open-bgm-subject-search")
    return
  end
  M.reset()
  mp.commandv("script-message-to", "uosc", "close-menu", "menu_bgm_manual_source")
  mp.commandv("script-message-to", "uosc", "close-menu", "menu_bgm_match")
  ui_menu.open_anime_search_menu(title_guess.get_default_search_query())
end)

mp.register_script_message("bgm-open-bgm-subject-search", function()
  mp.commandv("script-message-to", "uosc", "close-menu", "menu_bgm_subject_episodes")
  M.reset()
  mp.commandv("script-message-to", "uosc", "close-menu", "menu_bgm_manual_source")
  mp.commandv("script-message-to", "uosc", "close-menu", "menu_bgm_match")
  ui_menu.open_subject_search_menu(title_guess.get_default_search_query())
end)

local function search_menu(query, bangumi)
  search.cancel()
  local message = bangumi and "bgm-search-subjects" or "bgm-search-anime"
  local function update(items, note)
    ui_menu.update_uosc_menu({
      type = bangumi and "menu_bgm_subject" or "menu_bgm_anime",
      title = bangumi and "搜索Bangumi条目" or "输入番剧名称",
      search_style = "palette",
      search_debounce = "submit",
      search_suggestion = query or "",
      on_search = {"script-message-to", mp.get_script_name(), message},
      footnote = note or "使用 enter 或 ctrl+enter 进行搜索",
      items = items,
    })
  end
  if not query or query == "" then
    update({ui_menu.format_menu_item(bangumi and "请输入关键词" or "请输入番剧名称")})
    return
  end

  update({ui_menu.format_menu_item("加载中...")}, "正在加载搜索结果...")
  local find = bangumi and search_subjects or dandanplay_service.dandanplay_search
  search.start(function() return find(query) end, {
    resp = function(data)
      local items = {}
      for i, item in ipairs(data) do
        local title = bangumi and manual_binding.subject_label(item) or item.title
        items[i] = {
          title = title,
          hint = bangumi and ("#" .. tostring(item.id)) or item.type,
          value = bangumi and {"script-message-to", mp.get_script_name(), "bgm-select-subject", tostring(item.id), title, tostring(generation)}
            or {"script-message-to", mp.get_script_name(), "bgm-search-episodes", title, item.id, tostring(generation)},
          keep_open = false, selectable = true,
        }
      end
      if #items == 0 then items = {ui_menu.format_menu_item("无搜索结果")} end
      update(items, bangumi and "选择番剧后，继续选择要绑定的单集" or nil)
    end,
    err = function()
      update({ui_menu.format_menu_item("搜索失败，请重试")})
    end,
  })
end

mp.register_script_message("bgm-search-anime", function(query) search_menu(query, false) end)
mp.register_script_message("bgm-search-subjects", function(query) search_menu(query, true) end)

mp.register_script_message("bgm-select-subject", function(subject_id, title, session)
  if session and tonumber(session) ~= generation then return end
  open_bgm_episode_selection(subject_id, title)
end)

mp.register_script_message("bgm-select-subject-episode", function(serial, episode_id)
  local session = PendingBgmEpisodes
  if not session or serial ~= session.serial then
    return
  end
  mp.commandv("script-message-to", "uosc", "close-menu", "menu_bgm_subject_episodes")
  select_bgm_episode(session, episode_id)
end)

mp.register_script_message("bgm-search-episodes", function(anime_title, anime_id, session)
  if session and tonumber(session) ~= generation then return end
  if not anime_id then
    mp.msg.error "无效的番剧ID"
    return
  end
  mp.commandv("script-message-to", "uosc", "close-menu", "menu_bgm_anime")

  ui_menu.open_uosc_menu({
    type = "menu_bgm_episodes",
    title = string.format("选择剧集: %s", anime_title),
    search_style = "on_demand",
    footnote = "正在加载剧集...",
    items = { ui_menu.format_menu_item("加载中...") },
  })

  search.start(function() return dandanplay_service.get_dandanplay_episodes(anime_id) end, {
    resp = function(data)
      local items = {}
      for i, item in ipairs(data or {}) do
        items[i] = {
          title = item.title,
          hint = tostring(i),
          value = { "script-message-to", mp.get_script_name(), "bgm-select-episode", item.id, tostring(generation) },
          keep_open = false,
          selectable = true,
        }
      end
      if #items == 0 then
        items = { ui_menu.format_menu_item("没有找到匹配的剧集") }
      end
      ui_menu.update_uosc_menu({
        type = "menu_bgm_episodes",
        title = string.format("选择剧集: %s", anime_title),
        search_style = "on_demand",
        footnote = "使用 / 打开筛选",
        items = items,
      })
    end,
    err = function(err)
      mp.msg.error("获取剧集信息失败:", err)
      ui_menu.update_uosc_menu({
        type = "menu_bgm_episodes",
        title = string.format("选择剧集: %s", anime_title),
        search_style = "on_demand",
        footnote = "获取失败，请重试",
        items = { ui_menu.format_menu_item("获取剧集信息失败") },
      })
    end,
  })
end)

local function register_selection(message, menu)
  mp.register_script_message(message, function(episode_id, session)
    if session and tonumber(session) ~= generation then return end
    if not tonumber(episode_id) then
      mp.msg.error "无效的集数ID"
      return
    end
    mp.commandv("script-message-to", "uosc", "close-menu", menu)
    actions.init(tonumber(episode_id), {force_refresh = true})
  end)
end

register_selection("bgm-select-episode", "menu_bgm_episodes")
register_selection("bgm-select-match", "menu_bgm_match")

mp.register_script_message("manual-match", function()
  search.cancel()
  local matches = M.matches
  if actions.has_uosc() then
    if actions.is_stream() then
      ui_menu.open_subject_search_menu(title_guess.get_default_search_query())
      return
    end
    if matches then
      ui_menu.open_match_menu(matches, generation)
      return
    end
    ui_menu.open_manual_match_source_menu()
    return
  end
  local select_episode = function(anime_id)
    if not anime_id then
      mp.msg.error "无效的番剧ID"
      return
    end
    search.start(function() return dandanplay_service.get_dandanplay_episodes(anime_id) end, {
      resp = function(data)
        if not data or #data == 0 then
          mp.msg.error "没有找到匹配的剧集"
          mp.osd_message("没有找到匹配的剧集", 3)
          return
        end
        local episode_items = {}
        for i, item in ipairs(data) do
          episode_items[i] = item.title
        end
        prompt(input.select, {
          prompt = "请选择正确剧集：",
          items = episode_items,
          submit = function(idx)
            if idx < 1 or idx > #data then
              mp.msg.error "无效的选择"
              return
            end
            local selected_episode = data[idx]
            mp.msg.verbose(
              "选择的剧集",
              selected_episode.id,
              selected_episode.title
            )
            actions.init(selected_episode.id, { force_refresh = true })
          end,
        })
      end,
      err = function(err)
        mp.msg.error("获取剧集信息失败:", err)
        mp.osd_message("获取剧集信息失败", 3)
      end,
    })
  end
  local select_anime = function(data)
    if not data or #data == 0 then
      mp.msg.error "没有找到匹配的番剧"
      mp.osd_message("没有找到匹配的番剧", 3)
      return
    end
    local anime_items = {}
    for i, item in ipairs(data) do
      anime_items[i] = string.format("%d. %s\t[%s]", i, item.title, item.type)
    end
    input.terminate()
    prompt(input.select, {
      prompt = "请选择正确番剧：",
      items = anime_items,
      submit = function(idx)
        if idx < 1 or idx > #data then
          mp.msg.error "无效的选择"
          return
        end
        local selected_anime = data[idx]
        mp.msg.verbose("选择的番剧", selected_anime.title)
        select_episode(selected_anime.id)
      end,
    })
  end
  local select_bgm_subject = function(data)
    if not data or #data == 0 then
      mp.msg.error "没有找到Bangumi条目"
      mp.osd_message("没有找到Bangumi条目", 3)
      return
    end
    local items = {}
    for i, item in ipairs(data) do
      local title = manual_binding.subject_label(item)
      local id = "#" .. tostring(item.id)
      items[i] = string.format("%d. %s", i, title) .. (title == id and "" or "\t[" .. id .. "]")
    end
    input.terminate()
    prompt(input.select, {
      prompt = "请选择Bangumi条目：",
      items = items,
      submit = function(idx)
        if idx < 1 or idx > #data then
          mp.msg.error "无效的选择"
          return
        end
        local selected = data[idx]
        open_bgm_episode_selection(selected.id, manual_binding.subject_label(selected))
      end,
    })
  end
  local start_dandan_search = function()
    input.terminate()
    prompt(input.get, {
      prompt = "请输入番剧名：",
      submit = function(text)
        search.start(function() return dandanplay_service.dandanplay_search(text) end, {
          resp = function(data)
            select_anime(data)
          end,
          err = function(err)
            mp.msg.error("搜索番剧失败:", err)
            mp.osd_message("搜索番剧失败", 3)
          end,
        })
      end,
      closed = function()
        mp.set_property("pause", "no")
      end,
    })
  end
  local start_bgm_search = function()
    input.terminate()
    prompt(input.get, {
      prompt = "请输入Bangumi关键词：",
      default_text = title_guess.get_default_search_query(),
      submit = function(text)
        search.start(function() return search_subjects(text) end, {
          resp = select_bgm_subject,
          err = function() mp.osd_message("搜索Bangumi条目失败", 3) end,
        })
      end,
      closed = function()
        mp.set_property("pause", "no")
      end,
    })
  end
  local open_source_menu = function()
    input.terminate()
    prompt(input.select, {
      prompt = "请选择手动匹配来源：",
      items = { "弹弹play搜索", "Bangumi搜索" },
      submit = function(idx)
        if idx == 1 then
          start_dandan_search()
          return
        end
        if idx == 2 then
          start_bgm_search()
          return
        end
        mp.msg.error "无效的选择"
      end,
      closed = function()
        mp.set_property("pause", "no")
      end,
    })
  end

  mp.set_property("pause", "yes")
  if actions.is_stream() then
    start_bgm_search()
    return
  end

  if not matches then
    open_source_menu()
    return
  end

  local match_items = {}
  for i, match in ipairs(matches) do
    match_items[i] =
      string.format("%d. %s\t[%s]", i, match.animeTitle, match.episodeTitle)
  end
  match_items[#match_items + 1] = "没有结果，手动匹配"

  prompt(input.select, {
    prompt = "请选择匹配结果：",
    items = match_items,
    submit = function(idx)
      if idx < 1 or idx > #match_items then
        mp.msg.error "无效的选择"
        return
      end
      if idx == #match_items then
        mp.msg.verbose "选择了手动匹配"
        input.terminate()
        M.matches = nil
        open_source_menu()
        return
      end
      local selected_match = matches[idx]
      mp.msg.verbose(
        "选择的匹配结果",
        selected_match.animeTitle,
        selected_match.episodeTitle
      )
      actions.init(selected_match.episodeId, { force_refresh = true })
    end,
    closed = function()
      mp.set_property("pause", "no")
    end,
  })
end)

return M
