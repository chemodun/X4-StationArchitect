# Station Architect

Tell the build menu what your station should produce or build: this extension works out every module needed and places them as one compact block. Nothing is built until you press **Confirm**.

## Features

- **Target planner**: say what the station should make, not which modules: wares on the **Production** tab, ships to build or resupply per hour on the **Ships** tab; several targets in one plan.
- **Compact layout**: production, storage and habitats packed tight on connection modules; build modules on the sides with clear approach lanes; docks and piers on a row under the block, their lanes clear.
- **Full production chain and workforce**: optionally every intermediate ware down to raw resources and energy, habitats for the workforce, and its food and medicine.
- **Buy instead of make**: untick a production module the plan adds for anything but a target; its ware is bought and the rest of the plan follows.
- **Read from the game**: production rates, sunlight and workforce bonuses, module sizes, docking bays, ship build times and the production lines of every build module; docks sized for the planned traffic.
- **Docking**: the dock areas and piers the planned trade needs, each count on a slider you can lower, capped at the room around the station.
- **Special modules**: Scrap Processors fed by tugs; with **Full production chain** their scrap metal goes into your target wares and your ships' wares before any regular production.
- **Preview first**: modules, each ware's balance per hour, workforce and warnings before anything is placed.
- **Existing stations**: reads what a station makes and fills any shortfall, its docks included.
- **From the map**: right-click empty space, **Plan a station here**, and the build menu opens with the run started.
- **Module list**: a manual list of modules and counts, placed the same way.
- **Plot licence**: shows the plot size and price where the plot costs money; **Fit plot** shrinks it afterwards.
- **The plan stays yours**: edit, save or load it by hand; **Confirm module changes** pays as usual, **Cancel module changes** discards it.

## Compatible games

