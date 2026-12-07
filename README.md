AI Disclaimer: Written with Claude, thought of by me. Claude is not allowed to make any artwork.
That requires a human, probably me, and probably resembles hot garbage.


# Intracity Routes (Transport Fever 3) — prototype v1

Mod id `intracity_routes_1`. One tag, `[Hub]`, marks hub stations, the lines the mod keeps and the
trucks it uses. Saves made with the earlier test builds (mod id `town_supply_lines_1`, `[Supply]`
tag) do not carry over (renamed on purpose before release, 2026-12-07).

A script-only mod (no models, textures or icons). It turns a station next to your warehouses into a
town supply hub using **real trucks on one auto-maintained line**, so deliveries count as normal
vehicle deliveries (income, town growth, cargo stats — and, expected but not yet confirmed, Supply
Town subsidies).

## How it works

1. Build vanilla warehouses, a truck cargo station that has them in its catchment, a road depot,
   and cargo stations or kerbside road stops around town.
2. Rename the station to include a tag (since 2026-12-07 the tag goes on the station, not the
   warehouse; the same station will anchor passenger routes later):
   - `[Hub]` → uses the default radius from the mod settings (500 m)
   - `[Hub 300]` → 300 m radius (capped by the "Maximum supply radius" setting)
   Trucks load there from every warehouse in the station's catchment (the game only lets a station
   load from warehouses it reaches). A hub whose stations reach no warehouse gets no freight route.
3. Within one refresh interval (default 3 game days) the mod creates a line
   `Cst [Hub] <hub name> #<id>`:
   hub station → every stop within the radius (nearest-first tour, max 16 by default) → back.
   Stops are your truck cargo stations and kerbside road stops. Cargo stations come first, because
   trucks unload there off the street (road stops back up traffic once a route has several trucks).
   A cargo station is used when at least one building in its catchment accepts the cargo. **No stop
   with a warehouse in its catchment is ever used**, so a route never delivers into another
   warehouse. Road stops are judged only on the buildings the cargo stations do not reach, and none
   is kept just for being the best one left.
   - **Several hubs in one area:** each building gets a cargo from the nearest hub that carries it
     (and has the building in range). Hubs may stop at the same stops, but only for different goods:
     a hub only counts, builds stops for, and loads cargo for its own buildings. The game decides
     where a truck drops its load and has no per-cargo unload setting, so this is done through stop
     choice and loading, not at the stop.
4. **Buy trucks yourself, and put the first one on the route by hand.** The mod never buys or sells
   vehicles, and it never puts the first truck on a route. Once a route has a truck, the mod adds idle
   depot trucks when the route is busy and sends surplus ones back (in development, see "Route
   trucks" below).
5. When you add or remove road stops in range, the line's stop list is updated at the next refresh.
   Your per-stop settings (terminal, load mode, waiting times) are kept for stops that stay on the line.

Rules the script follows:
- Lines are named `Cst [Hub] <name> #<id>`: Auto Line Namer never renames names starting with
  `Cst`. A managed line without that prefix is renamed back once.
- Cargo is set automatically (setting "Set cargo automatically", On by default): the warehouse stop
  loads the cargo types the warehouse holds (any freight, if it holds nothing yet) that a building
  in the catchment of at least one road stop on the line accepts. Road stops load nothing. A
  warehouse stop you have set to load something yourself is left alone. Turn the setting Off to
  tick cargo by hand. It used to crash the game; that was fixed by giving every stop full-length
  cargo lists (see API reference).
- A road stop is used only if enough of the buildings around it accept cargo the warehouse holds
  (setting "Skip road stops with little demand", default 20%; options Off, any demand, 10–50%).
  The share counts every building in the stop's catchment, houses included (houses accept no cargo;
  in TF3 each town's commercial and industrial districts have their own cargo needs). A stop next
  to an industry that accepts the cargo is always used. If no stop in range shows any demand, the
  filter is assumed not to work and all stops are kept.
- Coverage: stops are picked best first; a stop is kept only if it reaches at least N accepting
  buildings no better stop reaches (setting "Skip road stops that reach few new businesses",
  default 10). The best stop is always kept.
- New road stops (setting "Build road stops (experimental)": Off / On, default On; for a dry run
  set "Intracity Debugging" to "On, plan road stops only"): when at least N accepting buildings in the warehouse's radius are reached by no stop, the
  mod finds the free street segment (30 m or longer, nothing on it yet) whose midpoint is within the
  stop's catchment radius (read from the stop model, 160 m for vanilla stops) of the most of them and puts a vanilla kerbside stop there (era-appropriate `small_*`).
  At most one per warehouse per refresh; it costs money like a stop you build. A segment the game
  refuses is not tried again. The dry run just logs the choice. Building works (first stops built in
  Lawton and Norristown, 2026-11-30): one `makeWorldBuildProposalCmd` removes the segment and adds
  a copy (all BaseEdge fields, incl. roadTemplate) with the stop on it. What the game needs:
  - stop model as on existing stops: `::/stations/street/small_stops/small_<era>.con`
  - new edge object id in the edge-object range: -400000000 (`-500000000 < id <= -400000000`)
  - junction configs (BASE_NODE_CONFIG) at both ends name the old segment in their lane
    connections: remove them (game makes defaults), or re-add customised ones pointing at -1
  - the result callback reports success even when nothing was built, so the next refresh checks
    that the old segment is gone.
  - a stop built by script gets an empty name. Street segments have no names; the game names a
    stop with a random street name from the save's name set (`api.res.getBaseConfig().nameId` ->
    `names/<set>/<language>/streets.lua`). The mod does the same (preferring unused names, then
    "<name> North/South/East/West", then numbers), so it follows whatever name set the save uses.
    Confirmed in-game 2026-12-03: new stops get names, and stops built earlier without one are
    renamed.
