local uv = vim.uv or vim.loop

local M = {}

M.timers = {}
M.times = {}

local function now()
  return uv.hrtime() / 1e9
end

function M.start(name)
  M.timers[name] = now()
end

function M.stop(name)
  local started = M.timers[name]
  if started == nil then
    return
  end
  M.timers[name] = nil
  M.times[name] = M.times[name] or {}
  table.insert(M.times[name], now() - started)
end

-- Records a value derived from the last completed sample of `name`, e.g.
-- statistic("provider", "lines", function() return #lines end).
function M.statistic(name, subname, func)
  local samples = M.times[name]
  if samples == nil or #samples == 0 then
    return
  end
  local key = name .. " " .. subname
  M.times[key] = M.times[key] or {}
  table.insert(M.times[key], func(samples[#samples]))
end

local function median(xs)
  table.sort(xs)
  if #xs % 2 == 1 then
    return xs[math.floor(#xs / 2) + 1]
  else
    return (xs[math.floor(#xs / 2)] + xs[math.floor(#xs / 2) + 1]) / 2
  end
end

local function mean(xs)
  local sum = 0
  for _, x in ipairs(xs) do
    sum = sum + x
  end
  return sum / #xs
end

local function maximum(xs)
  local m = -1
  for _, x in ipairs(xs) do
    m = math.max(m, x)
  end
  return m
end

function M.report()
  print("name    mean    median    max")
  for name, times in pairs(M.times) do
    print(string.format("%s  %f  %f  %f", name, mean(times), median(vim.deepcopy(times)), maximum(times)))
  end
end

return M
