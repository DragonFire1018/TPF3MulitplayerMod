-- Prüft alle Skript-Verweise der Mod so, wie das Spiel sie auflöst.
--
-- Fehlerklasse aus dem Spiel ("function data() not defined", v0.5.0): Jede
-- .gs.lua/.res.lua nennt in fileName/filePath/condition "datei.script@funktion".
-- Das Spiel führt die Zieldatei aus, ruft data() auf und nimmt die genannte
-- Funktion aus der Tabelle. Dieser Test macht für jeden Verweis dasselbe:
--   - Pfad auflösen (wie die Wiki-Regeln: "/x" ab content der eigenen Mod,
--     "x" relativ zur verweisenden Datei, "<modId>::/x" in Mod <modId>)
--   - Zieldatei mit .lua finden, ausführen, data() aufrufen
--   - die Funktion muss es dort geben
-- Außerdem: jede .res.lua/.gs.lua definiert data() und liefert eine Tabelle,
-- react-plugin-Ressourcen nennen einen Erweiterungspunkt und einen filePath
-- mit der eigenen modId, und die mod.json-Skript-Felder verweisen (falls
-- gesetzt) ebenso auf vorhandene Funktionen.
--   lua5.1 tests/lua/test_references.lua
dofile("tests/lua/setup.lua")

local MOD_ID = "lan_multiplayer_1"
local CONTENT = "mod/lan_multiplayer_1/content"

-- Nachgiebige Attrappen: Beim Ausführen einer Zieldatei laufen nur ihre
-- Kopfzeilen (require, ug_require, lokale Tabellen); die Spiel-API wird
-- dabei nicht aufgerufen, muss aber erreichbar sein.
local function anything(name)
  return setmetatable({}, {
    __index = function(_, k) return anything(name .. "." .. tostring(k)) end,
    __call = function(_, ...)
      if name:match("RegisterPluginRecipe$") or name:match("RegisterRecipe$") then
        local fn = select(3, ...)
        return fn
      end
      return anything(name .. "()")
    end,
  })
end
api = anything("api")
app = anything("app")
ug_require = function(p)
  assert(type(p) == "string" and p:match("^::/"), "ug_require mit Basisspiel-Pfad erwartet: " .. tostring(p))
  return anything("ug_require " .. p)
end
debugPrint = function() end

local failed, passed = 0, 0
local function check(cond, msg)
  if cond then passed = passed + 1 else failed = failed + 1; print("  FEHLER " .. msg) end
end

