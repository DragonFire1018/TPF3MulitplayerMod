-- Simulierte Spielwelt mit derselben Schnittstelle wie lanmp/game_api.lua.
-- Damit lassen sich Mod-Logik und der komplette Ablauf (zwei Spieler + Bridge)
-- ohne das echte Spiel testen.

local json = require "/lanmp/json.lua"
local EngineExec = require "/lanmp/engine_exec.lua"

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
  self.commands = {}         -- Befehle, die erst im nächsten Simulationsschritt wirken
  self.persisted = nil
  self.saveDir = opts.saveDir
  self.clockValue = 0
  self.logs = {}
  self.reloadRequested = nil
  self.terrain = {}          -- "x,y" (10-m-Raster) -> Höhe
  self.markers = {}
  self.sims = 1              -- Zustand der "Einwohner"-Simulation (Determinismus-Test)
  self.noise = opts.noise    -- true: nicht deterministische Simulation (Zufall je Rechner)
  self.stepCmd = opts.stepCmd ~= false
  -- Gleichtakt: feste Simulationsschritte (200 ms Spielzeit) mit Simulationsteil
  -- (engine_exec.lua, wie update/handleEvent des Game-Scripts). Die
  -- "Einwohner" hängen dann von den Bauten ab: eine Aktion, die nicht im
  -- selben Schritt ankommt, zeigt sich in der exakten Prüfung.
  self.discrete = opts.discrete
  self.gtMs = 0
  self.acc = 0
  self.stepsRun = 0
  if self.discrete then
    self:makeScriptState()
  end
  return self
end

