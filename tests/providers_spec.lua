local H = require("sylph_helpers")

local function fake_matcher()
  local m = { lines = {}, feeds = 0, dones = 0 }
  function m:feed(lines)
    m.feeds = m.feeds + 1
    for _, l in ipairs(lines or {}) do
      m.lines[#m.lines + 1] = l
    end
  end
  function m:done()
    m.dones = m.dones + 1
  end
  return m
end

local function identity(window, x)
  return { line = x, location = { path = x } }
end

H.describe("process provider", function()
  H.it("streams command output and finishes", function()
    local sylph = H.sylph()
    local handler = sylph:process("sh", { "-c", "printf 'alpha\\nbeta\\n'" }, identity)
    local matcher = fake_matcher()
    local finished
    local cancel = handler({ launched_from_name = "" }, "", matcher, function(lines)
      finished = lines
    end)

    H.wait(function()
      return finished ~= nil
    end, 3000, "provider to finish")

    H.eq({ "alpha", "beta" }, vim.tbl_map(function(l)
      return l.line
    end, matcher.lines))
    H.eq(1, matcher.dones)
    H.eq(2, #finished)
    cancel()
  end)

  H.it("feeds results as they arrive instead of waiting for exit", function()
    local sylph = H.sylph()
    local handler = sylph:process("sh", { "-c", "printf 'one\\n'; sleep 0.15; printf 'two\\n'" }, identity)
    local matcher = fake_matcher()
    local finished
    handler({ launched_from_name = "" }, "", matcher, function(lines)
      finished = lines
    end)

    H.wait(function()
      return #matcher.lines == 1
    end, 2000, "first line to be fed")
    H.falsy(finished, "provider finished before the process exited")

    H.wait(function()
      return finished ~= nil
    end, 3000, "provider to finish")
    H.eq({ "one", "two" }, vim.tbl_map(function(l)
      return l.line
    end, matcher.lines))
    H.ok(matcher.feeds >= 2, "results were fed incrementally")
  end)

  H.it("applies the postprocess function and drops nil results", function()
    local sylph = H.sylph()
    local handler = sylph:process("sh", { "-c", "printf 'keep\\ndrop\\nkeep2\\n'" }, function(_, line)
      if line == "drop" then
        return nil
      end
      return { line = line:upper(), location = { path = line } }
    end)
    local matcher = fake_matcher()
    local finished
    handler({ launched_from_name = "" }, "", matcher, function(lines)
      finished = lines
    end)
    H.wait(function()
      return finished ~= nil
    end, 3000)
    H.eq({ "KEEP", "KEEP2" }, vim.tbl_map(function(l)
      return l.line
    end, matcher.lines))
  end)

  H.it("reassembles lines split across reads, strips CRLF and flushes a trailing partial line", function()
    local sylph = H.sylph()
    local handler = sylph:process(
      "sh",
      { "-c", "printf 'alp'; sleep 0.15; printf 'ha\\r\\n'; printf 'beta'" },
      identity
    )
    local matcher = fake_matcher()
    local finished
    handler({ launched_from_name = "" }, "", matcher, function(lines)
      finished = lines
    end)
    H.wait(function()
      return finished ~= nil
    end, 3000, "provider to finish")
    H.eq({ "alpha", "beta" }, vim.tbl_map(function(l)
      return l.line
    end, matcher.lines))
  end)

  H.it("reports a non-zero exit code and does not finish", function()
    local sylph = H.sylph()
    local errors = {}
    H.stub(sylph, "print_err", function(fmt, ...)
      errors[#errors + 1] = select("#", ...) > 0 and string.format(fmt, ...) or fmt
    end)
    local handler = sylph:process("sh", { "-c", "printf 'boom\\n' >&2; exit 3" }, identity)
    local matcher = fake_matcher()
    local finished = false
    handler({ launched_from_name = "" }, "", matcher, function()
      finished = true
    end)

    H.wait(function()
      return #errors > 0
    end, 3000, "an error to be reported")
    H.settle(100)
    H.falsy(finished, "a failed command must not report results")
    H.ok(#errors > 0, "an error was reported")
  end)

  H.it("reports a missing executable instead of hanging", function()
    local sylph = H.sylph()
    local errors = {}
    H.stub(sylph, "print_err", function(fmt, ...)
      errors[#errors + 1] = select("#", ...) > 0 and string.format(fmt, ...) or fmt
    end)
    local handler = sylph:process("sylph-no-such-binary-xyz", {}, identity)
    local matcher = fake_matcher()
    local finished
    H.no_error(function()
      handler({ launched_from_name = "" }, "", matcher, function(lines)
        finished = lines
      end)
    end, "spawn failure does not throw")
    H.wait(function()
      return #errors > 0
    end, 500, "an error to be reported")
    -- finishing (with no results) keeps the ui from waiting forever
    H.ok(finished ~= nil, "provider finishes after a spawn failure")
    H.eq({}, finished)
    H.eq(1, matcher.dones)
    H.eq(0, #matcher.lines)
  end)

  H.it("cancel stops the process and suppresses results", function()
    local sylph = H.sylph()
    local handler = sylph:process("sh", { "-c", "sleep 5; printf 'late\\n'" }, identity)
    local matcher = fake_matcher()
    local finished = false
    local cancel = handler({ launched_from_name = "" }, "", matcher, function()
      finished = true
    end)

    H.no_error(cancel, "cancel does not throw")
    H.settle(200)
    H.falsy(finished, "cancelled provider must not report results")
  end)
end)

H.describe("files provider", function()
  H.it("lists the files in the current directory with fd", function()
    if vim.fn.executable("fd") == 0 then
      H.skip("fd is not installed")
    end
    local dir = H.tmpdir_for("files")
    vim.fn.writefile({ "one" }, dir .. "/one.txt")
    vim.fn.writefile({ "two" }, dir .. "/two.txt")
    local sylph = H.sylph()
    H.with_cwd(dir, function()
      sylph:init("files", "rust")
      H.wait(function()
        return sylph.window.lines and #sylph.window.lines > 0
      end, 5000, "file results")
      local names = vim.tbl_map(function(l)
        return l.line
      end, sylph.window.lines)
      table.sort(names)
      H.eq({ "one.txt", "two.txt" }, names)
    end)
  end)
end)

H.describe("grep provider", function()
  H.it("finds matches in the current directory with rg", function()
    if vim.fn.executable("rg") == 0 then
      H.skip("rg is not installed")
    end
    local dir = H.tmpdir_for("grep")
    vim.fn.writefile({ "alpha needle", "beta" }, dir .. "/a.txt")
    vim.fn.writefile({ "gamma", "needle here" }, dir .. "/b.txt")
    local sylph = H.sylph()
    H.with_cwd(dir, function()
      sylph:init("grep", "rust")
      vim.api.nvim_buf_set_lines(sylph.window.inp, 0, 1, false, { "needle" })
      H.wait(function()
        return sylph.window.lines and #sylph.window.lines > 0
      end, 5000, "grep results")

      local found = vim.tbl_map(function(l)
        return l.line
      end, sylph.window.lines)
      table.sort(found)
      H.eq({ "a.txt:alpha needle", "b.txt:needle here" }, found)

      local by_path = {}
      for _, l in ipairs(sylph.window.lines) do
        by_path[l.location.path] = l.location
      end
      H.eq({ path = "a.txt", row = "1", col = "7" }, by_path["a.txt"])
      H.eq({ path = "b.txt", row = "2", col = "1" }, by_path["b.txt"])
    end)
  end)
end)

H.describe("lsp provider", function()
  -- The provider must use the buffer-aware, method-style neovim lsp api and
  -- fan the results of all clients into a single list.
  local function stub_lsp(results, clients)
    local calls = {}
    local cancelled = 0
    H.stub(vim.lsp, "get_clients", function()
      return clients or { { id = 1, name = "fake" } }
    end)
    H.stub(vim.lsp, "buf_request_all", function(bufnr, method, params, callback)
      calls[#calls + 1] = { bufnr = bufnr, method = method, params = params }
      -- the real callback is asynchronous
      vim.schedule(function()
        callback(results)
      end)
      return function()
        cancelled = cancelled + 1
      end
    end)
    return calls, function()
      return cancelled
    end
  end

  local function symbol(name, path, line, character, cwd)
    return {
      name = name,
      location = {
        uri = vim.uri_from_fname(cwd .. "/" .. path),
        range = { start = { line = line, character = character } },
      },
    }
  end

  local function run_lsp_provider(query)
    local sylph = H.sylph()
    sylph:init("lsp", "rust")
    local window = sylph.window
    vim.api.nvim_buf_set_lines(window.inp, 0, 1, false, { query })
    H.wait(function()
      return window.stored_lines ~= nil
    end, 3000, "lsp results")
    return window
  end

  H.it("feeds one formatted line per symbol from every client", function()
    local cwd = vim.fn.getcwd()
    local calls, cancelled = stub_lsp({
      [1] = { result = { symbol("sym", "lua/foo.lua", 5, 2, cwd) } },
      [2] = { result = { symbol("other", "lua/bar.lua", 0, 0, cwd) } },
    })

    local window = run_lsp_provider("sym")

    H.eq(1, #calls)
    H.eq("workspace/symbol", calls[1].method)
    H.eq({ query = "sym" }, calls[1].params)
    H.eq(window.launched_from, calls[1].bufnr, "requests use the buffer sylph was launched from")

    local locations = {}
    for _, l in ipairs(window.stored_lines) do
      locations[l.line] = l.location
    end
    H.eq({ path = "lua/foo.lua", col = 3, row = 6 }, locations["lua/foo.lua:6:3: sym"])
    H.eq({ path = "lua/bar.lua", col = 1, row = 1 }, locations["lua/bar.lua:1:1: other"])

    -- the cancel function returned by buf_request_all is used to stop the
    -- provider when the window closes
    H.eq("function", type(window.provider_stop))
    H.eq(0, cancelled())
    window.provider_stop()
    H.eq(1, cancelled())
  end)

  H.it("reports per-client errors but keeps the other results", function()
    local sylph = H.sylph()
    local errors = {}
    H.stub(sylph, "print_err", function(fmt, ...)
      errors[#errors + 1] = select("#", ...) > 0 and string.format(fmt, ...) or fmt
    end)
    local cwd = vim.fn.getcwd()
    stub_lsp({
      [1] = { err = "client exploded" },
      [2] = { result = { symbol("ok", "x.lua", 0, 0, cwd) } },
    })

    local window = run_lsp_provider("q")

    H.eq(1, #window.stored_lines)
    H.eq("x.lua:1:1: ok", window.stored_lines[1].line)
    H.ok(#errors == 1, "one lsp error was reported")
    H.matches(errors[1], "client exploded")
  end)

  H.it("reports and returns a no-op when no clients are running", function()
    local sylph = H.sylph()
    local errors = {}
    H.stub(sylph, "print_err", function(fmt, ...)
      errors[#errors + 1] = select("#", ...) > 0 and string.format(fmt, ...) or fmt
    end)
    H.stub(vim.lsp, "get_clients", function()
      return {}
    end)
    H.stub(vim.lsp, "buf_request_all", function()
      error("buf_request_all must not be called without clients")
    end)

    sylph:init("lsp", "rust")
    vim.api.nvim_buf_set_lines(sylph.window.inp, 0, 1, false, { "q" })
    H.wait(function()
      return #errors > 0
    end, 2000, "error to be reported")

    H.matches(errors[1], "no running LSP clients")
    H.eq("function", type(sylph.window.provider_stop), "close can still tear the provider down")
  end)
end)
