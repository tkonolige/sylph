-- Providers for lsp, grep, and files
--
-- The handler for each provider takes a window, query, matcher, and finished function.
-- Call `matcher:feed(lines)` to incrementally provide lines to the filter/matcher.
-- Call `matcher:done()` and `finished(lines)` when all lines have been collected.
-- Provider for the built in neovim lsp server
local function lsp_handle(window, query, matcher, finished)
  local clients = vim.lsp.get_active_clients()
  if #clients == 0 then
    sylph.print_err("There are currently no running LSP clients")
  end
  local num_requests = #clients

  local lines = {} -- We accumulate lines because there are multiple clients
  local function h(err, result, ctx, config)
    local cwd = vim.fn.getcwd()
    num_requests = num_requests - 1
    if err then
      sylph.print_err("LSP error: %s", err)
    else
      if result ~= nil then
        for _, x in ipairs(result) do
          local protocol, path = x.location.uri:gmatch("([a-z]+)://(.+)")()
          if string.sub(path, 1, cwd:len()) == cwd then
            path = string.sub(path, cwd:len() + 2)
          end
          local col = x.location.range.start.character + 1
          local row = x.location.range.start.line + 1
          lines[#lines + 1] = {
            line = string.format("%s:%d:%d: %s", path, row, col, x.name),
            location = {
              path = path,
              col = col,
              row = row,
            },
          }
        end
      end
    end
    if num_requests == 0 then
      matcher:feed(lines)
      matcher:done()
      finished(lines)
    end
  end

  local cancels = {}
  for _, lsp in ipairs(clients) do
    local status, id = lsp.request("workspace/symbol", { query = query }, h)
    if not status then
      sylph.print_err("LSP server %s has shut down", lsp.name)
    end
    cancels[#cancels + 1] = function()
      lsp.cancel_request(id)
    end
  end
  return function()
    for _, f in ipairs(cancels) do
      f()
    end
  end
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

    local cmd = vim.list_extend({ process_name }, args)
    cmd[#cmd + 1] = query

    local ok, proc = pcall(vim.system, cmd, {
      text = true,
      stdout = function(_, data)
        if data == nil then
          return
        end
        push(data)
        feed()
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
      flush()
      feed()
      if res.code ~= 0 then
        sylph.print_err("Command %s exited with code %s", process_name, res.code)
        return
      end
      matcher:done()
      finished(lines)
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
