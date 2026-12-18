-- LAN-Multiplayer: formt das Gelände auf die Höhen, die ein Mitspieler mit dem
-- Geländewerkzeug hergestellt hat, und wird danach gleich wieder entfernt.
-- Nur die Mod baut sie (kein Eintrag in den Baumenüs: yearTo = 0).
function data()
	return {
		description = {
			name = "LAN-MP Gelände",
			description = "Geländeform eines Mitspielers",
			icon = "",
		},
		params = {},
		order = 100002,
		skipCollision = true,
		autoRemovable = true,
		updateScript = {
			fileName = "lanmp_terrain.script@updateFn",
			params = {},
		},
		availability = { yearFrom = 0, yearTo = 0 },
	}
end
