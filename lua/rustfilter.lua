local uv = vim.uv or vim.loop

local dir = vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))
local soname = uv.os_uname().sysname == "Darwin" and "dylib" or "so"

-- Prefer a locally compiled filter, otherwise fall back to the downloaded one.
local function filter_library()
  for _, path in ipairs({
    vim.fs.joinpath(dir, "..", "rust", "target", "release", "libfilter." .. soname),
    vim.fs.joinpath(dir, "libfilter." .. soname),
  }) do
    if uv.fs_stat(path) ~= nil then
      return path
    end
  end

  sylph.download.download_from_github()
  local downloaded = vim.fs.joinpath(dir, "libfilter." .. soname)
  if uv.fs_stat(downloaded) == nil then
    error("sylph: no libfilter." .. soname .. " and downloading it failed")
  end
  return downloaded
end

local filterer = package.loadlib(filter_library(), "luaopen_filter")()

-- create matcher object
local matcher = filterer.threaded_matcher()

-- The matcher processes queries on its own thread and only exposes a
-- non-blocking get_result(), so completed queries are picked up by polling.
-- A single timer is reused for every query (and every filter instance)
-- instead of allocating one uv timer per query.
local POLL_INTERVAL_MS = 10
local poll_timer = uv.new_timer()
local active_poll -- the poll owning the timer right now

local function stop_poll(poll)
  if active_poll ~= poll then
    -- a newer query has taken over the timer
    return
  end
  active_poll = nil
  if poll_timer:is_active() then
    poll_timer:stop()
  end
end

local function deliver(poll, res)
  local matched_lines = {}
  for _, x in ipairs(res) do
    local line = poll.lines[x.index + 1]
    if line ~= nil then
      line.frequency_score = x.frequency_score
      line.context_score = x.context_score
      line.query_score = x.query_score
      matched_lines[#matched_lines + 1] = line
    end
  end
  poll.callback(matched_lines)
end

local function noop_matcher()
  return { feed = function() end, done = function() end, exit = function() end }
end

local function handler(window, query, callback)
  local command_num, err = matcher:query(query, window.launched_from_name, 10)
  if err ~= nil then
    sylph.print_err(err)
    return noop_matcher()
  end

  local self = { lines = {} }

  function self.feed(_, lines)
    vim.list_extend(self.lines, lines)
    matcher:feed(lines)
  end

  function self.done()
    matcher:done()
    local poll = { command_num = command_num, callback = callback, lines = self.lines }
    self.poll = poll
    active_poll = poll

    -- schedule_wrap hands results back on the main loop, so filters never
    -- call back into neovim from a libuv callback
    poll_timer:start(POLL_INTERVAL_MS, POLL_INTERVAL_MS, vim.schedule_wrap(function()
      if active_poll ~= poll then
        return
      end
      local res, poll_err = matcher:get_result(poll.command_num)
      if poll_err ~= nil then
        -- e.g. the query was superseded by a newer one
        stop_poll(poll)
        return
      end
      if res == nil then
        return -- still processing
      end
      stop_poll(poll)
      deliver(poll, res)
    end))
  end

  function self.exit()
    if self.poll ~= nil then
      stop_poll(self.poll)
      self.poll = nil
    end
  end

  return self
end

local function on_selected(line)
  matcher:update(line.location.path)
end

sylph:register_filter("rust", { handler = handler, on_selected = on_selected })
