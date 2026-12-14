-- Game-Script der LAN-Multiplayer-Mod (Ressourcentyp ".gs.lua": das Spiel
-- findet es an der Dateiendung, eine Registrierung ist nicht nötig).
function data()
	return {
		updateScript = {
			fileName = "lan_multiplayer.script@update",
		},
		handleEventScript = {
			fileName = "lan_multiplayer.script@handleEvent",
		},
		guiUpdateScript = {
			fileName = "lan_multiplayer.script@guiUpdate",
		},
		guiHandleEventScript = {
			fileName = "lan_multiplayer.script@guiHandleEvent",
		},
	}
end
