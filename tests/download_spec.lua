local H = require("sylph_helpers")
local download = require("download")

local uv = vim.uv or vim.loop

local function expected_soname()
  return uv.os_uname().sysname == "Darwin" and "dylib" or "so"
end

H.describe("download", function()
  H.it("picks the release asset for the current platform", function()
    local asset = download.asset_name()
    if uv.os_uname().sysname == "Darwin" then
      H.eq("macos-latest-libfilter.dylib", asset)
    else
      H.eq("ubuntu-latest-libfilter.so", asset)
    end
  end)

  H.it("stores the filter next to the lua module", function()
    local path = download.library_file()
    H.eq("libfilter." .. expected_soname(), vim.fs.basename(path))
    H.eq(vim.fs.joinpath(H.root, "lua"), vim.fs.dirname(path))
  end)

  H.it("downloads the release asset with curl", function()
    local calls = {}
    H.stub(vim, "system", function(cmd, opts)
      calls[#calls + 1] = { cmd = cmd, opts = opts }
      return {
        wait = function()
          return { code = 0, stderr = "" }
        end,
      }
    end)
    H.stub(_G, "print", function() end)

    download.download_from_github()

    H.eq(1, #calls)
    local cmd = calls[1].cmd
    H.eq("curl", cmd[1])
    H.eq(
      "https://github.com/tkonolige/sylph/releases/latest/download/" .. download.asset_name(),
      cmd[3]
    )
    H.eq(download.library_file(), cmd[#cmd])
    H.eq(true, calls[1].opts.text)
  end)

  H.it("reports a failed download without throwing", function()
    local printed = {}
    H.stub(vim, "system", function()
      return {
        wait = function()
          return { code = 22, stderr = "404 not found" }
        end,
      }
    end)
    H.stub(_G, "print", function(line)
      printed[#printed + 1] = line
    end)

    H.no_error(download.download_from_github)
    H.ok(#printed > 0, "an error message was printed")
    H.matches(table.concat(printed, "\n"), "404 not found")
  end)
end)
