-- Anwesenheit: wo schaut / baut der andere Spieler gerade?
-- Kamera, Mausposition im Gelände und aktives Werkzeug werden ~5x pro
-- Sekunde übertragen (nur bei Änderung).

local util = require "/lanmp/util.lua"

local Presence = {}
Presence.__index = Presence

-- Werkzeug-IDs aus den builder.proposal*-Ereignissen (laut TF3-Referenz);
-- andere IDs werden unverändert angezeigt.
Presence.TOOL_NAMES = {
  trackBuilder = "baut Gleise",
  streetBuilder = "baut Straßen",
  constructionBuilder = "baut Gebäude/Bahnhof",
  streetTerminalBuilder = "baut Haltestelle",
  bulldozer = "reißt ab",
}

function Presence.new()
  local self = setmetatable({}, Presence)
  self.remote = {}       -- pid -> { name, cam, cursor, tool, toolAt, at }
  self.localTool = nil
  self.localToolAt = 0
  self.lastSent = nil
  self.lastSentAt = -1
  return self
end

function Presence:setLocalTool(id, now)
  if id and id ~= "" then
    self.localTool = id
    self.localToolAt = now
  end
end

-- Baut die zu sendende Nachricht (oder nil, wenn sich nichts geändert hat).
function Presence:makeMessage(cam, cursor, now)
  local tool = self.localTool
  if tool and now - self.localToolAt > 10 then tool = nil end
  local msg = { t = "presence", cam = cam, cursor = cursor, tool = tool }
  local sig = util.signature({ cam and util.rvec(cam, 2), cursor and util.rvec(cursor, 2), tool })
  if sig == self.lastSent and now - self.lastSentAt < 2 then return nil end
  self.lastSent = sig
  self.lastSentAt = now
  return msg
end

function Presence:onRemote(msg, now)
  if not msg.from then return end
  local p = self.remote[msg.from] or {}
  p.cam = msg.cam or p.cam
  p.cursor = msg.cursor or p.cursor
  if msg.tool ~= p.tool then p.toolAt = now end
  p.tool = msg.tool
  p.at = now
  self.remote[msg.from] = p
end

function Presence.describeTool(tool)
  if not tool then return "schaut zu" end
  return Presence.TOOL_NAMES[tool] or tool
end

-- Punkt, an dem der Spieler gerade ist (Maus bevorzugt, sonst Kamera)
function Presence.focus(p)
  if not p then return nil end
  return p.cursor or p.cam
end

return Presence
