local task = require "src.core.task"
local api = require "src.dandanplay_api"
local sync_context = require "src.services.sync_context"

local M = {}

function M.dandanplay_search(keyword)
  return task.operation(function()
    local results = api.search_anime(keyword)
    if not results then return nil end
    local formatted = {}
    for i, item in ipairs(results) do
      formatted[i] = {id = item.animeId, title = item.animeTitle, type = item.type}
    end
    return formatted
  end)
end

function M.get_dandanplay_episodes(anime_id)
  return task.operation(function()
    local anchor_id = anime_id * 10000 + 1
    local info = sync_context.get_anime_info_cached(anchor_id, anime_id)
    if not info or not info.episodes then return nil end
    local episodes = {}
    for i, item in ipairs(info.episodes) do
      episodes[i] = {id = item.episodeId, title = item.episodeTitle}
    end
    return episodes
  end)
end

return M
