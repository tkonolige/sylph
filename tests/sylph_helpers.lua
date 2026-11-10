-- Minimal test harness for sylph. No external dependencies: run with
--   make test
-- or
--   nvim --headless --noplugin -u NONE -l tests/run.lua
--
-- Tests are plain Lua functions that use the assertions below. Everything is
-- driven through Neovim itself so that buffers, windows, timers, libuv
-- callbacks and the real filter library are all exercised for real.

local H = {}

H.root = nil -- absolute path to the plugin root, set by run.lua
H.tmpdir = nil -- scratch directory used by individual specs

local tests = {}
local stack = {}
local restores = {}

local function fail(msg, level)
  error(msg, (level or 2) + 1)
end

local function full_name(name)
  if #stack == 0 then
    return name
  end
  return table.concat(stack, " / ") .. " / " .. name
end

function H.describe(name, fn)
  stack[#stack + 1] = name
  local ok, err = pcall(fn)
  stack[#stack] = nil
  if not ok then
    error(err, 0)
  end
end

function H.it(name, fn)
  tests[#tests + 1] = { name = full_name(name), fn = fn }
end

-- Test is expected to fail right now. Used to pin down known bugs; an xfail
-- that unexpectedly passes is reported as a failure so the marker gets
-- removed when the bug is fixed.
function H.xit(name, fn)
  tests[#tests + 1] = { name = full_name(name), fn = fn, expected_failure = true }
end

function H.skip(reason)
  error({ __skip = reason or "skipped" }, 0)
end

function H.tests()
  return tests
end

--------------------------------
-- Assertions
--------------------------------

function H.ok(cond, msg)
  if not cond then
    fail("expected a truthy value" .. (msg and (": " .. msg) or ""))
  end
end

function H.falsy(cond, msg)
  if cond then
    fail("expected a falsy value, got " .. vim.inspect(cond) .. (msg and (": " .. msg) or ""))
  end
end

function H.eq(actual, expected, msg)
  if not vim.deep_equal(actual, expected) then
    fail(
      (msg and (msg .. ": ") or "")
        .. "expected\n  "
        .. vim.inspect(expected)
        .. "\ngot\n  "
        .. vim.inspect(actual)
    )
  end
end

function H.neq(actual, unexpected, msg)
  if vim.deep_equal(actual, unexpected) then
    fail((msg and (msg .. ": ") or "") .. "did not expect " .. vim.inspect(unexpected))
  end
end

function H.matches(str, pat, msg)
  if type(str) ~= "string" or not str:find(pat) then
    fail((msg and (msg .. ": ") or "") .. "expected " .. vim.inspect(str) .. " to match " .. vim.inspect(pat))
  end
end

function H.contains(list, value, msg)
  for _, x in ipairs(list) do
    if vim.deep_equal(x, value) then
      return
    end
  end
  fail((msg and (msg .. ": ") or "") .. "expected " .. vim.inspect(list) .. " to contain " .. vim.inspect(value))
end

-- Asserts that fn raises an error, optionally matching a Lua pattern.
function H.errors(fn, pat, msg)
  local ok, err = pcall(fn)
  if ok then
    fail((msg and (msg .. ": ") or "") .. "expected an error")
  end
  err = tostring(err)
  if pat and not err:find(pat) then
    fail((msg and (msg .. ": ") or "") .. "expected error matching " .. vim.inspect(pat) .. ", got " .. vim.inspect(err))
  end
  return err
end

function H.no_error(fn, msg)
  local ok, err = pcall(fn)
  if not ok then
    fail((msg and (msg .. ": ") or "") .. "unexpected error: " .. tostring(err))
  end
  return err
end

--------------------------------
-- Async helpers
--------------------------------

-- Pumps the event loop until cond() is true. Returns true; fails on timeout.
function H.wait(cond, timeout, msg)
  local ok = vim.wait(timeout or 3000, cond, 5)
  if not ok then
    fail("timed out after " .. (timeout or 3000) .. "ms waiting for " .. (msg or "condition"))
  end
  return true
end

-- Pumps the event loop for at least `ms` milliseconds. Useful to assert that
-- something does *not* happen.
function H.settle(ms)
  vim.wait(ms or 100, function()
    return false
  end, 5)
end

--------------------------------
-- Stubbing
--------------------------------

-- Temporarily replaces tbl[key]; restored automatically by H.reset().
function H.stub(tbl, key, value)
  local had = rawget(tbl, key) ~= nil
  local old = rawget(tbl, key)
  rawset(tbl, key, value)
  restores[#restores + 1] = function()
    if had then
      rawset(tbl, key, old)
    else
      rawset(tbl, key, nil)
    end
  end
  return value
end

-- Registers a teardown callback, run by H.reset() after every test (even when
-- the test failed). Used for external processes and other resources that the
-- stub registry does not cover.
function H.on_reset(fn)
  restores[#restores + 1] = fn
end

--------------------------------
-- Accessors / fixtures
--------------------------------

local function uv()
  return vim.uv or vim.loop
end

-- Path of the compiled rust filter, or nil when it has not been built.
function H.filter_library()
  local soname = uv().os_uname().sysname == "Darwin" and "dylib" or "so"
  for _, path in ipairs({
    H.root .. "/rust/target/release/libfilter." .. soname,
    H.root .. "/lua/libfilter." .. soname,
  }) do
    if uv().fs_stat(path) then
      return path
    end
  end
  return nil
end

-- Requires the plugin. Skips the current test when the rust filter has not
-- been built (requiring sylph would otherwise try to download it).
function H.sylph()
  if not H.filter_library() then
    H.skip("libfilter not built (cargo build --release --lib in rust/)")
  end
  local ok, s = pcall(require, "sylph")
  if not ok then
    error("could not require sylph: " .. tostring(s), 2)
  end
  return s
end

-- Runs fn with Neovim's cwd set to dir, restoring it even when fn fails.
function H.with_cwd(dir, fn)
  local cwd = vim.fn.getcwd()
  vim.cmd.cd({ args = { dir } })
  local ok, err = pcall(fn)
  vim.cmd.cd({ args = { cwd } })
  if not ok then
    error(err, 0)
  end
end

function H.tmpdir_for(name)
  local dir = vim.fn.tempname() .. "-" .. name
  vim.fn.mkdir(dir, "p")
  H.tmpdir = dir
  return dir
end

-- Returns the buffer contents as a list of { string, "row" } style lines
-- trimmed of the trailing padding sylph adds.
function H.buf_text(buf)
  return vim.tbl_map(function(line)
    return (line:gsub("%s+$", ""))
  end, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
end

--------------------------------
-- Cleanup
--------------------------------

function H.reset()
  for i = #restores, 1, -1 do
    pcall(restores[i])
    restores[i] = nil
  end

  local s = rawget(_G, "sylph")
  if s then
    if s.window then
      pcall(function()
        s.window:close()
      end)
    end
    s.window = nil
    s.config = { num_lines = 10, debug = false, margin_side = 10, filter_feed_batch = 1500 }
  end

  if #vim.api.nvim_list_wins() > 1 then
    pcall(vim.cmd, "silent! only")
  end

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) then
      local name = vim.api.nvim_buf_get_name(buf)
      local scratch = name:find("__sylph", 1, true)
      local tmp = H.tmpdir and name:find(H.tmpdir, 1, true)
      if scratch or tmp then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
  end
end

return H
