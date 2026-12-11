AI Disclaimer: Written with Claude, thought of by me. Claude is not allowed to make any artwork.
That requires a human, probably me, and probably resembles hot garbage.


# Intracity Routes (Transport Fever 3)

Mod id `intracity_routes_1`. A script-only mod: no models, textures or icons of its own.

Put `[Hub]` in a station's name and the mod runs that station's local traffic for you:

- **Freight:** one truck line from the hub to the businesses around it. Trucks load at the station
  from the warehouses in its catchment and deliver to your cargo stations and road stops nearby.
  These are real vehicle deliveries, so they count for income, town growth and cargo stats.
- **Buses:** if the station has a bus terminal, a set of short loop lines from the hub through the
  bus stops around it.

The mod adds idle vehicles from your depots when a line is busy and sends surplus ones back. It
never buys or sells vehicles, never deletes lines, and never touches lines it did not create or
adopt.

## Setting up a hub

1. Build a station, a road depot nearby, and stops around town:
   - for freight: vanilla warehouses in the station's catchment, plus truck cargo stations or
     kerbside road stops near the businesses you want to supply;
   - for buses: a bus terminal at the station, plus bus stations or kerbside bus stops around it.
2. Rename the station to include `[Hub]`, e.g. `[Hub] Clinton Station`.
3. Within one refresh (default every 3 game days) the mod creates the lines and posts a notification.
4. Buy the vehicles yourself, and **put the first one on by hand**:
   - freight: the first truck on the route;
   - buses: the first bus on one of the hub's bus lines. After that, the hub's other bus lines get
     an idle bus from your depots.

From then on the mod keeps the lines up to date. Stops you add or remove in range join or leave the
lines at the next refresh, and your own per-stop settings (terminal, waiting times) are kept for
stops that stay on.

Remove the tag (or the station) and its lines are simply left alone; delete them yourself if you no
longer want them.

## Freight routes

The hub gets one line, `Cst [Hub] <hub name> #<id>`: hub → every stop in range → back to the hub.

- **Stops:** your truck cargo stations come first (trucks unload off the street there), then
  kerbside road stops for the businesses the stations miss. Range: "Default supply radius"
  (500 m), at most "Maximum road stops per intracity route" (16) stops.
- **Which stops are kept:** a stop is used only if businesses around it accept cargo the hub's
  warehouses hold ("Skip road stops with little demand", 20%) and it reaches enough accepting
  buildings that no better stop reaches ("Skip road stops that reach few new businesses", 10).
- **No delivering into warehouses:** a stop with a warehouse in its catchment is never used.
- **Cargo:** with "Set cargo automatically" On, the hub stop loads the cargo types its warehouses
  hold that a business on the line accepts. Road stops load nothing. Turn it Off to tick cargo by
  hand; a hub stop you set yourself is left alone.
- **Several hubs in one area:** each business gets a cargo type from the nearest hub that carries
  it. Hubs may share stops, but only for different goods.
- **New road stops ("Build road stops (experimental)", On):** when at least 10 accepting
  buildings in range are reached by no stop, the mod builds a vanilla kerbside stop on the street
  segment that reaches the most of them, at most one per hub per refresh. It costs money like a
  stop you build, and gets a street name from your save's name set. This has been tested less
  than the rest of the mod, hence the label.

### Route trucks

The mod checks each truck's load as it leaves the hub and as it leaves the last stop, and judges a
route on its **last 3 finished trips**:

- **Add one truck** when all 3 left full and came back empty, the route has fewer than "Maximum
  trucks per intracity route" (10), and for at least one cargo the town's demand is at least
  1.5 × its supply and the warehouses hold at least 2 truckloads.
- **Send one truck back** to the nearest depot when the route has 2 or more trucks and one of the
  3 trips left empty, or all 3 came back with cargo. A route always keeps at least one truck.
- After a change, the route is left alone for "Wait after adding or removing a truck" (1 month).

## Bus lines

A hub whose station has a bus terminal gets bus lines.

