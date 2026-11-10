local H = require("sylph_helpers")

-- End to end tests: everything here drives a *separate* neovim process.
--
-- The child loads the plugin the way a user does (runtimepath + plugin/sylph.vim,
-- which defines :Sylph), keys are injected with nvim_input so mappings, insert
-- mode and prompt buffers behave as they do interactively, and the resulting
-- editor state is inspected over RPC. This is the only place that covers the
-- vimscript entry point, real keystrokes and the process boundary; the other
-- specs talk to the lua modules directly.

local RESULTS = [[
  local out = {}
  for _, l in ipairs(vim.api.nvim_buf_get_lines(sylph.window.buf, 0, -1, false)) do
    out[#out + 1] = (l:gsub("%s+$", ""))
  end
  return out
]]

--- Starts a child neovim with sylph on its runtimepath and returns a handle.
local function child_nvim()
  local sock = vim.fn.tempname() .. ".sock"
  local pid = vim.fn.jobstart({
    vim.v.progpath,
    "--headless",
    "-u",
    "NONE",
    "-i",
    "NONE",
    "--listen",
    sock,
    "--cmd",
    "set rtp^=" .. H.root,
    "--cmd",
    "runtime! plugin/sylph.vim",
  })
  if pid <= 0 then
    error("could not start the child neovim: " .. vim.inspect(pid))
  end

  local chan
  local stopped = false

  local child = { pid = pid, sock = sock }

  local function stop()
    if stopped then
      return
    end
    stopped = true
    if chan ~= nil then
      pcall(vim.rpcrequest, chan, "nvim_command", "qa!")
      pcall(vim.fn.chanclose, chan)
    end
    pcall(vim.fn.jobwait, { pid }, 2000)
    pcall(vim.fn.jobstop, pid)
    pcall(vim.fn.delete, sock)
  end
  H.on_reset(stop)

  child.connected = vim.wait(15000, function()
    local ok, c = pcall(vim.fn.sockconnect, "pipe", sock, { rpc = true })
    if not ok or c == 0 then
      return false
    end
    chan = c
    return pcall(vim.rpcrequest, c, "nvim_eval", "1")
  end, 25)

  function child.request(method, ...)
    return vim.rpcrequest(chan, method, ...)
  end

  function child.eval(code)
    return vim.rpcrequest(chan, "nvim_exec_lua", code, {})
  end

  function child.input(keys)
    vim.rpcrequest(chan, "nvim_input", keys)
  end

  function child.command(cmd)
    vim.rpcrequest(chan, "nvim_command", cmd)
  end

  local function diagnostic(fn)
    local ok, res = pcall(fn)
    if not ok then
      return "error: " .. tostring(res)
    end
    return vim.inspect(res)
  end

  --- Waits until `code` evaluates to a truthy value in the child.
  function child.wait_for(code, label, timeout)
    local last_error
    local ok = vim.wait(timeout or 8000, function()
      local success, res = pcall(child.eval, code)
      if not success then
        last_error = res
        return false
      end
      return res or false
    end, 25)
    if not ok then
      error(("timed out waiting for %s\nerror: %s\nwindows: %s\nmode: %s\nbuf: %s\nquery: %s"):format(
        label,
        tostring(last_error),
        diagnostic(function()
          return child.eval("return #vim.api.nvim_list_wins()")
        end),
        diagnostic(function()
          return child.request("nvim_get_mode")
        end),
        diagnostic(function()
          return child.eval("return vim.fn.bufname()")
        end),
        diagnostic(function()
          return child.eval("return sylph.window and sylph.window.query or nil")
        end)
      ))
    end
    return ok
  end

  function child.close()
    stop()
  end

  return child
end

--- Creates a project directory with two files and opens `main.lua`.
local function project()
  local dir = H.tmpdir_for("e2e")
  vim.fn.writefile({ "local alpha = 1", "local needle_here = 2", "local gamma = 3" }, dir .. "/main.lua")
  vim.fn.writefile({ "local delta = 4" }, dir .. "/other.lua")
  -- the child resolves relative buffer names against its cwd
  return vim.fn.resolve(dir)
end

--- Reads the history log, which the plugin creates on the first selection.
local function read_log(path)
  if vim.fn.filereadable(path) == 0 then
    return {}
  end
  return vim.fn.readfile(path)
end

local function start_in(dir)
  local child = child_nvim()
  H.ok(child.connected, "child neovim connected")
  child.request("nvim_set_current_dir", dir)
  child.command("edit main.lua")
  return child
end

H.describe("end to end", function()
  H.it("filters with the files provider and opens the selection", function()
    if vim.fn.executable("fd") == 0 then
      H.skip("fd is not installed")
    end
    local dir = project()
    local child = start_in(dir)

    local log = vim.fn.expand("~/.cache/nvim/sylph.log")
    local records_before = #read_log(log)

    -- the :Sylph command comes from plugin/sylph.vim
    H.eq(2, child.eval("return vim.fn.exists(':Sylph')"), "the :Sylph command is defined")
    child.input(":Sylph files\r")

    child.wait_for("return #vim.api.nvim_list_wins() == 3", "input and results windows")
    H.eq("i", child.eval("return vim.api.nvim_get_mode().mode"), "the prompt is focused in insert mode")

    child.input("other")
    child.wait_for(
      "return sylph.window ~= nil and #vim.api.nvim_buf_get_lines(sylph.window.buf, 0, -1, false) > 0"
        .. " and vim.api.nvim_buf_get_lines(sylph.window.buf, 0, 1, false)[1]:find('other.lua') ~= nil",
      "filtered results"
    )
    H.eq({ "other.lua" }, child.eval(RESULTS), "the current file is filtered out of the results")
    H.eq("other", child.eval("return sylph.window.query"))

    child.input("\r")
    child.wait_for("return #vim.api.nvim_list_wins() == 1", "the sylph windows to close")

    H.eq(dir .. "/other.lua", child.eval([[return vim.fn.expand("%:p")]]), "the selection was opened")
    H.eq({ 1, 0 }, child.eval("return vim.api.nvim_win_get_cursor(0)"))

    -- the selection is appended to the history log the filter uses
    child.wait_for(
      ("return vim.fn.filereadable(%q) == 1 and #vim.fn.readfile(%q) > %d"):format(log, log, records_before),
      "the selection to be logged"
    )
    local raw = read_log(log)
    local record = vim.json.decode(raw[#raw])
    H.eq("other", record.query)
    H.eq("files", record.provider)
    H.eq("rust", record.filter)
    H.eq("other.lua", record.selected.line)
    H.eq("main.lua", record.launched_from)
    H.ok(#record.lines >= 1, "the log record contains the candidate lines")

    child.close()
  end)

  H.it("jumps to the matching row and column from the grep provider", function()
    if vim.fn.executable("rg") == 0 then
      H.skip("rg is not installed")
    end
    local dir = project()
    local child = start_in(dir)

    child.input(":Sylph grep\r")
    child.wait_for("return #vim.api.nvim_list_wins() == 3", "grep results window")
    child.input("needle")
    child.wait_for(
      "return sylph.window ~= nil and #vim.api.nvim_buf_get_lines(sylph.window.buf, 0, -1, false) > 0"
        .. " and vim.api.nvim_buf_get_lines(sylph.window.buf, 0, 1, false)[1]:find('needle') ~= nil",
      "grep results"
    )
    H.eq({ "main.lua:local needle_here = 2" }, child.eval(RESULTS))

    child.input("\r")
    child.wait_for("return #vim.api.nvim_list_wins() == 1", "the sylph windows to close")
    H.eq(dir .. "/main.lua", child.eval([[return vim.fn.expand("%:p")]]))
    -- rg reports the match at line 2, column 7 (1-based)
    H.eq({ 2, 6 }, child.eval("return vim.api.nvim_win_get_cursor(0)"), "cursor is on the match")

    child.close()
  end)

  H.it("esc closes the window and leaves normal mode", function()
    if vim.fn.executable("fd") == 0 then
      H.skip("fd is not installed")
    end
    local dir = project()
    local child = start_in(dir)

    child.input(":Sylph files\r")
    child.wait_for("return #vim.api.nvim_list_wins() == 3", "the sylph windows")
    child.input("\27")
    child.wait_for("return #vim.api.nvim_list_wins() == 1", "the sylph windows to close")

    H.eq("n", child.eval("return vim.api.nvim_get_mode().mode"), "back in normal mode")
    H.eq(true, child.eval("return sylph.window == nil"), "the window reference is cleared")
    H.eq("main.lua", child.eval("return vim.fn.bufname()"), "the original buffer is still current")

    child.close()
  end)
end)
