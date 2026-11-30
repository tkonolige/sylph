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

-- The matcher finishes queries on its own thread. It must not call into lua (or
-- neovim) from there, so it writes a single byte to this pipe instead; we watch
-- the read end with libuv and only touch neovim state on the main loop.
--
-- Both ends are non-blocking: a blocking write end would eventually stall the
-- worker when the pipe fills up.
local function create_notifier()
  local ok, fds = pcall(uv.pipe, { nonblock = true }, { nonblock = true })
  if not ok or type(fds) ~= "table" or fds.read == nil or fds.write == nil then
    return nil
  end
  local pipe = uv.new_pipe()
  local opened = pcall(function()
    pipe:open(fds.read)
  end)
  if not opened then
    pcall(function()
      pipe:close()
    end)
    return nil
  end
  -- The write end stays open for the lifetime of the process: rust borrows it
  -- and must never close it (a closed descriptor could be reused for something
  -- else while the worker still writes to it).
  return { pipe = pipe, write_fd = fds.write }
end

local notifier = create_notifier()

-- create matcher object
local matcher = filterer.threaded_matcher(notifier and notifier.write_fd or nil)

-- Diagnostics: "pipe" when completions are pushed to us, "timer" when they are
-- polled for (only when the pipe could not be created).
sylph.filter_transport = notifier and "pipe" or "timer"
-- Diagnostics: how many batches of candidate lines have been handed to the
-- matcher (see config.filter_feed_batch).
sylph.filter_feed_batches = 0

local POLL_INTERVAL_MS = 10
local DEFAULT_FEED_BATCH = 1500
local poll_timer = uv.new_timer()
local active_poll -- the poll that owns result delivery right now

local function stop_poll(poll)
  if active_poll ~= poll then
    -- a newer query has taken over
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

-- Takes whatever the matcher has for the active query. Results are drained
-- completely: one notification byte can cover several published results, and a
-- full pipe coalesces further notifications.
local function check_poll(poll)
  if active_poll ~= poll then
    return
  end
  local res, err = matcher:get_result(poll.command_num)
  if err ~= nil then
    stop_poll(poll)
    -- "expired command" only means the result belonged to a newer query, which
    -- is the normal supersede path. Anything else (e.g. a dead worker) is a
    -- real error.
    if not tostring(err):find("expired command", 1, true) then
      sylph.print_err(err)
    end
    return
  end
  if res == nil then
    return -- not finished yet
  end
  stop_poll(poll)
  deliver(poll, res)
end

-- Runs on the main loop, either scheduled from the pipe reader or from the
-- fallback timer.
local function drain()
  if active_poll ~= nil then
    check_poll(active_poll)
  end
end

if notifier ~= nil then
  notifier.pipe:read_start(function(err)
    if err ~= nil then
      return
    end
    -- libuv callback: hop to the main loop before doing anything else
    vim.schedule(drain)
  end)
end

local function start_poll(poll)
  active_poll = poll
  if notifier == nil then
    poll_timer:start(POLL_INTERVAL_MS, POLL_INTERVAL_MS, vim.schedule_wrap(drain))
  end
  -- a result that is already available should not wait for a wakeup
  vim.schedule(drain)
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

  -- Every command below is tagged with this query's id: the worker drops
  -- commands belonging to a query that has been superseded, so a late provider
  -- cannot feed lines into (or finish) a newer query.
  local self = {
    lines = {},
    command_num = command_num,
    callback = callback,
    closed = false,
    -- candidate lines not yet converted to rust values, and how far we got
    queue = {},
    head = 1,
  }

  local function batch_size()
    return math.max(tonumber(sylph.config.filter_feed_batch) or DEFAULT_FEED_BATCH, 1)
  end

  -- Converts queued lines to rust values in bounded batches, handing the main
  -- loop back in between. A refilter of 10^5 stored lines would otherwise be
  -- one long synchronous conversion that blocks input.
  local function pump(state)
    if state.closed or state.done_sent then
      return
    end

    if state.head <= #state.queue then
      local limit = math.min(state.head + batch_size() - 1, #state.queue)
      local batch = {}
      for i = state.head, limit do
        batch[#batch + 1] = state.queue[i]
      end
      state.head = limit + 1
      matcher:feed(state.command_num, batch)
      sylph.filter_feed_batches = sylph.filter_feed_batches + 1

      if state.head <= #state.queue then
        -- More to do. Hand control back to the event loop between batches:
        -- vim.schedule() only appends to neovim's fast event queue, which is
        -- drained in one go, so chaining scheduled callbacks would still keep
        -- timers, redraws and input waiting until every line was converted
        -- (noticeable on the first run in a large repository). A zero-delay
        -- timer returns to libuv and lets those run first.
        vim.defer_fn(function()
          pump(state)
        end, 0)
        return
      end
      state.queue = {}
      state.head = 1
    end

    -- done is only sent once every line has reached the matcher, otherwise the
    -- result would be computed from a partial input
    if state.done_requested then
      state.done_sent = true
      matcher:done(state.command_num)

      local poll = {
        command_num = state.command_num,
        callback = state.callback,
        lines = state.lines,
      }
      state.poll = poll
      start_poll(poll)
    end
  end

  function self.feed(_, lines)
    if self.closed or self.done_requested then
      return
    end
    vim.list_extend(self.lines, lines)
    for _, line in ipairs(lines) do
      self.queue[#self.queue + 1] = line
    end
    pump(self)
  end

  function self.done()
    if self.closed or self.done_requested then
      return
    end
    self.done_requested = true
    pump(self)
  end

  function self.exit()
    if self.poll ~= nil then
      stop_poll(self.poll)
      self.poll = nil
    end
    if self.closed then
      return
    end
    self.closed = true
    -- let the worker abandon the query instead of finishing it
    matcher:cancel(command_num)
  end

  return self
end

local function on_selected(line)
  matcher:update(line.location.path)
end

sylph:register_filter("rust", { handler = handler, on_selected = on_selected })
