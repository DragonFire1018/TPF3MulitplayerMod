-- Gleiche Rechnung auf allen PCs: Hilfen für den Lua-Teil der Simulation.
--
-- Die Skripte des Spiels (Städte, Industrien, Kredite, Bauwerk-Skripte …)
-- laufen in der Simulation in Lua. Zwei Dinge darin rechnen nicht auf jedem
-- PC gleich (Befund des Projekts MPFever, docs/RESEARCH.md dort, Abschnitte 3
-- und 6.2; MPFever behebt den ersten Punkt im Spiel selbst):
--
--  1. math.random: jeder PC zieht andere Zahlen.
--     -> random(): die Zahl hängt nur von der Spielzeit, der Stelle im Code
--        (Datei und Zeile) und davon ab, wie oft diese Stelle zu dieser
--        Spielzeit schon gezogen hat. math.randomseed(n) startet für die Datei
--        der Stelle eine eigene Folge ab n (Bauwerk-Skripte setzen den Seed aus
--        ihren Parametern).
--  2. pairs(): Lua 5.2 mischt Texte mit einem zufälligen Startwert je Prozess.
--     Tabellen mit Text-Schlüsseln werden deshalb auf jedem PC in anderer
--     Reihenfolge durchlaufen, und die Skripte handeln in dieser Reihenfolge.
--     -> sortedPairs: Tabellen mit Text-Schlüsseln werden sortiert durchlaufen
--        (Zahlen, dann Texte, dann Wahrheitswerte; andere Schlüssel in der
--        ursprünglichen Reihenfolge). Tabellen ohne Text-Schlüssel laufen
--        unverändert (deren Reihenfolge hängt nicht vom Startwert ab).
--     OFFEN: ob die Skripte des Spiels das globale pairs zur Laufzeit holen
--     (dann wirkt es) oder vorher in eine lokale Variable kopiert haben, und
--     wie viel Rechenzeit das Sortieren kostet. Darum nur auf Wunsch
--     (Einstellung "reihenfolge = sortiert"); der Schritt-Lockstep zeigt mit
--     seinen exakten Prüfungen, ob es hilft.
--
-- Eingesetzt wird beides nur im Schritt-Lockstep und nur beim ersten
-- update() nach dem Laden (Flags im Spielstand), damit es auf allen PCs ab
-- demselben Schritt gilt. Eigene Umsetzung; Idee und Befund von MPFever.

local D = {}

local MOD32 = 4294967296

-- 32-Bit-Mischfunktion in Gleitkomma (jedes Teilprodukt bleibt unter 2^53)
local function mul32(a, b)
  local ah, al = math.floor(a / 65536), a % 65536
  return ((ah * b) % 65536 * 65536 + al * b) % MOD32
end

function D.mix(h)
  h = h % MOD32
  for _ = 1, 3 do
    h = mul32(h, 2654435761)
    h = (h + math.floor(h / 32768)) % MOD32
    h = mul32(h, 2246822519)
    h = (h + math.floor(h / 8192)) % MOD32
  end
  return h
end

-- FNV-1a-ähnlicher Hash eines Textes (deterministisch, ohne Bitoperatoren)
function D.hashString(s)
  local h = 2166136261
  for i = 1, #s do
    h = (h + s:byte(i)) % MOD32
    h = mul32(h, 16777619)
  end
  return h
end

-- Stelle des Aufrufers: nur der Dateiname (die Ordner von Spiel und Mods
-- unterscheiden sich zwischen den PCs) und die Zeile.
local function callSite(getinfo, level)
  if not getinfo then return "?", "?" end
  local ok, info = pcall(getinfo, level, "Sl")
  if not ok or type(info) ~= "table" then return "?", "?" end
  local file = tostring(info.source or "?"):gsub("\\", "/"):match("([^/]*)$") or "?"
  return file .. ":" .. tostring(info.currentline), file
end