local function listFiles(pattern)
  local out = {}
  local p = io.popen('find "' .. CONTENT .. '" -type f -name "' .. pattern .. '" | sort')
  for line in p:lines() do out[#out + 1] = line end
  p:close()
  return out
end

local function exists(path)
  local f = io.open(path, "r")
  if f then f:close(); return true end
  return false
end

-- führt eine Lua-Datei aus und ruft ihr data() auf (wie das Spiel)
local function loadData(path)
  data = nil
  local chunk, err = loadfile(path)
  if not chunk then return nil, err end
  local ok, res = pcall(chunk)
  if not ok then return nil, res end
  if type(data) ~= "function" then return nil, "function data() not defined" end
  local ok2, t = pcall(data)
  data = nil
  if not ok2 then return nil, t end
  if type(t) ~= "table" then return nil, "data() liefert keine Tabelle" end
  return t
end

-- "pfad@funktion" -> Dateipfad auf der Platte, Funktionsname
local function resolve(ref, fromFile)
  local path, fn = ref:match("^(.-)@([%w_%.]+)$")
  if not path then return nil, nil, "kein '@funktion' in " .. ref end
  local modId, rest = path:match("^([%w_]*)::(.*)$")
  if modId then
    if modId == "" then return nil, nil, "Verweis ins Basisspiel: " .. ref end
    if modId ~= MOD_ID then return nil, nil, "fremde modId: " .. ref end
    path = rest
  end
  local file
  if path:sub(1, 1) == "/" then
    file = CONTENT .. path
  else
    if modId then return nil, nil, "nach '<modId>::' muss ein absoluter Pfad folgen: " .. ref end
    file = fromFile:match("^(.*)/[^/]*$") .. "/" .. path
  end
  if path:find("%.%./") then return nil, nil, "'../' ist nicht erlaubt: " .. ref end
  return file .. ".lua", fn
end

local function checkRef(ref, fromFile, what)
  local file, fn, err = resolve(ref, fromFile)
  if not file then check(false, fromFile .. " (" .. what .. "): " .. err); return end
  if not exists(file) then check(false, fromFile .. " (" .. what .. "): Datei fehlt: " .. file); return end
  local t, lerr = loadData(file)
  if not t then check(false, file .. ": " .. tostring(lerr)); return end
  local v = t
  for part in fn:gmatch("[^%.]+") do v = type(v) == "table" and v[part] or nil end
  check(type(v) == "function", ("%s (%s): %s liefert über data() keine Funktion %q"):format(fromFile, what, file, fn))
end

-- alle Tabellenfelder fileName/filePath/condition einsammeln
local function collectRefs(t, out, seen)
  seen = seen or {}
  if seen[t] then return out end
  seen[t] = true
  for k, v in pairs(t) do
    if (k == "fileName" or k == "filePath" or k == "condition") and type(v) == "string" and v ~= "" then
      out[#out + 1] = { key = k, ref = v }
    elseif type(v) == "table" then
      collectRefs(v, out, seen)
    end
  end
  return out
end

local nRefs = 0
for _, pattern in ipairs({ "*.gs.lua", "*.res.lua", "*.con.lua" }) do
  for _, file in ipairs(listFiles(pattern)) do
    local t, err = loadData(file)
    check(t ~= nil, file .. ": " .. tostring(err))
    if t then
      if pattern == "*.res.lua" then
        check(type(t.type) == "string" and type(t.data) == "table", file .. ": { type = ..., data = {...} } erwartet")
        if type(t.type) == "string" and t.type:match("^react%-plugin ") then
          check(t.type:match("^react%-plugin [%w_]*::%w+$") ~= nil, file .. ": Erweiterungspunkt 'react-plugin <modId>::<Name>'")
          check(t.type ~= "react-plugin ::ModEntryPointExtension",
            file .. ": ModEntryPointExtension ließ das Spiel abstürzen (v0.5.1/v0.5.2)")
          local fp = type(t.data) == "table" and t.data.filePath
          check(type(fp) == "string" and fp:sub(1, #MOD_ID + 2) == MOD_ID .. "::",
            file .. ": filePath mit der eigenen modId qualifizieren (" .. tostring(fp) .. ")")
        end
      end
      local refs = collectRefs(t, {})
      check(#refs > 0, file .. ": enthält keinen Skript-Verweis")
      for _, r in ipairs(refs) do
        nRefs = nRefs + 1
        checkRef(r.ref, file, r.key)
      end
    end
  end
end

-- mod.json: Skript-Felder, falls gesetzt, verweisen ebenfalls auf Funktionen
local json = require "/lanmp/json.lua"
local f = assert(io.open("mod/lan_multiplayer_1/mod.json", "r"))
local mod = json.decode(f:read("*a"))
f:close()
for _, hook in ipairs({ "preRunScript", "runScript", "postRunScript" }) do
  local h = mod[hook]
  check(type(h) == "table" and type(h.fileName) == "string", "mod.json: " .. hook .. " = { fileName = ... }")
  if type(h) == "table" and h.fileName and h.fileName ~= "" then
    nRefs = nRefs + 1
    checkRef(h.fileName, CONTENT .. "/mod.json", hook)
  end
end

check(nRefs >= 5, "mindestens die 4 Game-Script-Verweise und der Spielleisten-Verweis")
if failed > 0 then
  print(("test_references: %d Fehler"):format(failed))
  os.exit(1)
end
print(("test_references: %d Verweise, %d Prüfungen OK"):format(nRefs, passed))
