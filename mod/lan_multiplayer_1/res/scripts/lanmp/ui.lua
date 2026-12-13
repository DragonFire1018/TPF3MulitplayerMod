-- Oberfläche im Spiel: Fenster "LAN Multiplayer" mit Mitspielern, Firmenkassen,
-- Sync-Status, Chat und Knöpfen (Hinspringen / Folgen / Resync).
-- Benutzt api.gui (wie TF2). Alles ist abgesichert: schlägt die GUI fehl,
-- läuft die Synchronisation trotzdem weiter.

local util = require "lanmp/util"

local UI = {}
UI.__index = UI

local MAX_PLAYERS = 6

local function txt(s) return api.gui.comp.TextView.new(s or "") end
local function btn(label, fn)
  local b = api.gui.comp.Button.new(txt(label), true)
  b:onClick(function()
    local ok, err = pcall(fn)
    if not ok then print("[LAN-MP] UI-Fehler: " .. tostring(err)) end
  end)
  return b
end

function UI.new(session)
  local self = setmetatable({}, UI)
  self.session = session
  self.ok = pcall(function() self:build() end)
  return self
end

function UI:build()
  local s = self.session
  local layout = api.gui.layout.BoxLayout.new("VERTICAL")
  self.header = txt("LAN Multiplayer – warte auf Bridge …")
  self.syncText = txt("")
  self.noticeText = txt("")
  layout:addItem(self.header)
  layout:addItem(self.syncText)
  layout:addItem(self.noticeText)

  self.rows = {}
  for i = 1, MAX_PLAYERS do
    local row = api.gui.layout.BoxLayout.new("HORIZONTAL")
    local label = txt("")
    local jump = btn("Hinspringen", function()
      local r = self.rows[i]; if r.pid then s:jumpTo(r.pid) end
    end)
    local follow = btn("Folgen", function()
      local r = self.rows[i]; if r.pid then s:toggleFollow(r.pid) end
    end)
    row:addItem(label); row:addItem(jump); row:addItem(follow)
    local holder = api.gui.comp.Component.new("lanmpRow" .. i)
    holder:setLayout(row)
    layout:addItem(holder)
    self.rows[i] = { holder = holder, label = label, jump = jump, follow = follow }
  end

  self.chatText = txt("")
  layout:addItem(self.chatText)
  local chatRow = api.gui.layout.BoxLayout.new("HORIZONTAL")
  self.chatInput = api.gui.comp.TextInputField.new("Nachricht …")
  chatRow:addItem(self.chatInput)
  chatRow:addItem(btn("Senden", function()
    s:sendChat(self.chatInput:getText())
    self.chatInput:setText("", false)
  end))
  local chatHolder = api.gui.comp.Component.new("lanmpChat")
  chatHolder:setLayout(chatRow)
  layout:addItem(chatHolder)

  local actions = api.gui.layout.BoxLayout.new("HORIZONTAL")
  actions:addItem(btn("Resync", function() s:requestResync() end))
  actions:addItem(btn("Diagnose", function() self.showDiag = not self.showDiag end))
  local actionsHolder = api.gui.comp.Component.new("lanmpActions")
  actionsHolder:setLayout(actions)
  layout:addItem(actionsHolder)
  self.diagText = txt("")
  layout:addItem(self.diagText)

  self.window = api.gui.comp.Window.new("LAN Multiplayer", layout)
  self.window:setPosition(40, 120)
  self.window:addHideOnCloseHandler()

  -- Knopf in der Statusleiste unten zum Öffnen des Fensters
  pcall(function()
    local open = btn("LAN-MP", function() self.window:setVisible(true, false) end)
    api.gui.util.getById("gameInfo"):getLayout():addItem(open)
    self.statusButton = open
  end)
end

local function playerLine(p)
  local parts = { (p.isMe and "► " or "") .. tostring(p.name) .. " [" .. p.id .. "]" }
  if not p.isMe then parts[#parts + 1] = p.connected and p.tool or "getrennt" end
  if p.account then parts[#parts + 1] = "Kasse " .. util.formatMoney(p.account.balance) end
  parts[#parts + 1] = p.vehicles .. " Fzg."
  if p.distance then parts[#parts + 1] = string.format("%.1f km entfernt", p.distance / 1000) end
  if p.following then parts[#parts + 1] = "(folge)" end
  return table.concat(parts, " · ")
end

function UI:update(vm)
  if not self.ok then return end
  local head
  if not vm.bridge then
    head = "Bridge nicht gestartet – bitte 'lanmp-bridge' auf diesem PC starten."
  elseif vm.role == "host" then
    head = "Gastgeber · " .. #vm.players .. " Spieler"
  elseif not vm.active then
    head = "Mitspieler · noch nicht synchron – Sitzungs-Spielstand laden"
  else
    head = "Mitspieler · verbunden mit " .. tostring(vm.host)
  end
  self.header:setText(head)
  local sync = "Zeit: " .. tostring(vm.sync) .. string.format(" · Aktionen gesendet %d, angewendet %d, Fehler %d",
    vm.stats.sent, vm.stats.applied, vm.stats.failed)
  if vm.diverged then sync = sync .. " · ⚠ Welten weichen ab – Resync empfohlen" end
  self.syncText:setText(sync)
  self.noticeText:setText(vm.notice or "")

  for i, row in ipairs(self.rows) do
    local p = vm.players[i]
    row.pid = p and p.id
    row.holder:setVisible(p ~= nil, false)
    if p then
      row.label:setText(playerLine(p))
      row.jump:setVisible(not p.isMe, false)
      row.follow:setVisible(not p.isMe, false)
    end
  end

  local chat = {}
  for i = math.max(1, #vm.chat - 4), #vm.chat do
    chat[#chat + 1] = tostring(vm.chat[i].from) .. ": " .. tostring(vm.chat[i].text)
  end
  self.chatText:setText(table.concat(chat, "\n"))

  if self.showDiag then
    local lines = {}
    local api_ = self.session.api
    for _, d in ipairs(api_.diagnose and api_.diagnose() or {}) do
      lines[#lines + 1] = (d.ok and "OK   " or "FEHL ") .. d.name .. (d.ok and "" or (": " .. tostring(d.info)))
    end
    for i = math.max(1, #vm.log - 6), #vm.log do lines[#lines + 1] = vm.log[i] end
    self.diagText:setText(table.concat(lines, "\n"))
  else
    self.diagText:setText("")
  end
end

return UI
