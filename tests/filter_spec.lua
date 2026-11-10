local H = require("sylph_helpers")

-- Exercises the real rust filter through the full plugin pipeline. Skips when
-- the filter library has not been built.
local function sample_lines()
  return {
    { line = "alpha.txt", location = { path = "alpha.txt" } },
    { line = "beta.txt", location = { path = "beta.txt" } },
    { line = "gamma.txt", location = { path = "gamma.txt" } },
  }
end

local counter = 0
local function open_with_rust_filter()
  local sylph = H.sylph()
  counter = counter + 1
  local pname = "rust-test-provider-" .. counter
  local all = sample_lines()
  sylph:register_provider(pname, {
    run_on_input = false,
    handler = function(window, query, matcher, finished)
      matcher:feed(all)
      matcher:done()
      finished(all)
    end,
  })
  sylph:init(pname, "rust")
  return sylph.window
end

local function result_names(window)
  return vim.tbl_map(function(l)
    return l.line
  end, window.lines)
end

local function wait_for_results(window)
  H.wait(function()
    return window.lines and #window.lines > 0
  end, 3000, "initial results")
end

H.describe("filter transport", function()
  H.it("pushes completions through the notification pipe", function()
    local sylph = H.sylph()
    H.eq("pipe", sylph.filter_transport, "results are pushed instead of polled")
  end)
end)

