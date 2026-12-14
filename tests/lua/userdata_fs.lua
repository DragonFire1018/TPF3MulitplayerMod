-- Test-Ersatz für app.saveUserdata / loadUserdata / removeUserdata:
-- schreibt jede Tabelle als Lua-Datei "<ordner>/<name>.lua" ("return {...}").
-- Die Bridge übernimmt dieses Format aus der probe-Datei – genau wie im
-- Spiel aus der Datei, die app.saveUserdata schreibt.
local UD = {}

local function serialize(v, depth)
  depth = depth or 0
  local t = type(v)
  if t == "string" then return string.format("%q", v) end
  if t == "number" or t == "boolean" then return tostring(v) end
  if t == "table" and depth < 20 then
    local parts = {}
    for k, x in pairs(v) do
      local key
      if type(k) == "string" and k:match("^[%a_][%w_]*$") then key = k
      else key = "[" .. serialize(k, depth + 1) .. "]" end
      parts[#parts + 1] = key .. " = " .. serialize(x, depth + 1)
    end
    table.sort(parts)
    return "{\n" .. table.concat(parts, ",\n") .. "\n}"
  end
  return "nil"
end

function UD.new(dir)
  local function path(name) return dir .. "/" .. name .. ".lua" end
  return {
    save = function(name, tbl)
      local tmp = path(name) .. ".tmp"
      local f = assert(io.open(tmp, "wb"))
      f:write("return " .. serialize(tbl) .. "\n")
      f:close()
      assert(os.rename(tmp, path(name)))
    end,
    load = function(name)
      local f = io.open(path(name), "rb")
      if not f then return nil end
      local text = f:read("*a")
      f:close()
      local chunk = loadstring(text)
      if not chunk then return nil end
      local ok, t = pcall(chunk)
      if ok and type(t) == "table" then return t end
      return nil
    end,
    remove = function(name) os.remove(path(name)) end,
  }
end

return UD