- **Stops:** bus stations within "Default bus radius" (2000 m) first, then kerbside bus stops. A
  stop is used only if it reaches town buildings no other stop reaches (at least the "Skip road
  stops that reach few new businesses" number), so an industry's own station out of town, such as
  a farm's, gets no line. The mod does not build bus stops: place them yourself and they join a
  line at the next refresh. A stop in range of two hubs goes to the nearer one.
- **Lines:** the area around the hub is cut into slices by direction, one loop line per slice
  (hub → stops → hub), with at most "Maximum stops per bus line" (5) stops each. Lines are named
  `Cst [Hub] <hub name> Bus <n> #<id>.<n>` and coloured blue. Every stop on them loads passengers.
- **Your own bus lines:** a bus line of yours that stops at the hub station is adopted: it becomes
  one of the hub's lines (renamed and reshaped) and keeps its buses. Stops served by your other
  passenger lines are left out of the hub's lines.
- **`[Taxi]` lines:** a line with `[Taxi]` anywhere in its name is never adopted or changed. A line
  of yours that stops at two or more hubs is left alone, and the mod adds `[Taxi]` to its name so
  you can see why.

### Buses

A bus line is judged on its **last 3 round trips**. A trip's load is the average, over its legs,
of how full the bus was when it left each stop.

- **Add one bus** when all 3 trips averaged at least "Add a bus at average load" (80%), the people
  waiting along the line add up to at least one bus's seats, and the line has fewer than "Maximum
  buses per bus line" (10).
- **Send one bus back** when the line has 2 or more buses and all 3 trips averaged below "Send a
  bus back below average load" (35%). A line always keeps at least one bus.
- After a change, the line is left alone for "Wait after adding or removing a bus" (1 month). With
  the defaults a line takes about 3 game months to react.

## Vehicles from your depots

- Trucks and buses come from any of your road depots. One whose name starts with `[Hub]` can be
  used at once; any other only after it has stood in a depot for "Days before an idle truck may be
  used" (7 days). A vehicle that cannot drive to the line is skipped.
- The mod adds `[Hub] ` to the name of every vehicle it puts on a line, and a vehicle it sends back
  keeps the tag. Remove the tag to keep a vehicle for yourself; add it to offer one at once.

## Good to know

- Line names start with `Cst` so Auto Line Namer leaves them alone. You can rename a line; the
  mod remembers it by its id.
- If a hub station is rebuilt or the tag moves to another station, the new hub takes over the old
  hub's lines, with their vehicles and trip history.
- A line-grouping mod (e.g. "Line Folders") keeps the line list tidy.
- **New settings and new files need a full game restart**; loading a save is not enough.
- Settings are stored in the save when a game starts, so changing a default does not change an
  existing save.

## Settings

| Setting | Default | Options |
|---|---|---|
| Default supply radius | 500 m | 200 m – 1000 m |
| Maximum supply radius | 1000 m | 500 m – 2000 m |
| Maximum road stops per intracity route | 16 | 8, 16, 32, 64 |
| Refresh interval | 3 days | 1, 3, 7, 14 days |
| Intracity Debugging | Off | Off, On, On (plan road stops only) |
| Set cargo automatically | On | Off, On |
| Skip road stops with little demand | 20% | Off, any demand, 10% – 50% |
| Skip road stops that reach few new businesses | 10 | Off, 1, 3, 5, 10, 20 |
| Build road stops (experimental) | On | Off, On |
| Maximum trucks per intracity route | 10 | 1 – 20 |
| Wait after adding or removing a truck | 1 month | 2 weeks – 3 months |
| Days before an idle truck may be used | 7 days | 3, 7, 14, 30 days |
| Default bus radius | 2000 m | 500 m – 20 km |
| Maximum bus radius | 20 km | 500 m – 20 km |
| Maximum stops per bus line | 5 | 2 – 10 |
| Maximum buses per bus line | 10 | 1 – 20 |
| Wait after adding or removing a bus | 1 month | 2 weeks – 3 months |
| Add a bus at average load | 80% | 1% – 100% |
| Send a bus back below average load | 35% | 1% – 100% |

## Install

Copy the mod folder (`mod.json`, `_content.json`, `_metadata`, `content`) into your TF3 user `mods` folder, then enable it when
starting or loading a game. Settings are in the mod's options at game start.

Do not put it in the mod.io folder (`C:\Users\Public\mod.io\10640\mods`): that folder is managed by
the Mod Hub and holds subscribed mods only.

Saves made with the early test builds (mod id `town_supply_lines_1`, `[Supply]` tag) do not carry
over.

## Debug log

Turn on "Intracity Debugging" to write lines starting with `[Intracity]` to the game's log
(`stdout.txt`). Useful ones:

| Log line | Meaning |
|---|---|
| `settings: ...` / `settings: buses: ...` | The settings this save actually uses. |
| `scan: N hub(s)` | 0 means no station name has the `[Hub]` tag. |
| `'<hub>': trucks load at station ... from N warehouse(s), carrying ...` | The station trucks load at, and what its warehouses hold. |
| `no station of this hub has a warehouse in its catchment` | No freight route: move the station or a warehouse so the warehouse is in the station's catchment. |
| `created line` / `updated line` / `line up to date` | The freight route is being kept. |
| `route trucks: '<hub>': ...` | The truck decision at a refresh: no change (and why), add, or send back. |
| `'<hub>': N bus stop(s) -> M bus line(s)` | The hub's bus stops and how many lines they make. |
| `no bus terminal at this hub` / `no bus stops within X m to serve` | No bus lines for this hub, and why. |
| `adopted your bus line ...` | One of your bus lines became a hub line. |
| `buses: '<line>': ...` | The bus decision at a refresh. |
| `hub #N takes over ...` | Lines of an old or rebuilt hub now belong to this hub. |
| `WARNING: ...` | An API call failed; the text tells which one. |

---

## Developer notes

### Test checklist

1. Tag one station `[Hub]`, wait a few game days, confirm the `Cst [Hub] ... #id` line appears
   with the hub station first and the stops after it.
2. Assign 2–3 trucks; confirm cargo is unloaded across the stops and town cargo stats rise.
3. Add a road stop in range → after the next refresh it's on the line. Remove one → it's dropped.
4. Change a stop's settings by hand → they survive the next refresh.
5. Save, reload → no duplicate line is created.
6. When a Supply Town subsidy appears, run it through an intracity route and watch its progress.
7. Tag a station with a bus terminal and bus stops around it; put a bus on its first line; confirm
   the hub's other lines get depot buses and busy lines get more.

### Mod layout

Checked against installed TF3 mods (2026-11-29):
- `_content.json` lists every file under `content/`. All installed TF3 mods have one. Add any new
  `.lua` file to it.
- Scripts load other mod files with `ug_require` inside `pcall`, not plain `require`.
- The `mod.json` `params` block (ComboBox / Slider, `defaultIndex` 0-based, `yearFrom`/`yearTo`)
  matches installed mods. Keep it in sync with `rules.OPTIONS` (1-based defaults).
- `_metadata/modinfo.json` (name, summary, description, tags) and `_metadata/0.png` (logo,
  1920 × 1080) make the mod.io page; Urban Games' own mods have both (checked 2026-12-11).
- Files sit directly in `content/`, as in Urban Games' own mods (flattened 2026-12-11; was
  `content/intracity_routes/`).

