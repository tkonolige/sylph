local H = require("sylph_helpers")
local timer = require("timer")

local function reset()
  timer.timers = {}
  timer.times = {}
end

H.describe("timer", function()
  H.it("records an elapsed time for a named interval", function()
    reset()
    timer.start("work")
    H.settle(20)
    timer.stop("work")
    H.falsy(timer.timers.work, "active timer is cleared")
    H.eq(1, #timer.times.work)
    local t = timer.times.work[1]
    H.eq("number", type(t))
    H.ok(t > 0, "elapsed time is positive")
    H.ok(t < 5, "elapsed time is in seconds")
  end)

  H.it("stopping a timer that was never started is a no-op", function()
    reset()
    H.no_error(function()
      timer.stop("never-started")
    end)
    H.eq(nil, timer.times["never-started"])
  end)

  H.it("stopping twice only records one sample", function()
    reset()
    timer.start("work")
    H.settle(5)
    timer.stop("work")
    timer.stop("work")
    H.eq(1, #timer.times.work)
  end)

  H.it("statistic appends a derived value under '<name> <subname>'", function()
    reset()
    timer.start("provider")
    H.settle(10)
    timer.stop("provider")
    local elapsed = timer.times.provider[1]

    timer.statistic("provider", "lines", function()
      return 4
    end)
    timer.statistic("provider", "time/line", function(t)
      return t / 2
    end)

    H.eq({ 4 }, timer.times["provider lines"])
    H.eq({ elapsed / 2 }, timer.times["provider time/line"])

    -- repeated samples accumulate
    timer.statistic("provider", "lines", function()
      return 6
    end)
    H.eq({ 4, 6 }, timer.times["provider lines"])
  end)

  H.it("statistic without a completed sample is ignored", function()
    reset()
    H.no_error(function()
      timer.statistic("never-started", "lines", function()
        return 1
      end)
    end)
    H.eq(nil, timer.times["never-started lines"])
  end)

  H.it("does not leak globals", function()
    reset()
    H.stub(_G, "print", function() end)
    timer.start("work")
    H.settle(5)
    timer.stop("work")
    timer.statistic("work", "lines", function()
      return 1
    end)
    timer.report()
    H.eq(nil, rawget(_G, "s"))
    H.eq(nil, rawget(_G, "n"))
  end)

  H.it("report leaves the recorded samples untouched", function()
    reset()
    for _, ms in ipairs({ 3, 1, 2 }) do
      timer.start("work")
      H.settle(ms)
      timer.stop("work")
    end
    local before = vim.deepcopy(timer.times.work)
    H.stub(_G, "print", function() end)
    timer.report()
    H.eq(before, timer.times.work)
  end)

  H.it("report prints a header and one row per measurement", function()
    reset()
    timer.start("a")
    H.settle(5)
    timer.stop("a")
    local printed = {}
    H.stub(_G, "print", function(line)
      printed[#printed + 1] = line
    end)
    H.no_error(timer.report)
    H.eq("name    mean    median    max", printed[1])
    H.matches(printed[2], "^a  %d+%.%d+  %d+%.%d+  %d+%.%d+$")
  end)
end)
