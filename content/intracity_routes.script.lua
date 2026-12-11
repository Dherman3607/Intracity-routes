-- Intracity Routes: game script (engine state).
--
-- For every player station whose name contains "[Hub]" (or "[Hub 300]") and that can load from a
-- warehouse, keep ONE line named "Cst [Hub] <name> #<station group id>" that runs:
--   hub truck station -> cargo stations and road stops in radius (nearest-neighbour order) -> back.
-- It never delivers to a stop with a warehouse in its catchment, and hubs sharing an area split the
-- buildings per cargo (the nearest hub carrying a cargo delivers it).
--
-- Hard rules:
--   * never buys or sells vehicles. It only puts idle trucks from depots on its own routes and sends
--     surplus trucks from its own routes back to a depot (see "Route trucks" below)
--   * only creates/updates lines whose name starts with "[Hub]" and ends with "#<id>" of a
--     currently tagged hub (or that it created); never deletes any line
--
-- Many TF3 API details are unverified (see README). Every engine call is wrapped in pcall and
-- failures are logged with the prefix [Intracity] instead of crashing the game.

-- TF3 loads mod files with ug_require (plain require is not used by working TF3 mods).
-- Try the same path forms as installed mods, then fall back to plain require.
local function loadRules()
	local loader = ug_require or require
	for _, path in ipairs({
		-- Files sit directly in content/, as in Urban Games' own mods (flattened 2026-12-11).
		"intracity_routes_1::/rules.lua",
		"/rules.lua",
	}) do
		local ok, result = pcall(loader, path)
		if ok and type(result) == "table" then
			return result
		end
	end
	error("[Intracity] could not load rules.lua")
end

local rules = loadRules()

local M = {}

local OPTIONS = rules.OPTIONS

-- Fallback if game time cannot be read: scan every N update calls.
local FALLBACK_UPDATE_CALLS = 200

---------------------------------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------------------------------

local debugOn = true

local function log(fmt, ...)
	if debugOn then
		local ok, msg = pcall(string.format, fmt, ...)
		print("[Intracity] " .. (ok and msg or tostring(fmt)))
	end
end

local function warn(fmt, ...)
	local ok, msg = pcall(string.format, fmt, ...)
	print("[Intracity] WARNING: " .. (ok and msg or tostring(fmt)))
end

local function CT()
	return api.type.ComponentType
end

local function comp(entity, componentType)
	if entity == nil or componentType == nil then
		return nil
	end
	local ok, c = pcall(api.engine.getComponent, entity, componentType)
	if ok then
		return c
	end
	return nil
end

