local H = require("sylph_helpers")

local counter = 0
local function unique(prefix)
  counter = counter + 1
  return prefix .. "_" .. counter
end

local function sample_lines()
  return {
    { line = "alpha.txt", location = { path = "/tmp/alpha.txt" }, query_score = 1.0, frequency_score = 0.5, context_score = 0.25 },
    { line = "beta.txt", location = { path = "/tmp/beta.txt" }, query_score = 0.0, frequency_score = 0.0, context_score = 0.0 },
    { line = "gamma.txt", location = { path = "/tmp/gamma.txt" }, query_score = 0.0, frequency_score = 0.0, context_score = 0.0 },
  }
end

-- Provider that immediately hands over a fixed set of lines, like the files
-- and grep providers do once their process has finished.
local function static_provider(lines)
  local p = { run_on_input = false, calls = 0, queries = {} }
  p.handler = function(window, query, matcher, finished)
    p.calls = p.calls + 1
    p.queries[#p.queries + 1] = query
    matcher:feed(lines)
    matcher:done()
    finished(lines)
  end
  return p
end

-- Filter that passes everything through, but asynchronously like the real
-- rust filter.
local function pass_through_filter(on_selected)
  local f = { calls = {}, exits = 0 }
  f.handler = function(window, query, callback)
    f.calls[#f.calls + 1] = query
    local fed = {}
    return {
      feed = function(_, lines)
        for _, l in ipairs(lines) do
          fed[#fed + 1] = l
        end
      end,
      done = function()
        local lines = vim.deepcopy(fed)
        vim.schedule(function()
          callback(lines)
        end)
      end,
      exit = function()
        f.exits = f.exits + 1
      end,
    }
  end
  f.on_selected = on_selected
  return f
end

-- Registers a provider/filter pair under fresh names and opens sylph.
local function open(provider, filter)
  local sylph = H.sylph()
  local pname, fname = unique("provider"), unique("filter")
  provider = provider or static_provider(sample_lines())
  filter = filter or pass_through_filter()
  sylph:register_provider(pname, provider)
  sylph:register_filter(fname, filter)
  sylph:init(pname, fname)
  H.ok(sylph.window ~= nil, "window table was created")
  return sylph.window, sylph, provider, filter
end

local function buffer_lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

H.describe("window", function()
  H.it("creates a prompt input window and a results window", function()
    local w = open()
    H.ok(vim.api.nvim_win_is_valid(w.win), "results window is valid")
    H.ok(vim.api.nvim_win_is_valid(w.inp_win), "input window is valid")
    H.eq("prompt", vim.bo[w.inp].buftype)
    H.eq("sylph", vim.bo[w.inp].filetype)
    H.eq("sylph", vim.bo[w.buf].filetype)
    H.eq("wipe", vim.bo[w.buf].bufhidden)
    H.eq("wipe", vim.bo[w.inp].bufhidden)
    H.eq(w.inp_win, vim.api.nvim_get_current_win(), "input window is focused")
    H.eq("__sylph", vim.fn.fnamemodify(vim.api.nvim_buf_get_name(w.buf), ":t"))
    H.eq("__sylph_input", vim.fn.fnamemodify(vim.api.nvim_buf_get_name(w.inp), ":t"))

    local maps = {}
    for _, map in ipairs(vim.api.nvim_buf_get_keymap(w.inp, "i")) do
      maps[map.lhs] = map
    end
    for _, lhs in ipairs({ "<Esc>", "<CR>", "<C-J>", "<C-K>" }) do
      H.ok(maps[lhs] ~= nil, lhs .. " is mapped in the input buffer")
      H.ok(maps[lhs].callback ~= nil and maps[lhs].callback ~= 0, lhs .. " uses a lua callback")
    end
  end)

  H.it("draws provider results into the results buffer", function()
    local w = open()
    H.wait(function()
      return #buffer_lines(w.buf) == 3
    end, 2000, "three result lines")
    H.eq({ "alpha.txt", "beta.txt", "gamma.txt" }, H.buf_text(w.buf))
    H.eq(3, vim.api.nvim_win_get_height(w.win))
    H.eq(0, w.selected)
  end)

  H.it("draws results from a filter that calls back synchronously", function()
    local sync_filter = {
      handler = function(window, query, callback)
        return {
          feed = function() end,
          done = function()
            callback(vim.deepcopy(sample_lines()))
          end,
          exit = function() end,
        }
      end,
    }
    local w = open(static_provider(sample_lines()), sync_filter)
    H.wait(function()
      return #buffer_lines(w.buf) == 3
    end, 2000, "synchronous results")
    H.eq({ "alpha.txt", "beta.txt", "gamma.txt" }, H.buf_text(w.buf))
  end)

  H.it("respects config.num_lines", function()
    local sylph = H.sylph()
    sylph.config.num_lines = 2
    local w = open()
    H.wait(function()
      return #buffer_lines(w.buf) == 2
    end, 2000, "two result lines")
    H.eq({ "alpha.txt", "beta.txt" }, H.buf_text(w.buf))
    H.eq(2, vim.api.nvim_win_get_height(w.win))
  end)

  H.it("shows debug scores when configured", function()
    local sylph = H.sylph()
    sylph.config.debug = true
    local w = open()
    H.wait(function()
      return #buffer_lines(w.buf) == 3
    end, 2000, "three result lines")
    -- "<line> <query> <frequency> <context>"
    H.matches(H.buf_text(w.buf)[1], "^alpha%.txt +%d+%.%d +%d+%.%d +%d+%.%d$")
  end)

  local function marked_rows(w)
    local rows = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(w.buf, w.namespace, 0, -1, {})) do
      rows[mark[2]] = true
    end
    return rows
  end

  H.it("moves the selection, wraps around and highlights the selected line", function()
    local w = open()
    H.wait(function()
      return w.lines and #w.lines == 3
    end, 2000, "results")

    H.wait(function()
      return marked_rows(w)[0] == true
    end, 1000, "initial highlight")
    H.eq(1, #vim.api.nvim_buf_get_extmarks(w.buf, w.namespace, 0, -1, {}), "one highlight extmark")

    w:move(1)
    H.eq(1, w.selected)
    -- updated synchronously, so it never lags a frame behind the selection
    H.eq({ [1] = true }, marked_rows(w), "highlight follows the selection")
    H.eq(1, #vim.api.nvim_buf_get_extmarks(w.buf, w.namespace, 0, -1, {}), "the extmark is moved")

    w:move(1)
    H.eq(2, w.selected)
    w:move(1)
    H.eq(0, w.selected, "wraps forwards")
    w:move(-1)
    H.eq(2, w.selected, "wraps backwards")
    H.eq({ [2] = true }, marked_rows(w))
  end)

  H.it("only selects lines that are displayed", function()
    local sylph = H.sylph()
    sylph.config.num_lines = 2
    local w = open()
    H.wait(function()
      return #buffer_lines(w.buf) == 2
    end, 2000, "two result lines")
    H.eq({ "alpha.txt", "beta.txt" }, H.buf_text(w.buf))

    w:move(1)
    H.eq(1, w.selected)
    w:move(1)
    H.eq(0, w.selected, "wraps at the last displayed line, not the last stored line")
    H.no_error(function()
      w:move(-1)
    end)
    H.eq(1, w.selected)
  end)

  H.it("moving is a no-op when there are no results", function()
    local w = open(static_provider({}))
    H.settle(100)
    H.no_error(function()
      w:move(1)
    end, "moving without results does not error")
    H.eq(0, w.selected)
  end)

  H.it("keeps the query in sync and re-filters stored lines", function()
    local w, _, provider, filter = open()
    H.wait(function()
      return w.lines and #w.lines == 3
    end, 2000, "results")
    H.eq(1, provider.calls)
    H.eq(1, #filter.calls)

    vim.api.nvim_buf_set_lines(w.inp, 0, 1, false, { "beta" })
    H.eq("beta", w.query)
    H.wait(function()
      return #filter.calls == 2
    end, 1000, "filter to re-run")
    H.eq("beta", filter.calls[2])
    H.eq(1, provider.calls, "provider is not re-run for stored lines")
  end)

  H.it("debounces run_on_input providers", function()
    local provider = static_provider(sample_lines())
    provider.run_on_input = true
    local w, _ = open(provider)
    H.eq(0, provider.calls, "provider does not run on open")

    vim.api.nvim_buf_set_lines(w.inp, 0, 1, false, { "a" })
    H.wait(function()
      return provider.calls == 1
    end, 2000, "provider to run after the debounce delay")
    H.eq("a", provider.queries[1])

    -- two changes within the debounce window collapse into one run
    vim.api.nvim_buf_set_lines(w.inp, 0, 1, false, { "ab" })
    vim.api.nvim_buf_set_lines(w.inp, 0, 1, false, { "abc" })
    H.wait(function()
      return provider.calls == 2
    end, 2000, "debounced provider run")
    H.settle(250)
    H.eq(2, provider.calls, "rapid changes collapse into a single provider run")
    H.eq("abc", provider.queries[2])
  end)

  H.it("enter opens the selected location, positions the cursor and logs it", function()
    local dir = H.tmpdir_for("enter")
    local target = dir .. "/alpha.txt"
    local launched = dir .. "/launched.txt"
    vim.fn.writefile({ "one", "two", "three" }, target)
    vim.cmd.edit({ args = { launched } })
    local lines = {
      { line = "alpha.txt", location = { path = target, row = 2, col = 1 } },
      { line = "beta.txt", location = { path = dir .. "/beta.txt" } },
    }
    local selected
    local w, _, provider, filter = open(static_provider(lines), pass_through_filter(function(l)
      selected = l
    end))
    H.wait(function()
      return w.lines and #w.lines == 2
    end, 2000, "results")

    local log = vim.fn.expand("~/.cache/nvim/sylph.log")

    local window = H.sylph().window
    H.no_error(function()
      window:enter()
    end, "enter does not error")

    H.wait(function()
      return vim.fn.bufname() == target
    end, 2000, "target buffer to be opened")
    H.eq(2, vim.api.nvim_win_get_cursor(0)[1], "cursor is on the selected row")
    H.eq("alpha.txt", selected.line, "filter.on_selected was called")

    -- the log is written asynchronously, so wait for a complete record
    local entry
    H.wait(function()
      local raw = vim.fn.readfile(log)
      if #raw == 0 then
        return false
      end
      local ok, decoded = pcall(require("json").decode, raw[#raw])
      entry = ok and decoded or nil
      return entry ~= nil
    end, 2000, "selection to be logged")
    H.eq("alpha.txt", entry.selected.line)
    H.eq(2, #entry.lines)
    H.eq("", entry.query)
    H.eq(provider.name, entry.provider)
    H.eq(filter.name, entry.filter)
    H.eq(launched, entry.launched_from)
  end)

  H.it("opens paths containing spaces", function()
    local dir = H.tmpdir_for("spaces")
    local target = dir .. "/with space.txt"
    vim.fn.writefile({ "one", "two" }, target)
    local lines = { { line = "with space.txt", location = { path = target, row = 2, col = 1 } } }
    local w = open(static_provider(lines))
    H.wait(function()
      return w.lines and #w.lines == 1
    end, 2000, "results")

    local window = H.sylph().window
    H.no_error(function()
      window:enter()
    end, "enter does not error")
    H.wait(function()
      return vim.fn.bufname() == target
    end, 2000, "target buffer to be opened")
    H.eq(2, vim.api.nvim_win_get_cursor(0)[1])
  end)

  H.it("close_window closes both windows and wipes their buffers", function()
    local w, _, _, filter = open()
    H.wait(function()
      return w.lines and #w.lines == 3
    end, 2000, "results")
    local buf, inp, win, inp_win = w.buf, w.inp, w.win, w.inp_win

    H.no_error(function()
      H.sylph():close_window()
    end, "close does not error")
    H.falsy(vim.api.nvim_win_is_valid(win), "results window closed")
    H.falsy(vim.api.nvim_win_is_valid(inp_win), "input window closed")
    H.falsy(vim.api.nvim_buf_is_valid(buf), "results buffer wiped")
    H.falsy(vim.api.nvim_buf_is_valid(inp), "input buffer wiped")

    H.no_error(function()
      H.sylph():close_window()
    end, "closing twice does not error")
    H.eq(nil, H.sylph().window, "the window reference is cleared")
    H.eq(1, filter.exits, "the filter is torn down exactly once")
  end)

  H.it("closes automatically when the input window loses focus", function()
    local w = open()
    H.wait(function()
      return w.lines and #w.lines == 3
    end, 2000, "results")
    local win, inp_win = w.win, w.inp_win

    H.no_error(function()
      vim.api.nvim_set_current_win(win)
    end, "switching windows does not error")
    H.falsy(vim.api.nvim_win_is_valid(inp_win), "input window closed")
    H.falsy(vim.api.nvim_win_is_valid(win), "results window closed")
  end)

  H.it("reports unknown providers without opening a window", function()
    local sylph = H.sylph()
    sylph.window = nil
    local errors = {}
    H.stub(vim, "notify", function(msg, level)
      errors[#errors + 1] = { msg = msg, level = level }
    end)

    H.no_error(function()
      sylph:init("no-such-provider")
    end, "unknown provider does not throw")
    H.wait(function()
      return #errors == 1
    end, 1000, "error to be reported")
    H.matches(errors[1].msg, "provider no%-such%-provider not found")
    H.eq(vim.log.levels.ERROR, errors[1].level)
    H.eq(nil, sylph.window, "no window was created")
  end)

  H.it("reports unknown filters without opening a window", function()
    local sylph = H.sylph()
    sylph.window = nil
    local errors = {}
    H.stub(vim, "notify", function(msg, level)
      errors[#errors + 1] = { msg = msg, level = level }
    end)

    H.no_error(function()
      sylph:init("files", "no-such-filter")
    end, "unknown filter does not throw")
    H.wait(function()
      return #errors == 1
    end, 1000, "error to be reported")
    H.matches(errors[1].msg, "filter no%-such%-filter not found")
    H.eq(vim.log.levels.ERROR, errors[1].level)
    H.eq(nil, sylph.window, "no window was created")
  end)
end)