```
intracity-routes/   (repository root = the mod folder)
  mod.json                       mod id, revision, settings
  _content.json                  list of every file under content/
  _metadata/modinfo.json         mod.io page: name, summary, description
  content/
    intracity_routes.gs.lua      game script descriptor
    intracity_routes.script.lua  engine-state logic (hubs, lines, stops, trucks, buses)
    rules.lua                    pure logic (tags, vehicle rules, ordering, options)
    notifications/line_created.* "Intracity route created" notification type
```

### Notifications

When the mod creates a line it posts an Info notification ("Intracity route created" or
"Intracity bus line created"). It is the mod's own notification type
(`content/notifications/line_created.res.lua` + `.script.lua`, same layout as the
game's `game_mechanics/notifications/types`; registered as
`intracity_routes_1::/notifications/...`), posted with
`makeScriptingSendEventCmd("", "Notifications", "add", {type, params, autoDismissDuration})`.
Clicking uses the game's `notification_util.makeDefaultOnClick` with the line as
`entity_util.makeEntityAndRevision0(line)`: it moves the camera to the line and opens it.

### Building road stops

One `makeWorldBuildProposalCmd` replaces the street segment (from
`api.engine.util.proposal.replaceSegment`, which also replaces the junction configs at both ends)
with a copy that carries the stop. What the game needs:
- stop model as on existing stops: `::/stations/street/small_stops/small_<era>.con`;
- new edge object id in the edge-object range: -400000000 (`-500000000 < id <= -400000000`);
- the result callback reports success even when nothing was built, so the next refresh checks that
  the old segment is gone; a segment the game refuses is not tried again;
- a stop built by script gets an empty name. The mod names it like the game does, from the save's
  name set (`api.res.getBaseConfig().nameId` -> `names/<set>/<language>/streets.lua`), preferring
  unused names, then "<name> North/South/East/West", then numbers.

Confirmed in-game: first stops built in Lawton and Norristown (2026-11-30), with `replaceSegment` in
Lawton (2026-12-03).

### API reference

The game ships typed API definitions: `<TF3 install>\api\tealdef\` (e.g. `api\engine.d.tl` for
components such as `Line`, `api\cmd.d.tl` for commands, `api\type.d.tl` for `Terminal`). Check there
before guessing an API.

- `Line.stops` is a plain Lua array; reading it returns a copy, so stops must be set by assigning a
  whole list (`line.stops = { ... }`), not by appending to `line.stops`.
- `stopConfig.load` and `stopConfig.maxLoad` have one entry per cargo type *including hidden ones*
  (37 in a vanilla game), index = cargo id + 1 (passengers are cargo id 0), `maxLoad` all 1.
  Shorter lists crash the game ("internal error") right after the line is created. The mod takes
  the length from existing lines, else from `cargoTypeRep.getAll(true)`, and sets no cargo if it
  cannot tell. A blank `Stop.new()` config loads nothing.
- `Line.new()` gives `customFilters = false`, while hand-made cargo lines have `true`. Ticking cargo
  on a line with `false` crashed the game, so freight lines get `customFilters = true`. Bus lines
  keep the game's default (adopted ones keep theirs).
- New stops get `maxAdditionalWaitingTime = 30` (the game's value; `Stop.new()` gives 60).
- Road stops report no transport modes on their terminals (bus = truck = false); a road stop counts
  as a bus stop when a terminal has `passengersLoad`. Stations need `passengersLoad` plus the BUS
  mode.
- Kerbside road stops are the stations in `streetSystem.getEdgeObject2EdgeMap()`; positions come
  from `entity_util.getPosition`; nearby buildings, stations and street segments from
  `api.engine.util.octree.findEntitiesInCircle`.
- Mod options arrive via `api.engine.config.getModParams()`.
