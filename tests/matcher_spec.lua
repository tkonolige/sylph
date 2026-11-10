local H = require("sylph_helpers")

-- Protocol tests against the rust matcher itself: no window, no filter object,
-- no notification pipe. These pin down when results are published, which is
-- where cancellation, supersession and stale input actually live. The window
-- level behaviour is covered by filter_spec/integration_spec/e2e_spec.

local lib = H.filter_library()
if lib == nil then
  H.describe("matcher protocol", function()
    H.it("requires the compiled filter", function()
      H.skip("libfilter not built (cargo build --release --lib in rust/)")
    end)
  end)
  return
end

local filterer = package.loadlib(lib, "luaopen_filter")()

--- A matcher without a notification pipe: completions are polled for.
local function new_matcher()
  return filterer.threaded_matcher(nil)
end

local function make_lines(prefix, count)
  local lines = {}
  for i = 1, count do
    lines[i] = { line = prefix .. "-" .. i, location = { path = prefix .. "-" .. i } }
  end
  return lines
end

--- Polls until the matcher reports something for `id`.
local function poll(m, id, timeout)
  local res, err
  local got = vim.wait(timeout or 5000, function()
    res, err = m:get_result(id)
    return res ~= nil or err ~= nil
  end, 5)
  return got, res, err
end

local function matched_names(matches, lines)
  return vim.tbl_map(function(x)
    return lines[x.index + 1].line
  end, matches)
end

--- Match order is a ranking detail, so compare the matched set.
local function sorted_names(matches, lines)
  local names = matched_names(matches, lines)
  table.sort(names)
  return names
end

H.describe("matcher protocol", function()
  H.it("publishes matches once the query is completed", function()
    local m = new_matcher()
    local lines = make_lines("file", 3)
    local id = m:query("file-2", "", 10)
    m:feed(id, lines)
    m:done(id)

    local got, res, err = poll(m, id)
    H.ok(got, "a result arrived")
    H.eq(nil, err)
    H.eq(3, #res)
    H.eq("file-2", lines[res[1].index + 1].line, "the best match is ranked first")
    H.eq("number", type(res[1].query_score))
  end)

  H.it("publishes nothing while the query is still open", function()
    local m = new_matcher()
    local id = m:query("file", "", 10)
    m:feed(id, make_lines("file", 3))
    H.settle(100)

    local res, err = m:get_result(id)
    H.eq(nil, res, "done() has not been sent yet")
    H.eq(nil, err)
  end)

  H.it("never publishes a result for a cancelled query", function()
    local m = new_matcher()
    local id = m:query("file-2", "", 10)
    m:feed(id, make_lines("file", 3))
    m:cancel(id)
    -- a done arriving after the cancel must not resurrect the query
    m:done(id)
    H.settle(200)

    local res, err = m:get_result(id)
    H.eq(nil, res, "a cancelled query publishes nothing")
    H.eq(nil, err, "cancelling is not an error")
  end)

  H.it("cancelling while the query is finishing suppresses its result", function()
    local m = new_matcher()
    local lines = make_lines("big", 60000)
    local id = m:query("big-1", "", 10)
    m:feed(id, lines)
    m:done(id)
    -- the worker is in its finalization loop now; the cancel has to be picked
    -- up between processing chunks
    m:cancel(id)
    H.settle(300)

    local res, err = m:get_result(id)
    H.eq(nil, res, "the cancelled query did not publish a result")
    H.eq(nil, err)
  end)

  H.it("cancelling twice is harmless", function()
    local m = new_matcher()
    local id = m:query("file", "", 10)
    H.no_error(function()
      m:cancel(id)
      m:cancel(id)
    end, "cancelling twice does not error")
    H.settle(50)

    local res, err = m:get_result(id)
    H.eq(nil, res)
    H.eq(nil, err)
  end)

  H.it("a cancelled query does not block the next one", function()
    local m = new_matcher()
    local dead = m:query("dead", "", 10)
    m:feed(dead, make_lines("dead", 3))
    m:cancel(dead)

    local alive = m:query("alive", "", 10)
    local lines = make_lines("alive", 3)
    m:feed(alive, lines)
    m:done(alive)

    local got, res, err = poll(m, alive)
    H.ok(got, "the next query still completes")
    H.eq(nil, err)
    H.eq(3, #res)
    H.eq({ "alive-1", "alive-2", "alive-3" }, sorted_names(res, lines))
  end)

  H.it("ignores input and completion from a superseded query", function()
    local m = new_matcher()
    local stale = m:query("stale", "", 10)
    local current = m:query("current", "", 10)
    local lines = make_lines("current", 2)

    m:feed(current, lines)
    m:feed(stale, { { line = "polluted", location = { path = "polluted" } } })
    m:done(stale)
    m:done(current)

    local got, res, err = poll(m, current)
    H.ok(got, "the current query completed")
    H.eq(nil, err)
    H.eq({ "current-1", "current-2" }, sorted_names(res, lines), "the stale lines were dropped")
  end)

  H.it("reports a superseded result as expired, then serves it to its own query", function()
    local m = new_matcher()
    local first = m:query("first", "", 10)
    m:feed(first, make_lines("first", 2))
    m:done(first)
    m:cancel(first) -- so only the second query publishes

    local second = m:query("second", "", 10)
    local lines = make_lines("second", 2)
    m:feed(second, lines)
    m:done(second)

    -- asking for the cancelled query must surface the newer result as expired
    -- (this is the path rustfilter.lua relies on)
    local err
    local got = vim.wait(5000, function()
      local _, e = m:get_result(first)
      err = e
      return e ~= nil
    end, 5)
    H.ok(got, "the older query reported an expired result")
    H.matches(tostring(err), "expired command")

    local res, res_err = m:get_result(second)
    H.eq(nil, res_err, "the cached result is served to the query that owns it")
    H.eq({ "second-1", "second-2" }, sorted_names(res, lines))
  end)
end)