-- Zustand des Game-Scripts (state:get()/state:set()) – wie im Spiel nur als
-- Kopie: get() liefert eine Kopie, set() speichert eine Kopie. Der
-- Simulationsteil hat keine eigenen Lua-Variablen (im Spiel laufen update()
-- und handleEvent() in verschiedenen Lua-Zuständen, "Sim Pool 1…10"); jeder
-- Aufruf baut sich ein frisches Exec aus dem Zustand.
function W:makeScriptState()
  local w = self
  local stored = nil                      -- JSON-Text des Zustands
  w.stateSets = 0
  local function get()
    if stored == nil then return nil end
    return json.decode(stored)
  end
  local function set(t)
    stored = json.encode(t)
    w.stateSets = w.stateSets + 1
  end
  w.scriptGet, w.scriptSet = get, set
  local opts = { api = self:api({ immediate = true }), log = function(m) w.logs[#w.logs + 1] = m end }
  -- Hülle mit der alten Schnittstelle (für die Tests): onEvent/update/pending/out
  w.exec = setmetatable({
    onEvent = function(_, p, gt) return EngineExec.eventState(opts, get, set, p, gt) end,
    update = function(_, gt) return EngineExec.updateState(opts, get, set, gt) end,
    pending = function(_)
      local st = get()
      return (st and st.exec and st.exec.queue) and #st.exec.queue or 0
    end,
  }, { __index = function(_, k)
    if k == "out" then
      local st = get()
      return (st and st.exec) or { seq = 0, res = {}, checks = {} }
    end
  end })
end

local function count(t)
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n
end

-- Ein fester Schritt: Befehle (auch Skript-Ereignisse) -> update() des
-- Simulationsteils -> Simulation rechnet 200 ms weiter
function W:discreteStep()
  self:runCommands()
  if self.exec then self.exec:update(self.gtMs) end
  self.gtMs = self.gtMs + 200
  self.gt = self.gtMs / 1000
  self.stepsRun = self.stepsRun + 1
  self.money = self.money + 3 - count(self.edges)
  self.sims = (self.sims * 31 + 7 + count(self.edges) + 3 * count(self.cons) + count(self.vehicles)) % 1000003
  if self.noise then self.sims = (self.sims + math.random(1, 5)) % 1000003 end
  for _, v in pairs(self.vehicles) do
    if v.pos then v.pos = { x = v.pos.x + 1, y = v.pos.y, z = v.pos.z or 0 } end
  end
end

-- Zustand des Game-Scripts, wie ihn die GUI-Seite liest (stateRO:get())
function W:engineState()
  if not self.scriptGet then return nil end
  return self.scriptGet()
end

-- Ein Simulationsschritt (wie api.cmd.debug.makeGamePerformSimulationStepsCmd)
W.STEP = 0.2
function W:runCommands()
  local c = self.commands
  self.commands = {}
  for _, fn in ipairs(c) do fn() end
end

function W:simulate(n)
  if self.discrete then
    for _ = 1, n do self:discreteStep() end
    return
  end
  for _ = 1, n do
    self:runCommands()
    self.gt = self.gt + W.STEP
    self.money = self.money + 3
    self.sims = (self.sims * 31 + 7) % 1000003
    if self.noise then self.sims = (self.sims + math.random(1, 5)) % 1000003 end
    for _, v in pairs(self.vehicles) do
      if v.pos then v.pos = { x = v.pos.x + 1, y = v.pos.y, z = v.pos.z or 0 } end
    end
  end
end

function W:id()
  local id = self.nextId
  self.nextId = self.nextId + 1
  return id
end

function W:defer(fn) self.pending[#self.pending + 1] = fn end

function W:step(dt)
  self.clockValue = self.clockValue + dt
  if self.discrete then
    self.acc = self.acc + dt * self.speed
    while self.acc >= W.STEP - 1e-9 do
      self.acc = self.acc - W.STEP
      self:discreteStep()
    end
    local p = self.pending
    self.pending = {}
    for _, fn in ipairs(p) do fn() end
    return
  end
  self.gt = self.gt + dt * self.speed
  if self.speed > 0 then self:runCommands() end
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

function W:edgeEnds(id)
  local e = self.edges[id]
  return self.nodes[e.n0], self.nodes[e.n1]
end

function W:findEdgeBetween(p0, p1)
  for id, e in pairs(self.edges) do
    local a, b = self.nodes[e.n0], self.nodes[e.n1]
    if (d3(a, p0) < 1 and d3(b, p1) < 1) or (d3(a, p1) < 1 and d3(b, p0) < 1) then return id end
  end
end

-- Signal / Wegpunkt auf eine Kante setzen (param 0..1 ab node0)
function W:placeObject(edgeId, param, model, left, kind, oneWay)
  local e = self.edges[edgeId]
  e.objects = e.objects or {}
  e.objects[#e.objects + 1] = { param = param, model = model, left = left and true or false,
    kind = kind or "SIGNAL", oneWay = oneWay and true or false }
  local a, b = self:edgeEnds(edgeId)
  local pos = { x = a.x + (b.x - a.x) * param, y = a.y + (b.y - a.y) * param, z = 0 }
  return { proposal = { position = pos } }
end

-- Ausbau einer Kante (z.B. Oberleitung): wie im Spiel neue Entity, Signale bleiben
function W:upgradeEdge(edgeId, changes)
  local e = self.edges[edgeId]
  self.edges[edgeId] = nil
  local id = self:id()
  local data = {}
  for k, v in pairs(e.data) do data[k] = v end
  for k, v in pairs(changes) do data[k] = v end
  self.edges[id] = { n0 = e.n0, n1 = e.n1, t0 = e.t0, t1 = e.t1, kind = e.kind, data = data,
    owned = e.owned, objects = e.objects }
  self.money = self.money - 5000
  local a, b = self:edgeEnds(id)
  return id, { proposal = { a = { x = a.x, y = a.y }, b = { x = b.x, y = b.y } } }
end

-- Gelände anheben/absenken (10-m-Raster)
local TSTEP = 10
function W:terraform(center, r, h)
  for x = math.floor((center.x - r) / TSTEP), math.ceil((center.x + r) / TSTEP) do
    for y = math.floor((center.y - r) / TSTEP), math.ceil((center.y + r) / TSTEP) do
      if ((x * TSTEP - center.x) ^ 2 + (y * TSTEP - center.y) ^ 2) <= r * r then
        self.terrain[x .. "," .. y] = h
      end
    end
  end
  self.money = self.money - 3000
  return { terrain = true,
    proposal = { a = { x = center.x - r, y = center.y - r }, b = { x = center.x + r, y = center.y + r } } }
end

function W:buildConstruction(fileName, pos, cost, params)
  local id = self:id()
  self.cons[id] = { fileName = fileName, params = params or {},
    transf = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, pos.x, pos.y, pos.z or 0, 1 },
    pos = { x = pos.x, y = pos.y, z = pos.z or 0 }, owned = true }
  self.money = self.money - (cost or 0)
  return id, { result = { transf = self.cons[id].transf }, timeBuilt = self.discrete and self.gtMs or nil }
end

function W:buyVehicleLocal(depotId, models, cost)
  local c = self.cons[depotId]
  local id = self:id()
  self.vehicles[id] = { pos = { x = c.pos.x, y = c.pos.y, z = 0 }, name = "Fahrzeug " .. id,
    config = { models = models }, stop = 0, bought = self.discrete and self.gtMs or nil }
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
    edges[#edges + 1] = e.kind .. ":" .. k1 .. "-" .. k2 .. ((e.data and e.data.catenary) and "+Oberleitung" or "")
  end
  table.sort(edges)
  local objects = {}
  for _, e in pairs(self.edges) do
    local a, b = self.nodes[e.n0], self.nodes[e.n1]
    for _, o in ipairs(e.objects or {}) do
      local x, y = a.x + (b.x - a.x) * o.param, a.y + (b.y - a.y) * o.param
      -- Seite in Weltrichtung ausdrücken (unabhängig von der Kantenrichtung)
      local left = o.left
      if b.x < a.x or (b.x == a.x and b.y < a.y) then left = not left end
      objects[#objects + 1] = string.format("%s:%s@%.0f,%.0f/%s", o.kind, o.model, x, y, left and "L" or "R")
    end
  end
  table.sort(objects)
  local terrain = {}
  for k, h in pairs(self.terrain) do
    if h ~= 0 then terrain[#terrain + 1] = k .. "=" .. h end
  end
  table.sort(terrain)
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
  return { edges = edges, objects = objects, cons = cons, lines = lines, vehicles = vehicles,
    terrainCells = #terrain, terrainHash = table.concat(terrain, ";") }
end

-- Speichern / Laden -------------------------------------------------------------

function W:serialize()
  return json.encode({ nextId = self.nextId, nodes = self.nodes, edges = self.edges, cons = self.cons,
    vehicles = self.vehicles, lines = self.lines, money = self.money, gt = self.gt,
    persisted = self.persisted, terrain = self.terrain, sims = self.sims })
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
  w.gtMs = math.floor((data.gt or 0) * 1000 + 0.5)
  w.persisted = data.persisted
  w.terrain = data.terrain or {}
  w.sims = data.sims or 1
  return w
end

-- Adapter-Schnittstelle ------------------------------------------------------------

-- opts.immediate: wie im Engine-Zustand – Befehle wirken sofort, der Rückruf
-- kommt sofort (für den Simulationsteil engine_exec.lua)
function W:api(opts)
  local w = self
  local A = {}
  local immediate = opts and opts.immediate
  local function defer(fn)
    if immediate then fn() else w:defer(fn) end
  end

  function A.clock() return w.clockValue end
  function A.wallClock() return os.time() end
  function A.getGameTime() return w.gt end
  function A.getGameTimeMs() return w.discrete and w.gtMs or math.floor(w.gt * 1000 + 0.5) end
  function A.eventTime(param) return type(param) == "table" and param.timeBuilt or nil end
  -- wie makeScriptingSendEventCmd: wirkt im nächsten Simulationsschritt
  function A.sendEngine(param, cb)
    local data = json.decode(json.encode(param))
    w.commands[#w.commands + 1] = function()
      if w.exec then w.exec:onEvent(data, w.gtMs) end
      w.engineEvents = (w.engineEvents or 0) + 1
      if cb then w:defer(function() cb(true) end) end
    end
    return true
  end
  function A.getGameSpeed() return w.speed end
  function A.setGameSpeed(s) w.speed = s end
  function A.getMoney() return w.money end
  function A.getCamera() return { x = w.cam.x, y = w.cam.y, dist = w.cam.dist } end
  function A.setCamera(c) w.cam = { x = c.x, y = c.y, dist = c.dist or 500 } end
  function A.getCursorPos() return w.cursor end

  local function edgeRec(id, e)
    local a, b = w.nodes[e.n0], w.nodes[e.n1]
    local objs = {}
    for i, o in ipairs(e.objects or {}) do
      objs[i] = { param = o.param, model = o.model, left = o.left, kind = o.kind, oneWay = o.oneWay }
    end
    return { id = id, p0 = { x = a.x, y = a.y, z = a.z }, p1 = { x = b.x, y = b.y, z = b.z },
      t0 = e.t0, t1 = e.t1, kind = e.kind, data = e.data, owned = e.owned, objects = objs }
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

  function A.edgeStillThere(id, p0, p1)
    local e = w.edges[id]
    if not e or not p0 or not p1 then return false end
    local a, b = w.nodes[e.n0], w.nodes[e.n1]
    local function same(u, v) return math.abs(u.x - v.x) + math.abs(u.y - v.y) < 1.0 end
    return (same(a, p0) and same(b, p1)) or (same(a, p1) and same(b, p0))
  end

  function A.applyBuild(op, cb)
    defer(function()
      local removedEdges = {}
      for _, r in ipairs(op.edgesRemove or {}) do
        for id, e in pairs(w.edges) do
          local rec = edgeRec(id, e)
          if (d3(rec.p0, r.p0) < 1 and d3(rec.p1, r.p1) < 1) or (d3(rec.p0, r.p1) < 1 and d3(rec.p1, r.p0) < 1) then
            removedEdges[#removedEdges + 1] = { p0 = rec.p0, p1 = rec.p1, objects = e.objects or {} }
            w.edges[id] = nil
            break
          end
        end
      end
      for _, e in ipairs(op.edgesAdd or {}) do
        local id = w:addEdge(e.p0, e.p1, e.kind, e.data, 10000)
        w.edges[id].t0, w.edges[id].t1 = e.t0, e.t1
        if e.town then w.edges[id].owned = false end
        -- wie game_api: ersetzt die Kante eine entfernte, bleiben deren Objekte erhalten
        for _, old in ipairs(removedEdges) do
          local same = d3(old.p0, e.p0) < 1 and d3(old.p1, e.p1) < 1
          local rev = d3(old.p0, e.p1) < 1 and d3(old.p1, e.p0) < 1
          if same or rev then
            local objs = {}
            for _, x in ipairs(old.objects) do
              objs[#objs + 1] = { param = same and x.param or 1 - x.param, left = (same and x.left) or (rev and not x.left),
                model = x.model, kind = x.kind, oneWay = x.oneWay }
            end
            w.edges[id].objects = objs
            break
          end
        end
      end
      -- Kanten-Objekte: param/Seite liegen normalisiert vor (p0 -> p1)
      local function onEdge(o)
        local eid = w:findEdgeBetween(o.p0, o.p1)
        if not eid then return nil end
        local a = w:edgeEnds(eid)
        if d3(a, o.p0) < 1 then return eid, o.param, o.left end
        return eid, 1 - o.param, not o.left
      end
      for _, o in ipairs(op.objectsRemove or {}) do
        local eid, param, left = onEdge(o)
        if eid then
          local objs = w.edges[eid].objects or {}
          for i = #objs, 1, -1 do
            if math.abs(objs[i].param - param) < 0.02 and objs[i].model == o.model and objs[i].left == left then
              table.remove(objs, i)
            end
          end
        end
      end
      for _, o in ipairs(op.objectsAdd or {}) do
        local eid, param, left = onEdge(o)
        if eid then
          local e = w.edges[eid]
          e.objects = e.objects or {}
          local dup = false
          for _, x in ipairs(e.objects) do
            if math.abs(x.param - param) < 0.02 and x.model == o.model and x.left == left then dup = true end
          end
          if not dup then
            e.objects[#e.objects + 1] = { param = param, model = o.model, left = left, kind = o.kind,
              oneWay = o.oneWay }
            w.money = w.money - 2000
          end
        end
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
      res[id] = { pos = v.pos, line = v.line, stop = v.stop, name = v.name, config = v.config, bought = v.bought }
    end
    return res
  end

  function A.listLines()
    local res = {}
    for id, l in pairs(w.lines) do res[id] = { name = l.name, stops = l.stops, color = l.color } end
    return res
  end

  function A.buyVehicle(rec, cb)
    defer(function()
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

  function A.replaceVehicle(id, config, cb)
    defer(function()
      if not w.vehicles[id] then return cb(false) end
      w.vehicles[id].config = config
      w.money = w.money - 50000
      cb(true)
    end)
  end

  function A.sellVehicle(id, cb)
    defer(function() w.vehicles[id] = nil; cb(true) end)
  end

  function A.setVehicleLine(vid, lineId, stop, cb)
    defer(function()
      local v = w.vehicles[vid]
      if not v then return cb(false) end
      v.line, v.stop = lineId, stop or 0
      cb(true)
    end)
  end

  function A.renameEntity(id, name, cb)
    defer(function()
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
    defer(function()
      local stops = resolveStops(rec.stops)
      if not stops then return cb(false) end
      local id = w:id()
      w.lines[id] = { name = rec.name, stops = stops, color = rec.color }
      cb(true, id)
    end)
  end

  function A.updateLine(id, rec, cb)
    defer(function()
      local stops = resolveStops(rec.stops)
      if not (stops and w.lines[id]) then return cb(false) end
      w.lines[id].stops, w.lines[id].name, w.lines[id].color = stops, rec.name, rec.color
      cb(true)
    end)
  end

  function A.deleteLine(id, cb)
    defer(function() w.lines[id] = nil; cb(true) end)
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

  -- Gelände: wie im Spiel nur erkennbar, nicht per Befehl übertragbar
  function A.isTerrainChange(param) return type(param) == "table" and param.terrain == true end

  function A.setMarker(id, pos, r, color, filled, noBuild)
    w.markers[id] = { pos = { x = pos.x, y = pos.y }, r = r, color = color, filled = filled, noBuild = noBuild }
    if noBuild then w.noBuildZones = (w.noBuildZones or 0) + 1 end
  end
  function A.clearMarker(id) w.markers[id] = nil end

  -- wie im Spiel: ein Befehl wirkt erst im nächsten Simulationsschritt (bei
  -- stehendem Spiel erst bei einem Schritt-Befehl), der Rückruf danach
  function A.persist(tbl, cb)
    local data = json.decode(json.encode(tbl))
    w.commands[#w.commands + 1] = function()
      w.persisted = data
      if cb then w:defer(function() cb(true) end) end
    end
  end

  -- wie app.saveGame(name, callBack): Rückmeldung erst später
  function A.saveGame(name, cb)
    local f = w.saveDir and io.open(w.saveDir .. "/" .. name .. ".sav", "wb")
    if not f then return cb(false) end
    f:write(w:serialize())
    f:close()
    defer(function() cb(true) end)
  end

  function A.loadGame(name) w.reloadRequested = name; return true end
  function A.saveGameNames() return {} end
  function A.bookMoney(amount, cb)
    w.commands[#w.commands + 1] = function()
      w.money = w.money + math.floor(amount + 0.5)
      if cb then w:defer(function() cb(true) end) end
    end
  end
  function A.userDataFolder() return "(Test)" end

  function A.log(msg) w.logs[#w.logs + 1] = msg end
  function A.diagnose() return {} end

  function A.performSimulationSteps(n, cb)
    if not w.stepCmd then return cb(false, "attempt to index field 'debug' (a nil value)") end
    defer(function() w:simulate(n); cb(true) end)
  end

  function A.simFingerprint(opts)
    local noIds = type(opts) == "table" and opts.noIds
    local ids = {}
    for id in pairs(w.vehicles) do ids[#ids + 1] = id end
    table.sort(ids)
    local parts = {}
    for _, id in ipairs(ids) do
      local p = w.vehicles[id].pos or { x = 0, y = 0 }
      parts[#parts + 1] = noIds and string.format("%.2f,%.2f;", p.x, p.y) or string.format("%d:%.2f,%.2f;", id, p.x, p.y)
    end
    if noIds then table.sort(parts) end
    return { gt = string.format("%.3f", w.gt), money = tostring(w.money), vehicles = table.concat(parts),
      persons = tostring(w.sims), buildings = "?: nicht verfügbar" }
  end

  return A
end

return W
