-- Geländeanpassung der Hilfs-Konstruktion lanmp_terrain.con:
-- params.lanmpTerrain = { step = Abstand (m), w, h = Punkte je Richtung,
--   z = { Höhen zeilenweise, absolut } }; die Konstruktion liegt bei (x0, y0, 0).
-- Je Zelle zwei Dreiecke mit Anpassung "EQUAL" (Gelände = genau diese Fläche).
local MARKER = "::/assets/markers/marker_exclamation.mdl"

local function faces(t)
	local out = {}
	if type(t) ~= "table" or type(t.z) ~= "table" then return out end
	local w, h, s = tonumber(t.w) or 0, tonumber(t.h) or 0, tonumber(t.step) or 4
	if w < 2 or h < 2 or #t.z < w * h then return out end
	local function p(i, j) return { i * s, j * s, t.z[j * w + i + 1], 1 } end
	for j = 0, h - 2 do
		for i = 0, w - 2 do
			out[#out + 1] = { p(i, j), p(i + 1, j), p(i + 1, j + 1) }
			out[#out + 1] = { p(i, j), p(i + 1, j + 1), p(i, j + 1) }
		end
	end
	return out
end

function data()
	return {
		updateFn = function(_, params)
			local f = faces(params and params.lanmpTerrain)
			-- ein Modell braucht die Konstruktion; es steht nur einen Augenblick
			return { subconstructions = { {
				models = { { id = MARKER, transf = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, -50, 1 } } },
				terrainAlignmentLists = { { type = "EQUAL", faces = f } },
			} } }
		end,
		faces = faces,
	}
end