-- Erzeugt deterministische random/randomseed.
-- opts.gameTime(): Spielzeit (gleich auf allen PCs), opts.getinfo: debug.getinfo (oder nil)
function D.makeRandom(opts)
  local gameTime = opts.gameTime
  local getinfo = opts.getinfo
  local origSeed = opts.origSeed
  local lastT, counts, seeds = nil, {}, {}
  local function now()
    local ok, t = pcall(gameTime)
    t = ok and tonumber(t) or 0
    if t ~= lastT then lastT, counts, seeds = t, {}, {} end
    return t
  end
  local function draw(site, file)
    local t = now()
    local s = seeds[file]
    local h
    if s then
      s.n = s.n + 1
      h = D.mix(s.seed + mul32(s.n, 2654435769))
    else
      local n = (counts[site] or 0) + 1
      counts[site] = n
      h = D.mix(t % MOD32 + mul32(n, 2654435769) + D.hashString(site))
    end
    return h / MOD32
  end
  local function random(m, n)
    local site, file = callSite(getinfo, 3)
    local x = draw(site, file)
    if m == nil then return x end
    if n == nil then m, n = 1, m end
    m, n = math.floor(m), math.floor(n)
    if n < m then error("bad argument #2 to 'random' (interval is empty)", 2) end
    return m + math.floor(x * (n - m + 1))
  end
  local function randomseed(x)
    now()
    local _, file = callSite(getinfo, 3)
    seeds[file] = { seed = D.mix(math.floor(tonumber(x) or 0) % MOD32), n = 0 }
    if origSeed then pcall(origSeed, x) end
  end
  return random, randomseed
end

local TYPE_RANK = { number = 1, string = 2, boolean = 3 }

-- pairs, das Tabellen mit Text-Schlüsseln sortiert durchläuft
function D.makeSortedPairs(origPairs, origNext)
  local function sortedPairs(t)
    if type(t) ~= "table" then return origPairs(t) end
    local mt = getmetatable(t)
    -- (ohne rawget: die Lua-Zustände des Spiels haben es nicht, siehe D.install)
    if mt ~= nil and (type(mt) ~= "table" or mt.__pairs ~= nil) then return origPairs(t) end
    -- schneller Weg: ohne Text-Schlüssel ist die Reihenfolge ohnehin gleich
    local hasString = false
    local k = origNext(t)
    while k ~= nil do
      if type(k) == "string" then hasString = true; break end
      k = origNext(t, k)
    end
    if not hasString then return origNext, t, nil end
    local keys, n, onlyStrings = {}, 0, true
    k = origNext(t)
    while k ~= nil do
      n = n + 1
      keys[n] = k
      if onlyStrings and type(k) ~= "string" then onlyStrings = false end
      k = origNext(t, k)
    end
    if onlyStrings then
      table.sort(keys)          -- häufigster Fall: eingebauter Textvergleich (schnell)
    else
      local pos = {}
      for i = 1, n do pos[keys[i]] = i end
      table.sort(keys, function(a, b)
        local ta, tb = type(a), type(b)
        local ra, rb = TYPE_RANK[ta] or 4, TYPE_RANK[tb] or 4
        if ra ~= rb then return ra < rb end
        if ra == 1 or ra == 2 then
          if a ~= b then return a < b end
          return false
        end
        if ra == 3 then
          if a ~= b then return a == false end
          return false
        end
        return pos[a] < pos[b]
      end)
    end
    local i = 0
    local function iter()
      while true do
        i = i + 1
        local key = keys[i]
        if key == nil then return nil end
        local v = t[key]
        if v ~= nil then return key, v end   -- unterwegs gelöschte Einträge auslassen
      end
    end
    return iter, t, nil
  end
  return sortedPairs
end

-- In einen Lua-Zustand (env, z.B. _G) einsetzen. Nur einmal je Zustand.
-- opts: random=true/false, order=true/false, gameTime=function, log=function
-- Ohne rawget/rawset: Die Lua-Zustände der Simulation haben sie nicht (im
-- Spiel 0.5.14: "attempt to call global 'rawget' (a nil value)" aus jedem
-- "Sim Pool"); bis dahin waren die Hilfen im Spiel nie aktiv.
function D.install(env, opts)
  env = env or _G
  local res = {}
  local math_ = env.math
  if opts.random and type(math_) == "table" and not D.randomInstalled then
    local dbg = env.debug
    local random, randomseed = D.makeRandom({ gameTime = opts.gameTime,
      getinfo = type(dbg) == "table" and dbg.getinfo or nil, origSeed = math_.randomseed })
    D.origRandom, D.origRandomseed = math_.random, math_.randomseed
    math_.random, math_.randomseed = random, randomseed
    D.randomInstalled = true
    res[#res + 1] = "Zufall"
  end
  if opts.order and not D.orderInstalled then
    D.origPairs = env.pairs
    env.pairs = D.makeSortedPairs(D.origPairs, env.next)
    D.orderInstalled = true
    res[#res + 1] = "Reihenfolge"
  end
  if opts.log and #res > 0 then
    opts.log("Gleichlauf-Hilfen in der Simulation aktiv: " .. table.concat(res, ", "))
  end
  return res
end

return D
