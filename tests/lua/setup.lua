-- Testumgebung: Module der Mod so laden wie im Spiel.
-- Im Spiel löst "require" Pfade auf ".lua" wie Dateiverweise auf
-- ("/lanmp/x.lua" = content/lanmp/x.lua der eigenen Mod). Hier dasselbe
-- für den Lua-Interpreter.
local CONTENT = "mod/lan_multiplayer_1/content"
package.path = "tests/lua/?.lua;" .. package.path

local originalRequire = require
require = function(name)       -- luacheck: ignore (nur in Tests)
  local rel = type(name) == "string" and name:match("^/(.+%.lua)$")
  if not rel then return originalRequire(name) end
  if package.loaded[name] == nil then
    local chunk = assert(loadfile(CONTENT .. "/" .. rel))
    local res = chunk()
    package.loaded[name] = res == nil and true or res
  end
  return package.loaded[name]
end
