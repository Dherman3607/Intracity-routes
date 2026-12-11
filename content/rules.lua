-- Pure logic for Intracity Routes. No game API in here.

local M = {}

M.MOD_ID = "intracity_routes_1"
-- One tag for hub stations, managed lines and the trucks the mod uses (decided 2026-12-07).
M.TAG_PREFIX = "[Hub]"

-- Mod settings: name -> { mod.json key, values, default index (1-based) }.
-- Keep in sync with mod.json.
M.OPTIONS = {
	defaultRadius = { "ir_default_radius", { 200, 300, 500, 750, 1000 }, 3 },
	maxRadius = { "ir_max_radius", { 500, 1000, 1500, 2000 }, 2 },
	maxStops = { "ir_max_stops", { 8, 16, 32, 64 }, 2 },
	intervalDays = { "ir_interval", { 1, 3, 7, 14 }, 2 },
	-- "plan": debug logging, and new road stops are only planned (logged), never built.
	debug = { "ir_debug", { "off", "on", "plan" }, 1 },
	-- On by default. It crashed the game until every stop got full-length cargo lists (see README).
	autoCargo = { "ir_auto_cargo", { false, true }, 2 },
	-- Leave out road stops where too few of the surrounding buildings accept the warehouse's cargo.
	-- Fraction of all buildings in the stop's catchment; -1 = off (use every stop), 0 = at least one.
	minShare = { "ir_min_share", { -1, 0, 0.1, 0.2, 0.3, 0.5 }, 4 },
	-- Leave out a road stop that adds fewer than this many accepting buildings not already reached
	-- by a better stop (0 = off). Applies only when minShare is not off.
	minNew = { "ir_min_new", { 0, 1, 3, 5, 10, 20 }, 5 },
	-- Add a road stop where at least minNew accepting buildings in range are reached by no stop.
	-- The debug setting "plan" turns "on" into "plan" (log only).
	buildStops = { "ir_build_road_stops", { "off", "on" }, 2 },
	-- Route trucks: the most trucks the mod keeps on one route.
	maxTrucks = { "ir_max_trucks", { 1, 2, 3, 5, 10, 15, 20 }, 5 },
	-- Route trucks: days to wait after a truck was added or removed before the route is judged again.
	truckWaitDays = { "ir_truck_wait", { 14, 30, 60, 90 }, 2 },
	-- Route trucks: days an untagged truck must have stood in a depot before the mod may take it.
	idleDays = { "ir_idle_days", { 3, 7, 14, 30 }, 2 },
	-- Bus lines: the most stops on one line, the hub not counted (decided 2026-12-10, default 5).
	busMaxStops = { "ir_bus_max_stops", { 2, 3, 4, 5, 6, 7, 8, 9, 10 }, 4 },
	-- Bus lines: the most buses the mod keeps on one line (split from the truck setting 2026-12-10).
	maxBuses = { "ir_max_buses", { 1, 2, 3, 5, 10, 15, 20 }, 5 },
	-- Bus lines: days to wait after a bus was added or sent back before the line is judged again.
	busWaitDays = { "ir_bus_wait", { 14, 30, 60, 90 }, 2 },
}

-- Bus lines: their own radius settings (decided 2026-12-10): 500 m steps to 5 km, then 5 km steps
-- to 20 km. Default 2000 m, maximum 20 km. A hub's tag number ([Hub 700]) applies to buses too,
-- capped by the bus maximum.
local BUS_RADII = { 500, 1000, 1500, 2000, 2500, 3000, 3500, 4000, 4500, 5000, 10000, 15000, 20000 }
M.OPTIONS.busRadius = { "ir_bus_radius", BUS_RADII, 4 }
M.OPTIONS.busMaxRadius = { "ir_bus_max_radius", BUS_RADII, 13 }

-- 1%..100% as fractions, for the two bus sliders (decided 2026-12-07: 1% steps; the slider's page
-- step of 10 gives the 10% jumps).
local PERCENT = {}
for i = 1, 100 do
	PERCENT[i] = i / 100
end
-- Add a bus when each of the last 3 trips averaged at least this full (default 80%).
M.OPTIONS.busAddAt = { "ir_bus_add", PERCENT, 80 }
-- Send a bus back (2+ buses) when each of the last 3 trips averaged below this (default 35%).
M.OPTIONS.busBackBelow = { "ir_bus_back", PERCENT, 35 }

---------------------------------------------------------------------------------------------------
-- Bus lines (decided with the user 2026-12-10; see TODO.md "Passenger routes")
---------------------------------------------------------------------------------------------------

