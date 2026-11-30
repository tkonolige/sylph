-- Providers for lsp, grep, and files
--
-- The handler for each provider takes a window, query, matcher, and finished function.
-- Call `matcher:feed(lines)` to incrementally provide lines to the filter/matcher.
-- Call `matcher:done()` and `finished(lines)` when all lines have been collected.

-- Formats a `workspace/symbol` result as "path:row:col: name", with the path
-- made relative to the working directory when it is inside it.
local function symbol_line(symbol, cwd)
  local path = vim.uri_to_fname(symbol.location.uri)
  if vim.startswith(path, cwd .. "/") then
    path = path:sub(#cwd + 2)
  end
  local start = symbol.location.range.start
  local col = start.character + 1
  local row = start.line + 1
  return {
    line = string.format("%s:%d:%d: %s", path, row, col, symbol.name),
    location = { path = path, col = col, row = row },
  }
end

-- Provider for the built in neovim lsp server
local function lsp_handle(window, query, matcher, finished)
  if #vim.lsp.get_clients() == 0 then
    sylph.print_err("There are currently no running LSP clients")
    return function() end
  end

  -- Use the buffer sylph was launched from, not the prompt buffer.
  local bufnr = window.launched_from
  if bufnr == nil or not vim.api.nvim_buf_is_valid(bufnr) then
    bufnr = 0
  end

  local cancel = vim.lsp.buf_request_all(bufnr, "workspace/symbol", { query = query }, function(results)
    local cwd = vim.uv.cwd() or vim.fn.getcwd()
    local lines = {}
    for _, res in pairs(results) do
      if res.err then
        sylph.print_err("LSP error: %s", res.err)
      end
      for _, symbol in ipairs(res.result or {}) do
        lines[#lines + 1] = symbol_line(symbol, cwd)
      end
    end
    matcher:feed(lines)
    matcher:done()
    finished(lines)
  end)

  return cancel or function() end
end
sylph:register_provider("lsp", { handler = lsp_handle, run_on_input = true })

-- Accumulates streamed chunks of text and calls on_line for every complete
-- line. A trailing partial line is held back until the rest of it arrives.
local function line_reader(on_line)
  local partial = ""
  local function push(chunk)
    local data = partial .. chunk
    local start = 1
    while true do
      local nl = data:find("\n", start, true)
      if nl == nil then
        break
      end
      local line = data:sub(start, nl - 1)
      if line:sub(-1) == "\r" then
        line = line:sub(1, -2)
      end
      on_line(line)
      start = nl + 1
    end
    partial = data:sub(start)
  end
  local function flush()
    if partial ~= "" then
      local line = partial
      partial = ""
      on_line(line)
    end
  end
  return push, flush
end

-- Helper to create a provider from the output of a terminal command.
-- Lines are postprocessed and fed to the matcher as they arrive, so results
-- show up while the command is still running.
function sylph:process(process_name, args, postprocess)
  return function(window, query, matcher, finished)
    local lines = {} -- all postprocessed lines, for the finished callback
    local pending = {} -- postprocessed lines not yet fed to the matcher
    local cancelled = false
    local exited = false
    local completed = false
    local exit_code

    -- Raw output waiting to be split into lines. libuv may hand several reads
    -- to the stdout callback in a single event loop iteration, so parsing the
    -- output there would block the loop for as long as the command keeps the
    -- pipe busy. On a large repository that is a visible stall when a provider
    -- first runs. Reads only enqueue their data; one chunk is parsed and fed
    -- per event loop turn below.
    local queue = {}
    local queue_head = 1
    local queue_tail = 0
    local scheduled = false

    local function feed()
      if #pending > 0 then
        matcher:feed(pending)
        vim.list_extend(lines, pending)
        pending = {}
      end
    end

    local push, flush = line_reader(function(line)
      local processed = postprocess(window, line)
      if processed ~= nil then
        pending[#pending + 1] = processed
      end
    end)

    local function finish()
      if cancelled or completed then
        return
      end
      completed = true
      flush()
      feed()
      if exit_code ~= 0 then
        sylph.print_err("Command %s exited with code %s", process_name, exit_code)
        return
      end
      matcher:done()
      finished(lines)
    end

    local step
    local function schedule()
      if scheduled or cancelled then
        return
      end
      scheduled = true
      -- vim.schedule() is not enough: neovim drains its fast event queue in
      -- one go, so chained callbacks would still block input and redraws.
      vim.defer_fn(step, 0)
    end

    step = function()
      scheduled = false
      if cancelled or completed then
        queue, queue_head, queue_tail = {}, 1, 0
        return
      end

      if queue_head <= queue_tail then
        local data = queue[queue_head]
        queue[queue_head] = nil
        queue_head = queue_head + 1
        push(data)
        feed()
        if queue_head > queue_tail then
          queue, queue_head, queue_tail = {}, 1, 0
        end
      end

      if queue_head <= queue_tail then
        schedule()
      elseif exited then
        finish()
      end
    end

    local cmd = vim.list_extend({ process_name }, args)
    cmd[#cmd + 1] = query

    local ok, proc = pcall(vim.system, cmd, {
      text = true,
      stdout = function(_, data)
        if data == nil or cancelled or completed then
          return
        end
        queue_tail = queue_tail + 1
        queue[queue_tail] = data
        schedule()
      end,
      stderr = function(_, data)
        if data ~= nil and data ~= "" then
          sylph.print_err("sylph: Error while running command: %s", data)
        end
      end,
    }, function(res)
      if cancelled or exited then
        return
      end
      exited = true
      exit_code = res.code
      -- Finish only once every queued chunk has been parsed, otherwise the
      -- results (and the store used for later refilters) would miss lines.
      if scheduled or queue_head <= queue_tail then
        schedule()
      else
        finish()
      end
    end)

    if not ok then
      -- vim.system throws synchronously when the command cannot be spawned
      sylph.print_err("sylph: Error running command %s: %s", process_name, proc)
      exited = true
      matcher:done()
      finished(lines)
      return function() end
    end

    return function()
      if cancelled or exited then
        return
      end
      cancelled = true
      queue, queue_head, queue_tail = {}, 1, 0
      pcall(function()
        proc:kill("sigterm")
      end)
    end
  end
end

sylph:register_provider("files", {
  handler = sylph:process("fd", { "-t", "f" }, function(window, x)
    -- filter out our current file
    if window.launched_from_name == x then
      return nil
    else
      return { location = { path = x }, line = x }
    end
  end),
  run_on_input = false,
})
sylph:register_provider("grep", {
  handler = sylph:process("rg", { "-n", "--column" }, function(window, line)
    local m = line:gmatch("[^:]+")
    local path = m()
    local row = m()
    local col = m()
    local line = m()
    if path == nil or row == nil or line == nil then
      return nil
    end
    return { location = { path = path, row = row, col = col }, line = path .. ":" .. line }
  end),
  run_on_input = true,
})
