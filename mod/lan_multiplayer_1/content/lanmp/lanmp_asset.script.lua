-- Modelle der Hilfs-Konstruktion lanmp_asset.con:
-- params.lanmpModels = { { id = Modell ("::/…"), transf = 16 Zahlen relativ zur Konstruktion } }
local MARKER = "::/assets/markers/marker_exclamation.mdl"

local function models(params)
	local out = {}
	local list = params and params.lanmpModels
	if type(list) ~= "table" then return out end
	for _, m in ipairs(list) do
		if type(m) == "table" and type(m.id) == "string" and type(m.transf) == "table" and #m.transf == 16 then
			out[#out + 1] = { id = m.id, transf = m.transf }
		end
	end
	return out
end

function data()
	return {
		updateFn = function(_, params)
			local ms = models(params)
			if #ms == 0 then
				ms[1] = { id = MARKER, transf = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 } }
			end
			return { subconstructions = { { models = ms, terrainAlignmentLists = { { type = "EQUAL", faces = {} } } } } }
		end,
		models = models,
	}
end