local atan2 = math.atan2 or math.atan

-- Split a hub's stops into pie slices: one slice per line, each a loop hub -> stops -> hub.
-- Stops are sorted by direction from the hub and cut into ceil(n / maxPer) groups of near-equal
-- size, starting after the widest empty angle so no slice straddles a cluster. Each slice is then
-- ordered nearest-first from the hub. points = { { id, x, y } }; returns a list of slices.
function M.sliceStops(hub, points, maxPer)
	local n = #points
	if n == 0 then
		return {}
	end
	maxPer = math.max(1, maxPer or 5)
	local sorted = {}
	for i, p in ipairs(points) do
		sorted[i] = { p = p, a = atan2(p.y - hub.y, p.x - hub.x) }
	end
	table.sort(sorted, function(a, b)
		if a.a ~= b.a then
			return a.a < b.a
		end
		return a.p.id < b.p.id
	end)
	-- Start after the widest gap between neighbouring directions (wrapping round).
	local start, widest = 1, -1
	for i = 1, n do
		local prev = sorted[i == 1 and n or i - 1].a
		local gap = sorted[i].a - prev
		if gap <= 0 then
			gap = gap + 2 * math.pi
		end
		if gap > widest then
			start, widest = i, gap
		end
	end
	local count = math.ceil(n / maxPer)
	local base, extra = math.floor(n / count), n % count
	local slices, pos = {}, 0
	for k = 1, count do
		local size = base + (k <= extra and 1 or 0)
		local slice = {}
		for _ = 1, size do
			slice[#slice + 1] = sorted[(start - 1 + pos) % n + 1].p
			pos = pos + 1
		end
		slices[k] = M.orderTour(hub, slice)
	end
	return slices
end

-- Bus lines are named "Cst [Hub] <hub name> Bus <k> #<hub id>.<k>" (k = slice number). The ".<k>"
-- keeps parseLineName (freight lines) from taking them.
function M.busLineName(hubName, hubId, k)
	local base = M.stripTag(hubName)
	if base == "" then
		base = "Hub"
	end
	return string.format("%s%s %s Bus %d #%s.%d", M.PROTECT_PREFIX, M.TAG_PREFIX, base, k, tostring(hubId), k)
end

-- Bus trips (decided with the user 2026-12-07). A trip = a bus leaving each stop of the loop once,
-- hub first; its load = the average over its legs, each leg weighted the same (riders on board
-- leaving a stop / seats). Each trip also keeps the readings of people waiting on the whole line
-- taken during it (wsum / wn).
-- recent = finished trips, oldest first: { load, wsum, wn, vehicle }.
function M.addBusTrip(recent, trip)
	recent[#recent + 1] = trip
	while #recent > M.TRIPS_KEPT do
		table.remove(recent, 1)
	end
	return recent
end

-- What to do with a bus line at a refresh: "add", "remove" or nil, and a reason for the log.
--   * send one back when the line has 2+ buses and each of the last 3 trips averaged below backBelow;
--   * add one when each of the last 3 trips averaged at least addAt AND the people waiting on the
--     line (averaged over the readings taken during those trips) are at least the average seats
--     of the line's buses (buses of 14 and 12 seats -> 13 waiting), and the line has < maxBuses.
function M.busAction(nBuses, maxBuses, recent, addAt, backBelow, avgSeats)
	local n = #(recent or {})
	if n < M.RECENT_DEPARTURES then
		return nil, string.format("%d finished trip(s) since the last change, waiting for %d", n,
			M.RECENT_DEPARTURES)
	end
	local loads, allLow, allHigh, wsum, wn = {}, true, true, 0, 0
	for i = n - M.RECENT_DEPARTURES + 1, n do
		local t = recent[i]
		loads[#loads + 1] = string.format("%.0f%%", t.load * 100)
		if t.load >= backBelow then
			allLow = false
		end
		if t.load < addAt then
			allHigh = false
		end
		wsum, wn = wsum + (t.wsum or 0), wn + (t.wn or 0)
	end
	local waiting = wn > 0 and wsum / wn or 0
	local text = string.format("last %d trips %s full, %.1f waiting on average", M.RECENT_DEPARTURES,
		table.concat(loads, ", "), waiting)
	if nBuses > 1 and allLow then
		return "remove", string.format("%s; %d buses, each trip below %.0f%%", text, nBuses, backBelow * 100)
	end
	if not allHigh then
		return nil, string.format("%s; not every trip at least %.0f%%", text, addAt * 100)
	end
	if avgSeats == nil or waiting < avgSeats then
		return nil, string.format("%s; fewer waiting than one bus's seats (%s)", text,
			avgSeats and string.format("%.1f", avgSeats) or "seats unknown")
	end
	if nBuses >= maxBuses then
		return nil, string.format("%s; busy, but the line has the maximum of %d bus(es)", text, maxBuses)
	end
	return "add", string.format("%s; at least one bus's seats (%.1f) waiting", text, avgSeats)
end

-- Lines tagged "[Taxi]" (any case, anywhere in the name) are never adopted by a hub (decided
-- 2026-12-10). The mod tags lines that stop at two or more hub stations itself.
M.TAXI_TAG = "[Taxi]"

function M.isTaxiTagged(name)
	return type(name) == "string" and string.find(string.lower(name), "[taxi]", 1, true) ~= nil
end

-- "Cst [Taxi] <name>": the "Cst " prefix keeps Auto Line Namer from renaming it (and dropping the tag).
function M.taxiName(name)
	name = name or "Line"
	if string.sub(name, 1, #M.PROTECT_PREFIX) == M.PROTECT_PREFIX then
		name = string.sub(name, #M.PROTECT_PREFIX + 1)
	end
	return M.PROTECT_PREFIX .. M.TAXI_TAG .. " " .. name
end

-- Hub id and slice number of a bus line name, or nil.
function M.parseBusLineName(name)
	if type(name) ~= "string" then
		return nil
	end
	if string.sub(name, 1, #M.PROTECT_PREFIX) == M.PROTECT_PREFIX then
		name = string.sub(name, #M.PROTECT_PREFIX + 1)
	end
	if string.lower(string.sub(name, 1, #M.TAG_PREFIX)) ~= string.lower(M.TAG_PREFIX) then
		return nil
	end
	local id, k = string.match(name, "#(%d+)%.(%d+)%s*$")
	if id == nil then
		return nil
	end
	return tonumber(id), tonumber(k)
end

---------------------------------------------------------------------------------------------------
-- Route trucks (decided with the user 2026-12-04/05; see TODO.md "Automatic truck assignment")
---------------------------------------------------------------------------------------------------

-- Add a truck only if, for at least one cargo the route loads: town demand >= DEMAND_RATIO x supply
-- and warehouse stock >= STOCK_LOADS x the new truck's capacity for that cargo.
-- 1.5 decided by the user for release (was 1.15 for testing 2026-12-06 to 2026-12-10).
M.DEMAND_RATIO = 1.5
M.STOCK_LOADS = 2
-- A route is judged on its last RECENT_DEPARTURES finished trips, counted since the last change
-- (decided with the user 2026-12-06: an old empty trip, e.g. while the warehouse was being restocked,
-- must not block a route for good). A trip is finished when the truck leaves the route's last stop,
-- heading back to the warehouse; what it still carries then is what "came back".
M.RECENT_DEPARTURES = 3
-- Trips kept per route: unfinished ones (trucks still out) plus the finished ones that decide.
M.TRIPS_KEPT = 12

-- A truck left the warehouse. kind = "full" | "part" | "empty"; vehicle = id text.
-- recent = list of trips, oldest first: { kind, vehicle, back = load when it came back or nil }.
function M.addRecent(recent, kind, vehicle)
	recent[#recent + 1] = { kind = kind, vehicle = vehicle }
	while #recent > M.TRIPS_KEPT do
		table.remove(recent, 1)
	end
	return recent
end

-- A truck left the route's last stop with `load` on board: finish its newest unfinished trip.
-- Returns the trip, or nil if the truck had no unfinished trip (e.g. it joined the route mid-way).
function M.finishTrip(recent, vehicle, load)
	for i = #(recent or {}), 1, -1 do
		local d = recent[i]
		if d.vehicle == vehicle and d.back == nil then
			d.back = load
			return d
		end
	end
	return nil
end

-- The last RECENT_DEPARTURES finished trips, oldest first.
function M.finishedTrips(recent)
	local out = {}
	for i = #(recent or {}), 1, -1 do
		local d = recent[i]
		if d.back ~= nil then
			table.insert(out, 1, d)
			if #out == M.RECENT_DEPARTURES then
				break
			end
		end
	end
	return out
end

-- Counts over the last finished trips: { full, part, empty, total, backEmpty, backLoaded,
-- lastEmpty = vehicle of the newest trip that left empty, lastLoaded = vehicle of the newest trip
-- that came back with cargo }.
function M.recentCounts(recent)
	local c = { full = 0, part = 0, empty = 0, total = 0, backEmpty = 0, backLoaded = 0 }
	for _, d in ipairs(M.finishedTrips(recent)) do
		if c[d.kind] ~= nil then
			c[d.kind] = c[d.kind] + 1
			c.total = c.total + 1
			if d.kind == "empty" then
				c.lastEmpty = d.vehicle
			end
			if d.back > 0 then
				c.backLoaded = c.backLoaded + 1
				c.lastLoaded = d.vehicle
			else
				c.backEmpty = c.backEmpty + 1
			end
		end
	end
	return c
end

-- A truck the mod has put on a route carries the tag at the start of its name. Any case, like the
-- station tag (players type tags in lower case too).
function M.isTaggedTruck(name)
	return type(name) == "string" and string.lower(string.sub(name, 1, #M.TAG_PREFIX)) == string.lower(M.TAG_PREFIX)
end

function M.tagTruckName(name)
	if M.isTaggedTruck(name) then
		return name
	end
	return M.TAG_PREFIX .. " " .. (name or "Truck")
end

-- Town demand / supply for one cargo; math.huge if there is demand and no supply, 0 if no demand.
function M.demandRatio(demand, supply)
	demand, supply = demand or 0, supply or 0
	if demand <= 0 then
		return 0
	end
	if supply <= 0 then
		return math.huge
	end
	return demand / supply
end

-- What to do with a route at a refresh. recent = the route's trips since the last change (see
-- addRecent). Returns "remove", "add" or nil, a reason for the log, and for "remove" the truck to
-- send back (vehicle id text, or nil = any).
-- Rules (decided with the user 2026-12-06): add only when the last 3 trips all left full and came
-- back with nothing; with more than one truck, send one back when one of them left empty, or when
-- all of them came back with cargo (any amount: the town takes less than the route carries).
-- "add" still needs a cargo that passes M.cargoQualifies and a free truck.
function M.routeAction(truckCount, maxTrucks, recent)
	local c = M.recentCounts(recent)
	if c.total < M.RECENT_DEPARTURES then
		return nil, string.format("%d finished trip(s) since the last change, waiting for %d",
			c.total, M.RECENT_DEPARTURES)
	end
	if truckCount > 1 and c.empty > 0 then
		return "remove", string.format("%d truck(s) and %d of the last %d trips left the warehouse empty",
			truckCount, c.empty, c.total), c.lastEmpty
	end
	if truckCount > 1 and c.backLoaded == c.total then
		return "remove", string.format("%d truck(s) and all of the last %d trips came back with cargo",
			truckCount, c.total), c.lastLoaded
	end
	if c.full < c.total then
		return nil, string.format("not every truck left full (%d of the last %d)", c.full, c.total)
	end
	if c.backLoaded > 0 then
		return nil, string.format("%d of the last %d trips came back with cargo", c.backLoaded, c.total)
	end
	if truckCount >= maxTrucks then
		return nil, string.format("the last %d trips left full and came back empty, but the route has the "
			.. "maximum of %d truck(s)", c.total, maxTrucks)
	end
	return "add", string.format("the last %d trips left full and came back empty", c.total)
end

function M.cargoQualifies(demand, supply, stock, truckCapacity)
	return M.demandRatio(demand, supply) >= M.DEMAND_RATIO and (stock or 0) >= M.STOCK_LOADS * truckCapacity
end

-- Order of free trucks for one route: tagged trucks first, then trucks that carry more cargo types
-- (all-cargo before specialized), then the nearest, then the lowest id (deterministic).
-- a, b = { tagged = bool, cargoTypes = n, dist = metres, id = entity }
function M.truckBefore(a, b)
	if a.tagged ~= b.tagged then
		return a.tagged
	end
	if a.cargoTypes ~= b.cargoTypes then
		return a.cargoTypes > b.cargoTypes
	end
	if a.dist ~= b.dist then
		return a.dist < b.dist
	end
	return a.id < b.id
end

-- Hub tag on a station: "[Hub]" or "[Hub 300]" anywhere in the name (any case). The hub station
-- anchors the route, for freight now and passengers later (decided 2026-12-07). Returns nil if
-- untagged, otherwise { radius = number|nil } (nil = use the default).
function M.parseHubTag(name)
	if type(name) ~= "string" then
		return nil
	end
	local num = string.match(string.lower(name), "%[hub%s*(%d*)%s*m?%]")
	if num == nil then
		return nil
	end
	return { radius = tonumber(num) }
end

-- Hub name with the tag removed, used to build the line name.
function M.stripTag(name)
	local s = string.gsub(name or "", "%[[Hh][Uu][Bb][^%]]*%]", "")
	s = string.gsub(s, "^%s+", "")
	s = string.gsub(s, "%s+$", "")
	return s
end

-- Auto Line Namer (installed TF3 mod) renames every line unless its name starts with this
-- (its aln_config.lua tagPrefix default, case sensitive).
M.PROTECT_PREFIX = "Cst "

-- Managed lines are named "Cst [Hub] <hub name> #<hub station group id>".
function M.lineName(hubName, hubId)
	local base = M.stripTag(hubName)
	if base == "" then
		base = "Hub"
	end
	return M.PROTECT_PREFIX .. M.TAG_PREFIX .. " " .. base .. " #" .. tostring(hubId)
end

-- True if Auto Line Namer will leave this name alone.
function M.isProtectedName(name)
	return type(name) == "string" and string.sub(name, 1, #M.PROTECT_PREFIX - 1) == string.sub(M.PROTECT_PREFIX, 1, -2)
end

-- Returns the hub id if this is a managed line name ("[Hub] ... #id", tag in any case, with or
-- without the "Cst " prefix), else nil.
function M.parseLineName(name)
	if type(name) ~= "string" then
		return nil
	end
	if string.sub(name, 1, #M.PROTECT_PREFIX) == M.PROTECT_PREFIX then
		name = string.sub(name, #M.PROTECT_PREFIX + 1)
	end
	if string.lower(string.sub(name, 1, #M.TAG_PREFIX)) ~= string.lower(M.TAG_PREFIX) then
		return nil
	end
	local id = string.match(name, "#(%d+)%s*$")
	return id and tonumber(id) or nil
end

-- Read a ComboBox option. params = api.engine.config.getModParams():
-- mod id -> key -> index (the game hands scripts 1-based indices).
function M.option(params, key, values, defaultIndex)
	local index = defaultIndex
	local function pick(modParams)
		local v = type(modParams) == "table" and modParams[key] or nil
		-- 0 (or less) means "not set": keep the mod.json default, as installed TF3 mods do.
		if type(v) == "number" and v >= 1 then
			index = math.floor(v)
			return true
		end
		return false
	end
	if type(params) == "table" then
		if not pick(params[M.MOD_ID]) then
			for _, modParams in pairs(params) do
				if pick(modParams) then
					break
				end
			end
		end
	end
	if index < 1 then
		index = 1
	elseif index > #values then
		index = #values
	end
	return values[index]
end

function M.effectiveRadius(tagRadius, defaultRadius, maxRadius)
	local r = tagRadius or defaultRadius
	if r < 50 then
		r = 50
	end
	if r > maxRadius then
		r = maxRadius
	end
	return r
end

local function dist2(ax, ay, bx, by)
	local dx, dy = ax - bx, ay - by
	return dx * dx + dy * dy
end

-- Keep the `limit` points nearest to `origin` (ties broken by id, deterministic).
function M.nearest(origin, points, limit)
	local sorted = {}
	for i, p in ipairs(points) do
		sorted[i] = p
	end
	table.sort(sorted, function(a, b)
		local da = dist2(a.x, a.y, origin.x, origin.y)
		local db = dist2(b.x, b.y, origin.x, origin.y)
		if da ~= db then
			return da < db
		end
		return a.id < b.id
	end)
	local out = {}
	for i = 1, math.min(limit, #sorted) do
		out[i] = sorted[i]
	end
	return out
end

-- Greedy nearest-neighbour tour starting at `start` (deterministic).
function M.orderTour(start, points)
	local remaining = {}
	for i, p in ipairs(points) do
		remaining[i] = p
	end
	local out = {}
	local cx, cy = start.x, start.y
	while #remaining > 0 do
		local bi, bd = 1, math.huge
		for i, p in ipairs(remaining) do
			local d = dist2(p.x, p.y, cx, cy)
			if d < bd or (d == bd and p.id < remaining[bi].id) then
				bi, bd = i, d
			end
		end
		local p = table.remove(remaining, bi)
		out[#out + 1] = p
		cx, cy = p.x, p.y
	end
	return out
end

-- Compact string describing a stop list, used to detect changes.
function M.signature(keys)
	return table.concat(keys, ",")
end

return M
