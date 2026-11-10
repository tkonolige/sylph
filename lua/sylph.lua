sylph = {} -- not local so we can all into this module from viml callbacks

sylph.download = require("download")
sylph.timer = require("timer")
sylph.config = {
  num_lines = 10,
  debug = false,
  margin_side = 10,
  -- how many candidate lines are handed to the rust matcher per main loop
  -- iteration; larger values converge faster but block the ui for longer
  filter_feed_batch = 1500,
}

--------------------------------
-- Globals
--------------------------------
local providers = {}
local filters = {}

-- History log read by the rust filter for frequency scoring. The location is
-- deliberately fixed (not stdpath("cache")) so other tools can find it.
local output_file = vim.fn.expand("~/.cache/nvim/sylph.log")

local function print_err(fmt, ...)
  local err_msg = select("#", ...) == 0 and fmt or string.format(fmt, ...)
  vim.schedule(function()
    -- Close window first so error message is displayed afterwards
    sylph:close_window()
    vim.notify(string.format("Sylph error: %s", err_msg), vim.log.levels.ERROR)
  end)
end

sylph.print_err = print_err

--------------------------------
-- Window creation and handlers
--------------------------------

local default_filter = "rust"

-- Highlight group for the selected result. Users can override it.
vim.api.nvim_set_hl(0, "SylphSelection", { link = "StatusLine", default = true })