- **X4: Foundations 9.00**: tested on Windows and on the native Linux game.
- **X4: Foundations 8.00**: tested on Windows and on the native Linux game.
- **SW Interworlds**: tested with the [X4 Star Wars Interworlds (SWI)](https://www.nexusmods.com/x4foundations/mods/349) total conversion, version 0.91, on X4 8.00.
- **Proton or Wine**: the Windows game running on Linux should work as on Windows.

## Limitations

- Works only inside the open build menu of a station you own, with your own blueprints.
- On a build of the game it does not recognise, the panel says the editor is not reachable, or that the Extra UI API cannot read module data, and **Place modules** stays off; nothing else in the build menu changes.
- The plot is limited to the game's 20 km (the option **Largest plot** allows up to 40 km), or to the size it has when it is larger: a layout that needs more is refused before anything is placed. Piers and dock areas are capped at the room around the station within that limit, so a station whose trade needs more gets fewer.
- Extra-large modules are planned only as habitats and storage: when the plan fills at least 70 % of the module and it takes at most five times the space per worker or per m³ of the largest ordinary module of the chosen race, of any race with **Any** (without such a module, or a race-neutral one, it is not planned), in the layout **Compact** no more space than that one. Other extra-large modules, which some total conversions add, are never planned.
- Ship build times assume the station has its build drones; a shipyard without them builds several times slower than planned.
- Docks and storage are sized for a target's whole output, as if all of it sells. A module far above vanilla rates (some modded mining modules make millions of units per hour) can then bring dozens of piers, dock areas and storage modules when its ware is a target, an existing station's starting target included; the docks stop at the room around the station. Pick a smaller kind of module in the ware list where it offers one, or lower the **Docking** sliders and **Storage, hours** to the trade you expect.
- Such a module that only feeds the production chain runs part-time and gets a warning, but **Workforce** still houses all its workers; if a smaller variant is among your blueprints, the plan takes that one.
- A module the game's editor refuses is never dropped silently: the placement starts over once, and a second refusal removes every module placed.
- With Station Build Order, the panel cannot be expanded while a build order is changed there, and the build order cannot be changed while the panel is expanded or at work.

## Requirements

- **X4: Foundations**: Version **8.00** or higher, on Windows or native Linux.
- **Mod Support APIs**: Version **1.95** or higher by [SirNukes](https://next.nexusmods.com/profile/sirnukes?gameId=2659).
  - Available on Steam: [SirNukes Mod Support APIs](https://steamcommunity.com/sharedfiles/filedetails/?id=2042901274)
  - Available on Nexus Mods: [Mod Support APIs](https://www.nexusmods.com/x4foundations/mods/503)
- **Options Helper**: Version **1.30** or higher by [Chem O`Dun](https://next.nexusmods.com/profile/ChemODun/mods?gameId=2659).
  - Available on Steam: [Options Helper](https://steamcommunity.com/sharedfiles/filedetails/?id=3715253556)
  - Available on Nexus Mods: [Options Helper](https://www.nexusmods.com/x4foundations/mods/2089)
- **Print Extension List**: Version **1.00** or higher by [Chem O`Dun](https://next.nexusmods.com/profile/ChemODun/mods?gameId=2659).
  - Available on Steam: [Print Extension List](https://steamcommunity.com/sharedfiles/filedetails/?id=3770927339)
  - Available on Nexus Mods: [Print Extension List](https://www.nexusmods.com/x4foundations/mods/2191)
- **Lua Log API**: Version **1.00** or higher by [Chem O`Dun](https://next.nexusmods.com/profile/ChemODun/mods?gameId=2659).
  - Available on Steam: [Lua Log API](https://steamcommunity.com/sharedfiles/filedetails/?id=3823580916)
  - Available on Nexus Mods: [Lua Log API](https://www.nexusmods.com/x4foundations/mods/2473)
- **Extra UI API**: Version **1.08** or higher by [Chem O`Dun](https://next.nexusmods.com/profile/ChemODun/mods?gameId=2659).
  - Available on Steam: [Extra UI API](https://steamcommunity.com/sharedfiles/filedetails/?id=3839783822)
  - Available on Nexus Mods: [Extra UI API](https://www.nexusmods.com/x4foundations/mods/2602)

## Installation

You can download the latest version via Steam client - [Station Architect](https://steamcommunity.com/sharedfiles/filedetails/?id=3827769999)
Or you can do it via the Nexus Mods - [Station Architect](https://www.nexusmods.com/x4foundations/mods/2520)

## Save state

**No** (removing the extension does not break saves).

## Usage

Open the build menu of one of your stations. The Station Architect panel sits under the menu's title bar; click its title to open it. It has three tabs: **Production**, **Ships** and **Module list**. Production and Ships edit one target, so one plan can make wares and build ships; the options, the special modules and the docking under them are shared, and the number behind a tab's name counts its targets, on **Ships** its build modules with those the station has. What a station has counts its built modules and those already planned in the open menu; opening the panel reads them again when the plan has changed since. While it has not, your unfinished targets stay when you fold the panel to look at the station. **Reset** drops them. A line under the tabs says what is missing before **Place modules** can start, and every setting has a tooltip.

### Production

1. Pick a ware in **Add a target...**; it is added at once. Each target gets a slider for its number of production modules, with the ware's net per hour now and planned; on an existing station a slider starts at what the station already has, and releasing it at that lowest value removes the target. Modules with the same production count as one kind. A ware your blueprints make with several kinds (another race's recipe, a faster modded module) is listed once per kind, as "Ware / Module", and each such target counts only its own kind; with a **Module race** set, the list keeps that race's kinds.
2. Set the options:
   - **Module race**: the race whose modules and ship hulls the plan prefers; **Any** chooses from all your blueprints. Habitats, and under **Self-sufficient workforce** the modules that feed them, follow the race chosen at **Workforce**. A new station's connection structures follow **Module race**; under **Any**, the race holding most of the planned habitats and production modules, or your smallest connection structures when those modules are all generic.
   - **Layout**: how the run lays the station out, the same for production, ships and both in one plan. Your last choice is the default for every next station, in the panel and in the map dialog, until you choose another one. It is kept in the savegame; a new game starts with **Cube**.
     - **Cube** (the default): a square base, the station as close to a cube as its modules and docks allow. It takes extra-large habitats and storage where they fit, which usually makes the station faster to build, on a larger plot.
     - **Compact**: a base chosen for a small plot, up to 2.5 times as long as wide. For a new station it also tries the base of **Cube** when that may need less, and keeps the smaller plot. In both, a station whose trade needs up to six pier docks takes short piers with one approach lane if its module race has one (of the game's own the Argon 1-Dock Short Pier), you own a connection structure with six arms, and the station has at most one build module for XL ships. It keeps to them up to twelve.
     - **Fewer connectors**: modules snap directly onto each other, connection modules stand only where nothing else holds. When you extend a station, its modules stay where they are and the new ones go onto its free connections, whichever layout it was built with. A station without a free connection (as one from a plan that holds only a list of modules, all at one point) needs one of the other two. That saves most of them, but the calculation takes longer (a minute or more for a large station). A plan with extra-large modules is calculated a second time without them when that is likely to save connection modules, unless you unticked a module: they stay only when that saves connection modules or, with as many of these, plot. The plan without them can need a dock area or pier more or less. The plot can be larger, and few connections stay free, so a later upgrade can need a few connection modules. The docks are laid out with the modules, so the room around the station is not checked beforehand: all of them find a place, or the run stops.

     A station you extend keeps its place; in **Cube** and **Compact** it grows on its shorter side first.
   - **Full production chain**: every intermediate ware down to raw resources and energy.
   - **Workforce**: habitats for the workforce of the planned modules, and the race of that workforce, which sets what it eats. The list holds the races of your habitat blueprints. On an existing station it starts unticked while the station has no habitat.
   - **Self-sufficient workforce**: with **Full production chain** and **Workforce**, the food and medicine of that workforce too.
   - **Storage, hours**: how many hours of each ware's flow the storage holds, 1 to 24. It starts at the option **Storage hours** and changes this plan only. Each ware gets one module of the smallest size that holds it, several only of the largest size, beside them extra-large ones that are filled well. On an existing station the storage it has to spare is filled first, and only the rest gets new modules.
3. **Docking** has one slider for dock areas and one for piers, from what the station has up to what the planned trade needs. Both start at the top; a lowered one scales along when the target changes, and back at the top it follows the need again, unless the room around the station cuts both sliders. On an existing station they show without a target too, sized for the station's own trade; a small station with one short pier is offered up to three, more with a larger trade. The faces around the station take only so many: once the panel has checked them (a moment after a change, a few seconds on a very large station), a slider stops at what fits, and a line under the sliders tells how many fit of what the trade needs. While that check runs, a bar above the buttons shows its progress and **Place modules** waits for it.
4. Check the preview, one list under the number of modules to add, their build cost and their build time. The cost is what the build wares cost at the station's buy prices, and a minimum: the connection modules come with the layout, and equipment and a plot licence are not in it. The build time is a minimum too: a station builds one module after the other, every connection module adds a minute or two, and missing wares or a builder ship with fewer than about 30 drones make it longer. The list holds the warnings first, then the modules, the workforce and trade, the sector's sunlight where solar modules or the full production chain depend on it, the wares that are bought or mined, and each ware's net per hour. On an existing station a line under the modules names the shortfalls the plan covers: wares the station makes that run short (under **Full production chain** also the wares it uses) and missing housing.
5. A production module planned for anything but a target (an intermediate ware, the habitats' food, a shortfall, a ware your ships use) has a box in the planned modules, ticked. Untick it when the station should buy that ware instead: the module is not built, its row stays with the count it would take, and the plan is made again around the bought ware, its storage and docks included. The modules that only fed it go with it. The modules of the targets themselves have no box; their sliders set them.

![The Production tab: two Hull Part Production modules with the full production chain and the workforce, with the least build cost and build time above the planned modules](docs/images/panel_target.png)

![The list of layouts with the tooltip of **Compact**](docs/images/panel_layouts.png)

![The same twenty Claytronics modules with their production chain and workforce in the three layouts: plot, modules, connection modules and the time of the calculation](docs/images/layouts_claytronics20.jpg)

![The same target with Graphene Production unticked: its row stays, the station buys 320 Graphene per hour, and one habitat less is planned](docs/images/panel_buy.png)

![An existing claytronics station: its target starts at the station's own count, the docks show what it has, and the plan covers its shortfalls](docs/images/panel_existing.png)

![A fabrication bay for S and M ships at its full capacity: its trade needs 23 piers, the room around the station takes 19, the pier slider stops there, and the line under the sliders says so](docs/images/panel_docks.png)

![The same yard while the room around the station is checked: the bar above the buttons shows the check's progress, **Place modules** waits for it, and the pier slider still shows the trade's full 23](docs/images/panel_room_check.png)

### Ships

Pick a build module from your blueprints, a fabrication bay or a maintenance bay, in **Add a module...**. Every build module kind the station has or you added gets a slider of its count, starting at what the station has; an added kind released at 0 is removed.

- Under a fabrication bay, one slider per ship size it builds sets the **ships per hour**, up to what those bays can build. It starts at that top, the bays' full capacity: lower it to the ships you expect to sell. An existing yard's bays start there too, so its first plan sizes docks and storage for full capacity. Sizes that share a bay share its time, so lowering one raises the other's top.
- Under a maintenance bay, one slider per ship size sets the **resupplies per hour** (restocking a ship's ammunition and units). It starts at a tenth of what the bays manage.
- **now** on a slider is what the station's bays are working on at the moment, per hour.

Ships are planned with the game's High loadout, which sets their build time and wares; a bay builds one ship per production line at a time. The plan adds the wares those ships and resupplies use, their production chain under **Full production chain**, and the storage and docks for that flow. The options, the special modules and the Docking sliders are the ones of the Production tab.

![The Ships tab: an S/M Ship Fabrication Bay at 10 S and 5 M ships per hour, and an L Ship Maintenance Bay](docs/images/panel_ships.png)

### Special modules

Both tabs have this row. It works with **Full production chain** only and is greyed out without it. Special modules (Scrap Processors) are fed by tugs rather than by trade. Pick one in **Add a module...**: its slider sets how many the station has, from its own count up to 10 more, and shows the module's output per hour; released at the station's count it is removed. On an existing station the sliders start with the modules it has.

Their scrap metal feeds the scrap recycling modules that make your target wares and your ships' wares; only the rest comes from regular production modules, and a surplus is sold. Tugs bring the raw scrap straight to them, so it adds no docks, piers or storage.

![One Scrap Processor feeding four Scrap Recyclers that make the whole Claytronics target, the Hull Parts surplus sold](docs/images/panel_special.png)

### Place modules

1. Press **Place modules**. The run first finds a layout. When a pier or dock area finds no room within the plot limit (20 km, more with the option **Largest plot** or on a larger plot), the panel says how many and asks whether to **Continue** without them; the result line counts the docks left out. Where the plot costs money, it then shows the plot size it needs and the licence price, and places nothing until you press **Buy licence**; **Cancel** ends the run at either question. A layout with **Fewer connectors** that needs a much larger plot than usual asks before it goes on, too.

![The question when modules find no room: 26 of 42 docks, piers and build modules, the build modules named](docs/images/panel_question.png)

![A run waiting for the plot licence](docs/images/panel_licence.png)

2. The run places the modules one after another, in stages from the bottom up: the station works after its first stage and every stage adds output, its storage and production chain from energy up, the final product last, then the dock areas and piers its trade needs. A new station opens its first stage with one pier and one dock area and grows from that pier (with **Fewer connectors** the few modules they hang on come before them); habitats and the modules that only feed them come after 30 % of the stages, spread evenly over the rest. The panel shows the progress and the stage, and **Stop** halts the run after the current module. Changing the plan by hand stops the run too, and closing the build menu ends it. The list of saved construction plans is off until the run ends. The menu's lists are rebuilt once when the run ends, not after every module.

![A run in progress](docs/images/panel_running.png)

![The build menu during a run: the new modules appear on the station one by one](docs/images/build_menu_run.png)

3. If the game's editor still refuses a module after a few retries, the run removes every module it placed and starts the placement over, once. A second refusal removes everything again.

   A layout that does not work out is never swapped for another one: the run stops with nothing placed, the panel stays open, gives the reason and names the layouts you can try instead. **Cube** and **Compact** need a connection structure with six arms among your blueprints; **Fewer connectors** does not. An upgrade without one goes on at the free connections of the station.
![A run that placed nothing: the reason and the other layouts to try above the target](docs/images/panel_other_layouts.png)

4. When the run ends the panel folds to its result and says what is left to do: check the plan, change what you like by hand, and press **Confirm module changes** as usual. After a **Stop** the modules placed so far stay in the plan. **Fit plot** fits the plot to the planned modules, so a plot the run grew is not paid larger than needed. **Reset** starts the target over from what the station has. While a plot's licence is still due (a new plot before its run, or after a **Module list** run, which grows the plot without asking), the panel shows it as an additional licence fee, on top of what was paid, with its own **Buy licence**.

![A finished run: 193 modules placed, the plan waiting for Confirm module changes](docs/images/build_menu_done.png)

### From the map

Right-click empty space in a sector on the map and choose **Plan a station here**.

![The map's context menu on empty space](docs/images/map_context_menu.png)

The dialog has the same **Production** and **Ships** tabs, plus **Module loadout** (the loadout of the new modules). Its **Docking** sliders stop at the room around the station, as in the build menu, so the counts it shows are the ones the run builds; **Create new plot** waits while that room is checked, with the bar above it.

![The map dialog for a new station](docs/images/map_dialog.png)

**Create new plot** closes the dialog and puts the game's own plot box on your cursor, as the Plots tab's **Create plot** does: the box turns red where a plot may not go, and a left click reserves it. A right click or Escape before that click cancels the plan.

![The plot box on the cursor after Create new plot](docs/images/map_plot_placement.png)

The build menu then opens and the run starts. The plot starts at 1 km and grows with the modules, and the run leaves it on whole kilometres; **Confirm module changes** stays your click.

### Module list

The manual route: **Add** puts a row in the list, with the category of the row above; pick its category and a module from your blueprints and type the count, 1 to 99. Repeat for every module type; a row's X removes it, **Clear** empties the list.

![The Module list tab with two production modules, two storage modules, a habitat and a dock area](docs/images/panel_bill.png)

**Place modules** places the modules on the station's free connections, nearest to the centre first, docks, piers, build and defence modules on outward connections. A connection module in the list is not placed as such: it is the connector the run inserts when a module finds no free connection, up to six per module, whatever its count.

## Options

In the game's Extension Options, the Station Architect page has five settings:

![The Station Architect page in the Extension Options](docs/images/options_page.png)

- **Count research resources as station consumption** (off by default): the game reports the resources of a research in progress as an hourly consumption of the station, the whole amount over the research time, so a short research with a large bill reads as millions per hour. Off, a plan leaves them out as the one-time need they are. On, a plan covers them with production modules.
- **Trade through piers** (70 % by default, 50 to 95 %): the share of a station's trade planned for L and XL ships at piers; S and M ships at dock areas carry the rest. A higher share plans more piers and fewer dock areas. Where not all piers find room, the dock areas are cut in the same proportion.
- **Largest plot** (20 km by default, up to 40 km): how far a run may grow the plot along each axis. The plot sliders of the game stop at 20 km, the game itself does not. Above that a station can hold more modules, its plot costs more, and it can reach over what stands around it: the game checks the neighbours only while you place the plot, not when it grows. At 20 km the limit of the game counts, or that of a mod that raises it. A plot that is larger already keeps its size; the game's own plot sliders still end at 20 km, use them only to make it smaller.
- **Storage hours** (4 by default, 1 to 24): how many hours of each ware's flow the storage of a new plan holds. The slider in the panel changes it for one plan.
- **Debug Level** (None, Debug, Trace) for the game log.

## Videos

- [Intro video](https://www.youtube.com/watch?v=I0ORUjMGBjQ)
- [Star Wars Interworlds](https://www.youtube.com/watch?v=irCsdFh7BkQ)

## Credits

- Author: Chem O`Dun, on [Nexus Mods](https://next.nexusmods.com/profile/ChemODun/mods?gameId=2659) and [Steam Workshop](https://steamcommunity.com/id/chemodun/myworkshopfiles/?appid=392160)
- *"X4: Foundations"* is a trademark of [Egosoft](https://www.egosoft.com).

## Acknowledgements

- [EGOSOFT](https://www.egosoft.com) for the X series.
- [SirNukes](https://next.nexusmods.com/profile/sirnukes?gameId=2659) for the Mod Support APIs that power the UI hooks.

## Changelog

### [2.51] - 2027-01-??

- Added
  - **Fewer connectors** also for a station you extend: new modules go onto its free connections
- Changed
  - **Fewer connectors** is faster: the search starts while the plan is shown, and a slightly changed plan of a new station starts from the last layout
- Fixed
  - **Module list** with nothing but connection modules: **Place modules** is greyed out and says why

### [2.50] - 2026-12-29

- Added
  - Layout **Fewer connectors** for new stations: modules snap directly onto each other
  - Works on the native Linux version of the game, 8.00 too
  - The panel shows the least a plan costs and how long it takes to build before anything is placed, and the sunlight it reckons with
- Changed
  - Extra-large habitats and storage (as the Argon Housing Spire) are planned too when they are filled well and not oversized; **Fewer connectors** keeps them only when they save connection modules or plot
  - Of habitats or storage modules that hold the same, one that takes more than twice the space of the smallest is no longer taken: far smaller plots with some total conversions
  - **Compact** also tries the base of **Cube** for a new station and keeps the smaller plot
  - The layout is chosen in the panel and the map dialog, no longer in the options
  - When a layout does not work out, the panel stays open, gives the reason and names the other layouts to try
  - The result of a run says what is left to do, and the panel says why the button is off
  - Picking a ware or a module adds it at once
  - Warnings, modules and balance are one list with the number of planned modules, warnings first
  - Raw resources are listed as bought or mined, no longer as warnings
  - Every setting and each layout has a short tooltip
  - New names: **Production** (was Wares), **Module list** (Bill), **Place modules** (Run), **Fit plot** (Optimize plot), **Module race** (Modules race), **Full production chain** (Full cycle)
  - Folding the panel keeps unfinished targets
  - Needs Extra UI API 1.08 or higher
  - "Keep storage hours for later stations" is now the option **Storage hours**
  - Layout **Small plot** is now called **Compact**
  - Translations of all languages brought in line with the new texts, the heading **Docking** included
- Removed
  - Layout **Long**: **Cube** and **Compact** need less plot; where it was chosen, **Cube** takes its place
- Fixed
  - The list of planned modules was missing on small screens
  - A ship fabrication or maintenance bay without room was counted among the docks and piers: the question names it now
  - With several targets the panel could reach past the bottom of the screen, its buttons with it
  - Ship bays for S and M ships whose body reaches back over their own connector were left out of a Cube (SW Interworlds)
  - A module too large for the chosen base (the energy asteroids of a mining mod) made the plot of a new station several times larger: a wider base is tried first

### [2.00] - 2026-12-28

- Added
  - Option "Station shape": **Cube** (new default), **Small plot** or **Long** (the shape until now)
  - Option "Trade through piers": the share of the trade planned for piers, the rest goes to dock areas
  - Option "Largest plot": a run may grow the plot past the 20 km limit, up to 40 km
- Changed
  - Stations are close to a cube and need a smaller plot
  - The layout is calculated much faster, the larger the station, the more noticeable
  - Small stations take short piers where their race has one
  - A run leaves the plot on whole kilometres from the station, where the plot limit and the licence allow it
  - Where not all piers find room, the dock areas are cut in the same proportion
  - Options Helper 1.30 or higher is required
  - A station fills its lower floors before it grows higher
  - The search for places for piers and dock areas is faster on stations with connection structures of several races
  - The game stutters less while the layout of a large station is calculated
  - No saved construction plan can be loaded while a run is on
  - A target far past the 20 km plot limit is reported much earlier, before the whole layout is calculated
  - The plot limit is read from the game, so a mod that raises it is followed
- Fixed
  - The panel no longer covers the open **Load Plan** list, nor the loadout list of a module
  - A new station with only a wide pier (approach lanes on three sides), or with no pier at all, could end with nothing placed
  - Modules of an upgrade could reach into the station's pier
  - A large upgrade with many habitats could grow past the 20 km plot limit and end with nothing placed
  - Some upgrades of stations built by hand ended with nothing placed
  - On a plot already 20 km long on one side, docks offered for a station near its edge could end with nothing placed
  - A station of 20 km with a pier reaching out of its plot could not be extended, nothing was placed
  - A station with a plot larger than 20 km could not be extended, nothing was placed
  - The plot size pages of the build menu and the map closed with an error on a station with a plot larger than 20 km
  - A plot whose sides are not whole kilometres from the station grew by up to a kilometre although nothing reached past it
  - The progress bar could fall back while the layout of an upgrade was calculated
  - A new station kept a plot up to a kilometre per side larger than it needs
  - An upgrade built as a block of its own beside the station got a pier that was not planned
  - The licence for a new station covered the whole plot reserved for it, also the part the run gives back at its end

### [1.44] - 2026-12-21

- Added
  - **Docking** sliders stop at the piers and dock areas the room around the station takes, and a line says how many fit of what the trade needs; a bar above the buttons shows that check, and **Run** waits for it
  - The map dialog for a new station checks that room too, so its **Docking** sliders show the counts the run builds, and its OK waits for the check
- Changed
  - Fewer connection structures: a module takes a place one connection structure away first, a longer chain only where the short one would make the station taller
  - A new station is laid out long enough for its longest module to lie flat beside the root column
  - An upgrade fills the station's spare storage before it plans new storage modules
  - A station with far more docks than fit packs several times faster
- Fixed
  - An upgrade planned storage the station already had
  - A ware the station needs only a trickle of got no production module at all when a far faster modded module was among the blueprints
  - An upgrade could leave piers and dock areas out: no connection structure to hang them on, or approach lanes that crossed the station
  - A run could ask for a plot licence one kilometre larger than the layout needs

### [1.43] - 2026-12-20

- Added
  - The panel stays collapsed while Station Build Order changes a build order
  - Works on the native Linux version of the game, 9.00
- Changed
  - The game's Protected UI Mode no longer has to be off
  - Needs Extra UI API 1.07 or higher

### [1.42] - 2026-12-05

- Added
  - Option **Count research resources as station consumption**, off by default
  - The game log's Debug level shows the panel's plan size, shortfalls and research use
- Fixed
  - A research in progress made the Wares tab plan thousands of modules

### [1.41] - 2026-11-15

- Changed
  - Depends on Extra UI API instead of Extra Data API

### [1.40] - 2026-11-12

- Added
  - The panel says when a run stopped on an error, with the detail in the game log
  - When a pier or dock area finds no room within the plot limit, the panel asks whether to continue without it instead of stopping; the result line counts the docks left out
  - The plot questions come one at a time: the docks without room first, then the licence
- Changed
  - The pack stops at the first layout shape with nothing failed: about half the pack time on large plans
  - The pack itself runs about twice as fast on large plans and keeps the game at a playable frame rate while it runs
  - Piers of one kind are placed flush in pairs, so a row of piers takes less room
  - In a full cycle the ship build modules come right after the storage their wares need
  - The Bill tab has one Run / Stop button
  - The grid packs every module on one block: fewer connection structures, a smaller plan box, every floor filled before a higher one
  - Piers and dock areas are placed with the block, on a row under it, side by side with their approach lanes clear; the sides take over when the bottom is full: a faster pack and a smaller plot
- Fixed
  - A build module larger than the station's first pier could take the pier's place under the centre; the pier was placed there anyway, the editor refused the overlap and the run fell back to the coarse grid
  - Large modules could be left without a grid place and go to the editor's own search far from the block
  - A connection structure with diagonal arms was taken as a grid cross and the run stopped before placing anything
  - The pack progress started a new layout shape at the previous shape's count

### [1.30] - 2026-11-10

- Added
  - Production modules planned for anything but a target can be unticked in the planned modules; their ware is bought instead
  - **Keep storage hours for later stations** saves the storage hours for the next plans
- Changed
  - A station without connection structures is upgraded on the grid too: from its free connections, or beside it when they have no room
  - The plot grown for a plan goes back to its earlier size when the plan is cancelled, left unconfirmed at closing, or no longer needs it at the next run; a paid plot is kept
  - The licence still due after a run is shown as an additional fee
  - Habitats and the modules that only feed them come earlier in a run
- Fixed
  - **Modules race** and **Workforce race** listed only the races you have met, so your modules of another race could not be picked
  - An upgrade beside a pier whose approach lanes point up refused its new docks as past the plot limit, and planned slowly
  - Planning could run on for hours when approach lanes covered all the space above the station
  - An upgrade could plan new modules and connection structures against the approach lanes of the station's docks, where the game refuses them
  - On game version 8.00 the build menu kept showing the old plot box after the plot grew or shrank

### [1.21] - 2026-11-09

- Added
  - Tested with Star Wars Interworlds and adapted to work with it
- Fixed
  - **Workforce race** and **Modules race** could start on a race you have not met, an empty choice in the list
  - Star Wars Interworlds habitats without a maker race could never be picked
  - A large workforce could plan a station-sized habitat of a total conversion and stall the run
  - When a layout was packed again on the 400 m cell, the panel folded to its title and showed no progress of that second pass
  - Modules whose body reaches back past the connection they hang by were built inside other modules
  - A cross too small for a module stacked those modules into a tower beside the station
  - A module was refused while the mouse cursor rested over the spot it was placed at

### [1.20] - 2026-11-08

- Added
  - **Ships** tab: build modules sized by ships per hour and resupplies per hour
  - **Docking** section: dock area and pier count sliders
  - A warning names a producer that will mostly idle
  - A ware made by several kinds of module is listed once per kind, as "Ware / Module"
- Changed
  - The Target tab is now the **Wares** tab, in the map dialog too
  - Modules are placed in turns from the bottom up: the station works from its first turn, a new station grows from its first pier, every turn ends with the docks its trade needs, habitats come in the later turns
  - Denser layouts on a finer grid, found faster; a layout the editor refuses is packed again on the coarse one
  - A module the editor refuses on touching faces is placed when nothing overlaps it; one it keeps refusing restarts the placement once, without slowing the rest of the run
  - Storage per ware: the smallest module size that holds it
  - Ship builds, their supply chain and build times follow the ships per hour and each hull's High loadout, not the bays' full capacity
  - Special resource modules only with **Full cycle**; their scrap metal feeds the ships' wares too
  - An existing station without a target gets the docks its own trade needs
  - Spare output of producers the station feeds itself counts as neither trade nor storage; a producer or habitat far above its need gives way to a smaller owned one
  - A ware target counts its kind of module, no longer modules of net output
  - The panel plans faster on large stations, and the progress line shows the turn on the grid layout too
- Fixed
  - Game 8.00: piers and dock areas never hung under a connection structure
  - Expanding the panel kept the earlier target instead of reading the station's plan again
  - Ware balance values cut off by the scroll bar
  - Very high-output modules (modded mining modules) feeding the production chain brought dozens of piers, dock areas and storages
  - An upgrade planned new habitats for workers the station's habitats had room for
  - Docks and piers with no room within the 20 km plot failed after everything else was placed
  - Connection structures could take the wrong race: an upgrade lost its grid layout, a new station followed its storages
  - A layout that fitted the plot's size but not its faces asked for a plot licence for a kilometre more

### [1.10] - 2026-10-30

- Added
  - **Special resource modules** on the Target tab: Scrap Processors whose scrap metal feeds the target wares
- Fixed
  - Raw scrap added docks, piers and storage to the plan

### [1.00] - 2026-10-28

- Added
  - Initial version
