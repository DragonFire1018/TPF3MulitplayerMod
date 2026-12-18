-- LAN-Multiplayer: Bäume, Pflanzen und Steine, die ein Mitspieler mit dem
-- Asset-Pinsel gesetzt hat (Modelle als Parameter). Nur die Mod baut sie, nie
-- ein Spieler (kein Eintrag in den Baumenüs: yearTo = 0).
-- Kollision und automatisches Entfernen wie beim Pinsel des Spiels: Eine
-- Straße, die später durch die Bäume gebaut wird, nimmt sie überall mit.
function data()
	return {
		description = {
			name = "LAN-MP Bäume/Steine",
			description = "Bäume, Pflanzen und Steine eines Mitspielers",
			icon = "",
		},
		params = {},
		order = 100001,
		skipCollision = false,
		autoRemovable = true,
		updateScript = {
			fileName = "lanmp_asset.script@updateFn",
			params = {},
		},
		availability = { yearFrom = 0, yearTo = 0 },
	}
end
