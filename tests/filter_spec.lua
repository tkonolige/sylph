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
