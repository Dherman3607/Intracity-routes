# TODO

- [x] **Before release: set `rules.DEMAND_RATIO` back to 1.5** (done 2026-12-10). Lowered to 1.15 on
  2026-12-06 only to test adding a truck (Chino Hills Fuel was x1.24). The user decided 1.5 for release.
- [x] **Full rename to Intracity Routes (done 2026-12-07; confirmed in-game on a new save the same
  day):** the game loaded `intracity_routes_1` from `mods/release/intracity-routes/mod/`, settings
  read with their defaults, the notification type registered under the new id, hub '[hub] Cave Spring
  Station' got 'Cst [Hub] Cave Spring Station #113012' (Vegetables, Fuel to road stop Laurel Street),
  no warnings. Breaks save
  compatibility on purpose. Decided (user): mod id and folder `intracity_routes_1`; one tag `[Hub]`
  for hub stations, lines (`Cst [Hub] <name> #<id>`) and trucks (`[Hub] Road Vehicle 12`; replaced
  `[Supply]`); workspace folder `tf3-town-supply` -> `intracity-routes`. Also changed: content folder
  and files `intracity_routes/` + `intracity_routes.*.lua`, `_content.json`, `.gs.lua`, `rules.lua`
  `MOD_ID` / `TAG_PREFIX`, setting keys `tsl_*` -> `ir_*`, tooltips and `modinfo.json` (hub wording),
  notification param `warehouseName` -> `hubName`; line names are now matched in any case.
  Test: full game restart, **a new save** (the old test save needs the old mod), the mod folder
  copied as `intracity_routes_1`. Check the settings menu shows every setting with its default, the
  notification type registers (log "notification type 'line_created' registered as ..."), and a
  tagged hub gets a `Cst [Hub] ...` line.

- [x] (user confirmed 2026-12-06: stations detected correctly; Chino Hills used 2 cargo stations, log
  "cargo station ... used") Station names in the log (were `'?'`): now read from the station, falling back to its station
  group. Confirmed in-game 2026-12-07 (station 123319 logs as '[hub] Sunset Street Station').
  **Test in-game: truck cargo stations on routes** (added 2026-12-06, because trucks backed up at
  road stops). The player's truck cargo stations within the radius join the route first; road stops
  only cover buildings the stations miss. Check in stdout: "cargo station ... used" lines, the stop
  filter not keeping a road stop just for being first, and no WARNING. Unverified: reading a
  terminal's `transportModes` (TRUCK). If it can't be read, the log says "transport modes
  unreadable" and the station is not used.
- [ ] Check on a new save that "Build road stops (experimental)" shows On in the mod settings (not blank).
  Its key was renamed (now `ir_build_road_stops`) on 2026-12-03, because the old three-value setting
  (Off / Plan only / On) showed blank after it was cut to Off / On. The new save after the full
  rename covers this.
- [ ] Add a check that every setting in `mod.json` matches `rules.lua` OPTIONS (same key, same number of
  values, `defaultIndex` + 1 = the rules default). No Lua or Python is installed here, so it would be
  a PowerShell script.
