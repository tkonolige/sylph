-- Headless test runner.
--
--   nvim --headless --noplugin -u NONE -l tests/run.lua
--
-- Exits with a non-zero status if anything failed.

local this = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(this, ":p:h:h")

vim.opt.rtp:prepend(root)
package.path = root .. "/tests/?.lua;" .. package.path

-- Redirect $HOME before requiring anything: sylph writes its history log to
-- ~/.cache/nvim/sylph.log and uses it for frequency scoring, so tests must
-- never touch the user's real log.
local sandbox = vim.fn.tempname()
local H = require("sylph_helpers")
H.root = root
vim.env.HOME = sandbox
vim.env.XDG_CONFIG_HOME = sandbox .. "/config"
vim.fn.mkdir(vim.fn.expand("~/.cache/nvim"), "p")

-- SYLPH_SPEC only loads matching spec files, SYLPH_TEST only runs tests whose
-- name contains the given string (useful for the slower end to end specs).
local spec_pattern = vim.env.SYLPH_SPEC or "*_spec.lua"
local test_filter = vim.env.SYLPH_TEST

local specs = vim.fn.glob(root .. "/tests/" .. spec_pattern, true, true)
table.sort(specs)

for _, spec in ipairs(specs) do
  local ok, err = pcall(dofile, spec)
  if not ok then
    io.write(("ERROR while loading %s:\n%s\n"):format(spec, err))
    os.exit(1)
  end
end

local passed, failed, skipped, xfailed = 0, 0, 0, 0
local failures = {}

for _, t in ipairs(H.tests()) do
  if test_filter ~= nil and test_filter ~= "" and not t.name:find(test_filter, 1, true) then
    goto continue
  end
  H.reset()
  local ok, err = pcall(t.fn)
  H.reset()

  if ok then
    if t.expected_failure then
      failed = failed + 1
      local msg = ("XPASS %s (marked as a known failure but passed; remove H.xit)"):format(t.name)
      io.write(msg .. "\n")
      failures[#failures + 1] = msg
    else
      passed = passed + 1
      io.write("ok    " .. t.name .. "\n")
    end
  elseif type(err) == "table" and err.__skip then
    skipped = skipped + 1
    io.write(("skip  %s (%s)\n"):format(t.name, err.__skip))
  elseif t.expected_failure then
    xfailed = xfailed + 1
    io.write("xfail " .. t.name .. "\n")
  else
    failed = failed + 1
    local msg = ("FAIL  %s\n      %s"):format(t.name, tostring(err))
    io.write(msg .. "\n")
    failures[#failures + 1] = msg
  end
  ::continue::
end

io.write(("\n%d passed, %d failed, %d skipped, %d expected failures\n"):format(passed, failed, skipped, xfailed))

if #failures > 0 then
  io.write("\n" .. table.concat(failures, "\n\n") .. "\n")
end

io.stdout:flush()
os.exit(failed == 0 and 0 or 1)
