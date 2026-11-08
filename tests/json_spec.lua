local H = require("sylph_helpers")
local json = require("json")

-- The log written by sylph is one JSON object per line and is consumed by the
-- rust side with serde_json, so these tests focus on the round trip rather
-- than on byte-for-byte formatting (the encoder implementation may change).
local function roundtrip(value)
  return json.decode(json.encode(value))
end

H.describe("json", function()
  H.it("round trips scalars", function()
    H.eq("hello", roundtrip("hello"))
    H.eq("", roundtrip(""))
    H.eq(1, roundtrip(1))
    H.eq(0, roundtrip(0))
    H.eq(-12, roundtrip(-12))
    H.eq(1.5, roundtrip(1.5))
    H.eq(true, roundtrip(true))
    H.eq(false, roundtrip(false))
  end)

  H.it("round trips strings needing escapes", function()
    local tricky = 'quote " backslash \\ tab \t newline \n brace } colon :'
    H.eq(tricky, roundtrip(tricky))
  end)

  H.it("never emits raw newlines, so one record stays on one line", function()
    local encoded = json.encode({ line = "first\nsecond" })
    H.falsy(encoded:find("\n", 1, true), "encoded output contains a raw newline")
    H.eq("first\nsecond", json.decode(encoded).line)
  end)

  H.it("round trips nested arrays and objects", function()
    local value = {
      query = "foo",
      selected = { line = "lua/a.lua:2:3: sym", location = { path = "lua/a.lua", row = 2, col = 3 } },
      lines = {
        { line = "one", location = { path = "one" } },
        { line = "two", location = { path = "two" } },
      },
      flags = { true, false },
      nested = { { { "deep" } } },
    }
    H.eq(value, roundtrip(value))
  end)

  H.it("round trips the record shape written by sylph", function()
    local record = {
      lines = {
        {
          line = "alpha.txt",
          location = { path = "alpha.txt" },
          query_score = 1,
          frequency_score = 0,
          context_score = 0,
        },
        { line = "beta.txt", location = { path = "beta.txt", row = 3, col = 1 } },
      },
      launched_from = "lua/sylph.lua",
      selected = { line = "beta.txt", location = { path = "beta.txt", row = 3, col = 1 } },
      provider = "files",
      filter = "rust",
      query = "bet",
    }
    H.eq(record, roundtrip(record))
  end)

  H.it("errors on unsupported values", function()
    H.errors(function()
      json.encode(function() end)
    end)
  end)

  H.it("decode rejects trailing garbage", function()
    H.errors(function()
      json.decode("[1] nope")
    end)
  end)
end)
