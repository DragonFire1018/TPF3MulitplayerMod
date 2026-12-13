-- Simulierte Spielwelt mit derselben Schnittstelle wie lanmp/game_api.lua.
-- Damit lassen sich Mod-Logik und der komplette Ablauf (zwei Spieler + Bridge)
-- ohne das echte Spiel testen.

local json = require "lanmp/json"

local W = {}
W.__index = W

local function d3(a, b)
  return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + ((a.z or 0) - (b.z or 0)) ^ 2)
end

function W.new(opts)
  local self = setmetatable({}, W)
  opts = opts or {}
  self.nextId = opts.nextId or 1
  self.nodes, self.edges, self.cons, self.vehicles, self.lines = {}, {}, {}, {}, {}
  self.money = opts.money or 10000000
  self.gt = 0
  self.speed = 1
  self.cam = { x = 0, y = 0, dist = 500 }
  self.cursor = nil
  self.pending = {}
  self.persisted = nil
  self.saveDir = opts.saveDir
  self.clockValue = 0
  self.logs = {}
  self.reloadRequested = nil
  return self
end

function W:id()
  local id = self.nextId
  self.nextId = self.nextId + 1
  return id
end

function W:defer(fn) self.pending[#self.pending + 1] = fn end

function W:step(dt)
  self.clockValue = self.clockValue + dt
  self.gt = self.gt + dt * self.speed
  local p = self.pending
  self.pending = {}
  for _, fn in ipairs(p) do fn() end
end

-- Lokale Spieleraktionen (wie über die GUI) ----------------------------------

function W:nodeAt(p)
  for id, n in pairs(self.nodes) do
    if d3(n, p) < 0.5 then return id end
  end
  local id = self:id()
  self.nodes[id] = { x = p.x, y = p.y, z = p.z or 0 }
  return id
end

function W:addEdge(p0, p1, kind, data, cost)
  local n0, n1 = self:nodeAt(p0), self:nodeAt(p1)
  local id = self:id()
  local t = { x = p1.x - p0.x, y = p1.y - p0.y, z = 0 }
  self.edges[id] = { n0 = n0, n1 = n1, t0 = t, t1 = t, kind = kind or "TRACK",
    data = data or { trackType = "standard.lua", catenary = false }, owned = true }
  self.money = self.money - (cost or 0)
  return id
end

-- Gibt einen Ereignis-Parameter zurück, wie ihn guiHandleEvent liefern würde
function W:buildTrack(p0, p1, cost)
  local id = self:addEdge(p0, p1, "TRACK", nil, cost or 10000)
  return id, { proposal = { addedNodes = { { comp = { position = p0 } }, { comp = { position = p1 } } } } }
end

function W:removeEdge(id)
  self.edges[id] = nil
  return { proposal = {} }
end

function W:buildConstruction(fileName, pos, cost, params)
  local id = self:id()
  self.cons[id] = { fileName = fileName, params = params or {},
    transf = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, pos.x, pos.y, pos.z or 0, 1 },
    pos = { x = pos.x, y = pos.y, z = pos.z or 0 }, owned = true }
  self.money = self.money - (cost or 0)
  return id, { result = { transf = self.cons[id].transf } }
end

function W:buyVehicleLocal(depotId, models, cost)
  local c = self.cons[depotId]
  local id = self:id()
  self.vehicles[id] = { pos = { x = c.pos.x, y = c.pos.y, z = 0 }, name = "Fahrzeug " .. id,
    config = { models = models }, stop = 0 }
  self.money = self.money - (cost or 0)
  return id
end

function W:createLineLocal(name, stationIds)
  local id = self:id()
  local stops = {}
  for i, s in ipairs(stationIds) do
    stops[i] = { pos = { x = self.cons[s].pos.x, y = self.cons[s].pos.y, z = 0 }, terminal = 0 }
  end
  self.lines[id] = { name = name, stops = stops }
  return id
end

-- Zusammenfassung zum Vergleich zweier Welten ---------------------------------

