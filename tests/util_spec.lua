local H = require("sylph_helpers")
local util = require("util")

H.describe("util", function()
  H.it("map applies the function to every element in order", function()
    H.eq({ 2, 4, 6 }, util.map(function(x)
      return x * 2
    end, { 1, 2, 3 }))
    H.eq({}, util.map(function(x)
      return x
    end, {}))
  end)

  H.it("append mutates and returns the first list", function()
    local xs = { "a" }
    local ret = util.append(xs, { "b", "c" })
    H.eq(xs, ret)
    H.eq({ "a", "b", "c" }, xs)
    H.eq({ "a", "b", "c" }, util.append(xs, {}))
  end)

  -- util.filter is used by providers to drop nils produced by util.map. It
  -- only skips nil, so falsy values such as false/0/"" are preserved.
  H.it("filter preserves falsy values and returns a new table", function()
    local xs = { "a", false, 0, "" }
    local ys = util.filter(xs)
    H.eq({ "a", false, 0, "" }, ys)
    H.ok(ys ~= xs, "returns a copy")
  end)

  H.it("keys returns all keys of a table", function()
    local ks = util.keys({ a = 1, b = 2 })
    table.sort(ks)
    H.eq({ "a", "b" }, ks)
    H.eq({}, util.keys({}))
  end)

  H.it("split_lines splits on unix and windows newlines", function()
    H.eq({ "a", "b" }, util.split_lines("a\nb"))
    H.eq({ "a", "b" }, util.split_lines("a\r\nb"))
    H.eq({ "a", "b" }, util.split_lines("a\nb\n"))
    -- empty lines are dropped
    H.eq({ "a", "b" }, util.split_lines("a\n\n\nb\n"))
    H.eq({}, util.split_lines(""))
    H.eq({}, util.split_lines(nil))
  end)
end)

H.describe("modules", function()
  H.it("download module exposes a download function", function()
    local download = require("download")
    H.eq("function", type(download.download_from_github))
  end)
end)