- Game notifications: when the mod creates an intracity route it posts an Info notification "Intracity route
  created" (confirmed in-game 2026-12-03). It is the mod's own notification type
  (`content/intracity_routes/notifications/line_created.res.lua` + `.script.lua`, same layout as
  the game's `game_mechanics/notifications/types`; the game registered it as
  `town_supply_lines_1::/town_supply_lines/notifications/line_created.script` under the old mod id,
  so now expect `intracity_routes_1::/intracity_routes/...`; the mod looks the name up), posted with
  `makeScriptingSendEventCmd("", "Notifications", "add", {type, params, autoDismissDuration})`.
  Clicking uses the game's `notification_util.makeDefaultOnClick` with the line as
  `entity_util.makeEntityAndRevision0(line)`; confirmed: it moves the camera to the line and opens it.
  **New files (e.g. a new `.res.lua`) need a full game restart**: the game reads each mod's file list
  and registers resources once at launch. Reloading a save only re-runs scripts it already knows.
- It only edits lines it created itself. It remembers each one by its entity id in the saved state,
  so renaming the line (by hand or by Auto Line Namer) is fine. Lines named `[Hub] ... #<id>` that
  it does not remember yet are adopted by name.
- It never deletes lines. Remove the tag from the station (or delete it) and the line is simply
  left alone; delete it yourself if you no longer want it.
- Taking over a route: a hub without a line takes over an intracity route whose hub no longer
  exists or is no longer tagged (e.g. a hub station rebuilt with a new id): first one that starts at
  one of the hub's stations, else one with the same name, else one that stops within the hub's
  radius. The line keeps its trucks and trip history and gets the hub's `#<id>` in its name (unless
  you named it yourself).
- To keep the line list tidy, put intracity routes in a folder with a line-grouping mod (e.g. "Line Folders").

## Route trucks (in development, being tested in-game)

- Each truck's load is checked as it leaves the warehouse and again as it leaves the route's last
  stop (what it brings back). A route is judged on its **last 3 finished trips** since the last
  change, so older trips (for example while the warehouse was being restocked) stop counting. At
  each refresh the mod judges every route:
  - **Add one truck** when the last 3 trips all left full **and came back with nothing**, the route
    has fewer than "Maximum trucks per intracity route" (default 10), and for at least one cargo the
    route loads, the town's demand is at least 1.5 × its supply and the warehouse holds at least 2 ×
    the new truck's capacity. A truck that comes back with cargo only tops up at the warehouse, so
    "left full" alone does not show the town needs more.
  - **Send one truck back** to the nearest depot when the route has more than one truck and, of the
    last 3 trips, one left the warehouse empty or all 3 came back with cargo (any amount: the town
    takes less than the route carries). A route always keeps at least one truck.
  - After adding or removing a truck, the route is left alone for "Wait after adding or removing a
    truck" (default 1 month).
  - A route with no trucks is left alone: with nothing leaving the warehouse there is nothing to
    judge. Its first truck is always yours to add (decided 2026-12-06). This holds for a new route and
    for one you emptied by hand.
- Trucks come from any of your road depots. A truck whose name starts with `[Hub]` can be used at
  once; any other truck only after it has stood in a depot for "Days before an idle truck may be used"
  (default 7). The mod adds `[Hub] ` to the name of every truck it puts on a route, and a truck it
  sends back keeps the tag. Remove the tag to keep a truck for yourself; add it to offer a truck at once.
- Order: tagged trucks first, then trucks that carry more cargo types (all-cargo before specialized),
  then the nearest; a truck that cannot drive to the route is skipped. If several routes want a truck,
  the one with the highest demand ÷ supply goes first.

## Install

Copy the folder `mod/intracity_routes_1` into your TF3 local mods folder, then enable it when
starting or loading a game. Settings are in the mod's options at game start.

Do not put it in the mod.io folder (`C:\Users\Public\mod.io\10640\mods`): that folder is managed by
the Mod Hub and holds subscribed mods only. Use the TF3 user `mods` directory for manual installs.

**Layout checked against installed TF3 mods (2026-11-29):**
- `_content.json` lists every file under `content/`. All installed TF3 mods have one. Add any new
  `.lua` file to it.
- Scripts load other mod files with `ug_require` inside `pcall`, not plain `require`.
- The `mod.json` `params` block (ComboBox, `defaultIndex`, `yearFrom`/`yearTo`) matches installed mods.
- `_metadata/modinfo.json` does not appear in any installed mod. It is kept in case local mods use it
  for their name and description; it is likely unused.