function W:summary()
  local edges = {}
  for _, e in pairs(self.edges) do
    local a, b = self.nodes[e.n0], self.nodes[e.n1]
    local k1 = string.format("%.0f,%.0f", a.x, a.y)
    local k2 = string.format("%.0f,%.0f", b.x, b.y)
    if k2 < k1 then k1, k2 = k2, k1 end
    edges[#edges + 1] = e.kind .. ":" .. k1 .. "-" .. k2
  end
  table.sort(edges)
  local cons = {}
  for _, c in pairs(self.cons) do
    cons[#cons + 1] = string.format("%s@%.0f,%.0f", c.fileName, c.pos.x, c.pos.y)
  end
  table.sort(cons)
  local lines = {}
  for _, l in pairs(self.lines) do
    local st = {}
    for _, s in ipairs(l.stops) do st[#st + 1] = string.format("%.0f,%.0f", s.pos.x, s.pos.y) end
    lines[#lines + 1] = l.name .. "[" .. table.concat(st, ";") .. "]"
  end
  table.sort(lines)
  local vehicles = {}
  for _, v in pairs(self.vehicles) do
    local lname = v.line and self.lines[v.line] and self.lines[v.line].name or "-"
    vehicles[#vehicles + 1] = (v.config.models[1] and v.config.models[1].model or "?") .. "/" .. lname
  end
  table.sort(vehicles)
  return { edges = edges, cons = cons, lines = lines, vehicles = vehicles }
end

-- Speichern / Laden -------------------------------------------------------------

function W:serialize()
  return json.encode({ nextId = self.nextId, nodes = self.nodes, edges = self.edges, cons = self.cons,
    vehicles = self.vehicles, lines = self.lines, money = self.money, gt = self.gt,
    persisted = self.persisted })
end

-- JSON-Objektschlüssel sind Strings -> wieder in Zahlen umwandeln
local function numKeys(t)
  local r = {}
  for k, v in pairs(t or {}) do r[tonumber(k) or k] = v end
  return r
end

function W.load(path, opts)
  local f = assert(io.open(path, "rb"))
  local data = json.decode(f:read("*a"))
  f:close()
  local w = W.new(opts)
  w.nextId = data.nextId + (opts and opts.idShift or 0)
  w.nodes, w.edges, w.cons = numKeys(data.nodes), numKeys(data.edges), numKeys(data.cons)
  w.vehicles, w.lines = numKeys(data.vehicles), numKeys(data.lines)
  w.money, w.gt = data.money, data.gt
  w.persisted = data.persisted
  return w
end

-- Adapter-Schnittstelle ------------------------------------------------------------

function W:api()
  local w = self
  local A = {}

  function A.clock() return w.clockValue end
  function A.wallClock() return os.time() end
  function A.getGameTime() return w.gt end
  function A.getGameSpeed() return w.speed end
  function A.setGameSpeed(s) w.speed = s end
  function A.getMoney() return w.money end
  function A.getCamera() return { x = w.cam.x, y = w.cam.y, dist = w.cam.dist } end
  function A.setCamera(c) w.cam = { x = c.x, y = c.y, dist = c.dist or 500 } end
  function A.getCursorPos() return w.cursor end

  local function edgeRec(id, e)
    local a, b = w.nodes[e.n0], w.nodes[e.n1]
    return { id = id, p0 = { x = a.x, y = a.y, z = a.z }, p1 = { x = b.x, y = b.y, z = b.z },
      t0 = e.t0, t1 = e.t1, kind = e.kind, data = e.data, owned = e.owned }
  end

  local function inArea(p, area)
    return math.sqrt((p.x - area.x) ^ 2 + (p.y - area.y) ^ 2) <= area.r
  end

  function A.getEdgesInArea(area)
    local res = {}
    for id, e in pairs(w.edges) do
      local r = edgeRec(id, e)
      local mid = { x = (r.p0.x + r.p1.x) / 2, y = (r.p0.y + r.p1.y) / 2 }
      if inArea(mid, area) then res[#res + 1] = r end
    end
    return res
  end

  function A.getConstructionsInArea(area)
    local res = {}
    for id, c in pairs(w.cons) do
      if inArea(c.pos, area) then
        res[#res + 1] = { id = id, fileName = c.fileName, params = c.params, transf = c.transf,
          pos = c.pos, owned = c.owned }
      end
    end
    return res
  end

  function A.entityExists(id)
    return w.edges[id] ~= nil or w.cons[id] ~= nil or w.nodes[id] ~= nil
        or w.vehicles[id] ~= nil or w.lines[id] ~= nil
  end

  function A.applyBuild(op, cb)
    w:defer(function()
      for _, r in ipairs(op.edgesRemove or {}) do
        for id, e in pairs(w.edges) do
          local rec = edgeRec(id, e)
          if (d3(rec.p0, r.p0) < 1 and d3(rec.p1, r.p1) < 1) or (d3(rec.p0, r.p1) < 1 and d3(rec.p1, r.p0) < 1) then
            w.edges[id] = nil
            break
          end
        end
      end
      for _, e in ipairs(op.edgesAdd or {}) do
        local id = w:addEdge(e.p0, e.p1, e.kind, e.data, 10000)
        w.edges[id].t0, w.edges[id].t1 = e.t0, e.t1
      end
      for _, c in ipairs(op.consRemove or {}) do
        for id, k in pairs(w.cons) do
          if d3(k.pos, c.pos) < 2 then w.cons[id] = nil; break end
        end
      end
      for _, c in ipairs(op.consAdd or {}) do
        w:buildConstruction(c.fileName, c.pos, 50000, c.params)
      end
      for _, u in ipairs(op.consUpdate or {}) do
        for _, k in pairs(w.cons) do
          if d3(k.pos, u.match.pos) < 2 then k.fileName = u.fileName; k.params = u.params end
        end
      end
      cb(true)
    end)
  end

  function A.listVehicles()
    local res = {}
    for id, v in pairs(w.vehicles) do
      res[id] = { pos = v.pos, line = v.line, stop = v.stop, name = v.name, config = v.config }
    end
    return res
  end

  function A.listLines()
    local res = {}
    for id, l in pairs(w.lines) do res[id] = { name = l.name, stops = l.stops, color = l.color } end
    return res
  end

  function A.buyVehicle(rec, cb)
    w:defer(function()
      for cid, c in pairs(w.cons) do
        if c.fileName:find("depot") and d3(c.pos, rec.pos) < 300 then
          local id = w:buyVehicleLocal(cid, rec.config.models, 100000)
          if rec.name then w.vehicles[id].name = rec.name end
          return cb(true, id)
        end
      end
      cb(false)
    end)
  end

  function A.sellVehicle(id, cb)
    w:defer(function() w.vehicles[id] = nil; cb(true) end)
  end

  function A.setVehicleLine(vid, lineId, stop, cb)
    w:defer(function()
      local v = w.vehicles[vid]
      if not v then return cb(false) end
      v.line, v.stop = lineId, stop or 0
      cb(true)
    end)
  end

  function A.renameEntity(id, name, cb)
    w:defer(function()
      if w.vehicles[id] then w.vehicles[id].name = name end
      cb(true)
    end)
  end

  local function resolveStops(stops)
    local res = {}
    for i, s in ipairs(stops or {}) do
      local found
      for _, c in pairs(w.cons) do
        if c.fileName:find("station") and d3(c.pos, s.pos) < 3 then found = c end
      end
      if not found then return nil end
      res[i] = { pos = { x = found.pos.x, y = found.pos.y, z = 0 }, terminal = s.terminal }
    end
    return res
  end

  function A.createLine(rec, cb)
    w:defer(function()
      local stops = resolveStops(rec.stops)
      if not stops then return cb(false) end
      local id = w:id()
      w.lines[id] = { name = rec.name, stops = stops, color = rec.color }
      cb(true, id)
    end)
  end

  function A.updateLine(id, rec, cb)
    w:defer(function()
      local stops = resolveStops(rec.stops)
      if not (stops and w.lines[id]) then return cb(false) end
      w.lines[id].stops, w.lines[id].name = stops, rec.name
      cb(true)
    end)
  end

  function A.deleteLine(id, cb)
    w:defer(function() w.lines[id] = nil; cb(true) end)
  end

  function A.eventArea(id, name, param)
    local pts = {}
    local function walk(v, depth)
      if type(v) ~= "table" or depth > 8 then return end
      if type(v.x) == "number" and type(v.y) == "number" then pts[#pts + 1] = v end
      if #v == 16 and type(v[13]) == "number" then pts[#pts + 1] = { x = v[13], y = v[14] } end
      for _, c in pairs(v) do walk(c, depth + 1) end
    end
    walk(param, 0)
    if #pts == 0 then return nil end
    local cx, cy = 0, 0
    for _, p in ipairs(pts) do cx, cy = cx + p.x, cy + p.y end
    cx, cy = cx / #pts, cy / #pts
    local r = 0
    for _, p in ipairs(pts) do r = math.max(r, math.sqrt((p.x - cx) ^ 2 + (p.y - cy) ^ 2)) end
    return { x = cx, y = cy, r = r + 150 }
  end

  function A.persist(tbl) w.persisted = json.decode(json.encode(tbl)) end

  function A.saveGame(name)
    if not w.saveDir then return false end
    local f = io.open(w.saveDir .. "/" .. name .. ".sav", "wb")
    if not f then return false end
    f:write(w:serialize())
    f:close()
    return true
  end

  function A.loadGame(name) w.reloadRequested = name end

  function A.log(msg) w.logs[#w.logs + 1] = msg end
  function A.diagnose() return {} end

  return A
end

return W
