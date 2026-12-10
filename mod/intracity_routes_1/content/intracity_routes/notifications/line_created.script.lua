-- What the "intracity route created" notification shows. Runs in the GUI.
-- Same shape as the game's own types (e.g. ::/game_mechanics/notifications/types/station_useless.script):
-- the game loads this file with loaderHelper:useFn("<type>@useDataState") and calls
-- useDataState(params, simParams). Clicking uses the game's own handler, which focuses and selects
-- params.entity unless that entity was deleted (or its id reused) since the notification was posted.
-- params (sent by intracity_routes.script.lua): entity (line, from entity_util.makeEntityAndRevision0),
-- lineName, hubName, stops.
local notification_util = ug_require "::/game_mechanics/notifications/notification_util.tl"

local ICON = "::/game_mechanics/notifications/gui/icons/relation_truck_plus.tga"

local M = {}

M.useDataState = function(params)
	params = params or {}
	local stops = tonumber(params.stops) or 0
	local description
	if params.kind == "bus" then
		-- The hub's first bus comes from the player; after that the mod fills lines from depots.
		description = string.format("%s now has the bus line \"%s\" with %d stop%s. %s",
			tostring(params.hubName or "A hub"), tostring(params.lineName or "?"), stops, stops == 1 and "" or "s",
			params.needsFirstBus and "Assign a bus to it to start service; the hub's other bus lines then get "
				.. "idle buses from your depots." or "It gets an idle bus from your depots at the next refresh.")
	else
		description = string.format("%s now has the line \"%s\" with %d road stop%s. Assign trucks to it to "
			.. "start deliveries.", tostring(params.hubName or "A hub"),
			tostring(params.lineName or "?"), stops, stops == 1 and "" or "s")
	end
	local gui = {
		title = params.kind == "bus" and "Intracity bus line created" or "Intracity route created",
		description = description,
		icon = ICON,
	}
	if params.entity ~= nil then
		gui.wouldClick = notification_util.makeDefaultWouldClick({ params.entity })
		gui.onClick = notification_util.makeDefaultOnClick({ params.entity })
	end
	return gui
end

-- The game's .tl types return their table; Lua scripts referenced as "file@fn" in installed mods
-- define data() instead. Provide both so either way of loading finds useDataState.
function data()
	return M
end

return M