## Debug log

Debug logging is **on by default** in this prototype (setting "Intracity Debugging"). Look for lines
starting with `[Intracity]` in the game's log / console. Useful ones:

| Log line | Meaning |
|---|---|
| `stations: N total, M in constructions, K treated as road stops` | If K is 0 while you have road stops, road stops are being misdetected — report this line. |
| `scan: N hub(s)` | 0 means no station name has the `[Hub]` tag. |
| `'<hub>': trucks load at station ... from N warehouse(s), carrying ...` | The station trucks load at, and what its warehouses hold. |
| `no station of this hub has a warehouse in its catchment` | Move the station (or a warehouse) so the warehouse is inside the station's catchment. |
| `hub #N takes over line ...` | An older route (or one of a rebuilt hub) now belongs to this hub. |
| `not loading X (a nearer hub delivers it to those buildings)` | Another hub carries X and is nearer to the buildings on this route that want it. |
| `no road stops within X m` | Increase the radius or check road stop detection above. |
| `requested new line` / `created line` / `updated line` | Working. |
| `departure: '<route>' truck '<name>' (<id>) left the warehouse with X of Y -> FULL / partly loaded / EMPTY (capacities ...)` | A route truck just left the warehouse (its first stop); X is the cargo on board, Y its capacity. Only watched, nothing is changed. |
| `'<route>': N departure(s) from the warehouse in D day(s): F full, P partly loaded, E empty` | Totals per route, logged at each refresh. "(every truck left full)" is what will count as 100% utilization. |
| `route trucks (log only): '<warehouse>': ...` | The decision for each route at a refresh: no change (and why), would add, or would send back. "(log only)" disappears once the mod acts for real. |
| `route trucks ...: idle truck '<name>' (...)` | A depot truck the mod may use, with what it can carry. |
| `WARNING: ...` | An API call failed; the text tells which one. |

## Test checklist

1. Tag one station `[Hub]`, wait a few game days, confirm the `Cst [Hub] ... #id` line appears
   with the hub station first and the stops after it.
2. Assign 2–3 trucks; confirm cargo is unloaded across the stops and town cargo stats rise.
3. Add a road stop in range → after the next refresh it's on the line. Remove one → it's dropped.
4. Change a stop's settings by hand → they survive the next refresh.
5. Save, reload → no duplicate line is created.
6. When a Supply Town subsidy appears, run it through an intracity route and watch its progress.

## API reference

The game ships typed API definitions: `<TF3 install>\api\tealdef\` (e.g. `api\engine.d.tl` for components
such as `Line`, `api\cmd.d.tl` for commands). Check there before guessing an API.

Confirmed from it: `Line.stops` is a plain Lua array; reading it returns a copy, so stops must be set by
assigning a whole list (`line.stops = { ... }`), not by appending to `line.stops`.

Confirmed in-game (console dump of hand-made lines, 2026-11-30): `stopConfig.load` and
`stopConfig.maxLoad` have one entry per cargo type *including hidden ones* (37 in a vanilla game,
although only 30 cargo types with ids 0..33 are visible), index = cargo id + 1, `maxLoad` all 1.
Sending shorter lists crashes the game ("internal error") right after the line is created. The
mod takes the length from existing lines, else from `cargoTypeRep.getAll(true)`, and sets no cargo
if it cannot tell.

Also confirmed by comparing lines in-game: `Line.new()` gives `customFilters = false`, while
hand-made cargo lines have `true`. Ticking cargo on a line with `false` (by script or by hand in the
line window) crashed the game. The mod now sets `customFilters = true` on its lines, and
`maxAdditionalWaitingTime = 30` on new stops (the game's value; `Stop.new()` gives 60).

## Unverified assumptions (most likely failure points)

- (Confirmed 2026-12-03, now game functions:) kerbside road stops are the stations in
  `streetSystem.getEdgeObject2EdgeMap()`; station positions come from the game's
  `entity_util.getPosition`; nearby buildings, stations and street segments come from
  `api.engine.util.octree.findEntitiesInCircle`; a new stop's segment comes from
  `api.engine.util.proposal.replaceSegment` (confirmed: it also replaces the junction configs at
  both ends, so the mod no longer handles those itself).
- Lines are built with `api.type.Line.new()` / `Line.Stop.new()` and stops appended with
  `line.stops[#line.stops + 1] = stop` (fallback `:add`).
- `makeLineCreateCmd` accepts a `Vec3f` colour.
- Mod options arrive as 1-based indices via `api.engine.config.getModParams()`.

## Files

```
mod/intracity_routes_1/
  mod.json                       mod id + settings
  _metadata/modinfo.json         display name/description
  _content.json                  list of every file under content/
  content/intracity_routes/
    intracity_routes.gs.lua      game script descriptor
    intracity_routes.script.lua  engine-state logic (hubs, lines, stops, trucks)
    rules.lua                    pure logic (tags, truck rules, ordering, options)
    notifications/line_created.* "Intracity route created" notification type
```