-- Convert a Lua table or a userdata vector into a plain 1-based Lua table.
local function toList(v)
	if type(v) == "table" then
		return v
	end
	local out = {}
	if v == nil then
		return out
	end
	local ok, n = pcall(function()
		return #v
	end)
	if ok and type(n) == "number" then
		for i = 1, n do
			local ok2, x = pcall(function()
				return v[i]
			end)
			if ok2 and x ~= nil then
				out[#out + 1] = x
			end
		end
	end
	return out
end

local function entitiesWith(componentType)
	if componentType == nil then
		return {}
	end
	local ok, r = pcall(api.engine.getEntitiesWithComponent, componentType)
	if ok and r ~= nil then
		return toList(r)
	end
	return {}
end

local function nameOf(entity)
	local n = comp(entity, CT().NAME)
	if n ~= nil and type(n.name) == "string" then
		return n.name
	end
	return nil
end

-- A station's display name for the log. Cargo stations carry their name on the station group,
-- not on the station itself, so fall back to the group's name.
local function stationLabel(station)
	local n = nameOf(station)
	if n ~= nil and n ~= "" then
		return n
	end
	local ok, g = pcall(api.engine.system.stationGroupSystem.getStationGroup, station)
	if ok and g ~= nil and g ~= -1 then
		n = nameOf(g)
		if n ~= nil and n ~= "" then
			return n
		end
	end
	return "?"
end

local function ownerOf(entity)
	local po = comp(entity, CT().PLAYER_OWNED)
	if po ~= nil then
		return po.player
	end
	return nil
end

local function isMine(entity, player)
	local o = ownerOf(entity)
	return o == nil or o == player
end

local function posFromTransf(m)
	if m == nil then
		return nil
	end
	local ok, t = pcall(function()
		return m:getTransl()
	end)
	if ok and t ~= nil and type(t.x) == "number" then
		return { x = t.x, y = t.y }
	end
	local ok2, p = pcall(function()
		return { x = m[13], y = m[14] }
	end)
	if ok2 and type(p.x) == "number" and type(p.y) == "number" then
		return p
	end
	return nil
end

local function constructionPos(constructionEntity)
	local con = comp(constructionEntity, CT().CONSTRUCTION)
	if con ~= nil then
		return posFromTransf(con.transf)
	end
	return nil
end

local function dist(a, b)
	local dx, dy = a.x - b.x, a.y - b.y
	return math.sqrt(dx * dx + dy * dy)
end

-- The game's entity helper (::/scripts/entity_util.tl): positions (bounding-volume centre) and the
-- entity references notifications use. Checked in-game 2026-12-03: all 55 stations have a bounding
-- volume.
local entityUtil = nil

local function gameEntityUtil()
	if entityUtil == nil then
		local ok, mod = pcall(ug_require, "::/scripts/entity_util.tl")
		entityUtil = ok and type(mod) == "table" and mod or false
		if not entityUtil then
			warn("could not load the game's entity_util.tl; positions of stations and notification clicks will "
				.. "not work")
		end
	end
	return entityUtil or nil
end

-- Position of a station (or any entity with a bounding volume), via the game's entity_util.getPosition.
local function stationPos(station)
	local eu = gameEntityUtil()
	if eu == nil then
		return nil
	end
	local ok, p = pcall(eu.getPosition, station)
	if ok and p ~= nil and type(p.x) == "number" then
		return { x = p.x, y = p.y }
	end
	return nil
end

-- Entities of one component type within `radius` of `center`, from the game's spatial index
-- (api.engine.util.octree.findEntitiesInCircle). Checked in-game 2026-12-03: over the whole map it
-- finds every TOWN_BUILDING and STATION; the game's missions and installed mods use it for STATION,
-- CONSTRUCTION, BASE_EDGE and BASE_EDGE_STREET. Callers still check the exact distance.
local function entitiesInCircle(center, radius, componentType)
	local ok, list = pcall(function()
		return api.engine.util.octree.findEntitiesInCircle(api.type.Vec2f.new(center.x, center.y), radius,
			componentType)
	end)
	if ok and list ~= nil then
		return toList(list)
	end
	warn("circle search failed (%s)", tostring(list))
	return {}
end

-- Kerbside road stops: stations that are objects on a street. The game's edge-object map lists
-- them (a stop's edge object id is its station id; checked in-game: it finds all 7 road stops).
-- Returns a set { [station] = true }, or nil if the map cannot be read.
local function roadStopSet()
	local ok, m = pcall(api.engine.system.streetSystem.getEdgeObject2EdgeMap)
	if not ok or m == nil then
		return nil
	end
	local out = {}
	pcall(function()
		for e, _ in pairs(m) do
			if comp(e, CT().STATION) ~= nil then
				out[e] = true
			end
		end
	end)
	return out
end

---------------------------------------------------------------------------------------------------
-- Options, time, state
---------------------------------------------------------------------------------------------------

local function readOptions()
	local ok, params = pcall(api.engine.config.getModParams)
	if not ok then
		params = nil
	end
	local out = {}
	for name, o in pairs(OPTIONS) do
		out[name] = rules.option(params, o[1], o[2], o[3])
	end
	return out
end

local function gameTime()
	local ok, t = pcall(function()
		return comp(api.engine.util.getWorld(), CT().GAME_TIME).gameTime
	end)
	if ok and type(t) == "number" then
		return t
	end
	return nil
end

local function dayDuration()
	local ok, d = pcall(api.util.getDefaultDayDuration)
	if ok and type(d) == "number" and d > 0 then
		return d
	end
	return nil
end

local function readState(state)
	local ok, s = pcall(function()
		return state:get()
	end)
	if not ok or type(s) ~= "table" or s.version == nil then
		s = { version = 1, lastScan = nil, pending = {} }
	end
	s.pending = s.pending or {}
	s.lines = s.lines or {} -- tostring(warehouse id) -> line entity created by this mod
	s.stopBuild = s.stopBuild or {} -- tostring(warehouse id) -> game time a new road stop was requested
	s.filterSig = s.filterSig or {} -- tostring(warehouse id) -> last logged stop-filter result (log once per change)
	-- tostring(warehouse id) -> { full, part, empty, since }: how the route's trucks left the warehouse
	s.trips = s.trips or {}
	-- Version 2 drops totals counted before the fix for repeated departures (2026-12-05).
	if s.tripsVersion ~= 2 then
		s.trips = {}
		s.tripsVersion = 2
	end
	-- tostring(vehicle id) -> last seen departure time at the route's warehouse stop
	s.lastDeparture = s.lastDeparture or {}
	-- tostring(vehicle id) -> "<stop count>:<departure time>" at the route's last stop (trip finished)
	s.lastReturn = s.lastReturn or {}
	-- Passenger log test: line id text -> name of the player's passenger lines being watched, and
	-- tostring(vehicle id) -> its stop departure times joined by commas.
	s.paxLines = s.paxLines or {}
	s.paxSeen = s.paxSeen or {}
	-- Bus lines: tostring(hub id) -> { tostring(slice number) -> line entity }, and
	-- "<hub id>.<slice>" -> game time a line creation was requested.
	s.busLines = s.busLines or {}
	s.busPending = s.busPending or {}
	-- Bus handling: tostring(line) -> { recent = finished trips (rules.addBusTrip), lastChange };
	-- tostring(bus) -> the trip under way { line, stops, sum, n, wsum, wn }; tostring(bus) ->
	-- "<stop count>|<departure times>" last seen.
	s.busTrips = s.busTrips or {}
	s.busRun = s.busRun or {}
	s.busSeen = s.busSeen or {}
	-- tostring(warehouse id) -> { lastChange = game time }: when the mod last added or removed a
	-- truck on the route (or first saw the route)
	s.fleet = s.fleet or {}
	-- tostring(vehicle id) -> game time the mod first saw the truck standing in a depot
	s.depotSince = s.depotSince or {}
	-- tostring(street edge) -> true: the game refused a stop there. Version 2 drops the older list,
	-- which also held segments that only failed because of a bug in this script.
	-- Version 3 drops segments blacklisted while the stop model name was wrong.
	if s.badEdgesVersion ~= 3 then
		s.badEdges = {}
		s.badEdgesVersion = 3
	end
	s.badEdges = s.badEdges or {}
	return s
end

local fallbackCalls = 0

---------------------------------------------------------------------------------------------------
-- Stations
---------------------------------------------------------------------------------------------------

local function terminalsOf(station)
	local s = comp(station, CT().STATION)
	if s == nil then
		return {}
	end
	return toList(s.terminals)
end

-- True unless every terminal explicitly says it cannot unload cargo.
local function canUnloadCargo(station)
	local terms = terminalsOf(station)
	if #terms == 0 then
		return true
	end
	for _, t in ipairs(terms) do
		local ok, v = pcall(function()
			return t.cargoUnload
		end)
		if not ok or v ~= false then
			return true
		end
	end
	return false
end

local function catchablesContain(station, targets)
	local ok, list = pcall(api.engine.system.catchmentAreaSystem.getStationCatchables, station, true)
	if not ok or list == nil then
		return false
	end
	for _, e in ipairs(toList(list)) do
		if targets[e] then
			return true
		end
	end
	return false
end

-- Street (kerbside) stops within radius of the hub. A stop with a warehouse in its catchment is
-- left out, so a route never delivers into a warehouse (`whTargets`, see warehouseTargets).
-- If `why` is a table, a reason is appended for every road stop that was rejected.
local function findStreetStops(wh, radius, roadStopIds, player, exclude, whTargets, why)
	local out = {}
	local function reject(st, reason)
		if why ~= nil then
			why[#why + 1] = string.format("stop %s: %s", tostring(st), reason)
		end
	end
	for _, st in ipairs(entitiesInCircle(wh.pos, radius, CT().STATION)) do
		if roadStopIds[st] and st ~= exclude then
			if not isMine(st, player) then
				reject(st, string.format("owner %s, not player %s", tostring(ownerOf(st)), tostring(player)))
			elseif not canUnloadCargo(st) then
				reject(st, string.format("no terminal can unload cargo (%d terminals)", #terminalsOf(st)))
			elseif catchablesContain(st, whTargets) then
				reject(st, "a warehouse is in its catchment")
				log("'%s': road stop %s '%s' not used: a warehouse is in its catchment", wh.name, tostring(st),
					stationLabel(st))
			else
				local p = stationPos(st)
				if p == nil then
					reject(st, "position unreadable")
				else
					local d = dist(p, wh.pos)
					if d <= radius then
						out[#out + 1] = { id = st, x = p.x, y = p.y }
					else
						reject(st, string.format("%.0f m away at (%.0f, %.0f)", d, p.x, p.y))
					end
				end
			end
		end
	end
	return out
end

-- Whether trucks can use a terminal: true, false, or nil if its transport modes are unreadable.
-- Terminal.transportModes is { TransportMode = boolean } in the API docs; read it by enum key, by
-- enum key + 1 (in case it arrives as a 1-based list) and by pairs, whichever works.
local function terminalTakesMode(t, modeName)
	local okE, truck = pcall(function()
		return api.type.enum.TransportMode[modeName]
	end)
	if not okE then
		truck = nil
	end
	if truck == nil then
		return nil
	end
	local result = nil
	pcall(function()
		local tm = t.transportModes
		if tm == nil then
			return
		end
		local v = tm[truck]
		if type(v) == "boolean" then
			result = v
			return
		end
		if type(v) == "number" then
			result = v ~= 0
			return
		end
		for k, val in pairs(tm) do
			if k == truck then
				result = val == true or (type(val) == "number" and val ~= 0)
				return
			end
		end
	end)
	return result
end

local function terminalTakesTrucks(t)
	return terminalTakesMode(t, "TRUCK")
end

-- Whether a station has a terminal where buses pick up passengers: true, false, or nil (transport
-- modes unreadable). Terminal.passengersLoad and transportModes are in the game's api/type.d.tl.
-- Road stops report no transport modes at all (bus=false truck=false, seen in-game 2026-12-10), so
-- for them (roadStop = true) a terminal that loads passengers is enough.
local function isBusStation(station, roadStop)
	local unknown = false
	for _, t in ipairs(terminalsOf(station)) do
		local okP, paxLoad = pcall(function()
			return t.passengersLoad
		end)
		if okP and paxLoad == true then
			if roadStop then
				return true
			end
			local bus = terminalTakesMode(t, "BUS")
			if bus == true then
				return true
			elseif bus == nil then
				unknown = true
			end
		end
	end
	if unknown then
		return nil
	end
	return false
end

-- Debug text: each terminal's passenger/cargo flags and bus/truck modes, e.g.
-- "t1 pL=true pU=true cL=false cU=false bus=true truck=false".
local function terminalFlags(station)
	local parts = {}
	for i, t in ipairs(terminalsOf(station)) do
		local function f(field)
			local ok, v = pcall(function()
				return t[field]
			end)
			return ok and tostring(v) or "?"
		end
		parts[#parts + 1] = string.format("t%d pL=%s pU=%s cL=%s cU=%s bus=%s truck=%s", i, f("passengersLoad"),
			f("passengersUnload"), f("cargoLoad"), f("cargoUnload"), tostring(terminalTakesMode(t, "BUS")),
			tostring(terminalTakesMode(t, "TRUCK")))
	end
	return #parts > 0 and table.concat(parts, "; ") or "no terminals readable"
end

-- Whether a station is a truck station that can unload cargo: true, false, or nil (unknown), plus
-- a short reason for the log.
local function isTruckCargoStation(station)
	local terms = terminalsOf(station)
	if #terms == 0 then
		return nil, "no terminals readable"
	end
	local unknown = false
	for _, t in ipairs(terms) do
		local okU, unload = pcall(function()
			return t.cargoUnload
		end)
		if okU and unload == true then
			local trucks = terminalTakesTrucks(t)
			if trucks == true then
				return true, "truck cargo terminal"
			elseif trucks == nil then
				unknown = true
			end
		end
	end
	if unknown then
		return nil, "transport modes unreadable"
	end
	return false, "no terminal that unloads cargo from trucks"
end

-- Every warehouse on the map (entity, construction, stock list), for catchment checks.
local function warehouseTargets()
	local out = {}
	for _, e in ipairs(entitiesWith(CT().WAREHOUSE)) do
		out[e] = true
		local wh = comp(e, CT().WAREHOUSE)
		if wh ~= nil then
			if wh.construction ~= nil then
				out[wh.construction] = true
			end
			if wh.stockList ~= nil then
				out[wh.stockList] = true
			end
		end
	end
	return out
end

-- The player's truck cargo stations (not road stops) within radius of the warehouse. Left out:
-- the warehouse's own station (`exclude`) and any station whose catchment holds a warehouse, so
-- trucks never unload into a warehouse. If `why` is a table, a reason is added for each one left out.
local function findCargoStations(wh, radius, roadStopIds, player, exclude, whTargets, why)
	local out = {}
	local function reject(st, reason)
		if why ~= nil then
			why[#why + 1] = string.format("station %s '%s': %s", tostring(st), stationLabel(st), reason)
		end
	end
	for _, st in ipairs(entitiesInCircle(wh.pos, radius, CT().STATION)) do
		if not roadStopIds[st] and st ~= exclude and isMine(st, player) then
			local truck, how = isTruckCargoStation(st)
			if truck ~= true then
				-- Passenger and rail stations end up here too; only log the doubtful ones.
				if truck == nil then
					reject(st, how)
					log("'%s': station %s '%s' not used: %s", wh.name, tostring(st), stationLabel(st), how)
				end
			elseif catchablesContain(st, whTargets) then
				reject(st, "a warehouse is in its catchment")
				log("'%s': cargo station %s '%s' not used: a warehouse is in its catchment", wh.name, tostring(st),
					stationLabel(st))
			else
				local p = stationPos(st)
				if p == nil then
					reject(st, "position unreadable")
				else
					local d = dist(p, wh.pos)
					if d <= radius then
						out[#out + 1] = { id = st, x = p.x, y = p.y, isStation = true }
					end
				end
			end
		end
	end
	return out
end

---------------------------------------------------------------------------------------------------
-- Hubs
--
-- A route is anchored on a player station whose name carries "[Hub]" or "[Hub 300]" (decided
-- 2026-12-07; it replaced a tag on warehouses, and will anchor passenger routes too).
-- Trucks load at the hub's truck station from every warehouse that station can load from: the game
-- only lets a station load from warehouses in its catchment. The tag may be on the station group
-- (the name the station window shows) or on a station itself. Several hubs may share an area: each
-- cargo a building wants is delivered by the nearest hub that carries it (see hubTakes).
---------------------------------------------------------------------------------------------------

-- The player's warehouses, as a list of { entity, construction, stockList }, and an index from each
-- of those entities to its record (a station's catchables may list any of them).
local function playerWarehouses(player)
	local list, index = {}, {}
	for _, e in ipairs(entitiesWith(CT().WAREHOUSE)) do
		local w = comp(e, CT().WAREHOUSE)
		if w ~= nil and isMine(e, player) then
			local rec = { entity = e, construction = w.construction, stockList = w.stockList }
			list[#list + 1] = rec
			for _, k in ipairs({ e, w.construction, w.stockList }) do
				if k ~= nil then
					index[k] = rec
				end
			end
		end
	end
	return list, index
end

-- Warehouses a station can load from: those in its catchment, and those whose construction the
-- station is part of (a warehouse's built-in truck bay).
local function warehousesAt(station, list, index)
	local found, out = {}, {}
	local ok, catch = pcall(api.engine.system.catchmentAreaSystem.getStationCatchables, station, true)
	for _, e in ipairs((ok and catch ~= nil) and toList(catch) or {}) do
		local rec = index[e]
		if rec ~= nil and not found[rec] then
			found[rec] = true
			out[#out + 1] = rec
		end
	end
	for _, rec in ipairs(list) do
		if not found[rec] then
			local con = comp(rec.construction, CT().CONSTRUCTION)
			for _, st in ipairs(con and toList(con.stations) or {}) do
				if st == station then
					found[rec] = true
					out[#out + 1] = rec
					break
				end
			end
		end
	end
	return out
end

-- Every hub of the player: { id = station group, name, tag, pos, source = the station trucks load
-- at (nil if no station of the hub reaches a warehouse), warehouses, stations }, sorted by id.
local function findHubs(player)
	local whList, whIndex = playerWarehouses(player)
	local out = {}
	for _, g in ipairs(entitiesWith(CT().STATION_GROUP)) do
		local sg = comp(g, CT().STATION_GROUP)
		local stations = sg and toList(sg.stations) or {}
		local name = nameOf(g)
		local tag = rules.parseHubTag(name)
		if tag == nil then
			for _, st in ipairs(stations) do
				local n = nameOf(st)
				tag = rules.parseHubTag(n)
				if tag ~= nil then
					name = n
					break
				end
			end
		end
		local mine = {}
		if tag ~= nil then
			for _, st in ipairs(stations) do
				if isMine(st, player) then
					mine[#mine + 1] = st
				end
			end
		end
		if #mine > 0 then
			-- The station reaching the most warehouses loads the route; a station known to take
			-- trucks beats one whose transport modes are unreadable, which beats one that does not.
			local source, warehouses, rank = nil, {}, -1
			for _, st in ipairs(mine) do
				local w = warehousesAt(st, whList, whIndex)
				if #w > 0 then
					local truck = isTruckCargoStation(st)
					local r = (truck == true and 2 or truck == nil and 1 or 0) * 100000 + #w
					if r > rank then
						source, warehouses, rank = st, w, r
					end
				end
			end
			local pos = stationPos(source or mine[1])
			if pos == nil then
				warn("hub '%s' (%s): could not read its position", tostring(name), tostring(g))
			else
				out[#out + 1] = { id = g, name = name, tag = tag, pos = pos, source = source, warehouses = warehouses,
					stations = mine }
			end
		end
	end
	table.sort(out, function(a, b)
		return a.id < b.id
	end)
	return out
end

---------------------------------------------------------------------------------------------------
-- Lines
---------------------------------------------------------------------------------------------------

local function stationGroupOf(station)
	local ok, g = pcall(api.engine.system.stationGroupSystem.getStationGroup, station)
	if ok and g ~= nil and g ~= -1 then
		return g
	end
	return nil
end

local function indexInGroup(group, station)
	local sg = comp(group, CT().STATION_GROUP)
	if sg ~= nil then
		for i, s in ipairs(toList(sg.stations)) do
			if s == station then
				return i - 1
			end
		end
	end
	return 0
end

local function pickTerminal(station, wantLoad, pax)
	local flag = pax and "passengersLoad" or wantLoad and "cargoLoad" or "cargoUnload"
	for i, t in ipairs(terminalsOf(station)) do
		local ok, v = pcall(function()
			return t[flag]
		end)
		if ok and v == true then
			return i - 1
		end
	end
	return 0
end

-- Stop key used for change detection: "<stationGroup>:<station index>".
local function stopKeyFromStop(stop)
	local ok, k = pcall(function()
		return tostring(stop.stationGroup) .. ":" .. tostring(stop.station)
	end)
	return ok and k or "?"
end

-- desired = list of { station = entity, isSource = bool }; returns list of { key, group, index, station, isSource }
local function resolveStops(desired)
	local out = {}
	for _, d in ipairs(desired) do
		local g = stationGroupOf(d.station)
		if g == nil then
			warn("station %s has no station group; skipping it", tostring(d.station))
		else
			local idx = indexInGroup(g, d.station)
			out[#out + 1] = {
				key = tostring(g) .. ":" .. tostring(idx),
				group = g,
				index = idx,
				station = d.station,
				isSource = d.isSource,
			}
		end
	end
	return out
end

-- Number of elements in a Lua table or engine vector, or nil if it cannot be counted.
local function countOf(v)
	if v == nil then
		return nil
	end
	local ok, n = pcall(function()
		return #v
	end)
	if ok and type(n) == "number" then
		return n
	end
	ok, n = pcall(function()
		return v:size()
	end)
	if ok and type(n) == "number" then
		return n
	end
	return nil
end

-- Debug text describing an engine list object, to find out how TF3 wants stops added.
local function describeList(v)
	local parts = { "type " .. type(v), "value " .. tostring(v), "count " .. tostring(countOf(v)) }
	local mt = getmetatable(v)
	if type(mt) == "table" then
		local keys = {}
		for k, _ in pairs(mt) do
			keys[#keys + 1] = tostring(k)
		end
		table.sort(keys)
		parts[#parts + 1] = "metatable keys: " .. table.concat(keys, ",")
		if type(mt.__index) == "table" then
			local idx = {}
			for k, _ in pairs(mt.__index) do
				idx[#idx + 1] = tostring(k)
			end
			table.sort(idx)
			parts[#parts + 1] = "__index keys: " .. table.concat(idx, ",")
		end
	end
	return table.concat(parts, "; ")
end

local lineListReported = false

-- Put all stops on the line. Tries, in order: assigning a Lua list, then appending one by one
-- with index assignment, :add, :push_back, :append. Checks the count after each attempt.
local function setStops(line, stops)
	local want = #stops
	local function done()
		return countOf(line.stops) == want
	end
	if pcall(function()
		line.stops = stops
	end) and done() then
		return true, "assign"
	end
	local attempts = {
		{ "index", function(list, s) list[#list + 1] = s end },
		{ "add", function(list, s) list:add(s) end },
		{ "push_back", function(list, s) list:push_back(s) end },
		{ "append", function(list, s) list:append(s) end },
	}
	for _, a in ipairs(attempts) do
		local ok = pcall(function()
			local list = line.stops
			local start = countOf(list) or 0
			if start > 0 then
				return -- a previous attempt left partial stops; skip to avoid duplicates
			end
			for _, s in ipairs(stops) do
				a[2](list, s)
			end
			line.stops = list
		end)
		if ok and done() then
			return true, a[1]
		end
	end
	if not lineListReported then
		lineListReported = true
		warn("could not add stops to line; line.stops is: %s", describeList(line.stops))
		warn("a single stop object is: %s", describeList(stops[1]))
	end
	return false, nil
end

---------------------------------------------------------------------------------------------------
-- Cargo: what the warehouse stop should load
---------------------------------------------------------------------------------------------------

-- All freight cargo type ids, sorted (passengers excluded).
local function freightCargoIds()
	local ids = {}
	local okP, pax = pcall(api.res.cargoTypeRep.getPassengerCargoTypeId)
	local ok, all = pcall(api.res.cargoTypeRep.getAll)
	if ok and all ~= nil then
		pcall(function()
			for id, _ in pairs(all) do
				if type(id) == "number" and not (okP and id == pax) then
					ids[#ids + 1] = id
				end
			end
		end)
	end
	table.sort(ids)
	return ids
end

-- Set of cargo type ids the hub's warehouses hold or are assigned to, and its size. Read once per
-- scan (the hub record is made fresh at every scan).
local function warehouseCargo(wh)
	if wh.cargoSet ~= nil then
		return wh.cargoSet, wh.cargoCount
	end
	local set, n = {}, 0
	for _, w in ipairs(wh.warehouses or {}) do
		local sl = comp(w.stockList, CT().STOCK_LIST)
		local count = sl and countOf(sl.stocks) or 0
		for stockId = 0, count - 1 do
			local ok, list = pcall(api.engine.util.stock.getStockCargoTypes, w.stockList, stockId)
			if ok then
				for _, c in ipairs(toList(list)) do
					if type(c) == "number" and not set[c] then
						set[c] = true
						n = n + 1
					end
				end
			end
		end
	end
	wh.cargoSet, wh.cargoCount = set, n
	return set, n
end

-- The hubs of the running scan (set by scan, read by hubTakes within the same call) and the
-- building positions looked up during it.
local currentHubs = {}
local buildingPos = {}

-- Whether hub `wh` delivers cargo `c` to building `b` (position `pos`, looked up if nil). The hub
-- must carry the cargo (or carry nothing yet: then any freight counts), and no other hub that
-- carries it may have the building in range and be nearer to it (a tie goes to the lower hub id).
-- So hubs may share an area, and stop at the same stops, but only for different goods (decided
-- 2026-12-07).
local function hubTakes(wh, b, c, pos)
	local held, heldCount = warehouseCargo(wh)
	if heldCount > 0 and not held[c] then
		return false
	end
	for _, h in ipairs(currentHubs) do
		if h.id ~= wh.id and h.radius ~= nil then
			local hHeld = warehouseCargo(h)
			if hHeld[c] then
				pos = pos or buildingPos[b]
				if pos == nil then
					pos = stationPos(b) or false
					buildingPos[b] = pos
				end
				if not pos then
					return true
				end
				local dh = dist(h.pos, pos)
				if dh <= h.radius then
					local dw = dist(wh.pos, pos)
					if dh < dw or (dh == dw and h.id < wh.id) then
						return false
					end
				end
			end
		end
	end
	return true
end

local function setSize(set)
	local n = 0
	for _ in pairs(set) do
		n = n + 1
	end
	return n
end

-- Input-stock cargo types of one entity's stock list (a town building's demand).
local function inputCargoOf(entity, into)
	local sl = comp(entity, CT().STOCK_LIST)
	if sl == nil then
		return false
	end
	local okT, inputType = pcall(function()
		return api.type.StockListType.InputStock
	end)
	for i, stock in ipairs(toList(sl.stocks)) do
		local okS, st = pcall(function()
			return stock.type
		end)
		if okS and (not okT or st == inputType) then
			local ok, list = pcall(api.engine.util.stock.getStockCargoTypes, entity, i - 1)
			if ok then
				for _, c in ipairs(toList(list)) do
					into[c] = true
				end
			end
			pcall(function()
				if type(stock.cargoType) == "number" and stock.cargoType >= 0 then
					into[stock.cargoType] = true
				end
			end)
		end
	end
	return true
end

-- Display name of a cargo type ("Vegetables"); cargoTypeRep.getName returns the file path.
local function cargoName(c)
	local ok, name = pcall(function()
		return api.res.cargoTypeRep.get(c).name
	end)
	if ok and type(name) == "string" and name ~= "" then
		return name
	end
	return tostring(c)
end

local function cargoNames(ids)
	local names = {}
	for _, c in ipairs(ids) do
		names[#names + 1] = cargoName(c)
	end
	return #names > 0 and table.concat(names, ", ") or "none"
end

-- (The last logged stop-filter result per warehouse is kept in the saved state, s.filterSig: a
-- script-level table here lost its updates between calls, so the breakdown was logged every refresh.)

local function stopLabel(station)
	return string.format("'%s'", tostring(nameOf(station) or station))
end

-- Debug only, changes nothing: which accepting buildings (by entity id) each road stop shares with
-- the other stops in range, and a greedy pick (stop covering the most not-yet-covered buildings
-- first) showing how many new buildings each further stop adds.
local function logStopOverlap(candidates, acceptSets)
	if not debugOn or #candidates < 2 then
		return
	end
	log("  overlap of accepting buildings between stops in range:")
	for i, p in ipairs(candidates) do
		local mine = acceptSets[i]
		local n, unique, shared = 0, 0, {}
		for b, _ in pairs(mine) do
			n = n + 1
			local elsewhere = false
			for j, _ in ipairs(candidates) do
				if j ~= i and acceptSets[j][b] then
					elsewhere = true
					shared[j] = (shared[j] or 0) + 1
				end
			end
			if not elsewhere then
				unique = unique + 1
			end
		end
		local parts = {}
		for j, q in ipairs(candidates) do
			if shared[j] ~= nil then
				parts[#parts + 1] = string.format("%d with %s", shared[j], stopLabel(q.id))
			end
		end
		log("    %s: %d accepting, %d only reached by this stop%s", stopLabel(p.id), n, unique,
			#parts > 0 and ("; shares " .. table.concat(parts, ", ")) or "")
	end
	local covered, used, order, totalAll = {}, {}, {}, 0
	for _, set in ipairs(acceptSets) do
		for b, _ in pairs(set) do
			if covered[b] == nil then
				covered[b] = false
				totalAll = totalAll + 1
			end
		end
	end
	for _ = 1, #candidates do
		local best, bestGain = nil, -1
		for i, _ in ipairs(candidates) do
			if not used[i] then
				local gain = 0
				for b, _ in pairs(acceptSets[i]) do
					if not covered[b] then
						gain = gain + 1
					end
				end
				if gain > bestGain then
					best, bestGain = i, gain
				end
			end
		end
		if best == nil then
			break
		end
		used[best] = true
		for b, _ in pairs(acceptSets[best]) do
			covered[b] = true
		end
		order[#order + 1] = string.format("%s +%d", stopLabel(candidates[best].id), bestGain)
	end
	log("    greedy pick (%d accepting buildings in total): %s", totalAll, table.concat(order, ", "))
end

local function sortedIds(set)
	local ids = {}
	for c, _ in pairs(set) do
		if type(c) == "number" then
			ids[#ids + 1] = c
		end
	end
	table.sort(ids)
	return ids
end

-- District names. api.type.LandUseType is used if present; the game log showed plain numbers
-- (1 = commercial, 2 = industrial, matching the order of Town.cargoNeeds), so 0 = residential.
local landUseNames = nil

local function landUseName(t)
	if landUseNames == nil then
		landUseNames = { [0] = "residential", [1] = "commercial", [2] = "industrial" }
		pcall(function()
			local L = api.type.LandUseType
			landUseNames[L.RESIDENTIAL] = "residential"
			landUseNames[L.COMMERCIAL] = "commercial"
			landUseNames[L.INDUSTRIAL] = "industrial"
		end)
	end
	return landUseNames[t] or ("land use " .. tostring(t))
end

-- All town buildings, indexed by the building entity and by its stock-list and person-capacity
-- entities (a station's catchables may be any of these): -> { building, use, town }.
local function townBuildingIndex()
	local idx = {}
	for _, b in ipairs(entitiesWith(CT().TOWN_BUILDING)) do
		local tb = comp(b, CT().TOWN_BUILDING)
		if tb ~= nil then
			local info = { building = b, use = "unknown", town = nil, stockList = nil }
			pcall(function()
				info.town = tb.town
			end)
			pcall(function()
				info.stockList = tb.stockList
			end)
			pcall(function()
				local pc = comp(tb.personCapacity, CT().PERSON_CAPACITY)
				if pc ~= nil then
					info.use = landUseName(pc.type)
				end
			end)
			idx[b] = info
			if info.stockList ~= nil then
				idx[info.stockList] = info
			end
			pcall(function()
				idx[tb.personCapacity] = info
			end)
		end
	end
	return idx
end

-- Buildings around one road stop: every distinct building in its cargo and passenger catchment
-- (houses only show up in the passenger one), each with the freight cargo types it accepts.
-- Returns { [buildingKey] = { use = name, cargo = set, isTown = bool } }.
local function buildingsAtStop(station, idx, pax)
	local out = {}
	for _, cargo in ipairs({ true, false }) do
		local ok, list = pcall(api.engine.system.catchmentAreaSystem.getStationCatchables, station, cargo)
		for _, e in ipairs((ok and list ~= nil) and toList(list) or {}) do
			local info = idx[e]
			local key = info and info.building or e
			local b = out[key]
			if b == nil then
				b = { use = info and info.use or "other (not a town building)", cargo = {}, isTown = info ~= nil,
					town = info and info.town or nil }
				out[key] = b
			end
			if cargo then
				inputCargoOf(e, b.cargo)
				if info ~= nil and info.stockList ~= nil and info.stockList ~= e then
					inputCargoOf(info.stockList, b.cargo)
				end
			end
		end
	end
	if pax ~= nil then
		for _, b in pairs(out) do
			b.cargo[pax] = nil
		end
	end
	return out
end

-- Debug: a town's cargo supply and demand per district, from the game's own town helper
-- (town_util.getCargoSupplyDemands, as the town window shows it).
local townUtil = nil

local function townNeeds(town)
	if townUtil == nil then
		local ok, mod = pcall(ug_require, "::/game_mechanics/towns/town_util.tl")
		townUtil = ok and type(mod) == "table" and mod or false
	end
	if not townUtil then
		return "unavailable (could not load the game's town_util.tl)"
	end
	local ok, sd = pcall(townUtil.getCargoSupplyDemands, town)
	if not ok or type(sd) ~= "table" then
		return "unreadable"
	end
	local parts = {}
	for _, district in ipairs({ "residential", "commercial", "industrial" }) do
		local items = {}
		for _, d in ipairs(sd[district] or {}) do
			items[#items + 1] = string.format("%s %s/%s", cargoName(d.cargoTypeId), tostring(d.supply),
				tostring(d.demand))
		end
		parts[#parts + 1] = district .. " " .. (#items > 0 and table.concat(items, ", ") or "none")
	end
	return table.concat(parts, "; ")
end

-- Buildings (ids) in one station's catchment that accept cargo this hub delivers to them (see
-- hubTakes). Used for the hub's own station and cargo stations: what they reach needs no road stop.
local function acceptingAtStation(wh, station)
	local okP, pax = pcall(api.res.cargoTypeRep.getPassengerCargoTypeId)
	local out, n = {}, 0
	for key, b in pairs(buildingsAtStop(station, townBuildingIndex(), okP and pax or nil)) do
		for c, _ in pairs(b.cargo) do
			if hubTakes(wh, key, c) then
				out[key] = true
				n = n + 1
				break
			end
		end
	end
	return out, n
end

-- Choose the road stops worth serving, from the buildings around each that accept cargo the
-- warehouse holds (any freight, if it holds nothing yet):
-- 1) Share: at least `minShare` (0..1) of all buildings in the stop's catchment, houses included,
--    must accept the cargo (0 = at least one).
-- 2) Coverage: stops passing 1) are picked greedily, the stop reaching the most accepting buildings
--    not yet reached by a picked stop first. A stop is kept only if it adds at least `minNew` such
--    buildings (0 = off). The first pick is always kept, so a small town still gets a stop.
-- A stop next to a non-town building (e.g. an industry) that accepts the cargo is always kept.
-- If no stop shows any demand at all, the check is assumed not to work and every stop is kept.
-- `preCovered`: accepting buildings already reached without a road stop (the warehouse's own
-- station); a stop only gets credit for buildings beyond those.
-- `haveStations`: the route already has cargo stations, so no road stop is kept just for being first.
local function filterStopsByDemand(wh, candidates, minShare, minNew, preCovered, haveStations, sigStore)
	preCovered = preCovered or {}
	local idx = townBuildingIndex()
	local okP, pax = pcall(api.res.cargoTypeRep.getPassengerCargoTypeId)
	local anyDemand, towns = false, {}
	local info = {}
	local acceptSets = {} -- per candidate: set of building ids that accept the cargo
	local bInfo = {} -- building key -> { use, match = cargo set }, for the log
	for i, p in ipairs(candidates) do
		local s = { total = 0, accepting = 0, industryHit = false, match = {}, byUse = {} }
		info[i] = s
		local acc = {}
		acceptSets[i] = acc
		for key, b in pairs(buildingsAtStop(p.id, idx, okP and pax or nil)) do
			s.total = s.total + 1
			if b.town ~= nil then
				towns[b.town] = true
			end
			local u = s.byUse[b.use] or { n = 0, hit = 0 }
			s.byUse[b.use] = u
			u.n = u.n + 1
			local hit = false
			local bm = {}
			for c, _ in pairs(b.cargo) do
				anyDemand = true
				if hubTakes(wh, key, c) then
					s.match[c] = true
					bm[c] = true
					hit = true
				end
			end
			bInfo[key] = { use = b.use, match = bm }
			if hit then
				acc[key] = true
				s.accepting = s.accepting + 1
				u.hit = u.hit + 1
				if not b.isTown then
					s.industryHit = true
				end
			end
		end
		s.share = s.total > 0 and s.accepting / s.total or 0
		s.passShare = s.accepting > 0 and (s.share >= minShare or s.industryHit)
	end
	if not anyDemand then
		log("'%s': no demand found near any of %d road stop(s); keeping all (stop filter not applied)", wh.name,
			#candidates)
		return candidates, nil
	end
	-- Accepting buildings reached by the warehouse's station or any existing stop in range (used to
	-- plan new stops).
	local reached = {}
	for b, _ in pairs(preCovered) do
		reached[b] = true
	end
	for _, set in ipairs(acceptSets) do
		for b, _ in pairs(set) do
			reached[b] = true
		end
	end

	-- Coverage, greedy, starting from what the warehouse's station already reaches.
	local verdict, keepSet = {}, {}
	local covered, done = {}, {}
	for b, _ in pairs(preCovered) do
		covered[b] = true
	end
	local first = not haveStations
	-- What each stop would add on top of the warehouse station and the cargo stations alone, before
	-- any other road stop is picked (for the log: the greedy order decides which stop gets the credit).
	local soloGain = {}
	for i, set in ipairs(acceptSets) do
		local n = 0
		for b, _ in pairs(set) do
			if not covered[b] then
				n = n + 1
			end
		end
		soloGain[i] = n
	end
	local addedBy = {} -- per kept stop: building keys it was the first to reach
	while true do
		local best, bestGain = nil, -1
		for i, s in ipairs(info) do
			if s.passShare and not done[i] then
				local gain = 0
				for b, _ in pairs(acceptSets[i]) do
					if not covered[b] then
						gain = gain + 1
					end
				end
				if gain > bestGain then
					best, bestGain = i, gain
				end
			end
		end
		if best == nil then
			break
		end
		done[best] = true
		local s = info[best]
		if first or minNew <= 0 or bestGain >= minNew or s.industryHit then
			keepSet[best] = true
			local added = {}
			for b, _ in pairs(acceptSets[best]) do
				if not covered[b] then
					added[#added + 1] = b
				end
				covered[b] = true
			end
			addedBy[best] = added
			verdict[best] = string.format("kept, adds %d new, wants %s", bestGain, cargoNames(sortedIds(s.match)))
		else
			verdict[best] = string.format("skipped, adds only %d new (need %d)", bestGain, minNew)
		end
		first = false
	end

	local kept = {}
	for i, p in ipairs(candidates) do
		if keepSet[i] then
			kept[#kept + 1] = p
		end
	end

	-- Log the per-stop result when it changes.
	local ids = {}
	for _, p in ipairs(kept) do
		ids[#ids + 1] = tostring(p.id)
	end
	local sig = #candidates .. ":" .. minShare .. ":" .. minNew .. ":" .. table.concat(ids, ",")
	if sigStore[tostring(wh.id)] ~= sig then
		sigStore[tostring(wh.id)] = sig
		log("'%s': %d of %d road stop(s) in range kept (min share %.0f%%, min new buildings %d)", wh.name, #kept,
			#candidates, minShare * 100, minNew)
		for i, p in ipairs(candidates) do
			local s = info[i]
			local uses = {}
			for name, u in pairs(s.byUse) do
				uses[#uses + 1] = string.format("%s %d (%d accept)", name, u.n, u.hit)
			end
			table.sort(uses)
			log("  stop %s '%s': %d of %d building(s) accept the cargo (%.0f%%)%s -> %s", tostring(p.id),
				stationLabel(p.id), s.accepting, s.total, s.share * 100,
				s.industryHit and ", incl. an industry" or "",
				verdict[i] or (s.accepting == 0 and "skipped, no demand" or "skipped, below the minimum share"))
			log("      %s", table.concat(uses, ", "))
			if s.passShare then
				log("      on its own (with only the warehouse and cargo stations) it would add %d", soloGain[i])
			end
			-- Where the buildings it is kept for are, from the stop: distance and compass direction
			-- (map x = east, y = north).
			local sp = addedBy[i] and stationPos(p.id) or nil
			if sp ~= nil then
				local where = {}
				for _, b in ipairs(addedBy[i]) do
					local bp = stationPos(b)
					local bi = bInfo[b]
					local wants = bi and cargoNames(sortedIds(bi.match)) or "?"
					if bp ~= nil then
						local dx, dy = bp.x - sp.x, bp.y - sp.y
						---@diagnostic disable-next-line: deprecated
					local deg = math.deg(math.atan2 and math.atan2(dy, dx) or math.atan(dy, dx))
						local dirs = { "E", "NE", "N", "NW", "W", "SW", "S", "SE" }
						local dir = dirs[(math.floor((deg + 22.5) / 45) % 8) + 1]
						where[#where + 1] = { d = math.sqrt(dx * dx + dy * dy), text = string.format(
							"%s %d %.0f m %s (%s)", bi and bi.use or "?", b, math.sqrt(dx * dx + dy * dy), dir, wants) }
					else
						where[#where + 1] = { d = math.huge, text = string.format("%d position unknown (%s)", b, wants) }
					end
				end
				table.sort(where, function(a, c)
					return a.d < c.d
				end)
				log("      the %d building(s) it adds (reached by no cargo station or stop picked before it), from the stop:", #where)
				for _, w in ipairs(where) do
					log("        %s", w.text)
				end
			end
		end
		for town, _ in pairs(towns) do
			log("  town '%s' cargo supply/demand: %s", tostring(nameOf(town) or town), townNeeds(town))
		end
		logStopOverlap(candidates, acceptSets)
	end
	return kept, reached
end

local demandReported = {}

-- Cargo types wanted by buildings near the given road stops. Collected three independent ways
-- (the API docs leave some of this unclear); the first that finds anything is used, and the
-- counts of all three are logged once per warehouse.
local function demandAlongLine(whKey, roadStops)
	local catchables, catchCount = {}, 0
	for _, st in ipairs(roadStops) do
		local ok, list = pcall(api.engine.system.catchmentAreaSystem.getStationCatchables, st, true)
		local ents = (ok and list ~= nil) and toList(list) or {}
		catchables[#catchables + 1] = ents
		catchCount = catchCount + #ents
	end
	local freight = freightCargoIds()

	-- A) hasAnyCompatibleStock, both readings of its `load` flag.
	local byFlag = { [true] = {}, [false] = {} }
	for _, flag in ipairs({ true, false }) do
		for _, c in ipairs(freight) do
			for _, ents in ipairs(catchables) do
				local ok, yes = pcall(api.engine.util.stock.hasAnyCompatibleStock, ents, c, flag)
				if ok and yes then
					byFlag[flag][c] = true
					break
				end
			end
		end
	end

	-- B) Input stocks of the catchables themselves, or of the town building owning them.
	local direct, towns = {}, {}
	for _, ents in ipairs(catchables) do
		for _, e in ipairs(ents) do
			inputCargoOf(e, direct)
			local tb = comp(e, CT().TOWN_BUILDING)
			if tb ~= nil then
				pcall(function()
					inputCargoOf(tb.stockList, direct)
					towns[tb.town] = true
				end)
			end
		end
	end

	-- C) Town-level demand of the towns those buildings belong to.
	local townDemand = {}
	for town, _ in pairs(towns) do
		local ok, map = pcall(api.engine.system.townBuildingSystem.getCargoSupplyAndLimit, town)
		if ok and map ~= nil then
			pcall(function()
				for c, v in pairs(map) do
					if type(c) == "number" then
						local limit = type(v) == "table" and v[2] or nil
						if limit == nil or limit > 0 then
							townDemand[c] = true
						end
					end
				end
			end)
		end
	end

	local passFalse, passTrue = setSize(byFlag[false]), setSize(byFlag[true])
	if not demandReported[whKey] then
		demandReported[whKey] = true
		log("  demand check: %d stop(s), %d catchable(s); compatible(load=true) %d, compatible(load=false) %d, "
			.. "building input stocks %d, town demand %d (%d town(s))", #roadStops, catchCount, passTrue, passFalse,
			setSize(direct), setSize(townDemand), setSize(towns))
	end
	for _, set in ipairs({ direct, byFlag[true], byFlag[false], townDemand }) do
		if setSize(set) > 0 then
			return set
		end
	end
	return {}
end

-- Cargo types to load at the hub: those its warehouses hold (or, if they hold nothing yet, any
-- freight) that some building near at least one stop on the line wants. A cargo another hub also
-- carries is loaded only if at least one of those buildings gets it from this hub (see hubTakes),
-- so a route that shares a stop with another hub does not carry that hub's goods there.
-- Returns a sorted list of cargo type ids.
local function cargoToLoad(wh, roadStops)
	local held, heldCount = warehouseCargo(wh)
	local wanted = demandAlongLine(tostring(wh.id), roadStops)
	local shared = {}
	for _, h in ipairs(currentHubs) do
		if h.id ~= wh.id then
			for c, _ in pairs((warehouseCargo(h))) do
				shared[c] = true
			end
		end
	end
	local mine = nil -- cargo ids some building on the route gets from this hub; read only if needed
	local function ownsSome(c)
		if mine == nil then
			mine = {}
			local idx = townBuildingIndex()
			local okP, pax = pcall(api.res.cargoTypeRep.getPassengerCargoTypeId)
			for _, st in ipairs(roadStops) do
				for key, b in pairs(buildingsAtStop(st, idx, okP and pax or nil)) do
					for bc, _ in pairs(b.cargo) do
						if not mine[bc] and hubTakes(wh, key, bc) then
							mine[bc] = true
						end
					end
				end
			end
		end
		return mine[c] == true
	end
	local out, leftOut = {}, {}
	for _, c in ipairs(freightCargoIds()) do
		if (heldCount == 0 or held[c]) and wanted[c] then
			if shared[c] and not ownsSome(c) then
				leftOut[#leftOut + 1] = c
			else
				out[#out + 1] = c
			end
		end
	end
	log("'%s': warehouses hold %d cargo type(s)%s; loading %d wanted along the line: %s%s", wh.name, heldCount,
		heldCount == 0 and " (empty: considering all freight)" or "", #out, cargoNames(out),
		#leftOut > 0 and ("; not loading " .. cargoNames(leftOut) .. " (a nearer hub delivers it to those buildings)")
			or "")
	return out
end

-- True if a stop config loads at least one cargo type.
local function loadsAnything(stopConfig)
	local any = false
	pcall(function()
		for _, v in ipairs(toList(stopConfig.load)) do
			if v == true then
				any = true
				return
			end
		end
	end)
	return any
end

-- Length of the per-cargo lists (load, maxLoad) in a stop config.
-- Lists shorter than the game expects crash the game ("internal error") right after the line is
-- created: the mod once sent 34 entries (visible cargo ids 0..33) while the game uses 37 (it has
-- hidden cargo types too). Confirmed in-game: every stop of hand-made lines has 37/37 entries and
-- index = cargo id + 1.
-- 1) Use the length the game itself uses in existing lines (largest found).
-- 2) Else count all cargo types including hidden ones (highest id + 1).
-- Returns nil if neither works; then no cargo is set rather than guessing.
local cargoListLen = nil

local function cargoListLength(player)
	if cargoListLen ~= nil then
		return cargoListLen
	end
	local fromLines = 0
	local ok, lines = pcall(api.engine.system.lineSystem.getLinesForPlayer, player)
	if ok and lines ~= nil then
		for _, l in ipairs(toList(lines)) do
			local line = comp(l, CT().LINE)
			if line ~= nil then
				for _, st in ipairs(toList(line.stops)) do
					pcall(function()
						local n = countOf(st.stopConfig.load) or 0
						if n > fromLines then
							fromLines = n
						end
					end)
				end
			end
		end
	end
	local maxId, count = -1, 0
	local okAll, all = pcall(api.res.cargoTypeRep.getAll, true)
	if okAll and all ~= nil then
		pcall(function()
			for id, _ in pairs(all) do
				if type(id) == "number" then
					count = count + 1
					if id > maxId then
						maxId = id
					end
				end
			end
		end)
	end
	local n = nil
	if fromLines > 0 then
		n = fromLines
	elseif maxId >= 0 then
		n = maxId + 1
	end
	if n ~= nil and maxId >= n then
		warn("cargo list length %d from existing lines is shorter than highest cargo id %d + 1; not setting cargo",
			n, maxId)
		n = nil
	end
	log("cargo list length: %s (existing lines %d, all cargo types incl. hidden: %d, highest id %d)",
		tostring(n), fromLines, count, maxId)
	cargoListLen = n
	return n
end

-- Stop config that loads exactly the given cargo ids, with per-cargo lists of length `n`
-- (index = cargo id + 1; maxLoad all 1, as the game does).
local function makeStopConfig(loadIds, n)
	if n == nil or n < 1 then
		warn("cargo list length unknown; not setting cargo on the warehouse stop")
		return nil
	end
	local ok, cfg = pcall(api.type.Line.StopConfig.new)
	if not ok or cfg == nil then
		warn("api.type.Line.StopConfig.new failed")
		return nil
	end
	local want = {}
	for _, c in ipairs(loadIds) do
		if c + 1 > n then
			warn("cargo id %d does not fit a cargo list of length %d; not setting cargo", c, n)
			return nil
		end
		want[c] = true
	end
	local load, maxLoad = {}, {}
	for i = 1, n do
		load[i] = want[i - 1] == true
		maxLoad[i] = 1.0
	end
	local okSet, err = pcall(function()
		cfg.load = load
		cfg.maxLoad = maxLoad
	end)
	if not okSet or countOf(cfg.load) ~= n or countOf(cfg.maxLoad) ~= n then
		warn("could not set stop cargo config (lengths %s/%s, want %d): %s", tostring(countOf(cfg.load)),
			tostring(countOf(cfg.maxLoad)), n, tostring(err))
		return nil
	end
	return cfg
end

-- True if a stop's config has per-cargo lists of exactly length n.
local function configHasLength(stopConfig, n)
	local ok, good = pcall(function()
		return countOf(stopConfig.load) == n and countOf(stopConfig.maxLoad) == n
	end)
	return ok and good == true
end

-- Build a Line object. Settings of existing stops (terminal, load mode, waiting times,
-- stop config) are kept when the same station is still on the line. `sourceConfig` (optional)
-- is applied to the warehouse stop unless the player already set it to load something.
-- `listLen`: every stop gets a stop config with per-cargo lists of this length (all off), unless
-- it already has one of that length. Hand-made lines have full-length lists on every stop, even
-- stops that load nothing; Stop.new() does not, and ticking cargo on such a stop crashed the game.
local function buildLine(resolved, existing, sourceConfig, listLen, pax)
	local okNew, line = pcall(api.type.Line.new)
	if not okNew or line == nil then
		warn("api.type.Line.new failed")
		return nil
	end
	-- Hand-made cargo lines have customFilters = true; a line with it false crashed the game
	-- ("internal error") as soon as cargo loading was ticked, by the mod or by hand in the line
	-- window (confirmed by comparing lines in-game, 2026-11-30). Bus lines (pax) tick no cargo and
	-- keep the game's defaults.
	local okCF, errCF = true, nil
	if not pax then
		okCF, errCF = pcall(function()
			line.customFilters = true
		end)
	end
	if not okCF then
		warn("could not set customFilters on line: %s", tostring(errCF))
		return nil
	end
	local oldStops = {}
	-- Bus lines: a stop new to the line loads what the line's other stops load (passengers); the
	-- game's blank stop config loads nothing (Laurel Street, 2026-12-10). Without such a stop, a
	-- config loading passengers only is made.
	local paxTemplate = nil
	if pax then
		if existing ~= nil then
			pcall(function()
				line.customFilters = existing.customFilters
			end)
			for _, s in ipairs(toList(existing.stops)) do
				local okL, yes = pcall(loadsAnything, s.stopConfig)
				if okL and yes then
					paxTemplate = s.stopConfig
					break
				end
			end
		end
		if paxTemplate == nil and listLen ~= nil then
			local okP, paxId = pcall(api.res.cargoTypeRep.getPassengerCargoTypeId)
			if okP and type(paxId) == "number" then
				paxTemplate = makeStopConfig({ paxId }, listLen)
			end
		end
		if paxTemplate == nil then
			warn("no passenger stop config to copy or make; new stops on this bus line will load nothing")
		end
	end
	if existing ~= nil then
		pcall(function()
			line.vehicleInfo = existing.vehicleInfo
		end)
		pcall(function()
			line.reservationPriority = existing.reservationPriority
		end)
		for _, s in ipairs(toList(existing.stops)) do
			oldStops[stopKeyFromStop(s)] = s
		end
	end
	local stops = {}
	for _, r in ipairs(resolved) do
		local okStop, stop = pcall(api.type.Line.Stop.new)
		if not okStop or stop == nil then
			warn("api.type.Line.Stop.new failed")
			return nil
		end
		local okSet = pcall(function()
			stop.stationGroup = r.group
			stop.station = r.index
			stop.terminal = pickTerminal(r.station, r.isSource, pax)
		end)
		-- Match stops of hand-made lines (Stop.new() defaults this to 60; the game uses 30).
		pcall(function()
			stop.maxAdditionalWaitingTime = 30
		end)
		if not okSet then
			warn("could not fill stop for station %s", tostring(r.station))
			return nil
		end
		local old = oldStops[r.key]
		if old ~= nil then
			pcall(function()
				stop.terminal = old.terminal
			end)
			pcall(function()
				stop.loadMode = old.loadMode
			end)
			pcall(function()
				stop.minWaitingTime = old.minWaitingTime
			end)
			pcall(function()
				stop.maxWaitingTime = old.maxWaitingTime
			end)
			pcall(function()
				stop.maxAdditionalWaitingTime = old.maxAdditionalWaitingTime
			end)
			pcall(function()
				stop.stopConfig = api.type.Line.StopConfig.new(old.stopConfig)
			end)
		end
		if pax then
			-- Also a stop already on the line that loads nothing (stops the mod added before this fix).
			local okOld, oldLoads = pcall(function()
				return old ~= nil and loadsAnything(old.stopConfig)
			end)
			if (old == nil or (okOld and not oldLoads)) and paxTemplate ~= nil then
				local okT, errT = pcall(function()
					stop.stopConfig = api.type.Line.StopConfig.new(paxTemplate)
				end)
				if not okT then
					okT, errT = pcall(function()
						stop.stopConfig = paxTemplate
					end)
				end
				if not okT then
					warn("could not set passenger loading on new bus stop %s: %s", tostring(r.station), tostring(errT))
				end
			end
		elseif listLen ~= nil then
			local current = nil
			pcall(function()
				current = stop.stopConfig
			end)
			if not configHasLength(current, listLen) then
				local blank = makeStopConfig({}, listLen)
				if blank == nil then
					warn("could not make a blank cargo config for station %s; not building the line",
						tostring(r.station))
					return nil
				end
				local okBlank, errBlank = pcall(function()
					stop.stopConfig = blank
				end)
				if not okBlank then
					warn("could not set blank cargo config: %s", tostring(errBlank))
					return nil
				end
			end
		end
		if r.isSource and sourceConfig ~= nil and (old == nil or not loadsAnything(old.stopConfig)) then
			local okCfg, err = pcall(function()
				stop.stopConfig = sourceConfig
			end)
			if not okCfg then
				warn("could not apply cargo config to warehouse stop: %s", tostring(err))
			end
		end
		stops[#stops + 1] = stop
	end
	local ok, how = setStops(line, stops)
	if not ok then
		return nil
	end
	log("built line object with %d stops (method: %s)", #stops, how)
	return line
end

-- warehouse id -> line entity, for managed lines of this player.
-- Warehouse id -> line entity.
-- 1) Lines this mod created, remembered by entity id in the saved state (s.lines). This survives
--    renames, e.g. by Auto Line Namer, which renames every line not starting with "Cst".
-- 2) Fallback for lines not remembered yet: lines named "[Hub] ... #<hub id>".
local function findManagedLines(player, s)
	local out = {}
	for key, l in pairs(s.lines) do
		local whId = tonumber(key)
		local exists = false
		pcall(function()
			exists = api.engine.entityExists(l)
		end)
		if whId ~= nil and exists and comp(l, CT().LINE) ~= nil and isMine(l, player) then
			out[whId] = l
		else
			log("remembered line %s for warehouse #%s no longer exists; forgetting it", tostring(l), tostring(key))
			s.lines[key] = nil
		end
	end
	local ok, lines = pcall(api.engine.system.lineSystem.getLinesForPlayer, player)
	if not ok or lines == nil then
		warn("lineSystem.getLinesForPlayer failed")
		return out
	end
	for _, l in ipairs(toList(lines)) do
		local whId = rules.parseLineName(nameOf(l))
		if whId ~= nil and out[whId] == nil then
			out[whId] = l
			s.lines[tostring(whId)] = l
			log("adopted line %s for warehouse #%s by its name", tostring(l), tostring(whId))
		end
	end
	return out
end

-- Entity id of the line a LineCreate command produced, from the callback arguments.
local function createdEntityOf(data, resultEntities)
	local tries = {
		function()
			return data.resultEntity
		end,
		function()
			return data.data.resultEntity
		end,
		function()
			return resultEntities[1][1]
		end,
	}
	for _, f in ipairs(tries) do
		local ok, e = pcall(f)
		if ok and type(e) == "number" and e >= 0 then
			return e
		end
	end
	return nil
end

local function lineColor()
	local ok, c = pcall(api.type.Vec3f.new, 0.95, 0.65, 0.10)
	if ok then
		return c
	end
	return nil
end

-- Send a command with a result callback; if the game refuses callbacks in this context
-- ("Callbacks are currently disallowed"), send it without one (as the installed TF3 mod
-- "Parallel Roads" does). Returns ok, error text.
local function send(cmd, onResult)
	local ok, err = pcall(api.cmd.sendCommand, cmd, onResult)
	if ok then
		return true, nil
	end
	local ok2, err2 = pcall(api.cmd.sendCommand, cmd)
	if ok2 then
		log("sent without result callback (%s)", tostring(err))
		return true, nil
	end
	return false, tostring(err2)
end

-- Game notifications (pop-up and notification log). The mod's own types live in
-- content/notifications/<name>.res.lua + .script.lua; they are posted the way the
-- game posts its own (availability_notifications.script.tl): a "Notifications"/"add" script event
-- with the type's .script name. The registered name is looked up once, so it does not depend on
-- how the game prefixes mod resources.
local notificationTypeNames = {}

local function notificationType(file)
	local cached = notificationTypeNames[file]
	if cached ~= nil then
		return cached or nil
	end
	notificationTypeNames[file] = false
	local wanted = "notifications/" .. file .. ".res"
	local found = nil
	-- What the game reports, for the warning below if nothing matches.
	local count, samples, others = 0, {}, {}
	local okList, errList = pcall(function()
		for _, id in ipairs(api.res.genericRep.getAllOfType("notification", true)) do
			local name = api.res.genericRep.getName(id)
			count = count + 1
			if #samples < 2 then
				samples[#samples + 1] = tostring(name)
			end
			if type(name) == "string" then
				-- Ours only: another mod may have a notifications/<same name>.res too.
				if string.sub(name, -#wanted) == wanted and string.find(name, rules.MOD_ID, 1, true) then
					found = string.gsub(name, "%.res$", ".script")
					break
				end
				-- Not one of the game's own (they start with "::/"): another mod's, or ours under a
				-- name we do not expect.
				if string.sub(name, 1, 3) ~= "::/" and #others < 5 then
					others[#others + 1] = name
				end
			end
		end
	end)
	-- Direct lookups by the names the game would most likely use for a mod resource.
	local finds = {}
	if found == nil then
		for _, candidate in ipairs({ rules.MOD_ID .. "::/" .. wanted }) do
			local okFind, id = pcall(api.res.genericRep.find, candidate)
			finds[#finds + 1] = string.format("%s -> %s", candidate, okFind and tostring(id) or ("error " .. tostring(id)))
			if okFind and type(id) == "number" and id >= 0 and found == nil then
				found = string.gsub(candidate, "%.res$", ".script")
			end
		end
	end
	if found == nil then
		warn("notification type '%s' is not registered with the game; no pop-up is shown for it. "
			.. "getAllOfType('notification'): %s, %d type(s), e.g. %s; not from the base game: %s; find: %s", file,
			okList and "ok" or ("error " .. tostring(errList)), count, table.concat(samples, ", "),
			#others > 0 and table.concat(others, ", ") or "none", table.concat(finds, "; "))
		return nil
	end
	log("notification type '%s' registered as %s", file, found)
	notificationTypeNames[file] = found
	return found
end

local NOTIFICATION_SHOW_MS = 60000 -- the game's default (notification_util.defaultAutoDismissDurationMs)

-- Notifications reference entities as entity_util.makeEntityAndRevision0(entity), so the game's
-- click handler can tell a deleted (or reused) entity id apart.
local function entityRef(entity)
	local eu = gameEntityUtil()
	if eu == nil then
		return nil
	end
	local ok, ref = pcall(eu.makeEntityAndRevision0, entity)
	return ok and ref or nil
end

local function notify(file, params)
	local typeName = notificationType(file)
	if typeName == nil then
		return
	end
	local ok, err = pcall(function()
		api.cmd.sendCommand(api.cmd.makeScriptingSendEventCmd("", "Notifications", "add", {
			type = typeName,
			params = params,
			autoDismissDuration = NOTIFICATION_SHOW_MS,
		}))
	end)
	if not ok then
		warn("could not post notification '%s': %s", file, tostring(err))
	end
end

local function createLine(wh, line, player, s)
	local name = rules.lineName(wh.name, wh.id)
	local ok, cmd = pcall(api.cmd.makeLineCreateCmd, name, lineColor(), player, line)
	if not ok or cmd == nil then
		warn("makeLineCreateCmd failed for '%s': %s", name, tostring(cmd))
		return false
	end
	local okSend, err = send(cmd, function(data, success, resultEntities)
		if success then
			local e = createdEntityOf(data, resultEntities)
			if e ~= nil then
				s.lines[tostring(wh.id)] = e
				s.pending[tostring(wh.id)] = nil
				log("created line '%s' (entity %s)", name, tostring(e))
				local stops = 0
				pcall(function()
					stops = #line.stops - 1 -- without the warehouse station
				end)
				notify("line_created", {
					entity = entityRef(e),
					lineName = name,
					hubName = rules.stripTag(wh.name),
					stops = stops,
				})
			else
				warn("created line '%s' but could not read its entity id; it may be created again if renamed",
					name)
			end
		else
			warn("game rejected creating line '%s'", name)
		end
	end)
	if not okSend then
		warn("sendCommand (create) failed for '%s': %s", name, tostring(err))
		return false
	end
	return true
end

local function updateLine(lineEntity, line, label)
	local ok, cmd = pcall(api.cmd.makeLineUpdateCmd, lineEntity, line)
	if not ok or cmd == nil then
		warn("makeLineUpdateCmd failed for line %s: %s", tostring(lineEntity), tostring(cmd))
		return false
	end
	local okSend, err = send(cmd, function(_, success)
		if success then
			log("updated line '%s'", label)
		else
			warn("game rejected updating line '%s'", label)
		end
	end)
	if not okSend then
		warn("sendCommand (update) failed for line %s: %s", tostring(lineEntity), tostring(err))
		return false
	end
	return true
end

---------------------------------------------------------------------------------------------------
-- New road stops
---------------------------------------------------------------------------------------------------

-- How far a new stop reaches when planning: the stop model's own catchment radius
-- (ConstructionDesc.edgeObject.catchmentAreaRadius; 160 m in the vanilla street/small_stops/*.con).
-- 140 m was used before; real stops reached more than planned, so plans built fewer stops than
-- they listed. The default is only used if the game's value cannot be read.
local DEFAULT_STOP_REACH = 160
-- Vanilla stops need 10 m to a crossing; the stop goes in the middle of the street segment.
local NEW_STOP_MIN_EDGE_LENGTH = 30

local function currentYear()
	local ok, y = pcall(api.engine.util.getYear)
	if ok and type(y) == "number" then
		return y
	end
	return nil
end

-- Resource names of the edge-object constructions already on the map (e.g. kerbside stops), as
-- the game stores them. "street/small_stops/small_mid.con" was refused ("Couldn't find resource for
-- edge object"), so the name is taken from existing stops instead of guessed.
local function edgeObjectModelsOnMap()
	local names = {}
	local function add(n)
		if n == nil then
			return
		end
		if type(n) == "number" then
			local ok, s = pcall(api.res.constructionRep.getName, n)
			n = ok and s or ("construction id " .. n)
		end
		n = tostring(n)
		names[n] = (names[n] or 0) + 1
	end
	-- Edge-object entities: from the EDGE_OBJECT component list and the street system's map.
	local objs, seen = {}, {}
	for _, e in ipairs(entitiesWith(CT().EDGE_OBJECT)) do
		if not seen[e] then
			seen[e] = true
			objs[#objs + 1] = e
		end
	end
	pcall(function()
		for e, _ in pairs(api.engine.system.streetSystem.getEdgeObject2EdgeMap()) do
			if not seen[e] then
				seen[e] = true
				objs[#objs + 1] = e
			end
		end
	end)
	for _, e in ipairs(objs) do
		pcall(function()
			local eo = api.engine.getComponent(e, CT().EDGE_OBJECT)
			add(eo and eo.edgeObjectConstruction)
		end)
		pcall(function()
			local con = api.engine.getComponent(e, CT().CONSTRUCTION)
			add(con and con.fileName)
		end)
	end
	return names, #objs
end

-- True if the construction repository knows this resource name.
local function constructionExists(name)
	local ok, id = pcall(api.res.constructionRep.find, name)
	return ok and type(id) == "number" and id >= 0
end

-- Catchment radius of a stop model, from the game's construction description. Returns radius and
-- a note on where it came from.
local function stopReach(model)
	if model ~= nil then
		for _, name in ipairs({ model, (string.gsub(model, "^::/", "")) }) do
			local ok, r = pcall(function()
				local id = api.res.constructionRep.find(name)
				if id == nil or id < 0 then
					return nil
				end
				return api.res.constructionRep.get(id).edgeObject.catchmentAreaRadius
			end)
			if ok and type(r) == "number" and r > 0 then
				return r, "catchment radius of " .. name
			end
		end
	end
	return DEFAULT_STOP_REACH, "default; could not read the stop model's catchment radius"
end

local stopModelReported = false

-- The vanilla kerbside stop for the current era (small_old until 1920, small_mid until 1980, then
-- small_new), as a resource name the construction repository confirms. Candidates: names on
-- existing stops, then all repository names containing "small_stops/". Returns name or nil, and a
-- note on how it was found.
local function newStopModel()
	local y = currentYear()
	local era = (y ~= nil and y < 1920) and "small_old" or ((y ~= nil and y < 1980) and "small_mid" or "small_new")
	local onMap, objCount = edgeObjectModelsOnMap()
	local repo = {}
	pcall(function()
		for _, n in pairs(api.res.constructionRep.getAll(true)) do
			if type(n) == "string" and string.find(n, "small_stops", 1, true) then
				repo[#repo + 1] = n
			end
		end
	end)
	table.sort(repo)
	if not stopModelReported then
		stopModelReported = true
		local list = {}
		for n, c in pairs(onMap) do
			list[#list + 1] = string.format("%s (%d)", n, c)
		end
		table.sort(list)
		log("  edge objects on the map: %d, models: %s", objCount, #list > 0 and table.concat(list, ", ") or "none")
		log("  kerbside stop constructions known to the game: %s", #repo > 0 and table.concat(repo, ", ") or "none")
	end
	-- Existing stops store e.g. "::/stations/street/small_stops/small_mid.con" (confirmed in the
	-- in-game console). A name on the map is known to work, so it is used even if find() disagrees.
	local function pick(names, how, trusted)
		for _, n in ipairs(names) do
			if string.find(n, era, 1, true) and not string.find(n, "twosided", 1, true) then
				local bare = string.gsub(n, "^::/", "")
				if constructionExists(n) then
					return n, how
				elseif constructionExists(bare) then
					return bare, how
				elseif trusted then
					return n, how .. " (not confirmed by constructionRep.find)"
				end
			end
		end
		return nil
	end
	local mapNames = {}
	for n, _ in pairs(onMap) do
		mapNames[#mapNames + 1] = n
	end
	table.sort(mapNames)
	local n, how = pick(mapNames, "from an existing stop", true)
	if n ~= nil then
		return n, how
	end
	n, how = pick(repo, "from the game's construction list", false)
	if n ~= nil then
		return n, how
	end
	-- Last resort: the vanilla name as seen on stops in this game.
	local known = "stations/street/small_stops/" .. era .. ".con"
	if constructionExists(known) or constructionExists("::/" .. known) then
		return known, "vanilla name, confirmed by the game"
	end
	return nil, string.format("no %s kerbside stop construction confirmed by the game", era)
end

-- Town buildings within `radius` of `center` that accept cargo this hub delivers to them (see
-- hubTakes), with their positions: list of { id, x, y }.
local function acceptingBuildingsNear(wh, center, radius)
	local okP, pax = pcall(api.res.cargoTypeRep.getPassengerCargoTypeId)
	local out = {}
	for _, b in ipairs(entitiesInCircle(center, radius, CT().TOWN_BUILDING)) do
		local tb = comp(b, CT().TOWN_BUILDING)
		local p = tb and constructionPos(tb.construction) or nil
		if tb ~= nil and p ~= nil and dist(p, center) <= radius then
			local cargo = {}
			pcall(function()
				inputCargoOf(tb.stockList, cargo)
			end)
			for c, _ in pairs(cargo) do
				if not (okP and c == pax) and hubTakes(wh, b, c, p) then
					out[#out + 1] = { id = b, x = p.x, y = p.y }
					break
				end
			end
		end
	end
	return out
end

-- Stop names, as the game makes them. Street segments have no names (checked in-game: the game's
-- name helpers return nothing for them). When the player builds a stop, the game picks a random
-- street name from the save's name set: base_config nameId (e.g. ".../names/usa/usa.names") ->
-- its streetNamesScript (/names/names.script@streetsNameScriptFn), which reads
-- "<mod>::/names/<path>/<language>/streets.lua". In every vanilla name set <path> is the set's own
-- folder, and languages map to themselves with English as fallback. Nothing here is specific to one
-- name set: the folder and language come from the running game.
local streetNameList = nil -- false: could not load

-- The game's language code, e.g. "en" or "zh_CN" (api.util.getLanguage returns a table).
local function gameLanguage()
	local ok, l = pcall(api.util.getLanguage)
	if not ok or l == nil then
		return nil
	end
	if type(l) == "string" then
		return l
	end
	local code = nil
	pcall(function()
		code = l.code or l.lang or l.language or l[1]
		if type(code) ~= "string" then
			code = code and code.code
		end
	end)
	return type(code) == "string" and code or nil
end

local function loadStreetNames()
	if streetNameList ~= nil then
		return streetNameList
	end
	streetNameList = false
	local nameId = nil
	pcall(function()
		nameId = tostring(api.res.getBaseConfig().nameId)
	end)
	if nameId == nil or nameId == "" or nameId == "nil" then
		warn("could not read the save's name set (base config nameId); new stops get no generated name")
		return false
	end
	local mod, folder = string.match(nameId, "^(.-)::/?names/([^/]+)/")
	if folder == nil then
		mod, folder = "", string.match(nameId, "names/([^/]+)/")
	end
	if folder == nil then
		warn("name set '%s' is not in a names/<folder>/ path; new stops get no generated name", nameId)
		return false
	end
	local lang = gameLanguage()
	local langs = {}
	for _, l in ipairs({ lang, lang and string.sub(lang, 1, 2) or nil, "en" }) do
		if l ~= nil and langs[#langs] ~= l then
			langs[#langs + 1] = l
		end
	end
	local loaders = {}
	if ug_require ~= nil then
		loaders[#loaders + 1] = ug_require
	end
	if require ~= nil then
		loaders[#loaders + 1] = require
	end
	for _, l in ipairs(langs) do
		for _, prefix in ipairs({ (mod or "") .. "::/", "::/", "/" }) do
			local path = prefix .. "names/" .. folder .. "/" .. l .. "/streets.lua"
			for _, load in ipairs(loaders) do
				local ok, list = pcall(load, path)
				if ok and type(list) == "table" and #list > 0 then
					log("stop names: name set '%s', street list %s (%d names, game language %s)", nameId, path, #list,
						tostring(lang))
					streetNameList = list
					return list
				end
			end
		end
	end
	warn("could not load the street names of name set '%s' (folder '%s', languages %s); new stops get no "
		.. "generated name", nameId, folder, table.concat(langs, "/"))
	return false
end

-- Make a street name unique among stations, the way the game does when a name is taken: it adds a
-- compass direction ("Sesame Street" -> "Sesame Street North", seen in-game). The direction is from
-- the station already using the name to the new stop (assumes +y is north, +x east). Then the
-- other directions, then numbers. `except`: a station to ignore (the one being renamed).
local function uniqueStopName(base, pos, except)
	local used, holder = {}, nil
	for _, st in ipairs(entitiesWith(CT().STATION)) do
		if st ~= except then
			local n = nameOf(st)
			if n ~= nil and n ~= "" then
				used[n] = true
				if n == base and holder == nil then
					holder = st
				end
			end
		end
	end
	if not used[base] then
		return base
	end
	local order = { "North", "South", "East", "West" }
	local hp = holder and stationPos(holder) or nil
	if hp ~= nil and pos ~= nil then
		local dx, dy = pos.x - hp.x, pos.y - hp.y
		if math.abs(dy) >= math.abs(dx) then
			order = dy >= 0 and { "North", "South", "East", "West" } or { "South", "North", "East", "West" }
		else
			order = dx >= 0 and { "East", "West", "North", "South" } or { "West", "East", "North", "South" }
		end
	end
	for _, d in ipairs(order) do
		local n = base .. " " .. d
		if not used[n] then
			return n
		end
	end
	for i = 2, 99 do
		local n = base .. " " .. i
		if not used[n] then
			return n
		end
	end
	return base
end

-- A name for a new (or unnamed) road stop at `pos`: a random street name from the save's name set,
-- preferring one no station uses yet; if all are used, a random one made unique the game's way
-- ("... North"). `except`: the station being renamed. Returns name or nil, and a note.
local function stopNameFor(pos, except)
	local list = loadStreetNames()
	if not list then
		return nil, "no street names available"
	end
	local used = {}
	for _, st in ipairs(entitiesWith(CT().STATION)) do
		if st ~= except then
			local n = nameOf(st)
			if n ~= nil then
				used[n] = true
			end
		end
	end
	local free = {}
	for _, n in ipairs(list) do
		if not used[n] then
			free[#free + 1] = n
		end
	end
	if #free > 0 then
		return free[math.random(1, #free)], string.format("random street name from the save's name set, %d unused",
			#free)
	end
	local base = list[math.random(1, #list)]
	return uniqueStopName(base, pos, except), "all street names of the name set are used; made unique"
end

local function streetEdgesNear(center, radius, s)
	local out = {}
	local edges = entitiesInCircle(center, radius, CT().BASE_EDGE_STREET)
	local n = { total = #edges, noComp = 0, noPos = 0, inRange = 0, short = 0, used = 0, bad = 0 }
	for _, e in ipairs(edges) do
		if s.badEdges[tostring(e)] then
			n.bad = n.bad + 1
		else
			local be = comp(e, CT().BASE_EDGE)
			if be == nil then
				n.noComp = n.noComp + 1
			else
				local a, b = nil, nil
				pcall(function()
					if type(be.position0.x) == "number" and type(be.position1.x) == "number" then
						a = { x = be.position0.x, y = be.position0.y }
						b = { x = be.position1.x, y = be.position1.y }
					end
				end)
				if a == nil or b == nil then
					n.noPos = n.noPos + 1
				else
					local mid = { x = (a.x + b.x) / 2, y = (a.y + b.y) / 2 }
					if dist(mid, center) <= radius then
						n.inRange = n.inRange + 1
						local objects = 0
						pcall(function()
							objects = #toList(be.objects)
						end)
						if objects > 0 then
							n.used = n.used + 1
						elseif dist(a, b) < NEW_STOP_MIN_EDGE_LENGTH then
							n.short = n.short + 1
						else
							out[#out + 1] = { id = e, x = mid.x, y = mid.y, len = dist(a, b) }
						end
					end
				end
			end
		end
	end
	log("  street segments: %d found near the spot, %d unreadable, %d without positions, %d in range: "
		.. "%d with a stop or signal, %d shorter than %d m, %d free; %d refused before", n.total,
		n.noComp, n.noPos, n.inRange, n.used, n.short, NEW_STOP_MIN_EDGE_LENGTH, #out, n.bad)
	return out
end

-- Ask the game to put a vanilla kerbside stop in the middle of a street segment. The segment is
-- removed and added again with the stop on it, in one build proposal (the documented way to change
-- a street). ignoreErrors = false, so the game should refuse an invalid placement.
-- The new segment comes from the game: api.engine.util.proposal.replaceSegment(edge) returns a
-- proposal that replaces the segment with a copy (proposal.proposal.addedSegments, the same
-- Proposal.SegmentAndEntity type SimpleStreetProposal.edgesToAdd takes), together with whatever
-- junction-config changes the game makes for that. Only the stop is added here.
local function buildStop(edge, player, onResult)
	local model, modelHow = newStopModel()
	if model == nil then
		return false, "choosing the stop model: " .. modelHow
	end
	log("  stop model: %s (%s)", model, modelHow)
	local step = "asking the game to replace the street segment"
	local okBuild, err = pcall(function()
		local be = api.engine.getComponent(edge, CT().BASE_EDGE)
		local enum = api.type.enum and api.type.enum.EdgeObjectType or api.type.EdgeObjectType

		local replaced = api.engine.util.proposal.replaceSegment(edge).proposal
		local added = toList(replaced.addedSegments)
		local cfgRemove = toList(replaced.nodeConfigsToRemove)
		local cfgAdd = toList(replaced.nodeConfigsToAdd)
		log("  replaceSegment: %d segment(s) added, %d removed, %d node(s) added, %d junction config(s) removed, "
			.. "%d added", #added, #toList(replaced.removedSegments), #toList(replaced.addedNodes), #cfgRemove, #cfgAdd)
		if #added ~= 1 then
			error(string.format("expected 1 replacement segment, got %d", #added))
		end

		step = "putting the stop on the new segment"
		local seg = added[1]
		seg.entity = -1
		local c = seg.comp
		-- New edge objects use their own id range: the game asserts -500000000 < id <= -400000000
		-- (street_util::EdgeObjectEntityToIndex), so the first entry of edgeObjectsToAdd is -400000000.
		c.objects = { { -400000000, enum.STOP_RIGHT } }
		pcall(function()
			seg.comp = c
		end)

		step = "making the stop"
		local eo = api.type.SimpleStreetProposal.EdgeObject.new()
		eo.edgeEntity = -1
		eo.param = 0.5
		eo.oneWay = false
		eo.left = false
		eo.model = model
		eo.playerEntity = player
		-- Left empty, the game builds the stop with an empty name.
		local pos = nil
		pcall(function()
			pos = { x = (be.position0.x + be.position1.x) / 2, y = (be.position0.y + be.position1.y) / 2 }
		end)
		local stopName, nameHow = stopNameFor(pos, nil)
		log("  stop name: '%s' (%s)", tostring(stopName or ""), nameHow)
		if stopName ~= nil then
			eo.name = stopName
		end

		step = "making the build proposal"
		local proposal = api.type.SimpleProposal.new()
		local sp = proposal.streetProposal
		sp.edgesToAdd = { seg }
		sp.edgesToRemove = { edge }
		sp.edgeObjectsToAdd = { eo }
		if #cfgRemove > 0 then
			sp.nodeConfigsToRemove = cfgRemove
		end
		if #cfgAdd > 0 then
			sp.nodeConfigsToAdd = cfgAdd
		end
		proposal.streetProposal = sp

		step = "sending the build command"
		local cmd = api.cmd.makeWorldBuildProposalCmd(proposal, nil, false, true)
		local okSend, errSend = send(cmd, onResult)
		if not okSend then
			error(errSend)
		end
	end)
	return okBuild, okBuild and model or (step .. ": " .. tostring(err))
end

-- Most new stops a plan lists (it builds one per refresh anyway).
local PLAN_MAX_STOPS = 8
-- Kerbside stops also serve passengers. When choosing a new stop, segments whose cargo gain is at
-- least this fraction of the best are treated as equal on cargo, and the one reaching the most
-- people (residents and workers) is taken. Only used for placing new stops.
local PASSENGER_TOLERANCE = 0.9

-- Town buildings within `radius` of `center` with their person capacity: list of { x, y, cap }.
local function peopleNear(center, radius)
	local out = {}
	for _, b in ipairs(entitiesInCircle(center, radius, CT().TOWN_BUILDING)) do
		local tb = comp(b, CT().TOWN_BUILDING)
		local p = tb and constructionPos(tb.construction) or nil
		if tb ~= nil and p ~= nil and dist(p, center) <= radius then
			local cap = 0
			pcall(function()
				local pc = comp(tb.personCapacity, CT().PERSON_CAPACITY)
				if pc ~= nil and type(pc.capacity) == "number" then
					cap = pc.capacity
				end
			end)
			if cap > 0 then
				out[#out + 1] = { x = p.x, y = p.y, cap = cap }
			end
		end
	end
	return out
end
-- The pair check compares this many of the best single segments, pairwise.
local PLAN_PAIR_SEGMENTS = 120

-- Plan all new stops a warehouse needs, up front. `unserved`: accepting buildings no stop reaches;
-- `edges`: free street segments in range. Each stop in the plan must reach at least `minNew` of
-- them that the stops before it do not.
-- 1) Greedy: the segment reaching the most, then the one adding the most, and so on.
-- 2) Pair check: the best two segments together (each adding at least minNew); if they reach more
--    than greedy's first two, the plan starts with that pair and continues greedily.
-- The plan with more buildings reached wins (fewer stops on a tie). Within a greedy step, people
-- reached break near-ties on cargo (see PASSENGER_TOLERANCE). Returns a list of
-- { edge, gain, people } in build order and logs it. `reach`: the new stop's catchment radius.
local function planStops(wh, unserved, edges, minNew, people, reach)
	local cover = {}
	for _, e in ipairs(edges) do
		local idxs = {}
		for i, b in ipairs(unserved) do
			if dist(e, b) <= reach then
				idxs[#idxs + 1] = i
			end
		end
		if #idxs > 0 then
			local pidxs = {}
			for i, p in ipairs(people) do
				if dist(e, p) <= reach then
					pidxs[#pidxs + 1] = i
				end
			end
			cover[#cover + 1] = { edge = e, idxs = idxs, pidxs = pidxs }
		end
	end

	-- People reached by a segment that earlier picks in the plan do not already reach.
	local function peopleGain(c, pcovered)
		local n = 0
		for _, i in ipairs(c.pidxs) do
			if not pcovered[i] then
				n = n + people[i].cap
			end
		end
		return n
	end
	table.sort(cover, function(a, b)
		if #a.idxs ~= #b.idxs then
			return #a.idxs > #b.idxs
		end
		return a.edge.id < b.edge.id
	end)

	local function gainOf(c, covered)
		local g = 0
		for _, i in ipairs(c.idxs) do
			if not covered[i] then
				g = g + 1
			end
		end
		return g
	end

	-- Greedy plan, optionally starting from fixed picks.
	local function greedy(start)
		local covered, pcovered, chosen, used, reachedCount, peopleCount = {}, {}, {}, {}, 0, 0
		local function take(c, g, why)
			local pg = peopleGain(c, pcovered)
			chosen[#chosen + 1] = { edge = c.edge, gain = g, people = pg, why = why }
			used[c] = true
			peopleCount = peopleCount + pg
			for _, i in ipairs(c.idxs) do
				if not covered[i] then
					covered[i] = true
					reachedCount = reachedCount + 1
				end
			end
			for _, i in ipairs(c.pidxs) do
				pcovered[i] = true
			end
		end
		for _, c in ipairs(start) do
			take(c, gainOf(c, covered), nil)
		end
		local nextGain = 0
		while #chosen < PLAN_MAX_STOPS do
			local gains, bestGain = {}, -1
			for _, c in ipairs(cover) do
				if not used[c] then
					local g = gainOf(c, covered)
					gains[c] = g
					if g > bestGain then
						bestGain = g
					end
				end
			end
			if bestGain < minNew then
				nextGain = math.max(bestGain, 0)
				break
			end
			-- Near-ties on cargo: most people reached wins, then more cargo, then lower id.
			local floor = math.max(minNew, math.ceil(bestGain * PASSENGER_TOLERANCE))
			local best, bestPeople = nil, -1
			for _, c in ipairs(cover) do
				local g = gains[c]
				if g ~= nil and g >= floor then
					local pg = peopleGain(c, pcovered)
					if best == nil or pg > bestPeople or (pg == bestPeople and g > gains[best]) then
						best, bestPeople = c, pg
					end
				end
			end
			local why = nil
			if gains[best] < bestGain then
				why = string.format("chosen over a spot with +%d businesses for its passengers", bestGain)
			end
			take(best, gains[best], why)
		end
		return { stops = chosen, reached = reachedCount, people = peopleCount, nextGain = nextGain }
	end

	local g = greedy({})
	if #g.stops == 0 then
		log("  %d free street segment(s) checked; the best would reach %d (< %d)", #edges,
			cover[1] and #cover[1].idxs or 0, minNew)
		return {}
	end

	-- Pair check.
	local n = math.min(#cover, PLAN_PAIR_SEGMENTS)
	local bestPair, bestUnion = nil, -1
	local mark = {}
	for i = 1, n - 1 do
		local a = cover[i]
		for _, k in ipairs(a.idxs) do
			mark[k] = i
		end
		for j = i + 1, n do
			local b = cover[j]
			local extra = 0
			for _, k in ipairs(b.idxs) do
				if mark[k] ~= i then
					extra = extra + 1
				end
			end
			local union = #a.idxs + extra
			if extra >= minNew and union - #b.idxs >= minNew and union > bestUnion then
				bestPair, bestUnion = { a, b }, union
			end
		end
	end
	local greedyTwo = (g.stops[1] and g.stops[1].gain or 0) + (g.stops[2] and g.stops[2].gain or 0)
	local plan, how = g, "greedy"
	if bestPair ~= nil and bestUnion > greedyTwo then
		local p = greedy(bestPair)
		if p.reached > g.reached or (p.reached == g.reached and #p.stops < #g.stops) then
			plan, how = p, "best pair, then greedy"
		end
		log("  pair check: best pair reaches %d, greedy's first two %d -> using %s", bestUnion, greedyTwo,
			plan == p and "the pair" or "greedy (it reaches more overall)")
	end

	local parts = {}
	for i, st in ipairs(plan.stops) do
		parts[#parts + 1] = string.format("%d) segment %s at (%.0f, %.0f), %.0f m from the warehouse, "
			.. "+%d businesses, +%d people%s", i, tostring(st.edge.id), st.edge.x, st.edge.y, dist(st.edge, wh.pos),
			st.gain, st.people, st.why and (" (" .. st.why .. ")") or "")
	end
	log("  plan (%s, %d free segment(s) checked): %d new stop(s) reach %d of %d businesses and %d people; "
		.. "a further stop would add %d businesses (< %d)", how, #edges, #plan.stops, plan.reached, #unserved,
		plan.people, plan.nextGain, minNew)
	for _, line in ipairs(parts) do
		log("    %s", line)
	end
	return plan.stops
end

-- If the accepting buildings in the warehouse's radius that no existing stop reaches number at
-- least `minNew`, find the street segment whose stop would reach most of them. In "plan" mode only
-- log it; in "on" mode build it (at most one per warehouse per refresh). The new stop joins the
-- line at the next refresh like any other stop in range.
local function planNewStop(wh, radius, reached, opts, player, s, now)
	local key = tostring(wh.id)
	local day = dayDuration()
	local pending = s.stopBuild[key]
	if pending ~= nil then
		local t = type(pending) == "table" and pending.t or pending
		local edgeKey = type(pending) == "table" and pending.edge or nil
		-- A real build replaces the segment with a new one, so the old segment must be gone. The game
		-- has reported success for a build it did not do (unknown stop model), so check.
		if edgeKey ~= nil and comp(tonumber(edgeKey), CT().BASE_EDGE) ~= nil then
			s.unbuilt = (s.unbuilt or 0) + 1
			warn("'%s': the road stop requested on segment %s was not built (the segment is unchanged; see the "
				.. "game log for an ERROR just before the request). Not trying that segment again.", wh.name,
				edgeKey)
			s.badEdges[edgeKey] = true
			s.stopBuild[key] = nil
		elseif edgeKey ~= nil then
			log("'%s': the road stop requested on segment %s was built", wh.name, edgeKey)
			s.unbuilt = 0
			s.stopBuild[key] = nil
		elseif type(t) ~= "number" or (now ~= nil and day ~= nil and now - t > opts.intervalDays * day) then
			s.stopBuild[key] = nil
		else
			log("'%s': waiting for the requested road stop to be built", wh.name)
			return
		end
	end

	local unserved = {}
	local total = 0
	for _, b in ipairs(acceptingBuildingsNear(wh, wh.pos, radius)) do
		total = total + 1
		if not reached[b.id] then
			unserved[#unserved + 1] = b
		end
	end
	if #unserved < math.max(opts.minNew, 1) then
		log("'%s': %d of %d accepting building(s) in range not reached by a stop (minimum to add one: %d)",
			wh.name, #unserved, total, opts.minNew)
		return
	end

	log("'%s': %d of %d accepting building(s) in range not reached by a stop", wh.name, #unserved, total)
	local reach, reachHow = stopReach((newStopModel()))
	log("  planning with a stop reach of %.0f m (%s)", reach, reachHow)
	local plan = planStops(wh, unserved, streetEdgesNear(wh.pos, radius, s), math.max(opts.minNew, 1),
		peopleNear(wh.pos, radius + reach), reach)
	local best = plan[1]
	if best == nil then
		log("  no single new stop would reach at least %d; not adding one", opts.minNew)
		return
	end
	if opts.buildStops ~= "on" then
		log("  would build stop 1 of the plan now, on segment %s (setting 'Intracity Debugging' is 'plan road "
			.. "stops only')", tostring(best.edge.id))
		return
	end
	-- Two requests in a row that built nothing: something other than the spot is wrong. Stop
	-- building (and blacklisting segments) until the game is reloaded with a fixed script.
	if (s.unbuiltVersion or 0) ~= 3 then
		s.unbuilt = 0
		s.unbuiltVersion = 3
	end
	if (s.unbuilt or 0) >= 2 then
		warn("'%s': building road stops is paused: the last %d requests built nothing (see the warnings above)",
			wh.name, s.unbuilt)
		return
	end

	local edgeKey = tostring(best.edge.id)
	local function onResult(data, success)
		if success then
			log("'%s': the game accepted the road stop request for segment %s (checked at the next refresh)",
				wh.name, edgeKey)
		else
			s.badEdges[edgeKey] = true
			s.stopBuild[key] = nil
			local detail = ""
			pcall(function()
				detail = tostring(data.errorState and data.errorState.messages and
					table.concat(toList(data.errorState.messages), "; ") or "")
			end)
			warn("game refused a road stop on segment %s for '%s'; that segment will not be tried again %s",
				edgeKey, wh.name, detail)
		end
	end
	local ok, info = buildStop(best.edge.id, player, onResult)
	if ok then
		s.stopBuild[key] = { t = now or 0, edge = edgeKey }
		log("'%s': requested a road stop (%s) on segment %s", wh.name, info, edgeKey)
	else
		-- A failure in this script, not a refusal by the game: do not blacklist the segment, but
		-- wait one refresh interval before trying again.
		s.stopBuild[key] = now or 0
		warn("could not request a road stop on segment %s for '%s' (script error, will retry later): %s", edgeKey,
			wh.name, info)
	end
end

---------------------------------------------------------------------------------------------------
-- Scan
---------------------------------------------------------------------------------------------------

-- One hub's freight route (`wh` is the hub record from findHubs).
local function processWarehouse(wh, opts, roadStopIds, player, managed, s, now)
	local radius = wh.radius

	local source = wh.source
	if source == nil then
		log("'%s': no station of this hub has a warehouse in its catchment; no freight route", wh.name)
		return
	end
	log("'%s': trucks load at station %s '%s' from %d warehouse(s), carrying %s", wh.name, tostring(source),
		stationLabel(source), #wh.warehouses, cargoNames(sortedIds((warehouseCargo(wh)))))

	local why = {}
	local whTargets = warehouseTargets()
	local candidates = findStreetStops(wh, radius, roadStopIds, player, source, whTargets, why)

	-- Stop filter, then (when businesses in range are left unreached) plan a new road stop.
	-- This runs before the "no road stops" check, so a town without stops can get its first one.
	-- Road stops with an empty name (built by this mod before it set names; the game always names
	-- the ones the player builds) get a name the way the game makes one.
	for _, p in ipairs(candidates) do
		local current = nameOf(p.id)
		if current == nil or current == "" then
			local n, how = stopNameFor(p, p.id)
			if n ~= nil then
				local okCmd, cmd = pcall(api.cmd.makeEntitySetNameCmd, p.id, n)
				if okCmd and cmd ~= nil and send(cmd, function() end) then
					log("'%s': named unnamed road stop %s '%s' (%s)", wh.name, tostring(p.id), n, how)
				else
					warn("could not name road stop %s", tostring(p.id))
				end
			else
				log("'%s': road stop %s has no name and %s", wh.name, tostring(p.id), how)
			end
		end
	end

	local hadStops = #candidates > 0
	-- Businesses in the warehouse station's own catchment are reached without a road stop.
	local atSource, nAtSource = acceptingAtStation(wh, source)
	log("'%s': %d accepting building(s) in the warehouse station's own catchment (counted as reached)", wh.name,
		nAtSource)

	-- Truck cargo stations in range come first: trucks unload there off the street. Each one that
	-- reaches an accepting building is used; road stops are then judged only on the buildings the
	-- stations do not reach (decided with the user 2026-12-06: trucks backed up at road stops).
	local stations = {}
	for _, p in ipairs(findCargoStations(wh, radius, roadStopIds, player, source, whTargets, why)) do
		local acc, n = acceptingAtStation(wh, p.id)
		if n > 0 then
			stations[#stations + 1] = p
			for b, _ in pairs(acc) do
				atSource[b] = true
			end
			log("'%s': cargo station %s '%s' used, %d accepting building(s) in its catchment", wh.name,
				tostring(p.id), stationLabel(p.id), n)
		else
			log("'%s': cargo station %s '%s' not used, no building in its catchment accepts the cargo", wh.name,
				tostring(p.id), stationLabel(p.id))
		end
	end
	-- nil: existing stops' coverage unknown (filter off, or it found no demand at all).
	---@type table|nil
	local reached = nil
	if not hadStops then
		reached = atSource
	end
	if hadStops and opts.minShare >= 0 then
		candidates, reached = filterStopsByDemand(wh, candidates, opts.minShare, opts.minNew, atSource, #stations > 0,
			s.filterSig)
	end
	if opts.buildStops ~= "off" then
		if reached ~= nil then
			planNewStop(wh, radius, reached, opts, player, s, now)
		else
			log("'%s': not planning new road stops (needs 'Skip road stops with little demand' on)", wh.name)
		end
	end

	if not hadStops and #stations == 0 then
		log("'%s': no road stops or cargo stations within %d m; skipping", wh.name, radius)
		log("  hub %s at (%.0f, %.0f), source station %s, player %s",
			tostring(wh.id), wh.pos.x, wh.pos.y, tostring(source), tostring(player))
		for _, line in ipairs(why) do
			log("  %s", line)
		end
		return
	end
	if #candidates == 0 and #stations == 0 then
		log("'%s': no stop within %d m has enough buildings that want the warehouse's cargo; skipping",
			wh.name, radius)
		return
	end
	-- Stations take the first places of the stop limit; road stops fill the rest, nearest first.
	local chosen = rules.nearest(wh.pos, stations, opts.maxStops)
	for _, p in ipairs(rules.nearest(wh.pos, candidates, opts.maxStops - #chosen)) do
		chosen[#chosen + 1] = p
	end
	local tour = rules.orderTour(wh.pos, chosen)

	local desired = { { station = source, isSource = true } }
	for _, p in ipairs(tour) do
		desired[#desired + 1] = { station = p.id, isSource = false }
	end
	local resolved = resolveStops(desired)
	if #resolved < 2 or not resolved[1].isSource then
		log("'%s': fewer than 2 usable stops; skipping", wh.name)
		return
	end

	local keys = {}
	for i, r in ipairs(resolved) do
		keys[i] = r.key
	end
	local wantSig = rules.signature(keys)

	-- Every stop needs full-length per-cargo lists (see buildLine). Without a known length the
	-- line would crash the game as soon as cargo is ticked, so do nothing instead.
	local listLen = cargoListLength(player)
	if listLen == nil then
		warn("'%s': cargo list length unknown; not building or updating the line", wh.name)
		return
	end

	local roadStops = {}
	for _, r in ipairs(resolved) do
		if not r.isSource then
			roadStops[#roadStops + 1] = r.station
		end
	end
	local function sourceConfig()
		if not opts.autoCargo then
			return nil
		end
		local ids = cargoToLoad(wh, roadStops)
		if #ids == 0 then
			return nil
		end
		return makeStopConfig(ids, listLen)
	end

	local lineEntity = managed[wh.id]
	local pendingKey = tostring(wh.id)

	if lineEntity == nil then
		if s.pending[pendingKey] ~= nil then
			log("'%s': line creation still pending; waiting", wh.name)
			return
		end
		local line = buildLine(resolved, nil, sourceConfig(), listLen)
		if line ~= nil and createLine(wh, line, player, s) and s.lines[pendingKey] == nil then
			s.pending[pendingKey] = now or 0
			log("'%s': requested new line with %d stops (radius %d m)", wh.name, #resolved, radius)
		end
		return
	end

	s.pending[pendingKey] = nil
	local existing = comp(lineEntity, CT().LINE)
	if existing == nil then
		warn("'%s': could not read line %s", wh.name, tostring(lineEntity))
		return
	end
	-- Keep the name protected from Auto Line Namer; a name the player gave it with the
	-- protect prefix is left alone.
	local currentName = nameOf(lineEntity)
	if not rules.isProtectedName(currentName) then
		local newName = rules.lineName(wh.name, wh.id)
		local okCmd, cmd = pcall(api.cmd.makeEntitySetNameCmd, lineEntity, newName)
		if okCmd and cmd ~= nil and send(cmd, function() end) then
			log("'%s': renamed line '%s' -> '%s'", wh.name, tostring(currentName), newName)
		else
			warn("could not rename line %s", tostring(lineEntity))
		end
	end

	local haveKeys = {}
	local existingStops = toList(existing.stops)
	for i, st in ipairs(existingStops) do
		haveKeys[i] = stopKeyFromStop(st)
	end
	-- The warehouse stop loading nothing (e.g. lines made before cargo selection existed).
	local sourceEmpty = opts.autoCargo and existingStops[1] ~= nil and not loadsAnything(existingStops[1].stopConfig)
	-- Lines created before customFilters was set must be fixed (see buildLine).
	local filtersOff = true
	pcall(function()
		filtersOff = existing.customFilters ~= true
	end)
	-- Stops without full-length cargo lists (lines created before this was fixed).
	local shortLists = false
	for _, st in ipairs(existingStops) do
		local cfgOk = false
		pcall(function()
			cfgOk = configHasLength(st.stopConfig, listLen)
		end)
		if not cfgOk then
			shortLists = true
			break
		end
	end
	local needsFix = filtersOff or shortLists
	if rules.signature(haveKeys) == wantSig and not sourceEmpty and not needsFix then
		log("'%s': line up to date (%d stops)", wh.name, #resolved)
		return
	end
	local cfg = sourceConfig()
	if rules.signature(haveKeys) == wantSig and cfg == nil and not needsFix then
		log("'%s': line up to date (%d stops); no wanted cargo to load yet", wh.name, #resolved)
		return
	end
	local line = buildLine(resolved, existing, cfg, listLen)
	if line ~= nil then
		updateLine(lineEntity, line, currentName or tostring(lineEntity))
		log("'%s': line updated (stops %d -> %d%s%s%s)", wh.name, #haveKeys, #resolved,
			cfg ~= nil and sourceEmpty and ", warehouse stop cargo set" or "",
			filtersOff and ", customFilters turned on" or "",
			shortLists and ", stop cargo lists filled to " .. listLen or "")
	end
end

-- Stations a line stops at (Line.stops[i]: stationGroup + station index in the group).
local function lineStations(lineEntity)
	local out = {}
	local line = comp(lineEntity, CT().LINE)
	if line == nil then
		return out
	end
	for _, stop in ipairs(toList(line.stops)) do
		pcall(function()
			local sg = comp(stop.stationGroup, CT().STATION_GROUP)
			local st = sg and toList(sg.stations)[stop.station + 1] or nil
			if st ~= nil then
				out[#out + 1] = st
			end
		end)
	end
	return out
end

-- A hub without a line takes over a managed line whose hub is gone or no longer tagged, e.g. a hub
-- station that was moved or rebuilt (a new station group id); the line keeps its trucks and trip
-- history (decided 2026-12-07). It is matched, in this order, by the
-- line's first stop being one of the hub's stations, by the same name (tags removed), or by a stop
-- within the hub's radius. A line whose anchor is gone and not replaced is left alone (the mod
-- never deletes lines); it is no longer managed.
local function takeOverLines(hubs, managed, s)
	local isHub = {}
	for _, wh in ipairs(hubs) do
		isHub[wh.id] = true
	end
	local orphans = {}
	for oldId, l in pairs(managed) do
		if not isHub[oldId] then
			orphans[#orphans + 1] = { oldId = oldId, line = l, name = nameOf(l), stations = lineStations(l) }
		end
	end
	if #orphans == 0 then
		return
	end
	local function matches(wh, o)
		local own = {}
		for _, st in ipairs(wh.stations) do
			own[st] = true
		end
		if o.stations[1] ~= nil and own[o.stations[1]] then
			return "its first stop is this hub's station"
		end
		local want = string.lower(rules.stripTag(wh.name))
		if want ~= "" and rules.parseLineName(o.name) ~= nil
			and string.find(string.lower(o.name or ""), want, 1, true) ~= nil then
			return "same name"
		end
		for _, st in ipairs(o.stations) do
			local p = stationPos(st)
			if p ~= nil and dist(p, wh.pos) <= wh.radius then
				return "it stops within the hub's radius"
			end
		end
		return nil
	end
	-- The first-stop match beats the others for every hub, so run the passes in that order.
	for pass = 1, 2 do
		for _, wh in ipairs(hubs) do
			if managed[wh.id] == nil and s.pending[tostring(wh.id)] == nil and wh.source ~= nil then
				for i, o in ipairs(orphans) do
					local why = matches(wh, o)
					if why ~= nil and (pass == 2 or why == "its first stop is this hub's station") then
						table.remove(orphans, i)
						local oldKey, newKey = tostring(o.oldId), tostring(wh.id)
						managed[o.oldId] = nil
						managed[wh.id] = o.line
						for _, t in ipairs({ s.lines, s.fleet, s.trips, s.filterSig, s.stopBuild }) do
							if t[oldKey] ~= nil then
								t[newKey] = t[oldKey]
								t[oldKey] = nil
							end
						end
						s.lines[newKey] = o.line
						log("'%s': hub #%s takes over line %s '%s' of #%s (%s); its trucks and trip history stay",
							wh.name, newKey, tostring(o.line), tostring(o.name), oldKey, why)
						-- Rename a line still carrying the mod's name with the old id; a name the player
						-- chose is left alone.
						if rules.parseLineName(o.name) == o.oldId then
							local newName = rules.lineName(wh.name, wh.id)
							local okCmd, cmd = pcall(api.cmd.makeEntitySetNameCmd, o.line, newName)
							if okCmd and cmd ~= nil and send(cmd, function() end) then
								log("'%s': renamed line '%s' -> '%s'", wh.name, tostring(o.name), newName)
							end
						end
						if #orphans == 0 then
							return
						end
						break
					end
				end
			end
		end
	end
	for _, o in ipairs(orphans) do
		log("line %s '%s' (#%s) has no hub; not managed (tag the station it starts at [Hub] to take it over)",
			tostring(o.line), tostring(o.name), tostring(o.oldId))
	end
end

local function scan(s, opts, now)
	local okP, player = pcall(api.engine.util.getPlayer)
	if not okP or player == nil then
		warn("could not get player entity")
		return
	end
	local roadStopIds = roadStopSet()
	if roadStopIds == nil then
		warn("the game's edge-object map is unavailable; cannot tell road stops from stations. Doing nothing.")
		return
	end

	if debugOn then
		local n = 0
		for _ in pairs(roadStopIds) do
			n = n + 1
		end
		log("stations: %d road stop(s) on the map (from the game's edge-object map)", n)
	end

	local warehouses = findHubs(player)
	for _, wh in ipairs(warehouses) do
		wh.radius = rules.effectiveRadius(wh.tag.radius, opts.defaultRadius, opts.maxRadius)
	end
	currentHubs, buildingPos = warehouses, {}
	local managed = findManagedLines(player, s)
	local okRe, errRe = pcall(takeOverLines, warehouses, managed, s)
	if not okRe then
		warn("could not match lines to hubs: %s", tostring(errRe))
	end
	log("scan: %d hub(s), %d managed line(s)", #warehouses, (function()
		local n = 0
		for _ in pairs(managed) do
			n = n + 1
		end
		return n
	end)())

	local tagged = {}
	for _, wh in ipairs(warehouses) do
		tagged[tostring(wh.id)] = true
		local ok, err = pcall(processWarehouse, wh, opts, roadStopIds, player, managed, s, now)
		if not ok then
			warn("error processing hub '%s': %s", tostring(wh.name), tostring(err))
		end
	end
	-- Forget pending markers for hubs that are no longer tagged.
	for k, _ in pairs(s.pending) do
		if not tagged[k] then
			s.pending[k] = nil
		end
	end
	return warehouses, managed, player
end

---------------------------------------------------------------------------------------------------
-- Departure watcher (truck assignment, step 1: observe and log only, changes nothing in the game)
--
-- The line window's "Utilization" is not readable by scripts: getLineCapacityUsages is the load on
-- the trucks right now, and the line's logbook only has running totals (tested 2026-12-05). So each
-- route truck's load is read as it leaves the warehouse, which is always the route's first stop:
-- "every truck left full" stands in for 100% utilization, "left with nothing" marks an empty trip.
---------------------------------------------------------------------------------------------------

-- Look for departures every N postUpdate calls; it only reads a few trucks per route. 1 = every
-- call: test 4 (2026-12-05) saw as few as 5 calls per 3-day refresh, and a late check could read the
-- load after the truck had already unloaded at its first road stop.
local DEPARTURE_CHECK_CALLS = 1
local departureCalls = 0
-- The last seen departure time of each truck is kept in the saved state (s.lastDeparture), not in a
-- script variable: test 3 (2026-12-05) showed a script-level table losing its updates between calls,
-- so one departure was counted again at every check until the truck left again.
-- lineStopDepartures[1] (1-based) is the route's first stop: checked in-game in test 3.

-- Departure time of the truck at the route's first stop (the warehouse), or 0 if it has none yet.
local function warehouseDeparture(tv)
	local t = nil
	pcall(function()
		t = toList(tv.lineStopDepartures)[1]
	end)
	if type(t) == "number" then
		return t
	end
	return 0
end

-- The truck's departure at the route's last stop (it is heading back to the warehouse), as
-- "<stop count>:<time>", or nil. The stop count is part of it so a change to the route's stops is
-- not taken for a finished trip.
local function lastStopDeparture(tv)
	local key = nil
	pcall(function()
		local list = toList(tv.lineStopDepartures)
		local t = list[#list]
		if #list >= 2 and type(t) == "number" and t > 0 then
			key = tostring(#list) .. ":" .. tostring(t)
		end
	end)
	return key
end

-- Why the load could not be read, logged once per session.
local loadFailureLogged = false

-- Cargo on board, and how it was read. capList = list index -> capacity (index = cargo id + 1).
-- getVehicleSimEntitiesCount gave no number in the first test (2026-12-05), so two fallbacks follow:
-- the count per cargo type, then capacity minus the "available capacity" the truck has at stop 1.
local function vehicleLoad(v, tv, capList, capText)
	local sys = api.engine.system.simEntityAtVehicleSystem
	local ok, n = pcall(sys.getVehicleSimEntitiesCount, v)
	if ok and type(n) == "number" then
		return n, "count"
	end
	local why = { "count: " .. (ok and ("returned " .. type(n)) or tostring(n)) }

	-- No capacity entry at all: the truck has no cargo type yet. It lists the cargo it last carried
	-- even when empty (Road Vehicle 8: "10:15" at 0 of 15), so no entry means it has never loaded,
	-- i.e. it is empty. Seen 2026-12-06: trucks put on Norristown by hand left with "capacities none".
	-- (capText "unreadable" = the capacity call failed: not treated as empty.)
	if capText == "none" then
		return 0, "no cargo type yet (never loaded)"
	end

	local total, any = 0, false
	for i, c in pairs(capList) do
		if c > 0 then
			local ok2, m = pcall(sys.getVehicleSimEntitiesCountForCargoType, v, i - 1)
			if ok2 and type(m) == "number" then
				total = total + m
				any = true
			else
				why[#why + 1] = string.format("per cargo %d: %s", i - 1, ok2 and ("returned " .. type(m)) or tostring(m))
			end
		end
	end
	if any then
		return total, "per cargo"
	end

	local okA, avail = pcall(function()
		return toList(toList(tv.lineStop2cargo2available)[1])
	end)
	if okA and avail ~= nil then
		local used, found = 0, false
		for i, c in pairs(capList) do
			local a = avail[i]
			if c > 0 and type(a) == "number" then
				used = used + (c - a)
				found = true
			end
		end
		if found then
			return used, "capacity minus available"
		end
		why[#why + 1] = "available: no entry for the truck's cargo"
	else
		why[#why + 1] = "available: " .. tostring(avail)
	end

	if not loadFailureLogged then
		loadFailureLogged = true
		warn("could not read a truck's load (%s)", table.concat(why, "; "))
	end
	return nil, nil
end

-- A truck's capacity: getVehicleCapacities lists it under the cargo type the truck is set to carry
-- now (seen in-game 2026-12-05: "10:15", one entry), so the largest entry is the capacity. Returns
-- capacity, list index -> capacity, and the non-zero entries as text for the log.
local function vehicleCapacity(v)
	local ok, caps = pcall(api.engine.util.vehicle.getVehicleCapacities, v)
	if not ok or caps == nil then
		return nil, {}, "unreadable"
	end
	local list = caps
	if type(caps) ~= "table" then
		list = toList(caps)
	end
	local best, parts, out = 0, {}, {}
	for i, c in pairs(list) do
		if type(c) == "number" and c > 0 then
			out[i] = c
			parts[#parts + 1] = string.format("%s:%d", tostring(i), c)
			if c > best then
				best = c
			end
		end
	end
	return (best > 0 and best or nil), out, (#parts > 0 and table.concat(parts, " ") or "none")
end

local function newTrips(now)
	-- full/part/empty: running totals for the log; recent: the last few, which decide (rules.addRecent).
	return { full = 0, part = 0, empty = 0, since = now, recent = {} }
end

-- Returns true if the saved state changed (a departure was counted or a remembered time changed).
local function watchDepartures(s, now)
	local changed = false
	local seen, seenR = {}, {}
	local lastDeparture = s.lastDeparture
	for key, line in pairs(s.lines) do
		local okV, vs = pcall(api.engine.system.transportVehicleSystem.getLineVehicles, line)
		if okV and vs ~= nil then
			for _, v in ipairs(toList(vs)) do
				local tv = comp(v, CT().TRANSPORT_VEHICLE)
				if tv ~= nil then
					local t = warehouseDeparture(tv)
					local prev = lastDeparture[tostring(v)]
					seen[tostring(v)] = t
					if prev ~= t then
						changed = true
					end
					if prev ~= nil and t ~= prev and t > 0 then
						local cap, capList, capText = vehicleCapacity(v)
						local load, how = vehicleLoad(v, tv, capList, capText)
						local kind
						if load == nil then
							kind = nil
						elseif load == 0 then
							kind = "empty"
						elseif cap ~= nil and load >= cap then
							kind = "full"
						else
							kind = "part"
						end
						if kind ~= nil then
							s.trips[key] = s.trips[key] or newTrips(now)
							local tr = s.trips[key]
							tr[kind] = tr[kind] + 1
							-- Routes counted before the recent list existed start it now.
							tr.recent = rules.addRecent(tr.recent or {}, kind, tostring(v))
							changed = true
						end
						log("departure: '%s' truck '%s' (%s) left the warehouse with %s of %s -> %s (capacities %s, load read by %s)",
							tostring(nameOf(line)), tostring(nameOf(v)), tostring(v), tostring(load), tostring(cap),
							kind == "full" and "FULL" or kind == "empty" and "EMPTY" or kind == "part" and "partly loaded"
								or "load unreadable", capText, tostring(how))
					end

					-- Leaving the last stop = the trip is finished; what is still on board came back.
					local r = lastStopDeparture(tv)
					local prevR = s.lastReturn[tostring(v)]
					seenR[tostring(v)] = r
					if prevR ~= r then
						changed = true
					end
					if prevR ~= nil and r ~= nil and r ~= prevR
						and string.match(prevR, "^(%d+):") == string.match(r, "^(%d+):") then
						local cap, capList, capText = vehicleCapacity(v)
						local load, how = vehicleLoad(v, tv, capList, capText)
						local trip = nil
						if load ~= nil and s.trips[key] ~= nil then
							trip = rules.finishTrip(s.trips[key].recent, tostring(v), load)
						end
						log("return: '%s' truck '%s' (%s) left the last stop (%s) with %s of %s -> %s (load read by %s)",
							tostring(nameOf(line)), tostring(nameOf(v)), tostring(v), r, tostring(load), tostring(cap),
							load == nil and "load unreadable, not counted" or trip == nil
								and "no counted departure to finish (joined the route mid-trip), not counted"
								or load == 0 and "came back EMPTY" or "came back WITH CARGO", tostring(how))
					end
				end
			end
		end
	end
	s.lastDeparture = seen
	s.lastReturn = seenR
	return changed
end

-- Per route: how its trucks left the warehouse since counting started. Logged at each refresh.
local function logTrips(s, now)
	local day = dayDuration()
	for key, _ in pairs(s.trips) do
		if s.lines[key] == nil then
			s.trips[key] = nil
		end
	end
	for key, line in pairs(s.lines) do
		local t = s.trips[key]
		if t == nil then
			s.trips[key] = newTrips(now)
			t = s.trips[key]
		end
		local days = "?"
		if now ~= nil and t.since ~= nil and day ~= nil then
			days = string.format("%.0f", (now - t.since) / day)
		end
		local total = t.full + t.part + t.empty
		local last, out = {}, 0
		for _, d in ipairs(rules.finishedTrips(t.recent)) do
			last[#last + 1] = string.format("left %s, came back with %s", d.kind, tostring(d.back))
		end
		for _, d in ipairs(t.recent or {}) do
			if d.back == nil then
				out = out + 1
			end
		end
		log("'%s': %d departure(s) from the warehouse in %s day(s): %d full, %d partly loaded, %d empty; "
			.. "last %d finished trips: %s; %d trip(s) under way", tostring(nameOf(line)), total, days, t.full,
			t.part, t.empty, rules.RECENT_DEPARTURES, #last > 0 and table.concat(last, "; ") or "none yet", out)
	end
end

---------------------------------------------------------------------------------------------------
-- Route trucks (step 2): add idle trucks from depots to busy routes, send surplus ones back
--
-- Rules (decided with the user, TODO.md "Automatic truck assignment"); the pure parts are in rules.lua:
--   * never buys or sells; takes only trucks standing in a depot: tagged ("[Hub] ...") at once,
--     others after `idleDays` in the depot; tags every truck it puts on a route
--   * add one truck when the last 3 finished trips since the last change all left full and came back
--     with nothing, the route has fewer than `maxTrucks`, and for one cargo the route loads: town
--     demand >= DEMAND_RATIO x supply and warehouse stock >= 2 x the new truck's capacity
--   * send one truck back to the nearest depot when the route has more than 1 and of the last 3
--     finished trips one left empty, or all came back with cargo
--   * after a change, wait `truckWaitDays` before judging the route again
--   * several routes want a truck: highest demand/supply first, a tie to the route nearest the truck
---------------------------------------------------------------------------------------------------

-- Test switch: true = decide and log only ("would add ..."), send no command and change nothing.
-- The logged decisions were checked in-game in tests 1-2 (2026-12-05); now acting for real.
local TRUCKS_DRY_RUN = false

local function enumValue(group, name, fallback)
	local v = nil
	pcall(function()
		v = api.type.enum[group][name]
	end)
	if v == nil then
		return fallback
	end
	return v
end

-- Trucks counted on a route: on the line and not going to (or standing in) a depot.
local function routeTrucks(line)
	local out = {}
	local okV, vs = pcall(api.engine.system.transportVehicleSystem.getLineVehicles, line)
	if not okV or vs == nil then
		return out
	end
	local inDepot = enumValue("TransportVehicleState", "IN_DEPOT", 0)
	local toDepot = enumValue("TransportVehicleState", "GOING_TO_DEPOT", 3)
	for _, v in ipairs(toList(vs)) do
		local tv = comp(v, CT().TRANSPORT_VEHICLE)
		if tv ~= nil and tv.state ~= inDepot and tv.state ~= toDepot and not tv.sellOnArrival then
			out[#out + 1] = v
		end
	end
	return out
end

-- Cargo types the route loads at its warehouse stop (stopConfig.load: index = cargo id + 1).
local function routeCargo(line)
	local out = {}
	local l = comp(line, CT().LINE)
	if l == nil then
		return out
	end
	pcall(function()
		local first = toList(l.stops)[1]
		for i, v in ipairs(toList(first.stopConfig.load)) do
			if v == true then
				out[#out + 1] = i - 1
			end
		end
	end)
	return out
end

-- Units of one cargo type in the stocks of all the hub's warehouses, or nil if unreadable.
local function warehouseStock(wh, c)
	local total, any = 0, false
	for _, w in ipairs(wh.warehouses or {}) do
		local sl = comp(w.stockList, CT().STOCK_LIST)
		local count = sl and countOf(sl.stocks) or 0
		for stockId = 0, count - 1 do
			local ok, n = pcall(api.engine.system.simEntityAtStockSystem.getStockCountForCargoType, w.stockList,
				stockId, c)
			if ok and type(n) == "number" then
				total = total + n
				any = true
			end
		end
	end
	return any and total or nil
end

-- The town the warehouse belongs to (the closest one), and its cargo supply and demand summed over
-- its districts, from the game's town_util (as the town window shows them): cargo id -> {supply, demand}.
local function warehouseTownCargo(wh)
	local okT, town = pcall(function()
		return api.engine.util.town.getClosestTown(api.type.Vec3f.new(wh.pos.x, wh.pos.y, 0))
	end)
	if not okT or town == nil then
		return nil, nil
	end
	if townUtil == nil then
		local ok, mod = pcall(ug_require, "::/game_mechanics/towns/town_util.tl")
		townUtil = ok and type(mod) == "table" and mod or false
	end
	if not townUtil then
		return town, nil
	end
	local ok, sd = pcall(townUtil.getCargoSupplyDemands, town)
	if not ok or type(sd) ~= "table" then
		return town, nil
	end
	local out = {}
	for _, district in ipairs({ "residential", "commercial", "industrial" }) do
		for _, d in ipairs(sd[district] or {}) do
			local c = d.cargoTypeId
			local t = out[c] or { supply = 0, demand = 0 }
			out[c] = t
			t.supply = t.supply + (tonumber(d.supply) or 0)
			t.demand = t.demand + (tonumber(d.demand) or 0)
		end
	end
	return town, out
end

-- What a truck can carry: cargo id -> capacity, the number of freight cargo types, and how it was
-- read. Unverified in-game (step 2, test 1 logs it): first the capacities the game lists for
-- compartments without a set load (a truck in a depot), then the vehicle model's load configs, then
-- the capacity for the cargo the truck is set to now.
local function truckCargo(v, tv)
	local okP, pax = pcall(api.res.cargoTypeRep.getPassengerCargoTypeId)
	pax = okP and pax or -1
	local function finish(out, how)
		local n = 0
		for c, cap in pairs(out) do
			if c == pax or cap <= 0 then
				out[c] = nil
			else
				n = n + 1
			end
		end
		return out, n, how
	end

	local out = {}
	local ok, comps = pcall(api.engine.util.vehicle.getVehicleUnsetCapacities, v)
	if ok and comps ~= nil then
		for _, list in ipairs(toList(comps)) do
			local caps = type(list) == "table" and list or toList(list)
			for i, c in pairs(caps) do
				if type(i) == "number" and type(c) == "number" and c > 0 then
					out[i - 1] = (out[i - 1] or 0) + c
				end
			end
		end
		if next(out) ~= nil then
			return finish(out, "unset capacities")
		end
	end

	pcall(function()
		local rep = api.res.cargoTypeRep
		for _, part in ipairs(toList(tv.transportVehicleConfig.vehicles)) do
			local md = api.res.modelRep.get(part.part.modelId).metadata.transportVehicle
			for _, comp_ in ipairs(toList(md.compartments)) do
				local best = {}
				for _, lc in ipairs(toList(comp_.loadConfigs)) do
					local entry = lc.cargoEntry
					for _, c in ipairs(freightCargoIds()) do
						if rep.hasCargoType(entry.cargoTypeSet, c) then
							best[c] = math.max(best[c] or 0, entry.capacity)
						end
					end
				end
				for c, cap in pairs(best) do
					out[c] = (out[c] or 0) + cap
				end
			end
		end
	end)
	if next(out) ~= nil then
		return finish(out, "model load configs")
	end

	local _, capList = vehicleCapacity(v)
	for i, c in pairs(capList) do
		out[i - 1] = c
	end
	return finish(out, "current load only")
end

-- nil if the truck can drive to the route, else the reason. It is in api.engine.util.line (test 1 called
-- util.pathfinding, which has no such function). Unverified in-game: what the game returns when
-- there is no problem; the raw answer is logged.
local function reachProblem(v, line)
	local ok, f = pcall(api.engine.util.line.getFailedPathReason, v, line, false)
	if not ok then
		return nil, "check failed: " .. tostring(f)
	end
	if f == nil then
		return nil, "no failure"
	end
	local reason = nil
	pcall(function()
		reason = f.reason
	end)
	-- Failure.Reason in api/tealdef: 0 Unkown, 1 NoPath, 2 NoElectric, 3 NoTram, ..., 7 NoRoad. A truck
	-- that could reach the route returned 0 (test 2, 2026-12-05), so anything above 0 is a failure.
	if type(reason) == "number" and reason > 0 then
		return "failure reason " .. tostring(reason), "reason " .. tostring(reason)
	end
	return nil, "ok (reason " .. tostring(reason) .. ")"
end

-- Idle trucks the mod may take: standing in one of the player's depots, not being sold, road
-- vehicles; tagged ones at once, others after `idleDays` in the depot.
-- Days idle: the larger of the game's daysInDepot and the mod's own count from when it first saw the
-- truck standing in a depot (s.depotSince). Test 1 (2026-12-05) saw daysInDepot go 7, 10, 13 and
-- then drop below 7 again for trucks that never left the depot.
local function idleTrucks(player, opts, s, now, day)
	local out, waiting = {}, 0
	local stillIdle = {}
	local inDepot = enumValue("TransportVehicleState", "IN_DEPOT", 0)
	local road = enumValue("Carrier", "ROAD", 0)
	for _, depot in ipairs(entitiesWith(CT().VEHICLE_DEPOT)) do
		local dc = comp(depot, CT().VEHICLE_DEPOT)
		if dc ~= nil and isMine(depot, player) then
			local pos = nil
			pcall(function()
				local p = dc.catchmentArea.position
				pos = { x = p.x, y = p.y }
			end)
			pos = pos or stationPos(depot)
			local okV, vs = pcall(api.engine.system.transportVehicleSystem.getDepotVehicles, depot)
			for _, v in ipairs((okV and vs ~= nil) and toList(vs) or {}) do
				local tv = comp(v, CT().TRANSPORT_VEHICLE)
				if tv ~= nil and isMine(v, player) and tv.state == inDepot and not tv.sellOnArrival
					and tv.carrier == road then
					local name = nameOf(v)
					local tagged = rules.isTaggedTruck(name)
					local key = tostring(v)
					local since = s.depotSince[key] or now
					stillIdle[key] = since
					local days = math.max(tonumber(tv.daysInDepot) or 0, math.floor((now - since) / day))
					if tagged or days >= opts.idleDays then
						local cargo, nTypes, how = truckCargo(v, tv)
						out[#out + 1] = { id = v, tv = tv, name = name, tagged = tagged, days = days, depot = depot,
							pos = pos, cargo = cargo, cargoTypes = nTypes, how = how }
					else
						waiting = waiting + 1
					end
				end
			end
		end
	end
	-- Trucks no longer standing in a depot are forgotten; the clock restarts when they come back.
	s.depotSince = stillIdle
	return out, waiting
end

local function truckLabel(t)
	return string.format("'%s' (%s, %s, %d day(s) in depot %s, %d cargo type(s) read by %s)", tostring(t.name),
		tostring(t.id), t.tagged and "tagged" or "untagged", t.days, tostring(t.depot), t.cargoTypes, t.how)
end

local function sendLogged(what, cmd)
	local ok, err = send(cmd)
	if not ok then
		warn("could not %s: %s", what, tostring(err))
	end
	return ok
end

-- The free trucks that could serve a request, best first (rules.truckBefore), each with the cargo
-- it would carry and why: stock >= 2 x its capacity for a cargo that qualifies.
local function candidatesFor(req, pool, used)
	local list = {}
	for _, t in ipairs(pool) do
		if not used[t.id] then
			for _, q in ipairs(req.cargo) do
				local cap = t.cargo[q.c]
				if cap ~= nil and q.stock ~= nil and rules.cargoQualifies(q.demand, q.supply, q.stock, cap) then
					list[#list + 1] = { t = t, c = q.c, cap = cap, tagged = t.tagged, cargoTypes = t.cargoTypes,
						dist = t.pos and dist(t.pos, req.wh.pos) or math.huge, id = t.id }
					break
				end
			end
		end
	end
	table.sort(list, rules.truckBefore)
	return list
end

local function manageTrucks(warehouses, managed, s, opts, now, player)
	local day = dayDuration()
	if now == nil or day == nil then
		warn("route trucks: game time unreadable; not managing trucks")
		return
	end
	for key, _ in pairs(s.fleet) do
		if s.lines[key] == nil then
			s.fleet[key] = nil
		end
	end
	local prefix = TRUCKS_DRY_RUN and "route trucks (log only): " or "route trucks: "
	local requests = {}
	for _, wh in ipairs(warehouses) do
		local key = tostring(wh.id)
		local line = managed[wh.id]
		if line ~= nil then
			local f = s.fleet[key]
			if f == nil then
				-- First sight: start the clock and the departure counts now.
				f = { lastChange = now }
				s.fleet[key] = f
				s.trips[key] = newTrips(now)
			end
			local trucks = routeTrucks(line)
			local trips = s.trips[key] or newTrips(now)
			local action, why, pick = rules.routeAction(#trucks, opts.maxTrucks, trips.recent)
			local waitLeft = opts.truckWaitDays - (now - f.lastChange) / day
			local waiting = waitLeft > 0
			local waitText = waiting and string.format(" (waiting %.0f more day(s), nothing done)", waitLeft) or ""

			if action == "remove" then
				-- The truck the rule names (the newest that left empty or came back loaded), if it is
				-- still on the route; else the last one.
				local victim = nil
				for _, v in ipairs(trucks) do
					if tostring(v) == pick then
						victim = v
					end
				end
				victim = victim or trucks[#trucks]
				log("%s'%s': %s -> %s '%s' (%s) to the nearest depot%s", prefix, wh.name, why,
					(TRUCKS_DRY_RUN or waiting) and "would send" or "sending", tostring(nameOf(victim)), tostring(victim),
					waitText)
				if not TRUCKS_DRY_RUN and not waiting then
					if sendLogged("send a truck back", api.cmd.makeVehicleSendToDepotCmd(victim, false)) then
						f.lastChange = now
						s.trips[key] = newTrips(now)
					end
				end
			elseif action == "add" then
				local _, townCargo = warehouseTownCargo(wh)
				local cargo, parts, bestRatio = {}, {}, 0
				for _, c in ipairs(routeCargo(line)) do
					local td = townCargo and townCargo[c] or { supply = 0, demand = 0 }
					local ratio = rules.demandRatio(td.demand, td.supply)
					local stock = warehouseStock(wh, c)
					parts[#parts + 1] = string.format("%s: town demand %s / supply %s (x%s), stock %s", cargoName(c),
						tostring(td.demand), tostring(td.supply), ratio == math.huge and "inf" or string.format("%.2f", ratio),
						tostring(stock))
					if ratio >= rules.DEMAND_RATIO then
						cargo[#cargo + 1] = { c = c, demand = td.demand, supply = td.supply, stock = stock, ratio = ratio }
						if ratio > bestRatio then
							bestRatio = ratio
						end
					end
				end
				log("%s'%s': %s; %d truck(s); %s", prefix, wh.name, why, #trucks,
					#parts > 0 and table.concat(parts, "; ") or "loads no cargo")
				if #cargo == 0 then
					log("%s'%s': no cargo with town demand >= %.1f x supply; no truck needed", prefix, wh.name,
						rules.DEMAND_RATIO)
				else
					requests[#requests + 1] = { key = key, wh = wh, line = line, cargo = cargo, ratio = bestRatio,
						waiting = waiting, waitText = waitText, f = f }
				end
			else
				log("%s'%s': %d truck(s), no change: %s%s", prefix, wh.name, #trucks, why, waitText)
			end
		end
	end
	-- Every refresh, so the mod's own idle clock (s.depotSince) keeps running.
	local pool, notYet = idleTrucks(player, opts, s, now, day)
	if #requests == 0 then
		return
	end
	log("%s%d idle truck(s) usable in depots, %d more waiting for %d day(s) in a depot", prefix, #pool, notYet,
		opts.idleDays)
	for _, t in ipairs(pool) do
		local cargo = {}
		for c, cap in pairs(t.cargo) do
			cargo[#cargo + 1] = string.format("%s %d", cargoName(c), cap)
		end
		table.sort(cargo)
		log("%s  idle truck %s: %s", prefix, truckLabel(t), #cargo > 0 and table.concat(cargo, ", ") or "carries no freight")
	end

	-- Highest demand/supply first; a tie goes to the route nearest its best truck.
	local used = {}
	for _, req in ipairs(requests) do
		local first = candidatesFor(req, pool, used)[1]
		req.nearest = first and first.dist or math.huge
	end
	table.sort(requests, function(a, b)
		if a.ratio ~= b.ratio then
			return a.ratio > b.ratio
		end
		if a.nearest ~= b.nearest then
			return a.nearest < b.nearest
		end
		return a.key < b.key
	end)
	for _, req in ipairs(requests) do
		local chosen = nil
		for _, cand in ipairs(candidatesFor(req, pool, used)) do
			local problem, raw = reachProblem(cand.t.id, req.line)
			if problem == nil then
				chosen = cand
				chosen.reach = raw
				break
			end
			log("%s'%s': skipping truck %s: cannot reach the route (%s)", prefix, req.wh.name, truckLabel(cand.t), raw)
		end
		if chosen == nil then
			log("%s'%s': no idle truck carries a qualifying cargo with stock >= %d x its capacity%s", prefix,
				req.wh.name, rules.STOCK_LOADS, req.waitText)
		else
			local t = chosen.t
			used[t.id] = true
			log("%s'%s': %s truck %s for %s (capacity %d, %.0f m away, path check: %s)%s", prefix, req.wh.name,
				(TRUCKS_DRY_RUN or req.waiting) and "would add" or "adding", truckLabel(t), cargoName(chosen.c),
				chosen.cap, chosen.dist, chosen.reach, req.waitText)
			if not TRUCKS_DRY_RUN and not req.waiting then
				if sendLogged("put a truck on the route", api.cmd.makeVehicleSetLineCmd(t.id, req.line, 0)) then
					if t.tv.userStopped then
						sendLogged("start the truck", api.cmd.makeVehicleSetStoppedByUserCmd(t.id, false))
					end
					if not t.tagged then
						sendLogged("tag the truck", api.cmd.makeEntitySetNameCmd(t.id, rules.tagTruckName(t.name)))
					end
					req.f.lastChange = now
					s.trips[req.key] = newTrips(now)
				end
			end
		end
	end
end

---------------------------------------------------------------------------------------------------
-- Passenger log test (log only: reads, changes nothing in the game)
--
-- First step of passenger routes (decided with the user 2026-12-07: several short lines per hub,
-- passenger stations first, stops the player's own lines serve are skipped, and the rules for adding
-- or removing buses are chosen from what this test shows). It watches the player's own passenger
-- lines, never the mod's, and logs only when debugging is on:
--   * at each refresh, per line: buses, riders using the line, the line's used / total capacity and
--     the people waiting at each stop;
--   * each time a bus leaves a stop: the riders on board (the load on the next leg).
---------------------------------------------------------------------------------------------------

local function passengerCargoId()
	local ok, pax = pcall(api.res.cargoTypeRep.getPassengerCargoTypeId)
	if ok and type(pax) == "number" then
		return pax
	end
	return nil
end

-- True if the line carries passengers, false if not, nil if the game helper failed.
local function isPassengerLine(line)
	local ok, yes = pcall(api.engine.util.line.filterLineCapacity, false, true, line)
	if not ok then
		return nil
	end
	return yes == true
end

-- Refresh: pick the player's passenger lines (not the mod's own) and log a summary of each. The
-- chosen lines are kept in s.paxLines (line id text -> line name) for the departure watcher.
local function logPassengerLines(s, player)
	local pax = passengerCargoId()
	local okL, lines = pcall(api.engine.system.lineSystem.getLinesForPlayer, player)
	if pax == nil or not okL or lines == nil then
		warn("passenger test: could not read the passenger cargo id or the player's lines")
		return
	end
	local mine = {}
	for _, l in pairs(s.lines) do
		mine[l] = true
	end
	for _, busLines in pairs(s.busLines) do
		for _, l in pairs(busLines) do
			mine[l] = true
		end
	end
	local chosen, unreadable = {}, 0
	for _, l in ipairs(toList(lines)) do
		if not mine[l] then
			local yes = isPassengerLine(l)
			if yes == nil then
				unreadable = unreadable + 1
			elseif yes then
				chosen[tostring(l)] = tostring(nameOf(l) or l)
			end
		end
	end
	s.paxLines = chosen
	local n = 0
	for key, name in pairs(chosen) do
		n = n + 1
		local l = tonumber(key)
		local okV, vs = pcall(api.engine.system.transportVehicleSystem.getLineVehicles, l)
		local buses = (okV and vs ~= nil) and #toList(vs) or -1
		local okR, riders = pcall(api.engine.system.simPersonSystem.getSimPersonsForLine, l)
		local riderCount = (okR and riders ~= nil) and #toList(riders) or -1
		-- getLineCapacityUsages returns a 1-based list with index = cargo id + 1, like the stop cargo
		-- lists (seen in test 2, 2026-12-07: passengers, id 0, at index 1, "7/13"). The current load
		-- setup (false) is what the buses carry now.
		local usage = "unreadable"
		pcall(function()
			local u = toList(api.engine.util.line.getLineCapacityUsages(l, false))[pax + 1]
			if u ~= nil then
				usage = string.format("%s / %s", tostring(u.used), tostring(u.capacity))
			end
		end)
		local waiting, total = {}, 0
		for i, st in ipairs(lineStations(l)) do
			local okW, w = pcall(api.engine.system.simEntityAtTerminalSystem.getLineStopSimEntitiesCount, l, i - 1, pax)
			local count = (okW and type(w) == "number") and w or nil
			if count ~= nil then
				total = total + count
			end
			waiting[#waiting + 1] = string.format("%d '%s' %s", i, stationLabel(st), count and tostring(count) or "?")
		end
		log("passenger test: line %s '%s': %d bus(es), %d rider(s) using it, capacity used %s, %d waiting: %s",
			key, name, buses, riderCount, usage, total, #waiting > 0 and table.concat(waiting, ", ") or "no stops read")
	end
	log("passenger test: %d passenger line(s) of yours watched%s", n,
		unreadable > 0 and string.format(" (%d line(s) could not be checked)", unreadable) or "")
end

-- Every call: when a bus on a watched line leaves a stop, log the riders on board. The last seen
-- departure times per bus are kept in the saved state (s.paxSeen), as for trucks.
local function watchPassengerDepartures(s)
	local pax = passengerCargoId()
	if pax == nil or s.paxLines == nil then
		return false
	end
	local changed, seen = false, {}
	for key, name in pairs(s.paxLines) do
		local l = tonumber(key)
		local okV, vs = pcall(api.engine.system.transportVehicleSystem.getLineVehicles, l)
		if okV and vs ~= nil then
			local stations = nil
			for _, v in ipairs(toList(vs)) do
				local tv = comp(v, CT().TRANSPORT_VEHICLE)
				if tv ~= nil then
					local times = {}
					pcall(function()
						for i, t in ipairs(toList(tv.lineStopDepartures)) do
							times[i] = t
						end
					end)
					local prev = s.paxSeen[tostring(v)]
					local now = table.concat(times, ",")
					seen[tostring(v)] = now
					if prev ~= now then
						changed = true
					end
					if prev ~= nil and prev ~= now then
						local old = {}
						for t in string.gmatch(prev, "[^,]+") do
							old[#old + 1] = tonumber(t)
						end
						for i, t in ipairs(times) do
							if type(t) == "number" and t > 0 and old[i] ~= t then
								stations = stations or lineStations(l)
								local okC, riders = pcall(
									api.engine.system.simEntityAtVehicleSystem.getVehicleSimEntitiesCountForCargoType, v, pax)
								local _, _, capText = vehicleCapacity(v)
								log("passenger test: '%s' bus '%s' (%s) left stop %d '%s' with %s rider(s) (capacities %s)",
									name, tostring(nameOf(v) or v), tostring(v), i,
									stations[i] and stationLabel(stations[i]) or "?",
									(okC and type(riders) == "number") and tostring(riders) or "?", capText)
							end
						end
					end
				end
			end
		end
	end
	s.paxSeen = seen
	return changed
end

---------------------------------------------------------------------------------------------------
-- Bus lines (built 2026-12-10; decided with the user, see TODO.md "Passenger routes")
--
-- A hub with a bus terminal gets several short loop lines: hub -> stops -> hub. Its stops are the
-- player's bus stations in range first, then road stops for the town buildings those miss. Stops
-- one of the player's own passenger lines serves are skipped, and a stop in reach of several hubs
-- belongs to the nearest one. The stops are cut into pie slices by direction (rules.sliceStops),
-- one line per slice. This part builds and updates the lines only; buses are not managed yet.
---------------------------------------------------------------------------------------------------

-- The hub station buses load at: one of the hub's stations with a bus passenger terminal (a known
-- one before one whose transport modes are unreadable), or nil.
local function busHubStation(wh)
	local maybe = nil
	for _, st in ipairs(wh.stations) do
		local bus = isBusStation(st)
		if bus == true then
			return st
		elseif bus == nil and maybe == nil then
			maybe = st
		end
	end
	return maybe
end

-- Debug text: a line's customFilters and, per stop, whether it loads passengers and the length of
-- its cargo lists, e.g. "customFilters true; 1 pax=true/37, 2 pax=false/0".
local function busStopLoading(line)
	local pax = passengerCargoId()
	local cf = "?"
	pcall(function()
		cf = tostring(line.customFilters)
	end)
	local parts = {}
	for i, st in ipairs(toList(line.stops)) do
		local flag, len = "?", "?"
		pcall(function()
			local load = toList(st.stopConfig.load)
			len = tostring(#load)
			flag = tostring(load[(pax or 0) + 1])
		end)
		parts[#parts + 1] = string.format("%d pax=%s/%s", i, flag, len)
	end
	return "customFilters " .. cf .. "; " .. table.concat(parts, ", ")
end

-- Sort the player's own passenger lines (decided 2026-12-10):
--   * tagged [Taxi]: left alone; their stops are skipped;
--   * stopping at the stations of two or more hubs: a link between towns, left alone and tagged
--     [Taxi] by the mod so the player sees it;
--   * stopping at one hub's station: adopted by that hub (its stops join the hub's pool and it
--     becomes one of the hub's slice lines, keeping its buses);
--   * any other: left alone; their stops are skipped.
-- Returns served (station set to skip) and adopt (hub id -> list of line entities, by id).
local function sortPlayerBusLines(hubs, player, s)
	local mine = {}
	for _, l in pairs(s.lines) do
		mine[l] = true
	end
	for _, lines in pairs(s.busLines) do
		for _, l in pairs(lines) do
			mine[l] = true
		end
	end
	local hubOf = {}
	for _, wh in ipairs(hubs) do
		for _, st in ipairs(wh.stations) do
			hubOf[st] = wh
		end
	end
	local served, adopt = {}, {}
	local ok, lines = pcall(api.engine.system.lineSystem.getLinesForPlayer, player)
	for _, l in ipairs((ok and lines ~= nil) and toList(lines) or {}) do
		if not mine[l] and isPassengerLine(l) == true then
			local name = nameOf(l)
			local stations = lineStations(l)
			local hit, nHit = {}, 0
			---@type table|nil
			local theHub = nil
			for _, st in ipairs(stations) do
				local h = hubOf[st]
				if h ~= nil and not hit[h.id] then
					hit[h.id] = true
					nHit = nHit + 1
					theHub = h
				end
			end
			local keep = true
			if debugOn then
				local lc = comp(l, CT().LINE)
				log("your bus line %s '%s' stop loading: %s", tostring(l), tostring(name),
					lc and busStopLoading(lc) or "unreadable")
			end
			if rules.isTaxiTagged(name) then
				-- left alone
			elseif nHit >= 2 then
				local newName = rules.taxiName(name)
				local okCmd, cmd = pcall(api.cmd.makeEntitySetNameCmd, l, newName)
				if okCmd and cmd ~= nil and send(cmd, function() end) then
					log("line %s '%s' stops at %d hubs: left alone, renamed '%s'", tostring(l), tostring(name), nHit,
						newName)
				else
					warn("could not tag line %s '%s' [Taxi]", tostring(l), tostring(name))
				end
			elseif nHit == 1 and theHub ~= nil and theHub.busStation ~= nil then
				local key = tostring(theHub.id)
				adopt[key] = adopt[key] or {}
				adopt[key][#adopt[key] + 1] = l
				keep = false
			end
			if keep then
				for _, st in ipairs(stations) do
					served[st] = true
				end
			end
		end
	end
	for _, list in pairs(adopt) do
		table.sort(list)
	end
	return served, adopt
end

-- Town buildings (ids) in a station's passenger catchment.
local function townBuildingsReached(station, idx)
	local out, n = {}, 0
	local ok, list = pcall(api.engine.system.catchmentAreaSystem.getStationCatchables, station, false)
	for _, e in ipairs((ok and list ~= nil) and toList(list) or {}) do
		local info = idx[e]
		if info ~= nil and not out[info.building] then
			out[info.building] = true
			n = n + 1
		end
	end
	return out, n
end

-- The bus hub nearest to a point (ties: lower id).
local function nearestBusHub(p, busHubs)
	local best, bestD = nil, math.huge
	for _, h in ipairs(busHubs) do
		local d = dist(p, h.busPos)
		if d <= h.busRadius and (d < bestD or (d == bestD and best ~= nil and h.id < best.id)) then
			best, bestD = h, d
		end
	end
	return best
end

-- The stops of one bus hub: { id, x, y }, bus stations first, then road stops. Each must reach at
-- least `minNew` (at least 1) town buildings no chosen stop or the hub reaches; most new first.
-- Stations too (user, 2026-12-11), so an industry's own station out of town (a farm) is skipped.
local function findBusStops(wh, busHubs, roadStopIds, player, served, idx, opts)
	local center, radius = wh.busPos, wh.busRadius
	local own = {}
	for _, st in ipairs(wh.stations) do
		own[st] = true
	end
	local stations, roads = {}, {}
	local nServed, nOther = 0, 0
	if debugOn then
		log("'%s': bus hub station %s '%s': %s", wh.name, tostring(wh.busStation), stationLabel(wh.busStation),
			terminalFlags(wh.busStation))
	end
	for _, st in ipairs(entitiesInCircle(center, radius, CT().STATION)) do
		if debugOn and not own[st] then
			local p = stationPos(st)
			log("'%s': in range: station %s '%s'%s, %s, %s: %s", wh.name, tostring(st), stationLabel(st),
				roadStopIds[st] and " (road stop)" or "", isMine(st, player) and "yours" or "not yours",
				p and string.format("%.0f m", dist(p, center)) or "position unreadable", terminalFlags(st))
		end
		if not own[st] and isMine(st, player) then
			local p = stationPos(st)
			if p ~= nil and dist(p, center) <= radius and isBusStation(st, roadStopIds[st] == true) ~= false then
				if served[st] then
					nServed = nServed + 1
				elseif nearestBusHub(p, busHubs) ~= wh then
					nOther = nOther + 1
				else
					local rec = { id = st, x = p.x, y = p.y }
					if roadStopIds[st] then
						roads[#roads + 1] = rec
					else
						stations[#stations + 1] = rec
					end
				end
			end
		end
	end
	if nServed > 0 or nOther > 0 then
		log("'%s': %d passenger stop(s) in range skipped: %d served by your own lines, %d nearer another hub",
			wh.name, nServed + nOther, nServed, nOther)
	end
	-- Stations first, then road stops for the gaps the hub and the stations leave. Each pick is
	-- the stop reaching the most town buildings not yet reached (ties: nearer, then lower id).
	local covered = townBuildingsReached(wh.busStation, idx)
	local need = math.max(1, opts.minNew or 1)
	local chosen = {}
	local function pick(list, kind)
		for _, p in ipairs(list) do
			p.reach = townBuildingsReached(p.id, idx)
			p.d = dist(p, center)
		end
		while #list > 0 do
			local bi, bn = nil, -1
			for i, p in ipairs(list) do
				local n = 0
				for b, _ in pairs(p.reach) do
					if not covered[b] then
						n = n + 1
					end
				end
				p.new = n
				if n > bn or (n == bn and (p.d < list[bi].d or (p.d == list[bi].d and p.id < list[bi].id))) then
					bi, bn = i, n
				end
			end
			if bn < need then
				for _, p in ipairs(list) do
					log("'%s': %s %s '%s' not used: reaches %d town building(s) no other stop reaches (needs %d)",
						wh.name, kind, tostring(p.id), stationLabel(p.id), p.new, need)
				end
				return
			end
			local p = table.remove(list, bi)
			for b, _ in pairs(p.reach) do
				covered[b] = true
			end
			chosen[#chosen + 1] = { id = p.id, x = p.x, y = p.y }
			log("'%s': %s %s '%s' used, reaches %d town building(s) no other stop reaches", wh.name, kind,
				tostring(p.id), stationLabel(p.id), bn)
		end
	end
	pick(stations, "bus station")
	pick(roads, "road stop")
	return chosen
end

local function busLineColor()
	local ok, c = pcall(api.type.Vec3f.new, 0.15, 0.45, 0.85)
	if ok then
		return c
	end
	return nil
end

-- Check the remembered bus lines still exist, and adopt bus lines found by name.
local function findManagedBusLines(player, s)
	local known = {}
	for hubKey, lines in pairs(s.busLines) do
		for k, l in pairs(lines) do
			local exists = false
			pcall(function()
				exists = api.engine.entityExists(l)
			end)
			if exists and comp(l, CT().LINE) ~= nil and isMine(l, player) then
				known[l] = true
			else
				log("remembered bus line %s (hub #%s, slice %s) no longer exists; forgetting it", tostring(l), hubKey, k)
				lines[k] = nil
			end
		end
		if next(lines) == nil then
			s.busLines[hubKey] = nil
		end
	end
	local ok, lines = pcall(api.engine.system.lineSystem.getLinesForPlayer, player)
	for _, l in ipairs((ok and lines ~= nil) and toList(lines) or {}) do
		local hubId, k = rules.parseBusLineName(nameOf(l))
		if hubId ~= nil and not known[l] then
			local hubKey = tostring(hubId)
			s.busLines[hubKey] = s.busLines[hubKey] or {}
			if s.busLines[hubKey][tostring(k)] == nil then
				s.busLines[hubKey][tostring(k)] = l
				known[l] = true
				log("adopted bus line %s for hub #%s, slice %d, by its name", tostring(l), hubKey, k)
			end
		end
	end
end

local function createBusLine(wh, k, line, player, s, nStops, needsFirstBus)
	local name = rules.busLineName(wh.name, wh.id, k)
	local hubKey, pk = tostring(wh.id), tostring(wh.id) .. "." .. tostring(k)
	local ok, cmd = pcall(api.cmd.makeLineCreateCmd, name, busLineColor(), player, line)
	if not ok or cmd == nil then
		warn("makeLineCreateCmd failed for '%s': %s", name, tostring(cmd))
		return false
	end
	local okSend, err = send(cmd, function(data, success, resultEntities)
		if success then
			local e = createdEntityOf(data, resultEntities)
			if e ~= nil then
				s.busLines[hubKey] = s.busLines[hubKey] or {}
				s.busLines[hubKey][tostring(k)] = e
				s.busPending[pk] = nil
				log("created bus line '%s' (entity %s)", name, tostring(e))
				notify("line_created", {
					entity = entityRef(e),
					lineName = name,
					hubName = rules.stripTag(wh.name),
					stops = nStops,
					kind = "bus",
					needsFirstBus = needsFirstBus,
				})
			else
				warn("created bus line '%s' but could not read its entity id; it is found again by its name", name)
			end
		else
			warn("game rejected creating bus line '%s'", name)
		end
	end)
	if not okSend then
		warn("sendCommand (create) failed for '%s': %s", name, tostring(err))
		return false
	end
	return true
end

local function processBusHub(wh, busHubs, roadStopIds, player, served, idx, opts, s, now, adoptLines)
	local chosen = findBusStops(wh, busHubs, roadStopIds, player, served, idx, opts)
	if #chosen == 0 then
		log("'%s': no bus stops within %d m to serve; no bus lines", wh.name, wh.busRadius)
		if adoptLines ~= nil and #adoptLines > 0 then
			log("'%s': %d of your bus line(s) stop here but have no usable stops in range; not adopted", wh.name,
				#adoptLines)
		end
		return
	end
	local slices = rules.sliceStops(wh.busPos, chosen, opts.busMaxStops)
	log("'%s': %d bus stop(s) -> %d bus line(s) of at most %d stops, loading at station %s '%s'", wh.name, #chosen,
		#slices, opts.busMaxStops, tostring(wh.busStation), stationLabel(wh.busStation))
	local hubKey = tostring(wh.id)
	-- Adopt the player's lines that stop at this hub into free slice numbers, lowest first; they are
	-- then reshaped like the mod's own lines below and keep their buses.
	if adoptLines ~= nil and #adoptLines > 0 then
		s.busLines[hubKey] = s.busLines[hubKey] or {}
		local lines = s.busLines[hubKey]
		local nextLine = 1
		for k = 1, #slices do
			if lines[tostring(k)] == nil and s.busPending[hubKey .. "." .. tostring(k)] == nil
				and adoptLines[nextLine] ~= nil then
				local l = adoptLines[nextLine]
				nextLine = nextLine + 1
				lines[tostring(k)] = l
				log("'%s': adopted your bus line %s '%s' as bus line %d; its buses stay on it", wh.name, tostring(l),
					tostring(nameOf(l)), k)
			end
		end
		for i = nextLine, #adoptLines do
			log("'%s': your bus line %s '%s' stops here but the hub needs only %d line(s); left as it is", wh.name,
				tostring(adoptLines[i]), tostring(nameOf(adoptLines[i])), #slices)
		end
	end
	local have = s.busLines[hubKey] or {}
	-- A new line needs its bus from the player only while none of the hub's lines has one.
	local hubHasBus = false
	for _, l in pairs(have) do
		if #routeTrucks(l) > 0 then
			hubHasBus = true
			break
		end
	end
	for k, slice in ipairs(slices) do
		local desired = { { station = wh.busStation, isSource = true } }
		local names = {}
		for _, p in ipairs(slice) do
			desired[#desired + 1] = { station = p.id, isSource = false }
			names[#names + 1] = stationLabel(p.id)
		end
		local resolved = resolveStops(desired)
		local label = rules.busLineName(wh.name, wh.id, k)
		if #resolved < 2 or not resolved[1].isSource then
			log("'%s': bus line %d has fewer than 2 usable stops; skipping", wh.name, k)
		else
			local keys = {}
			for i, r in ipairs(resolved) do
				keys[i] = r.key
			end
			local wantSig = rules.signature(keys)
			local lineEntity = have[tostring(k)]
			local pk = hubKey .. "." .. tostring(k)
			if lineEntity == nil then
				if s.busPending[pk] ~= nil then
					log("'%s': bus line %d creation still pending; waiting", wh.name, k)
				else
					local line = buildLine(resolved, nil, nil, cargoListLength(player), true)
					if line ~= nil and createBusLine(wh, k, line, player, s, #resolved - 1, not hubHasBus)
						and (s.busLines[hubKey] == nil or s.busLines[hubKey][tostring(k)] == nil) then
						s.busPending[pk] = now or 0
						log("'%s': requested bus line %d: hub -> %s -> hub", wh.name, k, table.concat(names, " -> "))
					end
				end
			else
				s.busPending[pk] = nil
				local existing = comp(lineEntity, CT().LINE)
				if existing == nil then
					warn("'%s': could not read bus line %s", wh.name, tostring(lineEntity))
				else
					local currentName = nameOf(lineEntity)
					if not rules.isProtectedName(currentName) then
						local okCmd, cmd = pcall(api.cmd.makeEntitySetNameCmd, lineEntity, label)
						if okCmd and cmd ~= nil and send(cmd, function() end) then
							log("'%s': renamed bus line '%s' -> '%s'", wh.name, tostring(currentName), label)
						end
					end
					local haveKeys, idle = {}, 0
					for i, st in ipairs(toList(existing.stops)) do
						haveKeys[i] = stopKeyFromStop(st)
						local okL, yes = pcall(loadsAnything, st.stopConfig)
						if okL and not yes then
							idle = idle + 1
						end
					end
					if debugOn then
						log("'%s': bus line %d stop loading: %s", wh.name, k, busStopLoading(existing))
					end
					if rules.signature(haveKeys) == wantSig and idle == 0 then
						log("'%s': bus line %d up to date (%d stops)", wh.name, k, #resolved)
					else
						local line = buildLine(resolved, existing, nil, cargoListLength(player), true)
						if line ~= nil then
							updateLine(lineEntity, line, currentName or label)
							log("'%s': bus line %d updated (stops %d -> %d%s): hub -> %s -> hub", wh.name, k, #haveKeys,
								#resolved, idle > 0 and string.format(", %d stop(s) set to load passengers", idle) or "",
								table.concat(names, " -> "))
						end
					end
				end
			end
		end
	end
	for k, l in pairs(have) do
		if (tonumber(k) or 0) > #slices then
			log("'%s': bus line %s '%s' is not needed any more (%d slice(s) now); left as it is, remove it by hand "
				.. "if you like", wh.name, tostring(l), tostring(nameOf(l)), #slices)
		end
	end
end

-- A bus hub without bus lines takes over the bus lines of a hub that is gone or no longer tagged,
-- e.g. a hub station that was moved or rebuilt (a new station group id), as the truck routes do
-- (takeOverLines; decided 2026-12-10). The lines keep their buses and trip history (s.busTrips is
-- keyed by line). An old hub's lines are matched, in this order, by a line starting at one of the
-- new hub's stations, by the same hub name, or by a stop within the new hub's radius.
local function takeOverBusLines(hubs, busHubs, s)
	local live = {}
	for _, wh in ipairs(hubs) do
		live[tostring(wh.id)] = true
	end
	local orphans = {}
	for oldKey, lines in pairs(s.busLines) do
		if not live[oldKey] then
			local list = {}
			for k, l in pairs(lines) do
				list[#list + 1] = { k = k, line = l, name = nameOf(l), stations = lineStations(l) }
			end
			orphans[#orphans + 1] = { key = oldKey, lines = list }
		end
	end
	if #orphans == 0 then
		return
	end
	table.sort(orphans, function(a, b)
		return a.key < b.key
	end)
	local function matches(wh, o)
		local own = {}
		for _, st in ipairs(wh.stations) do
			own[st] = true
		end
		local want = string.lower(rules.stripTag(wh.name))
		local byName, byRange = false, false
		for _, li in ipairs(o.lines) do
			if li.stations[1] ~= nil and own[li.stations[1]] then
				return 1, "a line starts at this hub's station"
			end
			if want ~= "" and string.find(string.lower(li.name or ""), want, 1, true) ~= nil then
				byName = true
			end
			for _, st in ipairs(li.stations) do
				local p = stationPos(st)
				if p ~= nil and dist(p, wh.busPos) <= wh.busRadius then
					byRange = true
				end
			end
		end
		if byName then
			return 2, "same hub name"
		end
		if byRange then
			return 3, "its lines stop within the hub's radius"
		end
		return nil
	end
	for pass = 1, 3 do
		for _, wh in ipairs(busHubs) do
			local newKey = tostring(wh.id)
			if s.busLines[newKey] == nil then
				for i, o in ipairs(orphans) do
					local rank, why = matches(wh, o)
					if rank ~= nil and rank <= pass then
						table.remove(orphans, i)
						s.busLines[newKey] = s.busLines[o.key]
						s.busLines[o.key] = nil
						for pk, t in pairs(s.busPending) do
							local k = string.match(pk, "^" .. o.key .. "%.(%d+)$")
							if k ~= nil then
								s.busPending[pk] = nil
								s.busPending[newKey .. "." .. k] = t
							end
						end
						log("'%s': hub #%s takes over %d bus line(s) of #%s (%s); their buses and trips stay", wh.name,
							newKey, #o.lines, o.key, why)
						-- Rename lines still carrying the old hub id; a name the player chose is left alone.
						for _, li in ipairs(o.lines) do
							local oldId = rules.parseBusLineName(li.name)
							if tostring(oldId) == o.key then
								local newName = rules.busLineName(wh.name, wh.id, tonumber(li.k) or 0)
								local okCmd, cmd = pcall(api.cmd.makeEntitySetNameCmd, li.line, newName)
								if okCmd and cmd ~= nil and send(cmd, function() end) then
									log("'%s': renamed bus line '%s' -> '%s'", wh.name, tostring(li.name), newName)
								end
							end
						end
						break
					end
				end
			end
		end
	end
	for _, o in ipairs(orphans) do
		log("%d bus line(s) of hub #%s have no hub; not managed (tag a station near them [Hub] to take them over)",
			#o.lines, o.key)
	end
end

local function manageBusLines(hubs, s, opts, now, player)
	local roadStopIds = roadStopSet()
	if roadStopIds == nil then
		return
	end
	findManagedBusLines(player, s)
	local busHubs = {}
	for _, wh in ipairs(hubs) do
		local st = busHubStation(wh)
		local p = st and stationPos(st) or nil
		if p ~= nil then
			wh.busStation, wh.busPos = st, p
			-- Own bus radius (2026-12-10); a number in the hub's tag applies to buses too.
			wh.busRadius = rules.effectiveRadius(wh.tag and wh.tag.radius or nil, opts.busRadius,
				opts.busMaxRadius)
			busHubs[#busHubs + 1] = wh
		else
			log("'%s': no bus terminal at this hub; no bus lines", wh.name)
		end
	end
	local okT, errT = pcall(takeOverBusLines, hubs, busHubs, s)
	if not okT then
		warn("could not match bus lines to hubs: %s", tostring(errT))
	end
	if #busHubs == 0 then
		return
	end
	local served, adopt = sortPlayerBusLines(hubs, player, s)
	local idx = townBuildingIndex()
	for _, wh in ipairs(busHubs) do
		local ok, err = pcall(processBusHub, wh, busHubs, roadStopIds, player, served, idx, opts, s, now,
			adopt[tostring(wh.id)])
		if not ok then
			warn("error making bus lines for hub '%s': %s", tostring(wh.name), tostring(err))
		end
	end
end

---------------------------------------------------------------------------------------------------
-- Bus handling (step 2, built 2026-12-10; rules decided with the user 2026-12-07/10, see TODO.md)
--
--   * first bus: the player puts it on one of a hub's lines; once one of the hub's lines has a bus,
--     each of its lines without one gets an idle bus from a depot;
--   * add one bus / send one back: rules.busAction, judged on the last 3 trips since the last change,
--     after `busWaitDays`, at most `maxBuses` buses (own settings since 2026-12-10);
--   * never buys or sells; idle buses come from depots like trucks (tagged at once, others after
--     `idleDays`), and the mod tags every bus it puts on a line.
---------------------------------------------------------------------------------------------------

-- Seats of a bus, from its model's load configs (passengers), else from the game's current
-- capacity list (known only once it has carried someone). nil if neither reads.
local function busSeats(v, tv)
	local pax = passengerCargoId()
	if pax == nil then
		return nil
	end
	local seats = 0
	pcall(function()
		local rep = api.res.cargoTypeRep
		for _, part in ipairs(toList(tv.transportVehicleConfig.vehicles)) do
			local md = api.res.modelRep.get(part.part.modelId).metadata.transportVehicle
			for _, comp_ in ipairs(toList(md.compartments)) do
				local best = 0
				for _, lc in ipairs(toList(comp_.loadConfigs)) do
					local entry = lc.cargoEntry
					if rep.hasCargoType(entry.cargoTypeSet, pax) and entry.capacity > best then
						best = entry.capacity
					end
				end
				seats = seats + best
			end
		end
	end)
	if seats > 0 then
		return seats
	end
	local _, capList = vehicleCapacity(v)
	local c = capList[pax + 1]
	if type(c) == "number" and c > 0 then
		return c
	end
	return nil
end

-- People waiting at all of a line's stops, or nil if unreadable.
local function lineWaiting(line, pax)
	local total, any = 0, false
	local l = comp(line, CT().LINE)
	for i = 1, l and #toList(l.stops) or 0 do
		local ok, w = pcall(api.engine.system.simEntityAtTerminalSystem.getLineStopSimEntitiesCount, line, i - 1, pax)
		if ok and type(w) == "number" then
			total = total + w
			any = true
		end
	end
	return any and total or nil
end

local function busLineList(s)
	local out = {}
	for _, lines in pairs(s.busLines) do
		for _, l in pairs(lines) do
			out[#out + 1] = l
		end
	end
	return out
end

-- Every call: follow each bus on the mod's bus lines stop by stop. A departure from the hub starts a
-- trip; each departure adds a leg (riders on board / seats) and a reading of the people waiting on
-- the line; the departure from the last stop finishes the trip. Returns true if the state changed.
local function watchBusDepartures(s)
	local pax = passengerCargoId()
	if pax == nil then
		return false
	end
	local changed, seen, runs = false, {}, {}
	for _, line in ipairs(busLineList(s)) do
		local lineKey = tostring(line)
		local okV, vs = pcall(api.engine.system.transportVehicleSystem.getLineVehicles, line)
		for _, v in ipairs((okV and vs ~= nil) and toList(vs) or {}) do
			local tv = comp(v, CT().TRANSPORT_VEHICLE)
			if tv ~= nil then
				local key = tostring(v)
				local times = {}
				pcall(function()
					for i, t in ipairs(toList(tv.lineStopDepartures)) do
						times[i] = t
					end
				end)
				local now = lineKey .. "|" .. #times .. "|" .. table.concat(times, ",")
				local prev = s.busSeen[key]
				seen[key] = now
				local run = s.busRun[key]
				if run ~= nil and (run.line ~= lineKey or run.stops ~= #times) then
					run = nil -- moved to another line, or the line's stops changed: drop the trip
				end
				if prev ~= now then
					changed = true
				end
				local pl, pn, pt = nil, nil, nil
				if prev ~= nil then
					pl, pn, pt = string.match(prev, "^([^|]*)|(%d+)|(.*)$")
				end
				if pl == lineKey and tonumber(pn) == #times and prev ~= now then
					local old = {}
					for t in string.gmatch(pt or "", "[^,]+") do
						old[#old + 1] = tonumber(t)
					end
					-- Departures in stop order (a bus leaves one stop at a time; order by time to be safe).
					local left = {}
					for i, t in ipairs(times) do
						if type(t) == "number" and t > 0 and old[i] ~= t then
							left[#left + 1] = { i = i, t = t }
						end
					end
					table.sort(left, function(a, b)
						return a.t < b.t
					end)
					for _, d in ipairs(left) do
						local okC, riders = pcall(api.engine.system.simEntityAtVehicleSystem.getVehicleSimEntitiesCountForCargoType,
							v, pax)
						local seats = busSeats(v, tv)
						local waiting = lineWaiting(line, pax)
						if d.i == 1 then
							run = { line = lineKey, stops = #times, sum = 0, n = 0, wsum = 0, wn = 0 }
						end
						if run ~= nil and okC and type(riders) == "number" and seats ~= nil then
							run.sum = run.sum + math.min(1, riders / seats)
							run.n = run.n + 1
							if waiting ~= nil then
								run.wsum = run.wsum + waiting
								run.wn = run.wn + 1
							end
						end
						if debugOn then
							log("bus leg: '%s' bus '%s' (%s) left stop %d of %d with %s of %s seat(s), %s waiting on the line; %s",
								tostring(nameOf(line)), tostring(nameOf(v)), key, d.i, #times,
								okC and tostring(riders) or "?", tostring(seats), tostring(waiting),
								run ~= nil and string.format("trip leg %d", run.n) or "no trip under way (waiting to leave the hub)")
						end
						if run ~= nil and d.i == #times then
							if run.n == #times then
								local trip = { load = run.sum / run.n, wsum = run.wsum, wn = run.wn, vehicle = key }
								local bt = s.busTrips[lineKey] or { recent = {} }
								s.busTrips[lineKey] = bt
								rules.addBusTrip(bt.recent, trip)
								log("bus trip: '%s' bus '%s' (%s) finished a trip: %.0f%% full on average over %d leg(s), "
									.. "%.1f waiting on the line on average", tostring(nameOf(line)), tostring(nameOf(v)), key,
									trip.load * 100, run.n, run.wn > 0 and run.wsum / run.wn or 0)
							else
								log("bus trip: '%s' bus '%s' (%s): trip not counted, %d of %d legs read", tostring(nameOf(line)),
									tostring(nameOf(v)), key, run.n, #times)
							end
							run = nil
						end
					end
				end
				runs[key] = run
			end
		end
	end
	s.busSeen = seen
	s.busRun = runs
	return changed
end

-- The hub's buses, lines without one, and the idle buses, then add / send back per line.
local function manageBuses(hubs, s, opts, now, player)
	local day = dayDuration()
	if now == nil or day == nil then
		warn("bus lines: game time unreadable; not managing buses")
		return
	end
	-- Forget trips of lines that are no longer the mod's.
	local isBusLine = {}
	for _, l in ipairs(busLineList(s)) do
		isBusLine[tostring(l)] = true
	end
	for k, _ in pairs(s.busTrips) do
		if not isBusLine[k] then
			s.busTrips[k] = nil
		end
	end

	local pool = nil
	local used = {}
	-- Best idle bus for a line: tagged first, then nearest to the hub, then lowest id; it must reach
	-- the line.
	local function takeBus(wh, line)
		if pool == nil then
			pool = {}
			for _, t in ipairs((idleTrucks(player, opts, s, now, day))) do
				t.seats = busSeats(t.id, t.tv)
				if t.seats ~= nil then
					t.dist = t.pos and dist(t.pos, wh.busPos) or math.huge
					pool[#pool + 1] = t
				end
			end
			log("buses: %d idle bus(es) usable in depots", #pool)
		end
		local list = {}
		for _, t in ipairs(pool) do
			if not used[t.id] then
				list[#list + 1] = { t = t, tagged = t.tagged, cargoTypes = 0, dist = t.pos and dist(t.pos, wh.busPos)
					or math.huge, id = t.id }
			end
		end
		table.sort(list, rules.truckBefore)
		for _, c in ipairs(list) do
			local problem, raw = reachProblem(c.t.id, line)
			if problem == nil then
				used[c.t.id] = true
				return c.t, c.dist
			end
			log("buses: skipping bus '%s' (%s): cannot reach line %s (%s)", tostring(c.t.name), tostring(c.t.id),
				tostring(line), raw)
		end
		return nil
	end
	local function addBus(wh, line, why)
		local t, d = takeBus(wh, line)
		if t == nil then
			log("buses: '%s': %s, but no idle bus in your depots can reach it", tostring(nameOf(line)), why)
			return false
		end
		log("buses: '%s': %s -> adding bus '%s' (%s, %d seats, %.0f m away)", tostring(nameOf(line)), why,
			tostring(t.name), tostring(t.id), t.seats, d)
		if not sendLogged("put a bus on the line", api.cmd.makeVehicleSetLineCmd(t.id, line, 0)) then
			return false
		end
		if t.tv.userStopped then
			sendLogged("start the bus", api.cmd.makeVehicleSetStoppedByUserCmd(t.id, false))
		end
		if not t.tagged then
			sendLogged("tag the bus", api.cmd.makeEntitySetNameCmd(t.id, rules.tagTruckName(t.name)))
		end
		return true
	end
	local function changed(lineKey)
		s.busTrips[lineKey] = { recent = {}, lastChange = now }
	end

	for _, wh in ipairs(hubs) do
		local lines = wh.busStation and s.busLines[tostring(wh.id)] or nil
		if lines ~= nil then
			local info, anyBus = {}, false
			for k, l in pairs(lines) do
				local buses = routeTrucks(l)
				info[#info + 1] = { k = tonumber(k) or 0, line = l, buses = buses }
				if #buses > 0 then
					anyBus = true
				end
			end
			table.sort(info, function(a, b)
				return a.k < b.k
			end)
			for _, li in ipairs(info) do
				local l, lineKey = li.line, tostring(li.line)
				local bt = s.busTrips[lineKey]
				if bt == nil then
					bt = { recent = {} }
					s.busTrips[lineKey] = bt
				end
				-- First sight of the line (the watcher may have started its trips): start the wait now.
				bt.lastChange = bt.lastChange or now
				if #li.buses == 0 then
					if anyBus then
						if addBus(wh, l, "no bus yet, and another of the hub's lines has one") then
							changed(lineKey)
						end
					else
						log("buses: '%s': no bus yet; put the first bus on one of '%s''s lines by hand", tostring(nameOf(l)),
							wh.name)
					end
				else
					local seats, nSeats = 0, 0
					for _, v in ipairs(li.buses) do
						local tv = comp(v, CT().TRANSPORT_VEHICLE)
						local n = tv and busSeats(v, tv) or nil
						if n ~= nil then
							seats, nSeats = seats + n, nSeats + 1
						end
					end
					local avgSeats = nSeats > 0 and seats / nSeats or nil
					local action, why = rules.busAction(#li.buses, opts.maxBuses, bt.recent, opts.busAddAt,
						opts.busBackBelow, avgSeats)
					local waitLeft = opts.busWaitDays - (now - (bt.lastChange or now)) / day
					local waitText = waitLeft > 0 and string.format(" (waiting %.0f more day(s), nothing done)", waitLeft) or ""
					if action == "remove" and waitLeft <= 0 then
						local victim = li.buses[#li.buses]
						log("buses: '%s': %s -> sending bus '%s' (%s) to the nearest depot", tostring(nameOf(l)), why,
							tostring(nameOf(victim)), tostring(victim))
						if sendLogged("send a bus back", api.cmd.makeVehicleSendToDepotCmd(victim, false)) then
							changed(lineKey)
						end
					elseif action == "add" and waitLeft <= 0 then
						if addBus(wh, l, why) then
							changed(lineKey)
						end
					else
						log("buses: '%s': %d bus(es), %s%s", tostring(nameOf(l)), #li.buses,
							action and ("would " .. action .. ": " .. why) or ("no change: " .. why), action and waitText or "")
					end
				end
			end
		end
	end
end

---------------------------------------------------------------------------------------------------
-- Game script entry points
---------------------------------------------------------------------------------------------------

-- The work runs in postUpdate: in update the game refuses command callbacks ("Callbacks are
-- currently disallowed"). The installed TF3 mod "Warehouse Town Supply" also sends its commands
-- from postUpdate and returns true from update.
function M.update(_userParams, _state, _dt)
	return true
end

function M.postUpdate(_userParams, state, dt, _updateResult)
	if dt == 0 then
		return
	end
	local okRun, err = pcall(function()
		local opts = readOptions()
		debugOn = opts.debug ~= "off"
		if opts.debug == "plan" and opts.buildStops == "on" then
			opts.buildStops = "plan"
		end
		local s = readState(state)

		local now = gameTime()
		local day = dayDuration()

		departureCalls = departureCalls + 1
		if departureCalls >= DEPARTURE_CHECK_CALLS then
			departureCalls = 0
			local okW, changed = pcall(watchDepartures, s, now)
			if not okW then
				warn("could not check truck departures: %s", tostring(changed))
			elseif changed then
				state:set(s)
			end
			local okB, busChanged = pcall(watchBusDepartures, s)
			if not okB then
				warn("could not check bus departures: %s", tostring(busChanged))
			elseif busChanged then
				state:set(s)
			end
			if debugOn then
				local okP, paxChanged = pcall(watchPassengerDepartures, s)
				if not okP then
					warn("passenger test: could not check bus departures: %s", tostring(paxChanged))
				elseif paxChanged then
					state:set(s)
				end
			end
		end

		local due
		if now ~= nil and day ~= nil then
			local interval = opts.intervalDays * day
			due = s.lastScan == nil or now - s.lastScan >= interval or now < s.lastScan
		else
			fallbackCalls = fallbackCalls + 1
			due = fallbackCalls >= FALLBACK_UPDATE_CALLS
		end
		if not due then
			return
		end
		fallbackCalls = 0
		s.lastScan = now

		-- Mod settings are stored in the save when the game is started, so a changed default in
		-- mod.json does not reach an existing save. Show what this save actually uses.
		if debugOn then
			local okP, params = pcall(api.engine.config.getModParams)
			local mine = okP and type(params) == "table" and params[rules.MOD_ID] or nil
			local raw = type(mine) == "table" and mine[OPTIONS.autoCargo[1]] or nil
			log("settings: set cargo automatically %s (stored value %s), skip stops below %s demand or adding "
				.. "fewer than %d new buildings, build road stops %s, radius %d m (max %d m), max stops %d, "
				.. "refresh every %d day(s)",
				opts.autoCargo and "On" or "Off", tostring(raw),
				opts.minShare < 0 and "off" or string.format("%.0f%%", opts.minShare * 100), opts.minNew,
				opts.buildStops,
				opts.defaultRadius, opts.maxRadius, opts.maxStops, opts.intervalDays)
			log("settings: buses: radius %d m (max %d m), max %d stops per bus line, max %d bus(es) per line, "
				.. "wait %d day(s) after adding or removing a bus, add one at %.0f%% load, send one back below %.0f%%",
				opts.busRadius, opts.busMaxRadius, opts.busMaxStops, opts.maxBuses, opts.busWaitDays,
				opts.busAddAt * 100, opts.busBackBelow * 100)
		end

		-- A pending creation older than one interval has failed; allow a retry.
		if now ~= nil and day ~= nil then
			for k, t in pairs(s.pending) do
				if now - t > opts.intervalDays * day then
					s.pending[k] = nil
				end
			end
			for k, t in pairs(s.busPending) do
				if now - t > opts.intervalDays * day then
					s.busPending[k] = nil
				end
			end
		end

		local warehouses, managed, player = scan(s, opts, now)
		if warehouses ~= nil then
			local okM, errM = pcall(manageTrucks, warehouses, managed, s, opts, now, player)
			if not okM then
				warn("could not manage route trucks: %s", tostring(errM))
			end
			local okB, errB = pcall(manageBusLines, warehouses, s, opts, now, player)
			if not okB then
				warn("could not manage bus lines: %s", tostring(errB))
			end
			local okU, errU = pcall(manageBuses, warehouses, s, opts, now, player)
			if not okU then
				warn("could not manage buses: %s", tostring(errU))
			end
			if debugOn then
				local okP, errP = pcall(logPassengerLines, s, player)
				if not okP then
					warn("passenger test: could not read passenger lines: %s", tostring(errP))
				end
			end
		end
		local okT, errT = pcall(logTrips, s, now)
		if not okT then
			warn("could not log truck departures: %s", tostring(errT))
		end
		state:set(s)
	end)
	if not okRun then
		warn("postUpdate failed: %s", tostring(err))
	end
end

function data()
	return M
end

return M
