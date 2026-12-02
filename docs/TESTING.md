# Regression testing

A fixed routine to run after each batch of fixes and before every release. It shows whether a change made anything else worse, and it produces the screenshots and numbers for the Nexus page.

## The clean profile

MO2 profile **`RT Clean`** (`C:\GTS\profiles\RT Clean`, created 2026-11-28) runs the game with only:

- Starfield Script Extender (SFSE)
- Address Library for SFSE Plugins
- Streamline 2.14.16 (RT)
- Starfield RT (Dev)
- the Shattered Space and Terran Armada DLCs

Its display and DLSS settings are a copy of `okok`'s (`StarfieldPrefs.ini`). Its `StarfieldCustom.ini` has only MO2's own lines: none of okok's shadow, bloom or terrain tweaks. It has its own saves folder: a copy of okok's saves as of 2026-11-28.

What it's for:

- **Confirm a bug here before fixing it.** If a problem only shows in `okok` (288 mods, including Rabbit's Real Lights, the Neon overhauls, Luma HDR and Upscaling Fix 2), it's a compatibility issue, not an RT bug. Note it, and treat it separately.
- **Screenshots and performance numbers for the Nexus page** come from this profile, because it's what most users will have.

The first time you load a save there, the game warns about missing content (the saves came from the modded profile). Choose to continue, then make the new spot saves below. Only use those from then on.

## The spots

Saves 180-189 in `RT Clean` (made 2026-11-28) are RT01-RT10 in order. Make one save at each spot in `RT Clean`, named `RT01` to `RT10`, at the time of day shown. Always stand in the same place and face the same way, so screenshots line up from one version to the next.

| Save | Where | Time | What to look at |
|---|---|---|---|
| RT01 | Neon, the Ebbside walkway with smoke | night | Thin-glass reflections under smoke, glow screens, noise |
| RT02 | Neon, Ryujin Tower lobby | any | Glossy floor reflections, lamps, the marketing shot |
| RT03 | New Atlantis, MAST plaza or Trident pillars | day | Sun shadows, curved-pillar reflections, distant building shadows |
| RT04 | New Atlantis, outdoors with a long view | day | Distant shadows and LOD rings, trees and leaves, performance outdoors |
| RT05 | Jemison, MAST Defense office floor | night | Random dark patches on the floor (blocker 10) |
| RT06 | Jemison tram, riding | night | Tram brightness (blocker 11) |
| RT07 | The atrium with the tree | night | Tree glow (0.5.154), plant reflections (0.5.152) |
| RT08 | The room with the roof-lattice wall panel | night | Shadow lines shifting as you strafe (open) |
| RT09 | The Lodge, ground floor | any | Interior lamps, lamp shadows, GI in a room |
| RT10 | Any planet surface, open terrain | day | Long sun shadows, foliage alpha test, sky |

## The routine (about 15 minutes)

At each spot:

1. Start the game, load the save and wait 10 seconds for RT to fade in. Restarting the game for each spot is fine (Starfield gets unreliable after many loads): since 0.5.157 each run's log is kept in `SFSE\Logs\Starfield RT Logs\`. Go through the spots in order, so the logs line up with RT01-RT10.
2. Take a screenshot with RT on.
3. Press **F8** (RT off) and take a screenshot. Press F8 again.
4. Strafe left and right for 3 seconds. Note anything that pops, crawls or shifts.
5. At RT01, RT03 and RT04, stand still for 15 seconds, so the log gets a `PERF` line for the spot.

Save the screenshots as `<version>\RT01-on.png`, `RT01-off.png` and so on, in a folder such as `Pictures\Starfield RT Tests\`. After the run, tell the developer which spots looked different from the previous version. The developer reads the PERF lines from the log.

For a release run, also do the routine once at High and once at Ultra (Gameplay Options > Starfield RT > Ray Tracing Quality), with Frame Generation off.

## The soak run (0.5.205)

For the 0.6.0 gate: an hour of normal play on Ultra with the soak monitor on (`[Soak] bSoakMonitor=1`, the default in the dev ini).

1. Play normally: Neon, New Atlantis, outdoors, a few save/loads, fast travel, menus, photo mode, a screenshot, alt-tab. Half the time with Frame Generation on, half off.
2. Stand still or walk slowly for a few seconds now and then, in places with lots of shadows: the pop watcher only judges frames where the screen holds still.
3. Whenever you see something wrong (a pop, a flicker, a character shadow freaking out, a shadow from nothing), press **Alt+Numpad .** right away. Say what it was afterwards, with the time if you can.
4. Afterwards, from the source folder: `py -3 tools\soak_report.py`. It reads the newest soak log and writes `Soak Report <time>.md` and `.html` next to it in `SFSE\Logs\Starfield RT Logs\`. Send the report path (and the soak log, if asked).

## Record

Add a line after each run.

| Date | Version | Profile | Result |
|---|---|---|---|
| 2026-11-29 | 0.5.203 | RT Clean, Ultra, FG on | Audit H1 (GPU completion markers): game runs fine, no hang; two logged ring waits |
| 2026-11-29 | 0.5.202 | RT Clean, Ultra | Audit fixes H2, M3, H3: no hang; RR resumes after loads, menus and FG switches; TLAS lower |
| 2026-11-29 | 0.5.199 | RT Clean, Ultra, The Eye | Ceiling noise and floor shadows better (invisible family-12 box, material 17, now ignored) |
| 2026-11-29 | 0.5.198 | RT Clean, Ultra | Rug sheen fixed (boosts fade out on rough surfaces) |
| 2026-11-29 | 0.5.197 | RT Clean, Ultra | Character shadow blobs on empty floors fixed (stable detail for character copies). New: a dark rug too reflective |
| 2026-11-29 | 0.5.195 | RT Clean, Ultra, Cydonia + Neon | Cydonia hangar: lamps at reflection hits 50% + probe cap look fine for now (tune later). Neon billboard reflection: correct after all |
| 2026-11-29 | 0.5.189 | RT Clean, Ultra, Cydonia | Floor line (0.5.188) fixed; bar-front reflections a little better (0.5.189); new: bright square in a glass railing moving with the camera |
| 2026-11-29 | 0.5.187 | RT Clean, Ultra, Akila | Path shadow and puddle "cylinder" fixed. GPU hang right after taking a screenshot (DLSS mode switch, FG signature) |
| 2026-11-29 | 0.5.184 | RT Clean, Ultra | Walk-through after the stable-detail change: flickering and pop-ins clearly better, not completely gone |
| 2026-11-29 | 0.5.179 | RT Clean, Ultra | RT08: lattice shadow lines on the panel steady (0.5.178 depth start); the spotlight flash on the panel is barely noticeable (0.5.179 shell rule). Parked as good enough |
| 2026-11-29 | 0.5.173 | RT Clean, Ultra | RT03 sun steady under the roof and RT07 ceiling shadows steady (fixed: shadow rays skipped blockers in front of a pass-through hit). Distant New Atlantis buildings flicker less |
| 2026-11-28 | 0.5.157 | RT Clean, Ultra, FG on | Pink reflections after F8 at RT03, 04, 06, 07, 08 (cause: alt-tab/screenshot resize; fixed in 0.5.158). RT03 sun too bright. RT05 shapes in the floor reflections (blocker 10). RT07 ceiling shadows flash. RT08 panel shadows still shift, so it's an RT bug, not a mod conflict. RT01, 02, 09, 10 fine. Rendered fps with RT on / off: RT01 48-72 / ~141, RT03 26-41 / 57-86, RT04 41-48 / 59-94. Plugin GPU on Ultra: GI 4-9 ms, sun shadow rays 4-8 ms outdoors, reflections 3.5-4 ms |