function sylph:init(provider_name, filter_name)
  vim.cmd.stopinsert()
  local provider = providers[provider_name]
  if provider == nil then
    print_err(
      "sylph: Error: provider %s not found. Available providers are %s",
      provider_name,
      vim.inspect(vim.tbl_keys(providers))
    )
    return
  end
  -- Use rust as the default filter
  if filter_name == nil then
    filter_name = default_filter
  end
  local filter = filters[filter_name]
  if filter == nil then
    print_err(
      "sylph: Error: filter %s not found. Available filters are %s",
      filter_name,
      vim.inspect(vim.tbl_keys(filters))
    )
    return
  end

  -- Window holds all information for the current fuzzy finder session
  local window = {
    provider = provider,
    filter = filter,
    launched_from = vim.api.nvim_get_current_buf(),
    launched_from_name = vim.fn.expand("%"),
    query = "",
    running_proc = nil,
    selected = 0,
    lines = {},
  }
  -- Ensure window.launched_from_name is a string
  if window.launched_from_name == nil then
    window.launched_from_name = ""
  end

  function window:create()
    self.inp = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(self.inp, "__sylph_input")
    self.buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(self.buf, "__sylph")

    -- Set the window size and location
    local current_height = vim.api.nvim_win_get_height(vim.api.nvim_get_current_win())
    local top = math.floor((current_height - 10) * 0.4)
    local current_width = vim.api.nvim_win_get_width(vim.api.nvim_get_current_win())
    self.width = math.min(math.max(80, current_width - sylph.config.margin_side * 2), 100)
    self.win = vim.api.nvim_open_win(
      self.buf,
      false,
      { relative = "win", row = top, col = sylph.config.margin_side, width = self.width, height = 1, style = "minimal" }
    )
    self.inp_win = vim.api.nvim_open_win(
      self.inp,
      true,
      { relative = "win", row = top - 1, col = sylph.config.margin_side, width = self.width, height = 1,
        style = "minimal" }
    )

    vim.bo[self.buf].filetype = "sylph"
    vim.bo[self.inp].filetype = "sylph"
    vim.bo[self.inp].buftype = "prompt"
    vim.bo[self.inp].bufhidden = "wipe"
    vim.bo[self.buf].bufhidden = "wipe"
    vim.fn.prompt_setprompt(self.inp, "")
    vim.cmd.startinsert({ bang = true })

    -- on_lines also reports programmatic buffer changes (tests, other
    -- plugins) in a single event, unlike TextChanged/TextChangedI.
    vim.api.nvim_buf_attach(self.inp, false, {
      on_lines = function()
        self:on_input()
      end,
    })

    local map_opts = { buffer = self.inp, nowait = true, silent = true }
    vim.keymap.set("i", "<Esc>", function()
      self:close()
    end, map_opts)
    vim.keymap.set("i", "<CR>", function()
      self:enter()
    end, map_opts)
    vim.keymap.set("i", "<C-J>", function()
      self:move(1)
    end, map_opts)
    vim.keymap.set("i", "<C-K>", function()
      self:move(-1)
    end, map_opts)

    -- Close when the input window loses focus, and leave the user in normal
    -- mode afterwards. The group makes these autocmds removable and keeps
    -- them from piling up when sylph is opened repeatedly.
    self.augroup = vim.api.nvim_create_augroup("Sylph" .. self.inp, { clear = true })
    vim.api.nvim_create_autocmd("WinLeave", {
      group = self.augroup,
      buffer = self.inp,
      once = true,
      callback = function()
        sylph:close_window()
        vim.cmd.stopinsert()
      end,
    })

    -- run initial provider
    if not self.provider.run_on_input then
      sylph.timer.start("all")
      self:run_provider()
    end
  end

  -- Stops the filter and provider that are currently running.
  function window:stop_running()
    if self.provider_stop ~= nil then
      self.provider_stop()
      self.provider_stop = nil
    end
    if self.filter_stop ~= nil then
      self.filter_stop()
      self.filter_stop = nil
    end
  end

  -- Runs the filter and provider for the current query. Results are only
  -- usable once the provider has finished, which is what stores the lines for
  -- later re-filtering.
  function window:run_provider()
    self:stop_running()
    -- Providers signal completion asynchronously. A provider that has been
    -- superseded must not overwrite the results the newest query stored.
    self.provider_generation = (self.provider_generation or 0) + 1
    local generation = self.provider_generation
    sylph.timer.start("provider")
    local matcher = self.filter.handler(self, self.query, function(matched_lines)
      self:lines_callback(matched_lines)
    end)
    self.filter_stop = function()
      matcher:exit()
    end
    self.provider_stop = self.provider.handler(self, self.query, matcher, function(lines)
      if self.closing or generation ~= self.provider_generation then
        return
      end
      sylph.timer.stop("provider")
      sylph.timer.statistic("provider", "time/line", function(t)
        return t / #lines
      end)
      sylph.timer.statistic("provider", "lines", function()
        return #lines
      end)
      if lines ~= nil then
        -- prevent the on input handler from filtering until the provider has
        -- produced something
        self.stored_lines = lines
        sylph.timer.start("filter")
      end
    end)
  end

  function window:on_input()
    if self.closing then
      return
    end
    sylph.timer.start("all")
    self.query = vim.api.nvim_buf_get_lines(self.inp, 0, 1, false)[1] or ""
    if self.provider.run_on_input then
      -- schedule query to run after 100ms
      if self.throttle ~= nil then
        self.throttle:stop()
        self.throttle:close()
        self.throttle = nil
      end
      self.throttle = vim.defer_fn(function()
        self.throttle = nil
        if self.closing then
          return
        end
        sylph.timer.start("all")
        self:run_provider()
      end, 100)
    elseif self.stored_lines ~= nil then
      -- only the query changed, so re-filter the lines we already have
      if self.filter_stop ~= nil then
        self.filter_stop()
        self.filter_stop = nil
      end
      sylph.timer.start("filter")
      local matcher = self.filter.handler(self, self.query, function(matched_lines)
        self:lines_callback(matched_lines)
      end)
      self.filter_stop = function()
        matcher:exit()
      end
      matcher:feed(self.stored_lines)
      matcher:done()
    end
  end

  function window:lines_callback(matched_lines)
    sylph.timer.stop("filter")
    if self.closing then
      return
    end
    -- sylph.timer.statistic("filter", "time/line", function(t) return t/#self.stored_lines end)
    self:draw(matched_lines)
  end

  -- Appends the selection to the history log (one json object per line) that
  -- the rust filter reads for frequency scoring.
  function window:write_selected(selected)
    local record = vim.json.encode({
      lines = self.stored_lines,
      launched_from = self.launched_from_name,
      selected = selected,
      provider = self.provider.name,
      filter = self.filter.name,
      query = self.query,
    })
    local ok, err = pcall(vim.fn.writefile, { record }, output_file, "a")
    if not ok then
      print_err("Could not append to %s: %s", output_file, err)
    end
  end

  function window:draw(lines)
    if lines ~= nil and not self.closing then
      sylph.timer.start("draw")
      self.lines = lines
      self.selected = 0
      -- TODO: move to config
      local num_lines = math.min(sylph.config.num_lines, #lines)
      local format = function(x)
        local width_left = math.max(self.width - (sylph.config.debug and 18 or 0), 0)
        -- Manual pad string because format cannot handle long string formats
        local s
        if x.line:len() > width_left then
          s = x.line:sub(-width_left, -1)
        else
          s = x.line .. string.rep(" ", width_left - x.line:len())
        end
        if sylph.config.debug then
          return string.format("%s %5.1f %5.1f %5.1f", s, x.query_score, x.frequency_score, x.context_score)
        else
          return s
        end
      end
      local formatted = {}
      for i = 1, num_lines do
        formatted[i] = format(lines[i])
      end
      vim.schedule(function()
        if self.closing or self.buf == -1 or not vim.api.nvim_buf_is_valid(self.buf) then
          return
        end
        vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, formatted)
        vim.api.nvim_win_set_height(self.win, num_lines)
        self:update_highlights()
        sylph.timer.stop("draw")
        sylph.timer.stop("all")
      end)
    end
  end

  window.namespace = vim.api.nvim_create_namespace("sylph")

  -- Moves the highlight extmark onto the selected line. Called directly from
  -- keymap callbacks and from inside draw()'s scheduled callback, so it must
  -- stay synchronous: updating it lazily would make the highlight lag one
  -- event loop iteration behind the selection.
  function window:update_highlights()
    if self.closing or self.buf == -1 or not vim.api.nvim_buf_is_valid(self.buf) then
      return
    end
    self.selection_mark = vim.api.nvim_buf_set_extmark(self.buf, self.namespace, self.selected, 0, {
      id = self.selection_mark,
      line_hl_group = "SylphSelection",
    })
  end

  function window:move(dir)
    -- only lines that are actually drawn can be selected
    local shown = math.min(#self.lines, sylph.config.num_lines)
    if shown == 0 then
      return
    end
    self.selected = (self.selected + dir) % shown
    self:update_highlights()
  end

  function window:enter()
    local line = self.lines[self.selected + 1]
    if line == nil then
      return
    end
    -- selected is 0-indexed
    self:write_selected(line)
    if self.filter.on_selected ~= nil then
      self.filter.on_selected(line)
    end
    local loc = line.location
    self:close()

    vim.schedule(function()
      -- bufadd/bufload avoid building a `:edit`/`:buffer` command string, so
      -- paths with spaces or cmdline metacharacters work as-is
      local buf = vim.fn.bufadd(loc.path)
      vim.fn.bufload(buf)
      vim.api.nvim_win_set_buf(0, buf)
      if loc.row ~= nil then
        local row = math.min(math.max(loc.row, 1), vim.api.nvim_buf_line_count(buf))
        vim.api.nvim_win_set_cursor(0, { row, math.max((loc.col or 1) - 1, 0) })
        -- center cursor in window
        vim.cmd.normal({ args = { "zz" }, bang = true })
      end
    end)
  end

  function window:close()
    if self.closing then
      return
    end
    self.closing = true

    -- stop anything that could still call back into this window
    self:stop_running()
    if self.throttle ~= nil then
      self.throttle:stop()
      self.throttle:close()
      self.throttle = nil
    end
    if self.augroup ~= nil then
      vim.api.nvim_clear_autocmds({ group = self.augroup })
    end

    for _, win in ipairs({ self.win, self.inp_win }) do
      if win ~= nil and win ~= -1 and vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_win_close(win, true)
      end
    end
    self.win = -1
    self.inp_win = -1
    self.buf = -1
    self.inp = -1
    if sylph.window == self then
      sylph.window = nil
    end
  end

  window:create()

  sylph.window = window
end

function sylph:close_window()
  if sylph.window ~= nil then
    sylph.window:close()
  end
end

function sylph:register_provider(name, initializer)
  if providers[name] ~= nil then
    print_err("sylph: Error: provider with name %s already exists", name)
  else
    providers[name] = initializer
    providers[name].name = name
  end
end

function sylph:register_filter(name, initializer)
  if filters[name] ~= nil then
    print_err("sylph: Error: filter with name %s already exists", name)
  else
    filters[name] = initializer
    filters[name].name = name
  end
end

require("rustfilter")
require("providers")

-- Let the user know that sylph has been initialized
vim.api.nvim_exec_autocmds("User", { pattern = "SylphStarted" })

return sylph
