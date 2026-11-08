local download = {}

local uv = vim.uv or vim.loop

local function dir()
  return vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))
end

-- Name of the release asset for this platform.
function download.asset_name()
  if uv.os_uname().sysname == "Darwin" then
    return "macos-latest-libfilter.dylib"
  end
  return "ubuntu-latest-libfilter.so"
end

-- Where the filter is (and would be) stored next to this module.
function download.library_file()
  local soname = uv.os_uname().sysname == "Darwin" and "dylib" or "so"
  return vim.fs.joinpath(dir(), "libfilter." .. soname)
end

-- Blocking download of the prebuilt filter. Only used when no compiled filter
-- is available at all.
function download.download_from_github()
  local url = "https://github.com/tkonolige/sylph/releases/latest/download/" .. download.asset_name()
  local target = download.library_file()
  print("Downloading " .. url)
  local ok, proc = pcall(vim.system, { "curl", "-sL", url, "--output", target }, { text = true })
  local res = ok and proc:wait(30000) or nil
  if not ok or res == nil or res.code ~= 0 then
    local reason = ok and (res and res.stderr or "") or tostring(proc)
    print("sylph: could not download libfilter: " .. reason)
  end
end

return download