H.describe("rust filter", function()
  H.it("returns all fed lines for an empty query", function()
    local window = open_with_rust_filter()
    wait_for_results(window)

    local names = result_names(window)
    table.sort(names)
    H.eq({ "alpha.txt", "beta.txt", "gamma.txt" }, names)
  end)

  H.it("ranks the best match first and attaches scores", function()
    local window = open_with_rust_filter()
    wait_for_results(window)

    vim.api.nvim_buf_set_lines(window.inp, 0, 1, false, { "gamma" })
    H.wait(function()
      return window.lines[1] and window.lines[1].line == "gamma.txt"
    end, 3000, "gamma.txt to be ranked first")

    H.eq("gamma", window.query)
    for _, key in ipairs({ "query_score", "frequency_score", "context_score" }) do
      H.eq("number", type(window.lines[1][key]), key .. " is a number")
    end
    H.eq("gamma.txt", window.lines[1].line, "the best match is ranked first")
  end)

  -- A provider that hands its matcher to the test so it can keep feeding or
  -- finish after the window has moved on to a newer query.
  local function fencing_provider()
    counter = counter + 1
    local provider = { run_on_input = true, runs = {} }
    provider.handler = function(window, query, matcher, finished)
      matcher:feed({ { line = "own-" .. query, location = { path = query } } })
      provider.runs[#provider.runs + 1] = { matcher = matcher, finished = finished, query = query }
      return function() end
    end
    return provider
  end

  local function open_with(provider)
    local sylph = H.sylph()
    local name = "fence-provider-" .. counter
    sylph:register_provider(name, provider)
    sylph:init(name, "rust")
    return sylph.window
  end

  local function line_names(window)
    return vim.tbl_map(function(l)
      return l.line
    end, window.lines or {})
  end

  local function type_query(window, query)
    vim.api.nvim_buf_set_lines(window.inp, 0, 1, false, { query })
  end

  H.it("a superseded provider cannot feed or finish a newer query", function()
    local provider = fencing_provider()
    local window = open_with(provider)

    type_query(window, "one")
    H.wait(function()
      return #provider.runs >= 1
    end, 2000, "first provider run")
    type_query(window, "two")
    H.wait(function()
      return #provider.runs >= 2
    end, 2000, "second provider run")

    local stale, current = provider.runs[1], provider.runs[2]

    -- the superseded provider keeps feeding and then finishes: neither may
    -- reach the newest query
    stale.matcher:feed({ { line = "stale-line", location = { path = "stale" } } })
    H.settle(100) -- give the worker time to consume the stale feed
    stale.matcher:done()

    local current_lines = { { line = "own-two", location = { path = "two" } } }
    current.matcher:done()
    current.finished(current_lines)

    -- and a late completion callback must not overwrite what the newest
    -- provider stored
    stale.finished({ { line = "stale-line", location = { path = "stale" } } })

    H.wait(function()
      return window.lines and #window.lines > 0
    end, 3000, "results for the newest query")

    H.eq({ "own-two" }, line_names(window), "stale lines were not matched")
    H.settle(150)
    H.eq({ "own-two" }, line_names(window), "no stale result was delivered later")
    H.eq(current_lines, window.stored_lines, "the stale provider did not store its lines")
  end)

  H.it("cancelling a query does not break the next one", function()
    local provider = fencing_provider()
    local window = open_with(provider)

    type_query(window, "one")
    H.wait(function()
      return #provider.runs >= 1
    end, 2000, "first provider run")
    provider.runs[1].matcher:exit() -- cancel

    type_query(window, "two")
    H.wait(function()
      return #provider.runs >= 2
    end, 2000, "second provider run")
    provider.runs[2].matcher:done()
    provider.runs[2].finished({})
    H.wait(function()
      return window.lines and #window.lines > 0
    end, 3000, "results after cancelling the previous query")
    H.eq({ "own-two" }, line_names(window))
  end)

  H.it("feeds a large refilter in bounded batches before completing", function()
    local sylph = H.sylph()
    sylph.config.filter_feed_batch = 2

    local stored = {}
    for i = 1, 5 do
      stored[#stored + 1] = { line = "line-" .. i, location = { path = "path-" .. i } }
    end
    local provider = {
      run_on_input = false,
      handler = function(window, query, matcher, finished)
        matcher:feed(stored)
        matcher:done()
        finished(stored)
      end,
    }
    local name = "batch-provider-" .. (counter + 1)
    sylph:register_provider(name, provider)
    sylph:init(name, "rust")
    local window = sylph.window

    H.wait(function()
      return window.lines and #window.lines == 5
    end, 3000, "all fed lines to be matched")

    -- refiltering feeds all stored lines at once; with a batch size of 2 that
    -- has to happen over several main loop turns, and done may only be sent
    -- after the last batch (otherwise results would miss lines)
    local batches_before = sylph.filter_feed_batches
    local previous_lines = window.lines
    type_query(window, "line-5")
    H.wait(function()
      -- a completed query replaces the drawn result list
      return window.lines ~= previous_lines
    end, 3000, "refiltered results")

    local names = vim.tbl_map(function(l)
      return l.line
    end, window.lines)
    table.sort(names)
    H.eq({ "line-1", "line-2", "line-3", "line-4", "line-5" }, names)
    H.ok(
      sylph.filter_feed_batches - batches_before >= 3,
      "the refilter was split into several batches"
    )
  end)

  H.it("only the newest query is delivered", function()
    local window = open_with_rust_filter()
    wait_for_results(window)

    -- two queries in the same tick: the first poll is superseded
    vim.api.nvim_buf_set_lines(window.inp, 0, 1, false, { "beta" })
    vim.api.nvim_buf_set_lines(window.inp, 0, 1, false, { "gamma" })

    H.wait(function()
      return window.lines[1] ~= nil and window.lines[1].line == "gamma.txt"
    end, 3000, "gamma.txt to be ranked first")
    H.settle(200)
    H.eq("gamma.txt", window.lines[1].line, "a stale query did not overwrite the results")
    H.eq("gamma", window.query)
  end)

  H.it("re-runs the filter on input without re-running the provider", function()
    local window = open_with_rust_filter()
    wait_for_results(window)
    local stored = window.stored_lines
    H.ok(stored ~= nil, "provider results are stored for later filtering")

    vim.api.nvim_buf_set_lines(window.inp, 0, 1, false, { "beta" })
    H.wait(function()
      return window.query == "beta" and window.lines[1] and window.lines[1].line == "beta.txt"
    end, 3000, "re-filtered results")
    H.eq(stored, window.stored_lines, "stored lines are reused")
  end)
end)