- [ ] **Automatic truck assignment** (design in progress, 2026-12-04). Decided: the mod never buys
  vehicles. A truck is added only when all of these hold (values may change): line utilization 100%,
  demand ≥ 150% of current supply, available goods ≥ 2× the new truck's maximum load. Also decided:
  - Where trucks come from (2026-12-05, replaces "depot in range"): idle trucks in **any** depot.
    - The mod tags every truck it puts on a route (`[Supply] ` + its name, via
      `api.cmd.makeEntitySetNameCmd`). A truck sent back keeps its tag.
    - First choice: tagged trucks in any depot, usable at once. Second: untagged trucks that have been
      in a depot at least N days (`daysInDepot`; a setting, default 7).
    - Within each group: nearest first, skipping trucks that cannot reach the route
      (`api.engine.util.pathfinding.getFailedPathReason(vehicle, line)`); all-cargo before specialized.
    - The player controls it by renaming: remove the tag to treat a truck as untagged, add it to offer
      a truck at once.
    - No tagged or special depots (depot upkeep is too high for that).
  - Demand and supply are for the whole town.
  - One cargo meeting all the conditions is enough to add a truck.
  - Trucks that run empty are sent back to the nearest depot.
  - After a change (a truck added or removed), wait before checking the route again: a setting,
    default 1 month. The time is kept in the mod's saved
    state (`s.lines`) for each route; routes made before this start their clock when first seen.
  - "Running empty": the route has more than 1 truck and one of them makes a whole trip completely
    empty. Then one truck goes back to the nearest depot.
  - A route always keeps at least 1 truck.
  - Judged on the **last 3 departures** since the last change (decided 2026-12-06, option A of three;
    `rules.RECENT_DEPARTURES`, replaces `MIN_DEPARTURES = 2` and "every departure since the last
    change"). Why: Chino Hills had 17 FULL departures in a row but stayed blocked at "17 of 31" by
    12 empty trips from while its moved warehouse was restocking. Saved routes start the list at
    the next departure, so each needs 3 new departures after the update.
  - A route with no trucks never gets one from the mod; the player adds the first truck (decided
    2026-12-06, option A; options B "always seed one" and C "seed one if a cargo qualifies" were
    rejected). It falls out of the 2-departure rule, so no extra code is needed.
  - Settings: "Maximum trucks per route" (default 10), the wait after a change (default 1 month),
    days an untagged truck must wait in a depot (default 7).
  - Several warehouses want a truck and there are too few: highest demand ÷ supply goes first; a tie
    goes to the warehouse nearest the truck.
  Game API found (api/tealdef, 2026-12-04):
  - Depot repair area: component `VEHICLE_DEPOT` `.catchmentArea` {position, radius}; also
    `.maintenancePool` (how many vehicles it can maintain).
  - Trucks in a depot: `api.engine.system.transportVehicleSystem.getDepotVehicles(depot)`;
    vehicle component `TRANSPORT_VEHICLE` has `state` (IN_DEPOT), `depot`, `line`, `userStopped`,
    `daysInDepot`, `transportVehicleConfig` (model, for capacity and cargo types).
  - Assign: `api.cmd.makeVehicleSetLineCmd(vehicle, line, stopIndex)`. Send back:
    `api.cmd.makeVehicleSendToDepotCmd(vehicle, false)` (nearest reachable depot; never `true` = sell).
  - Also in `transportVehicleSystem`: `getLineVehicles(line)`, `getLineCargoInfo(line, cargo)` (numVehicles, totalCapacity).
  Utilization and empty trips (tested in-game 2026-12-05):
  - The line window's "Utilization" is not readable by a script. `getLineCapacityUsages` is the load on
    the trucks right now (changes as they unload); the line's `LOG_BOOK` only has running totals
    (`itemsTransported`, `itemsTransported<cargo>`, `itemsAtStop<i>_c<cargo>`);
    `getVehiclesWithRoundTripCount()` returned an empty map.
  - Decided (user): "100% utilization" = **every truck left the warehouse full** during the wait
    period. "Running empty" = a truck **left the warehouse with no cargo**.
  - How: watch each route truck's `TRANSPORT_VEHICLE.lineStopDepartures[warehouse stop]`; when it
    changes, the truck has just left, so read its load then (e.g. `getVehicleSimEntitiesCount(vehicle)`
    vs. its capacity) and store full / empty for the route. This needs a light check more often than
    the 3-day refresh.
  Build steps:
  1. [ ] **Departure watcher, log only** (written 2026-12-05, `watchDepartures` / `logTrips`, saved
     totals in `s.trips`). To check in-game: `departure:` lines appear when a truck leaves the
     warehouse; X of Y matches the truck window; FULL / partly / EMPTY are right; the logged
     `capacities` show whether taking the largest entry as the capacity is right.
     Test 1 (2026-12-05): departures are detected; capacity reads right (one entry, the cargo the
     truck is set to carry, e.g. `10:15`); the load was unreadable (`getVehicleSimEntitiesCount` gave
     no number). Added fallbacks (count per cargo type, then capacity minus `lineStop2cargo2available`)
     and a one-time WARNING with the reasons. Test 2: check `load read by` in the departure lines.
     Test 2 (2026-12-05, save "mod testing 1", ~40 game days): the load reads **by count per cargo
     type** (no warning). Chino Hills: 12 departures FULL 15/15, then 14, 11, 8 of 15 (stock running
     down?). Norristown: 17 departures, all EMPTY 0/15. Lawton: no trucks. Still to confirm by the
     user: that Norristown's truck really leaves empty, and why.
     User (2026-12-05): Norristown empty is right. Chino Hills is wrong: the warehouse has 100+
     Vegetables, loading takes ~10 game days, yet "departures" came every ~3 days, and the falling loads
     (15, 14, 11, 8, 6, 0, then 15) look like unloading at Sunset Street. **Departure detection is
     wrong.** The false events nearly always land just before a refresh. Test 3 logs the whole
     `lineStopDepartures` list (0- and 1-based), `stopIndex`, `state`, the old and new time, and how
     often the watcher runs per refresh.
     Test 3 (partial): entry `[1]` is the warehouse stop (right). Bug: the "was" time never moved on,
     so one departure was counted at every check until the next one. The script-level table lost its
     updates between calls. Fixed: remembered times now live in the saved state (`s.lastDeparture`,
     text keys); old totals are cleared once (`tripsVersion` 2). Test 4: each real departure logged once.
     Test 4 (2026-12-05, ~99 game days): **works**. Chino Hills 1 departure FULL 15/15 (user: truck still
     on that trip); Norristown 3, all EMPTY; each once, load read soon after leaving. The watcher ran as
     few as once per refresh, so it now checks on every call (`DEPARTURE_CHECK_CALLS` 1).
     Before step 2: drop or shorten the `departure detail` and `watcher ran` diagnostics.
  2. [ ] Adding and removing trucks: tagging, truck search, add/remove rules, the 3 new settings.
     Written 2026-12-05 (`manageTrucks` in the script, rules in `rules.lua`, settings
     `tsl_max_trucks` / `tsl_truck_wait` / `tsl_idle_days`). **Test 1 is log only**
     (`TRUCKS_DRY_RUN = true`): the log says "would add / would send". Unverified, test 1 logs them:
     what a truck in a depot can carry (`getVehicleUnsetCapacities`, else model load configs), what
     `getFailedPathReason` returns when there is no problem, warehouse stock per cargo
     (`getStockCountForCargoType` on the stock list), the closest town's supply/demand.
     Decisions also logged while a route is still in its wait ("waiting N more days, nothing done").
     After test 1: set `TRUCKS_DRY_RUN = false` and test adding, tagging, starting and sending back.
     Test 1 (2026-12-05): works: decision ("every truck left full (1 of 1)"), town demand/supply
     (Vegetables 81/32, Fuel 57/18), warehouse stock (90 to 105 Vegetables), idle trucks in depot 93609
     with cargo by `getVehicleUnsetCapacities` (29 types x 15: all-cargo), choice "would add
     '[supply]chino test' for Vegetables, 92 m". Fixed: path check is `api.engine.util.line.
     getFailedPathReason` (not util.pathfinding); truck tag is case-insensitive; `daysInDepot`
     went 7, 10, 13 then below 7 again for parked trucks, so the mod also counts days itself
     (`s.depotSince`, every refresh) and uses the larger. Test 2 (log only): path check result.
     Test 2 (2026-12-05, ~75 game days): path check for a reachable truck returns reason 0, so
     reason > 0 now counts as "cannot reach". Idle days now rise steadily. Only 'Road Vehicle 12'
     was listed ('[supply]chino test' no longer in a depot?). Chino Hills had 1 departure in ~75 days:
     a round trip is ~100 game days, much longer than the 1-month wait (raised with the user).
     Decided (user): judge a route only after >= 2 departures since the last change
     (`rules.MIN_DEPARTURES`, for adding and removing). `TRUCKS_DRY_RUN = false` from test 3.
     Test 3 (live): Chino Hills should get Road Vehicle 12 (or a tagged truck) after 2 full
     departures and the 1-month wait; check it is tagged "[Supply] ...", starts, and drives the route.
     Test 3 (2026-12-06, with `DEMAND_RATIO` 1.15 for the test): **adding works.** Chino Hills, last 3
     FULL, Fuel x1.24 stock 102 -> "adding truck 'Road Vehicle 12' (untagged, 2034 days in depot, 29
     cargo types) for Fuel (capacity 15, 757 m away, path check ok)". It was renamed "[Supply] Road
     Vehicle 12", drove the route and left the warehouse FULL 15/15; the counts reset and the 30-day
     wait ran. Only the 29-type truck carries Fuel, so the tagged 12-type truck was rightly passed over.
     Still to test: **sending a truck back** (a route with 2+ trucks where one of the last 3 leaves empty).
     Test 4 (2026-12-06, user put 3 trucks on Norristown by hand, 4 in all): **sending back works**:
     "4 truck(s) and 3 of the last 3 departures left empty -> sending 'Road Vehicle 8' to the nearest
     depot"; counts reset, the 30-day wait ran. Bug found and fixed: the new trucks had never loaded,
     so `getVehicleCapacities` listed nothing ("capacities none") and the load was "unreadable"; those
     departures were not counted, so the route could never be judged again. Now "none" (readable,
     empty) counts as an empty departure; "unreadable" still does not. To check next run: departures
     of never-loaded trucks log "0 of nil -> EMPTY (... load read by no cargo type yet)", and after 3
     of them plus the wait a second truck goes back. Also check that Road Vehicle 8 reached a depot.
     Result: works. Norristown went 4 -> 1 truck (Road Vehicles 8, 5, 13 sent back); the mod then put
     Road Vehicles 5 and 13 (all-cargo, can carry Fuel) on Chino Hills, 3880 m away.
     **Trip rule changed (decided 2026-12-06, option A):** Chino Hills' 4 trucks left full but came
     back with 1/4–1/2 loads (a truck with leftovers only tops up, so it still leaves "full"). Now the
     load is also read when a truck leaves the route's last stop, and a route is judged on its last
     3 finished trips: add only if all left full and came back with 0; send one back (2+ trucks) if
     one left empty or all 3 came back with any cargo. Confirmed in-game (2026-12-07):
     `lineStopDepartures` has one entry per stop (Chino Hills, 3 stops, logs "(3:<time>)" on every
     return). Chino Hills sent trucks back while they returned loaded and dropped to 1 truck, then
     grew again after a second cargo station improved coverage and trucks came back empty.
     Saved routes need 3 finished trips after the update. Expect Chino Hills to drop one truck at a
     time (3 trips + 30-day wait each) until trucks come back empty.
- [ ] **Passenger routes (later phase, after truck add/remove works in-game).** Discussed 2026-12-06.
  Decided (user): a passenger route is anchored on a **station** whose name carries `[Hub]`, so a
  mixed station (cargo and passenger terminals) can anchor both freight and passengers (2026-12-07:
  `[Hub]` only; `[Supply]` stays the tag on lines and trucks). Reuses: stop search in a radius, catchments, building and naming road stops, managed
  lines, taking vehicles from depots (tags, idle days, path check). Open design questions:
  - Route shape: one loop per anchor (simple, but TF routes people by travel time, so long loops get
    few riders), both directions, or several lines per town.
  - How to judge a busy bus route (it loads at every stop, so "left the warehouse full" does not
    apply): average load, people waiting at stops? Needs log-only API tests first, as for trucks.
  - Shared kerbside stops: buses add to the traffic trucks were moved away from; own stops, or
    prefer bus stations?
  - Never touch the player's own bus lines, and avoid competing with them for riders.
  - Same mod or a separate one.
  - Done 2026-12-07: freight routes are already anchored on `[Hub]` stations (see the entry below).
    A passenger route would use the hub's bus/passenger station from the same station group.
  First step: a log-only test of what passenger data a game script can read.
  **Decided (user, 2026-12-07):** several short lines per hub (how to split the area and each line's
  shape: still open, to decide after the test); passenger stations first, road stops only for areas
  they miss (as for trucks); stops one of the player's own lines serves are skipped; the rules for
  adding or sending back buses are chosen from the test's numbers.
  **Test 1 (2026-12-07, short run, 2 bus lines of 1 bus each in Cave Spring):** readable: the
  player's passenger lines (`filterLineCapacity`), buses per line, riders using a line (1-2),
  people waiting per stop (0-1), riders on board at each stop departure (0). Not readable:
  `getLineCapacityUsages(line, false)[pax]` (nil, logged "unreadable") and a bus's capacity
  (`getVehicleCapacities` "none", as for a never-loaded truck). Changed to log every entry of
  `getLineCapacityUsages` for both flags. Numbers too small to choose bus rules: needs a longer run.
  **Test 2 (2026-12-07, 3 lines, 13-seat buses):** everything reads. `getLineCapacityUsages` is a
  1-based list, index = cargo id + 1 (passengers id 0 at 1: "7/13"; the log now reads that slot).
  A bus reports its seats ("1:13") once it has carried someone, like trucks. Load per leg works:
  'Bus Passengers-Cli-LO-1' (4 stops) left its stops with 3-13 riders, once full (13/13 at 3rd
  Street); the two Cave Spring lines carried 0-3. People waiting per stop stayed 0-4.
  **Bus rules (decided by user, 2026-12-07, after test 2):** a trip's load = the average of its
  legs, each leg weighted the same (riders leaving a stop / seats). Not the busiest leg: a line
  full on one leg would get buses that run empty the rest of the way.
  - Add one bus when each of the last 3 trips averaged at least the add setting AND the people
    waiting (total over all the line's stops, averaged over the readings taken during those 3
    trips) is at least the average seats of the line's buses (14 + 12 seats -> 13 waiting).
  - Send one back (line has 2+ buses) when each of the last 3 trips averaged below the
    send-back setting.
  - Two settings, both sliders 1%-100% in 1% steps: add (default 80%), send back (default 35%).
    The user asked for a slider "sticky" at the 10s; not possible in the mod settings screen (the
    game's `gui/main/script_param_util.tl` has the step callback commented out), so the slider's
    page step of 10 (page keys / clicking the track) gives the 10% jumps and dragging gives 1%.
  - Still to build.
  **Line split (decided by user, 2026-12-10):** pie slices around the hub, one line per slice;
  each line is a loop hub -> stops -> hub (like the truck routes); max stops per line (hub not
  counted) is a setting, default 5. Implementation (Claude): sort the hub's stops by direction
  from the hub and cut them into ceil(stops / max) groups of near-equal count, so busy areas get
  narrower slices; within a slice, visit stops nearest-first from the hub.
  **First bus (decided by user, 2026-12-10):** a new hub's first line gets its first bus from the
  player, by hand. Once one of the hub's lines has a bus, the mod may put one idle bus (from a
  depot, never bought) on each of that hub's other lines that has none, including lines added later.
  **Step 1 built 2026-12-10, not yet tested in-game: bus lines only, no bus handling.** A hub with a
  bus terminal (Terminal.passengersLoad + TransportMode.BUS) gets loop lines named
  "Cst [Hub] <hub> Bus <k> #<hub id>.<k>" (blue). Stops: your bus stations in range, then road stops
  that reach at least 'few new businesses' (min 1) town buildings no other stop reaches; stops on
  your own passenger lines are skipped; a stop in range of several bus hubs goes to the nearest.
  Bus lines keep the game's default customFilters and stop configs (no cargo). When a hub needs
  fewer slices, the extra line is left alone (logged). Not yet: takeover of bus lines when a hub's
  id changes; bus handling (first bus, add, send back) = step 2.
  **Adopting your lines (decided by user, 2026-12-10; replaces "skip stops your own lines serve"
  for these lines):** a hub adopts your bus lines that stop at one of its stations: the line becomes
  one of the hub's slice lines (renamed, stops reshaped, buses kept), filling free slice numbers
  lowest first; extra lines beyond the slice count are left as they are. Never adopted: lines
  tagged [Taxi] (any case, anywhere in the name). A line stopping at two or more hubs is left
  alone and the mod renames it "Cst [Taxi] <name>" (Cst keeps Auto Line Namer off it). Stops of
  any line not adopted are still skipped.
  **Step 2 built 2026-12-10, not yet tested in-game: bus handling.** Each bus on a mod bus line is
  followed stop by stop (every postUpdate call): leaving the hub starts a trip, each departure adds
  a leg (riders / seats) and a reading of the people waiting on the whole line, leaving the last
  stop ends it ("bus trip: ... finished a trip: X% full ..."). At each refresh, per line:
  rules.busAction on the last 3 trips since the last change (settings "Add a bus at average load"
  80%, "Send a bus back below average load" 35%, sliders 1-100%). Shared with trucks (Claude's
  choice, ask if separate settings are wanted): the wait after a change (truck wait setting), the
  most buses per line (max trucks setting), the depot rules (tagged at once, others after the idle
  days; buses the mod adds are tagged [Hub]). First bus: a line without a bus gets one only when
  another line of the same hub has a bus. Seats come from the bus model's load configs.
  **Built 2026-12-10 (user request), confirmed in-game 2026-12-10:** buses have their own settings,
  "Maximum buses per bus line" (default 10) and "Wait after adding or removing a bus" (default 1
  month), no longer the truck ones. Takeover: a bus hub without bus lines takes over the bus lines
  of a hub that is gone or untagged (first stop at one of its stations, then same name, then a stop
  in range); buses and trips stay; lines still named with the old id are renamed.
  Test: rebuild or re-tag a hub station so it gets a new station group (or untag the old one and
  tag a station next to it), refresh, look for "takes over N bus line(s)".
  Result: both settings show in the mod menu (user). '[hub]Lower Clinton Station' adopted
  'Bus Passengers-Cli-LO-1' as #117063.1; after the tag moved back to Clinton Station Transfer,
  "hub #71664 takes over 1 bus line(s) of #117063 (its lines stop within the hub's radius)", the
  line was renamed to #71664.1 and kept its bus. Ash Street left the line (outside 500 m of the
  new hub). The startup "settings:" log line now has a second "settings: buses:" line (2026-12-10).
  **Bus stations need town coverage too (user, 2026-12-11), confirmed in-game 2026-12-11** (Chulmleigh: "bus station 42083 'Blyth Clay Pit' not used: reaches 0 town building(s)"): on a new map
  the Hinckley hub made a line to 'Bentham Crop Farm', the farm's own station (it has a bus
  terminal loading passengers). User: a business should not get an automatic line. Now bus stations
  go through the same rule as road stops: used only if they reach at least 'few new businesses'
  (min 1) town buildings no chosen stop or the hub reaches (stations picked first, then road stops).
  Test: the Hinckley hub should log "bus station 32480 'Bentham Crop Farm' not used". Its existing
  line is left alone (the mod never deletes lines).
  **Bus radius settings (user, 2026-12-10), confirmed in-game 2026-12-11** ("settings: buses: radius
  2000 m (max 20000 m)"). Was: not yet tested in-game: "Default bus radius" (default
  2000 m) and "Maximum bus radius" (default 20 km), separate from the freight radius; values 500 m
  steps to 5 km, then 5 km steps to 20 km ("5 km" and up shown in km). A tag number ([Hub 700])
  applies to buses too, capped by the bus maximum. Test: full restart, check "settings: buses:
  radius 2000 m (max 20000 m)" and that Clinton Station Transfer gets Ash Street back.
  Step 2 test (2026-12-10, 3 game months + more): trip tracking works (a 3-stop loop with one bus
  takes about a month; Clinton 41%, 26%, 23%, Cave Spring 23%, ...; 2-4 waiting); "no change: not
  every trip at least 80%" as expected. Send back confirmed: the user put a second bus on Clinton,
  and after trips at 26%, 23%, 28% the mod sent 'Road Vehicle 4' to the depot (it picks the last
  bus in the line's list, here the original one). User: about 3 months to react is fine. Not yet
  seen in-game: adding a bus (needs 80% + 13 waiting), filling a second line of a hub.
  Test 2 (2026-12-10): works. Clinton adopted 'Bus Passengers-Cli-LO-1' (now hub -> 5th Street ->
  3rd Street; Ash Street dropped, outside 500 m), Cave Spring adopted 'Bus Passengers-CavSpr-LO-1'
  (now hub -> Laurel Street -> Oak Street), 'CavSpr-Cli-IC-1' tagged [Taxi]. Bug: the stop the mod
  added (Laurel Street) did not load passengers (blank stop config). Fixed: a stop new to a bus line,
  or one loading nothing, copies the config of a stop on the line that loads something (else a
  passengers-only config); adopted lines keep their customFilters. Debug logs each bus line's
  stop loading. Note: a stop the player sets to load nothing gets passengers ticked again.
  Test 1 (2026-12-10): both hubs found a bus terminal but no stops: road stops report no transport
  modes (bus=false truck=false, passengersLoad true), so every road stop was rejected. Fixed: a
  road stop counts when a terminal loads passengers; stations still need the BUS mode.
  Test: tag a station that has a bus terminal [Hub], with a few bus stops / bus stations around it
  that none of your own lines use, refresh, and check stdout for "bus stop(s) -> N bus line(s)".
  **Log test built 2026-12-07.** Read-only, debugging on only; watches the
  player's own passenger lines, never the mod's. API used (from the game's tealdef): per refresh
  `lineSystem.getLinesForPlayer` + `util.line.filterLineCapacity(false, true, line)`,
  `transportVehicleSystem.getLineVehicles`, `simPersonSystem.getSimPersonsForLine`,
  `util.line.getLineCapacityUsages(line, false)[pax]`,
  `simEntityAtTerminalSystem.getLineStopSimEntitiesCount(line, stop0, pax)`; per bus departure
  (a change in `lineStopDepartures[i]`) `simEntityAtVehicleSystem.getVehicleSimEntitiesCountForCargoType`.
  Test: build one or two ordinary bus lines of your own, run a few weeks, then check stdout for
  "passenger test: line ..." (refresh summary) and "passenger test: ... left stop N ... with X
  rider(s)" (load per leg). Also not yet used: `util.station.isStationOfType(station, false)` for
  passenger stations, `simPersonSystem.getSimPersonsForDestination` for where people want to go.
- [ ] **Hub stations replace tagged warehouses (built 2026-12-07; single hub confirmed in-game).**
  Test 1 (2026-12-07, Chino Hills): the user tagged the truck station "[hub] Sunset Street Station";
  the tag was found on the station group, the station loads from 1 warehouse (Vegetables, Fuel), and
  hub #121719 took over 'Cst [Supply] Chino Hills Warehouse #109094' by its first stop, keeping its
  2 trucks and trip history (10 departures, 3 trips under way). No new line, no warnings. Truck rules
  ran as before (3 trips came back with cargo -> one truck sent back).
  Test 2 (same day): a Goods warehouse built across the street joined the hub at the next refresh
  ("from 2 warehouse(s)", 13 cargo types). A second hub, '[Hub] Chino Hills Station Branch', existed
  for one refresh: both hubs loaded from the same warehouse, each refused the other's station as a
  delivery stop (warehouse in catchment), and with the same cargo the nearer hub kept the buildings
  (the Branch got too few for a route). Warehouses have no built-in truck stop (user), so that open
  question is closed. Still untested: two hubs that differ in one cargo (the "different goods"
  split; the test save has few second goods), a road stop dropped for a warehouse in its catchment.
  Open: the hub stop's loading is set only while it loads nothing, so cargo from a newly added
  warehouse is not added to an existing line (offered to the user: remember what the mod set and
  keep it in sync until the player changes it). Decided
  (user): the route anchor is a station named `[Hub]` / `[Hub 300]`, for cargo and later passengers.
  Trucks load from every warehouse in the hub station's catchment; a route never delivers to a stop
  with a warehouse in its catchment (cargo stations already, now road stops too). Several hubs may
  share an area, "but only for different goods": each building gets a cargo from the nearest hub
  carrying it that has the building in range (`hubTakes`); a hub counts, plans stops for and loads
  only its own buildings' cargo. No per-cargo unload setting exists (stopConfig has load/maxLoad
  only), so the game may still drop a hub's cargo at a shared stop if it carries the same cargo for
  its own buildings elsewhere. Lines and trucks keep `[Supply]` (user, until the pre-release rename).
  Old warehouse routes: a hub takes over the route that starts at its station, with trucks and trip
  history (user). Test: tag Chino Hills' / Norristown's / Lawton's station `[Hub]` and check stdout for
  "hub #... takes over line", "trucks load at station ... from N warehouse(s)", and that no route
  is recreated. The tag is read from the station group name (confirmed in test 1).
- [ ] **Publishing on mod.io (in-game Mod Manager; guide pasted by user 2026-12-11).** Upload source:
  `<Steam>\userdata\<id>\3493540\local\staging_area\intracity_routes_1\` (the whole mod folder).
  Needs: `_metadata\modinfo.json` with name, summary (added), description, tags (not set: choose
  them in the upload dialog or tell Claude the valid tag names); `_metadata\0.png` logo, 1920 x 1080
  PNG (user's screenshot). Remove the copy in `steamapps\common\Transport Fever 3\mods\release\`
  first (duplicate modId: the game warns and uses the staging copy). Restart, Mod Manager -> My Mods,
  dialog must say "A new mod will be created on mod.io." After upload the game writes
  `_metadata\mod.io_fileid.txt` (the numeric mod id): copy it into this repo at
  `_metadata/` (repository root) so a fresh copy never loses the link. Updates: raise
  `revision` in mod.json (now 1), restart, upload only if the dialog says "The existing mod on
  mod.io will be updated."
- [ ] **Custom icon for "Intracity route created"** (you make the art; GIMP is not installed yet). Spec, matching
  the game's `relation_truck_plus@2x.tga`: 48 × 48 px, greyscale (one channel), white symbol on black
  (the game tints white to the notification colour), uncompressed TGA, named `<name>@2x.tga`. Style: simple
  heavy shapes (~2 px stroke), object plus a small badge (+, −, ×, wrench) in the top-right corner.
  Save it in `content/icons/`. Then Claude: adds it to
  `_content.json`, adds a `texture_metadata_cache.lua` entry (channels 1, extent 24 × 24), points
  `line_created.script.lua` at `intracity_routes_1::/icons/<name>.tga`, and checks the
  file. Needs a full game restart. Until then the game's `relation_truck_plus` icon stays.

## Use the game's own functions instead of ours (review 2026-12-03)

Do these in this order, after the notification test.

2026-12-04: after a long play session with #2–#6 in the script (making new lines, adding stops to
lines), the user noticed no problems. Log checked (`stdout.txt`, 922 `[Intracity]` lines, 38 refreshes):
**no `[Intracity] WARNING` and no Lua errors.** All 3 tagged warehouses (Lawton, Norristown, Chino Hills)
were found every refresh with their lines up to date. The edge-object map found 7 road stops, building
and stop counts within the radius came out, and town supply/demand was logged for each town, so #2–#6
work. No road stop was built in the session (unreached buildings stayed below the minimum of 10), so
the stop-building path was not exercised again with the new searches.

1. [x] (confirmed in-game 2026-12-03: Lawton "13th Street", game handled both junction configs) **Building a stop:** try `api.engine.util.proposal.replaceSegment(edge)` (it returns a proposal
   that replaces the segment with a fresh copy) and only add the stop to it. If it works, remove
   `EDGE_FIELDS` and `junctionConfigs` from `buildStop`. Those cause the junction errors and stutter.
   Test it in the game.
2. [x] **Nearby searches:** use `api.engine.util.octree.findEntitiesInCircle(center, radius, componentType)`
   in `acceptingBuildingsNear`, `streetEdgesNear`/`allStreetEdges`, `findStreetStops` and `peopleNear`
   instead of walking through every entity on the map.
3. [x] **Spotting road stops:** use `streetSystem.getEdgeObject2EdgeMap()` (a stop's object id = its
   station id) instead of "a station that is not in a construction".
4. [x] **`currentYear`:** use `api.engine.util.getYear()`.
5. [x] **`townNeeds`** (debug log): use `town_util.getCargoSupplyDemands(town)`, which gives supply and demand
   for each district.
6. [x] **Positions:** check in the console whether stations have a bounding volume. If they do, use
   `entity_util.getPosition` and drop the fallback chain (construction transform, terminal node,
   edge midpoint).
7. [ ] **Street names for modded name sets (maybe):** stop names already come from the save's own
   name set (`loadStreetNames`: base config `nameId`, e.g. `usa.names` = "American", then
   `names/<set>/<language>/streets.lua`, English fallback). That path layout is what every vanilla set
   uses; a modded set laid out differently gets a warning and no generated name. The game's
   `streetsNameScriptFn` would handle any layout (and returns the whole shuffled list with `num = -1`),
   but it needs the set's settings from `nameRep`, which only the menu can reach. Check whether a game
   script can reach them another way.

Kept on purpose: the "North/South" suffix (it is inside the engine, not in any script),
the fixed line colour (`line_util.makeLineColor` only runs in the game's interface), our own
notification type (no built-in type takes free text).
