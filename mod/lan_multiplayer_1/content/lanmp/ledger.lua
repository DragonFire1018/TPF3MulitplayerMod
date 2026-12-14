-- Firmenkassen: jeder Spieler hat ein eigenes (virtuelles) Konto.
--
-- Das Spiel kennt nur EINE Spielerkasse. Die Mod teilt deren Bewegungen auf:
--   * Baukosten: werden dem Spieler belastet, der gebaut hat (Geld vorher/nachher).
--   * Laufendes Ergebnis (Einnahmen - Unterhalt): wird nach Linien-Gewinn
--     aufgeteilt, wenn das Spiel ihn liefert, sonst nach Anzahl Fahrzeugen.
-- Nur der Gastgeber rechnet; die anderen zeigen seine Zahlen an.

local util = require "/lanmp/util.lua"

local Ledger = {}
Ledger.__index = Ledger

function Ledger.new(store, startCapital)
  local self = setmetatable({}, Ledger)
  self.store = store
  store.accounts = store.accounts or {}
  self.startCapital = startCapital or 5000000
  self.lastMoney = nil
  self.pendingCost = 0       -- in diesem Intervall bereits zugeordnete Kosten
  return self
end

function Ledger:ensure(pid, name)
  local a = self.store.accounts[pid]
  if not a then
    a = { balance = self.startCapital, built = 0, income = 0, name = name or pid }
    self.store.accounts[pid] = a
  end
  if name then a.name = name end
  return a
end

-- Baukosten (positiv = Ausgabe) einem Spieler zuordnen.
function Ledger:charge(pid, cost)
  if not cost or cost == 0 then return end
  local a = self:ensure(pid)
  a.balance = a.balance - cost
  a.built = a.built + cost
  self.pendingCost = self.pendingCost + cost
end

-- Periodisch aufrufen (nur Gastgeber). money = aktuelle Spielerkasse.
-- shares: { pid = Gewicht } für das laufende Ergebnis.
function Ledger:settle(money, shares)
  if self.lastMoney == nil then
    self.lastMoney = money
    self.pendingCost = 0
    return 0
  end
  local delta = money - self.lastMoney
  self.lastMoney = money
  -- Was nicht schon als Baukosten verbucht wurde, ist laufendes Ergebnis.
  local operating = delta + self.pendingCost
  self.pendingCost = 0
  if operating == 0 then return 0 end
  local total = 0
  for _, w in pairs(shares) do total = total + w end
  if total <= 0 then
    shares, total = {}, 0
    for pid in pairs(self.store.accounts) do shares[pid] = 1; total = total + 1 end
    if total == 0 then return operating end
  end
  for pid, w in pairs(shares) do
    if w > 0 then
      local part = operating * w / total
      local a = self:ensure(pid)
      a.balance = a.balance + part
      a.income = a.income + part
    end
  end
  return operating
end

function Ledger:canAfford(pid, amount)
  local a = self.store.accounts[pid]
  return not a or a.balance >= (amount or 0)
end

function Ledger:snapshot()
  local res = {}
  for pid, a in pairs(self.store.accounts) do
    res[pid] = { balance = math.floor(a.balance), built = math.floor(a.built),
      income = math.floor(a.income), name = a.name }
  end
  return res
end

function Ledger.describe(acc)
  return util.formatMoney(acc.balance)
end

return Ledger
