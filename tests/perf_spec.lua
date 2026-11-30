local H = require("sylph_helpers")

-- Performance regression tests.
--
-- These run the real pipeline with large outputs and assert budgets rather than
-- exact timings. The numbers are deliberately loose so they hold on a slow or
-- loaded machine; every failure reports the measured value. The point is to
-- catch work that blocks the event loop: the first run in a large repository
-- used to freeze for 70-150ms at a time while provider output and candidate
-- lines were converted synchronously.
local MAX_LAG_MS = 60
local FIRST_RUN_BUDGET_MS = 5000
local REFILTER_BUDGET_MS = 3000

local uv = vim.uv or vim.loop

local function elapsed_ms(start)
  return (uv.hrtime() - start) / 1e6
end

-- Samples how long the main loop is unavailable while a test runs. Timers only
-- fire when the loop gets control back, so a delayed tick is visible as lag.
local function lag_probe()
  local probe = { max_lag = 0, samples = 0 }
  local last = uv.hrtime()
  local closed = false
  local timer = uv.new_timer()
  timer:start(1, 1, vim.schedule_wrap(function()
    local now = uv.hrtime()
    local lag = (now - last) / 1e6
    last = now
    probe.samples = probe.samples + 1
    if lag > probe.max_lag then
      probe.max_lag = lag
    end
  end))

  function probe:stop()
    if closed then
      return self.max_lag
    end
    closed = true
    timer:stop()
    timer:close()
    return self.max_lag
  end

  -- also stop when the test fails before reaching its own cleanup
  H.on_reset(function()
    probe:stop()
  end)
  return probe
end

local function require_streaming_tools()
  if vim.fn.executable("sh") == 0 or vim.fn.executable("awk") == 0 then
    H.skip("sh and awk are needed to generate large streams")
  end
end

-- `awk` because seq is not available everywhere (e.g. stock macos).
local function numbered_lines(n)
  return ("awk 'BEGIN { for (i = 1; i <= %d; i++) print \"file-\" i }'"):format(n)
end

local function identity_line(_, x)
  return { line = x, location = { path = x } }
end

local counter = 0
local function unique(prefix)
  counter = counter + 1
  return prefix .. "_" .. counter
end

-- Opens sylph with a provider that streams `n` numbered lines through the real
-- rust filter. Returns the window, the lag probe and the start timestamp.
local function open_streaming(n)
  local sylph = H.sylph()
  local name = unique("perf_provider")
  sylph:register_provider(name, {
    run_on_input = false,
    handler = sylph:process("sh", { "-c", numbered_lines(n) }, identity_line),
  })
  local probe = lag_probe()
  local start = uv.hrtime()
  sylph:init(name, "rust")
  return sylph.window, probe, start
end

local function wait_for_initial_results(window)
  H.wait(function()
    return window.stored_lines ~= nil and window.lines ~= nil and #window.lines > 0
  end, 15000, "initial results")
end

H.describe("performance", function()
  H.it("streams a large command's output without stalling the event loop", function()
    require_streaming_tools()
    local sylph = H.sylph()
    local n = 300000

    local matcher = { lines = {}, feeds = 0 }
    function matcher:feed(lines)
      matcher.feeds = matcher.feeds + 1
      for _, line in ipairs(lines or {}) do
        matcher.lines[#matcher.lines + 1] = line
      end
    end
    function matcher:done() end

    local probe = lag_probe()
    local finished
    local handler = sylph:process("sh", { "-c", numbered_lines(n) }, identity_line)
    handler({ launched_from_name = "" }, "", matcher, function(lines)
      finished = lines
    end)

    H.wait(function()
      return finished ~= nil
    end, 30000, "provider to finish")
    local max_lag = probe:stop()

    H.eq(n, #finished, "every line of output reaches the results")
    H.ok(probe.samples > 0, "the lag probe sampled the event loop")
    H.ok(max_lag < MAX_LAG_MS, ("the event loop stalled for %.1f ms"):format(max_lag))
  end)

  H.it("first run on a large result set draws results responsively", function()
    require_streaming_tools()
    local n = 100000
    local window, probe, start = open_streaming(n)
    wait_for_initial_results(window)
    local took = elapsed_ms(start)
    local max_lag = probe:stop()

    H.eq(n, #window.stored_lines, "the provider result set is complete")
    H.ok(
      took < FIRST_RUN_BUDGET_MS,
      ("first results took %.0f ms (budget %d ms)"):format(took, FIRST_RUN_BUDGET_MS)
    )
    H.ok(probe.samples > 0, "the lag probe sampled the event loop")
    H.ok(max_lag < MAX_LAG_MS, ("the event loop stalled for %.1f ms"):format(max_lag))
  end)

  H.it("refilters a large stored result set without stalling the event loop", function()
    require_streaming_tools()
    local n = 100000
    local window = open_streaming(n)
    wait_for_initial_results(window)

    local previous = window.lines
    local probe = lag_probe()
    local start = uv.hrtime()
    vim.api.nvim_buf_set_lines(window.inp, 0, 1, false, { "file-" .. n })
    H.wait(function()
      return window.lines ~= previous and window.lines[1] ~= nil
    end, 15000, "refiltered results")
    local took = elapsed_ms(start)
    local max_lag = probe:stop()

    H.eq("file-" .. n, window.lines[1].line, "the exact match is ranked first")
    H.ok(
      took < REFILTER_BUDGET_MS,
      ("refiltering took %.0f ms (budget %d ms)"):format(took, REFILTER_BUDGET_MS)
    )
    H.ok(probe.samples > 0, "the lag probe sampled the event loop")
    H.ok(max_lag < MAX_LAG_MS, ("the event loop stalled for %.1f ms"):format(max_lag))
  end)
end)
