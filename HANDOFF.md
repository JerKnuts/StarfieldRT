# Handoff

The single page a new developer or AI assistant reads first to pick up this project. **Keep it current:** update "Current state" and "Next steps" with every version bump (AGENTS.md requires it).

_Last updated: 2026-11-29, version 0.5.199._

## What this is

Starfield RT is an SFSE plugin that ray-traces sun shadows, reflections, thin glass, lamps and GI in Starfield 1.16.244, with DLSS Ray Reconstruction. It builds its own BLAS/TLAS from the game's GPU geometry and writes its results into the game's render targets.

- How it works: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).
- The game's internals: [docs/RT_FINDINGS.md](docs/RT_FINDINGS.md).
- The roadmap: [docs/PLAN.md](docs/PLAN.md).

## How work is done

- **The owner tests in game** and reports with screenshots, probes (Numpad . writes to the log) and screen recordings in `%USERPROFILE%\Videos\Screen Recordings\`.
- **The developer** (usually an AI assistant) reads the log, diagnoses, changes code, bumps the version, builds and installs the DLL. Then the owner tests again.
- **One change, one version:** every behaviour change gets a new `0.5.C`, with a CHANGELOG entry that says what to check in game.

### Hard rules

- **Never commit or push to GitHub unless the owner says so in plain words.** Don't offer to either. The repo is public: https://github.com/JerKnuts/StarfieldRT (branch `main`, commits go straight to main).
- Follow [AGENTS.md](AGENTS.md):
  - on every bump, change `VERSION`, `set_version` in `xmake.lua`, the README heading and `CHANGELOG.md` together;
  - always rebuild, then install.
- **Install only while Starfield is closed.** The DLL is locked while the game runs. Build anyway, then install when the owner says the game is closed.
- Build from **PowerShell**, not Git Bash.
- Use `py -3` for Python. `python` and `python3` are Microsoft Store stubs that hang.

## Paths and commands

| What | Where |
|---|---|
| Project | `%USERPROFILE%\Desktop\Starfield Modding\Ray Tracing` |
| Install target (MO2 mod) | `C:\GTS\mods\Starfield RT (Dev)\SFSE\Plugins\` (DLL + ini); the esm sits at the mod root |
| Streamline 2.14.16 mod | `C:\GTS\mods\Streamline 2.14.16 (RT)`. The clean SDK copy to restore it from is in `dlls\Streamline-sdk-v2.14.16\bin\x64` (git-ignored) |
| Game folder the game runs from | `C:\GTS\Stock Game\` (MO2 Stock Game copy, not the Steam folder). Streamline loads from here |
| Game INIs (MO2 profile) | `C:\GTS\profiles\okok\` (not `Documents\My Games`) |
| Clean test profile | `C:\GTS\profiles\RT Clean` (only SFSE, Address Library, Streamline, RT and the DLCs). Routine in [docs/TESTING.md](docs/TESTING.md) |
| Plugin log | `%USERPROFILE%\Documents\My Games\Starfield\SFSE\Logs\Starfield RT.log` |
| Crash logs | `%USERPROFILE%\Documents\My Games\Starfield\SFSE\Crashlogs\` |
| Extracted game data, PIX exports | `analysis\` (5 GB, git-ignored, local only) |

Build and install:

```powershell
powershell -ExecutionPolicy Bypass -File tools\build_shaders.ps1   # only if shaders/ changed
xmake f -p windows -a x64 -m release -y
xmake -y
Copy-Item build\windows\x64\release\StarfieldRT.dll "C:\GTS\mods\Starfield RT (Dev)\SFSE\Plugins\"
Copy-Item dist\StarfieldRT.ini "C:\GTS\mods\Starfield RT (Dev)\SFSE\Plugins\"   # only if the ini changed
```

- After installing, check that the DLL's file version matches `VERSION`.
- After the next game start, grep the log for `pipeline unavailable`. It means a root signature doesn't match a shader, and that effect silently does nothing.

### Analysing a screen recording

- Serve the recordings folder locally: the Claude desktop app has a `recordings` launch config (`.claude/launch.json`, git-ignored). It is `py -3 -m http.server 8765 --bind 127.0.0.1 --directory "%USERPROFILE%/Videos/Screen Recordings"`.
- Load the video in a page, draw frames to a canvas at chosen times, and diff consecutive frames to find pops and flicker. This only works while the browser pane is visible: a hidden pane returns the first frame every time.
- Simpler: decode locally with OpenCV (`py -3`, `import cv2`). Read every frame, log mean brightness and the diff to the previous frame, and save one still per second.
- Big frame-diff spikes are often camera cuts or menus, not bugs.

## Debugging playbook

1. **Compare first.** Every effect has a toggle (key map at the top of `dist/StarfieldRT.ini`), and F8 switches everything off. Ask for screenshots or clips with each toggle, so you know which pass causes the problem before you theorise.
2. **Read the probe.** Numpad . logs:
   - the centre ray's hit (instance, mesh, family, material, flags);
   - whether it matches the depth buffer;
   - what blocks the sun ray;
   - reflection details (roughness before and after the gloss boost, weight, hit instance).

   A centre ray that hits the player's own body (t < 0.1 m, many grid mismatches) means that probe is about the body, not the surface.
3. **Rings or circles around the camera mean LOD self-hits.** Probe the ray hit before trying other theories. The RT scene always uses LOD0, while the game may draw a lower LOD.
4. **Shadows from nothing:** look for objects the game doesn't draw (phantom detector, `bPhantomDetect`), glowing cards (mask 0x10), or distant city-block LODs.
5. **GPU hangs:** the log's DRED section lists the plugin's labelled dispatches. If none of ours were running, it's the game or Streamline (Frame Generation's pacer is a known signature).

### Facts you'll need often

- **Instance masks:**
  - 0x01 solid, 0x02 glass, 0x03 glass the game also draws solid, 0x04 effects;
  - 0x08 family 7 screens, 0x10 glow cards and phantoms, 0x20 family 13 windows.
- **Ray masks:** sun shadows 0x03; reflections and GI 0x09.
- **LOD dword:** family is bits 0-4, material is bits 13-27.
- **G-buffer material type:** 2 covers both glass and plant leaves; 1 and 8 are skin and hair.
- **Reflection art controls (replace-all mode):**
  - `fReflectionGloss` (0.55) scales the roughness of non-metals;
  - `fReflectionStrength` (1.3) scales the weight;
  - vegetation is exempt from both and weighted 0.33.
- **Sun shadows** have no temporal history: they are traced at reduced resolution with a spatial denoise.
- **The TLAS** isn't frustum-culled, because reflections need what's behind the camera. The cull distance is 1500 units.

## Current state (0.5.187)

- **0.5.188 confirmed (floor line gone); 0.5.189 "a little better" on the bar front.**
- **0.5.190 confirmed: the railing glass looks better.**
- **0.5.191 result:** hangar still too bright with Numpad 5 on; right with it off, but reflections lose too much. Reflections cost 4.1 ms (unchanged).
- **0.5.194 result:** "looks fine for now", lamp brightness and cap to be tuned later.
- **0.5.197 confirmed: the character shadow blobs are fixed.**
- **0.5.199 confirmed: The Eye "looks better".**
- **0.5.199, The Eye:** Probes 21:40: reflection rays hit instance 10308 (family 12, material 17, 8 m, 1496 tris) 0.21-0.36 m out; the sun blocked by it 0.26 m above the floor; GI rays 12/15 back faces. BuildInstances: family 12 materials 1-31 -> effect (mask 0x04). Sun elevation there is -4.8 deg (orbit); if blotches remain, consider keeping the game's cascades in interior cells (min mode) rather than replacing them.
- **0.5.198 confirmed: the rug looks "much better".**
- **0.5.198, rug sheen:** probe 21:35, rug roughness 0.486 (boosted to 0.267), albedo ~0.01, weight 0.056. LoadSurface now fades the gloss and strength boosts with 1 - smoothstep(0.3, 0.5, original roughness).
- **0.5.197, character shadow blobs:** Recording `Screen Recording 2026-11-29 212909.mp4` + probes (21:28); owner: this is what character shadows freaking out looks like. `[chars]`: 202-478 candidates, 128/128 slots every frame, 1,184-13,868 mesh changes and 0-117 handovers per 600 frames. Cause: skinned candidates carried LOD entry 0's mesh, which swaps constantly, and are read back kRing frames late, so a slot skinned a stale mesh with current bones; also RecordMesh returned entry 1 for characters (RT_RIGID_LOD1) while their BLAS used entry 0. Fix: BuildInstances writes entry 1's mesh into SkinCands when AlphaTest bit 2 is set. Still open: 128 slots for up to 478 nearby characters (far ones get no shadow; handovers).
- **Neon billboard reflection: resolved, no fix needed (2026-11-29).** Probe 2 (21:21) showed floor rays blocked by billboard piece 24543 (family 0, material 772, drawn-solid glass, mask 0x03), and a later screenshot shows the billboard reflected correctly with the screen cut off at its edge. The yellow patch was the real reflection of a screen past the billboard's edge.
- **0.5.195 result (21:20):** floor reflection ray hit family 7 screen 40222 at 4.57 m; the only mask-0xF6 object along it is 40150 (family 0, material 577, flags 0x12, a glass cover) at 4.58 m, behind the screen. So no mask rule hides the billboard. 0.5.196: the [R] dump's crosshair ray (Resolve MDMP) now traces mask 0xFF and skips hit group 1, to check whether the billboard is in the TLAS (compare its distance with the depth).
- **0.5.195, Neon billboard missing from reflections:** Probe 21:15: floor reflection ray hit family 7 screen 44540 at 4.1 m through a billboard. The [R] dump now adds a mask-0xF6 trace (everything kReflectMask 0x09 leaves out) at db+112..143: instance, t, LOD dword, hit group, face, material +108 and +16 flags. Likely suspects: glowCard (glass-tagged + emission -> mask 0x10) or the family 12 phantom rule.
- **0.5.194:** owner: 25% made some scenes too dark, set 50% as the default. The 0.5.193 probe cap is still untested in game (0.5.193 was never installed: the game was running).
- **0.5.193:** owner picked 25% -> `fReflectionLocalLightScale` default 0.25 (main.cpp, Reflections.h, dist ini). Ceiling probes 20:55-20:56: hit instance 131189 at 24 m, ShadeHit 2.6 HDR with lamps / 0.035 without, game probe 0.036. Off-screen (ShadeHit) reflection radiance is now capped at 4 x probe luminance + 0.05/e, after the metal probe floor. Not applied to the glass pass (no probe there).
- **0.5.192:** Numpad 5 cycles `localLightScale` 1 / 0.5 / 0.25 / off (`rt::CycleLocalLights`). Waiting for the owner's pick to set the `fReflectionLocalLightScale` default. Open question: why our hit lamps are brighter than the game's (more lamps than the 2 shadow-tested, unshadowed fill lamps, or a brightness mismatch); a lamp probe in the hangar would tell.
- **0.5.191, hit-lamp shadows:** A Cydonia hangar: RT much brighter than the game; only Numpad 5 (game lamps at reflection/GI hits) restored the dark look. `LocalLights` now shadow-tests the strongest lamps at hits only when the game shadows them (r0.x bit 20) and steps past hit-group-3 stand-ins (closest-hit query, 3 tries). `iHitLampShadowRays` default 0 -> 2 (main.cpp + dist ini). Watch the PERF reflections cost and for over-dark reflections.
- **0.5.190, Cydonia glass railing square:** G3 probe 20:37: glass instance 48277 (family 13), reflection hits floor instance 43546 (screen colour lum ~0.3; our shading: lamps 4.3 HDR). The Glass entry now applies the ShadeCache correction (same Flags bit 20 condition as the glow memory). Recurring theme: ShadeHit's unshadowed lamps (iHitLampShadowRays 0) over-light off-screen hits; a hit-lamp shadow ray at Ultra may be the real fix.
- **0.5.189, Cydonia bar reflections:** Recording `Screen Recording 2026-11-29 203210.mp4` + 3 probes (20:32): bar front roughness 0.149 (boosted to 0.082), weight 0.05-0.08; reflection hits instances 57527/57353/57524 (family 0, materials 65/59) 0.8-1.2 m below: screen 0.065, ShadeHit 7.6-16 HDR, used 1.9-2.5 off screen (correction floored at 0.25). The shade-correction floor is now 1/64 at both the learn and the apply sites. Root cause is probably unshadowed lamps in ShadeHit (iHitLampShadowRays defaults to 0); consider 1 shadow ray at Ultra if over-bright hits keep turning up.
- **0.5.188, Cydonia floor line, waiting for the in-game test.** Lamp probes 20:27: spot lamp (5.9 m, cos(axis) 0.98) blocked 0.17-0.40 m out by instance 142625 (hit group 3, family 6, material 28408; GI rays hit it 0.08-0.33 m out). `LampShadowHit` now skips every hit-group-3 hit (any face); both GI loops skip group-3 hits within 1.5 m. The sun keeps the back-face-only rule. The probe printed no PROBE sun/primary lines indoors there (no sun pass?).
- **0.5.186 + 0.5.187 confirmed in game (2026-11-29):** the Akila path shadow and the puddle "cylinder" are fixed.
- **Crash on 0.5.187 (20:24, GPU hang) right after a screenshot:** DRED shows only DLSS-G's pacer list and an internal DXGI list unfinished (none of ours), page fault at VA 0. At 20:24:06 DLSS went to mode 0 on viewport 0 and every RT buffer was reallocated at 2560x1440; at 20:24:07 the scene went to "loading" (1908 records settling); hang at 20:24:13. Same signature as the 0.5.81 hang (DLSS mode switch with Frame Generation). Not yet reproduced; asked the owner how the screenshot was taken and whether it repeats, and with FG off.
- **0.5.187:** reflection and GI screen reuse (PrevFrame lookup) accept hit-group-3 hits (ground tiles, giant blocks) within 10% + 2 m instead of 3% + 10 cm, for the Akila puddle's bright "cylinder". Off-screen tile hits still get ShadeHit. Waiting for the in-game test together with 0.5.186.

- **0.5.186, ground tiles (Akila), waiting for the in-game test.** Probes 20:06 and 20:07: outdoor ground in the TLAS is only coarse landscape tiles (mesh record +32 = 864 indices, +44 = 146 vertices, identity rotation, 16 or 32 m; materials vary). The drawn near terrain matches no record (camera ray hit the tile 1.25 m in front of depth on a path, 4 m behind it at a puddle). BuildInstances tags these tiles `terrain` -> hit group 3, so TraceSun passes their back faces (giant rule) and `LampShadowHit` now passes group-3 back faces too. Open: reflection rays still hit the coarse tiles' front faces (the bright "cylinder" in an Akila puddle: instance 20484 hit 0.9 m above the water, our shading HDR 8.6 vs the game's 0.1). Options: drop ground tiles from reflection rays near the start, or fall back to the game's reflection when the hit is a ground tile that disagrees with the screen.

- **0.5.185, character-shadow event log, collected opportunistically:** the glitch is too rare for a dedicated run. The owner presses Alt+Numpad . whenever it happens during normal play; search the archived logs (`SFSE\Logs\Starfield RT Logs\`) for `[mark]` and `[chars]`.
- Details: `UpdateSkinned` (Blas.cpp) records slot events with `NoteChar` into `g_charEvents` (20 s, 2000 max): gains, handovers (stale slot reused), drops (stale), mesh changes for the same instance, unusable meshes, allocation failures, and the over-the-slot-limit count when it changes. Alt+Numpad . sets `g_charMarkRequested`; the next UpdateSkinned logs the last 8 s plus the active slots (`[mark]`). `[chars]` sums every 600 frames. Next: read the marks against the owner's descriptions and fix the slot logic (likely suspects: candidates are kRing frames old, the 30-frame stale window, the slot limit, the player/T-pose tagging in BuildInstances).

- **0.5.183 census result (log 19:40-19:44):** per 600 frames within 150 m: family 0 about 1,500-2,900 down and up, family 3 up to ~3,000 (now harmless), family 7 ~100-500, family 12 and 13 up to ~45; 0 reloaded. So LOD entry 0 swaps everywhere.
- **0.5.184 tested (2026-11-29):** "flickering and pop-ins are definitely better, not completely fixed". Remaining pops could be TLAS membership changes (MinAngle size cull, CullDistance) or BLAS rebuilds; not yet measured.
- **0.5.184, rigid objects on LOD entry 1:** `rt::RigidLod1()` (default on, Alt+Numpad 1 toggles) reaches BuildInstances (AlphaTest bit 2) and every ray pass in the same frame: sun AlphaFlags bit 9, reflection Flags bit 21 (set in PushConstants), probe ProbeFlags bit 0. `RecordMesh()` uses the `RT_RIGID_LOD1` macro each includer defines from its own constants. Next sweep: character shadows (skin slots), with an always-on event ring and a "mark" key that dumps the last seconds.

- **0.5.182 confirmed:** the probed tree no longer pops. The owner reports many other popping objects and wants bigger sweeps, not one object at a time.
- **0.5.183, detail-swap census, waiting for a walk-through.** BuildInstances keeps each record's last LOD entry 0 and entry 1 (`LodPrev`, u5, 8 B x 2^19, `g_tlas.lodPrev`) and counts entry-0 changes for rigid records within 150 m (same entry 1 = same object): down (to one of entries 1-3), up, reloaded (another mesh at the same level), per family 0-15, at Counter + 3264 (192 B), read back at readback + 256 (readback slots are now 512 B). `[lodswap]` logs the sums every 600 frames. Next: per family, choose a fix: entry 1 like vegetation (0.5.182), or keep the old BLAS through reloads.

- **0.5.182, vegetation on LOD entry 1, waiting for the in-game test.** Owner: game shadows (Numpad 3) don't pop, RT tree shadows pop as you move (also with soft shadows off and with Alt+Numpad 3). LOD entry 0 switches full <-> entry-1 mesh as the game streams; entry 1 is stable. `RecordMesh()` in AlphaTest.hlsli (family 3 -> entry 1 mesh at +24, else entry 0 at +4) replaces every hit-mesh lookup (AlphaValue, ShadeHit/HitAlbedo meshB, glass meshB, probe), and BuildInstances applies the same rule inline. No new bindings. The BLAS scan covers every mesh record, so entry-1 meshes have BLASes. If trunks (family 0) still pop, consider the same rule for objects whose entry 0 equals one of entries 1-3 at times (needs a stable choice the shaders can recompute).

- **0.5.181 reverts 0.5.180.** The reflection root signature (Reflections.cpp `CreatePipeline`) is at the 64-DWORD limit: 27 root constants + 18 root descriptors x 2 + 1 table = 64. 0.5.180's extra root UAV made it 66, so CreateRootSignature failed and reflections, GI, lamps and glass were all "pipeline unavailable". Any new root parameter there first needs the 27 constants moved into an upload-ring CBV (PushConstants, plus the 4 single-dword updates of c.flags at dword 7). The owner also saw tree shadows still shifting with 0.5.180's sun side working, so LOD fallback isn't the whole tree story. Next: tree shadows with soft shadows off (Numpad /): the soft-ray pattern (InterleavedGradientNoise on screen pixels) is screen-anchored and slides over leaf shadows.
- **0.5.180 (reverted), full-detail mesh memory.** Tree probes (19:15): instance 1330's LOD entry 0 mesh switched 0x34d4 / 0x3739 (1404 tris, same mesh re-streamed) and 0x3c16 (658 tris), and 0x3c16 is exactly LOD entry 1. So entry 0 falls back to a lower level. New `Keep` buffer (Blas.cpp `g_tlas.keep`, 16 B x 2^19 records, u5 in BuildInstances, u7 space1 in the sun, probe and reflection root signatures): x = this frame's override (mesh + 1), y = last full-detail mesh + 1, z = `MeshPrint` fingerprint (mesh record +32, +44, +48), w = LOD entry 1 mesh (identity check). Full detail = entry 0 not equal to entries 1-3. Every hit-mesh lookup goes through `RecordMesh()` in AlphaTest.hlsli. Risk: if the game frees the full mesh's pool data while its record stays, alpha/UV reads of the kept mesh would read stale data (wrong leaves); the fingerprint guards against slot reuse only.

- **0.5.179 tested (2026-11-29): RT08 is "barely noticeable now but still doing it a little bit"; the owner parked it as good enough for now.** Residual: a faint panel brightness change as the shell swaps detail levels. If it comes back up, probe the panel lit vs normal again and look for the lamp's real occluder.
- **0.5.179, RT08 lamp fix:** Probes at 19:07: probe 1 (panel normal) had spot lamp #32 (2.8 m, cos(axis) 0.95, game-shadowed) blocked 0.55 m out by instance 18825 (320 tris, 16 m, the depth point 0.20 m inside it); probes 2-3 (panel lit) had the lamp and the sun reach. The 16 m piece is a coarse distance shell that swaps LOD meshes. New: `g_shellInst` (RtSunShadow, set in `ShadowRayOrigin` from the windowed camera ray when it hits more than 2 cm + 0.2% in front of depth) and `PixelShell` (RtReflectDebug, lazily in `LampShadowHit`): back faces of that instance never block, at any distance. Watch for light leaks through single-sided meshes. Caveat: the game's own lamps leave the panel dim, so the shell's blocking matched the game; if 0.5.179 leaves the panel always lit, the real occluder is missing from the TLAS (find it with a lamp probe and the [near]/SUSPECT lines) and the shell rule may need reverting for lamps.

- **0.5.178:** the depth start for sun shadow rays is the default (`g_depthOrigin{ true }`). The owner confirmed with 0.5.177 that Alt+Numpad 3 (depth start) stops RT08's lattice lines from jumping. Still open at RT08: a lamp below the panel sometimes lights the whole panel. Lamp shadow rays already start at depth + n * (0.03 + 0.001 d), which is still inside our proud copy of the panel (9 or 19 cm depending on the LOD), so suspect `LampShadowHit` self-hit handling there. Next test: Numpad 2 (RT vs game lamps). Watch for new sun-shadow acne anywhere with the depth start.

- **0.5.176 didn't fix RT08.** Probes at 18:53: the panel record (now 19273, same place) switches its LOD-entry-0 mesh between 14398 (320 tris, depth point 0.19 m inside it) and 19775 (626 tris, 0.09 m inside). So LOD entry 0 follows the game's current detail level, and our copy changes shape. The lattice record also switched (20139, 128 m, mesh 13987). 0.5.177 adds Alt+Numpad 3: SoftFlags bit 28 makes `ShadowRayOrigin` return the depth point (`g_depthOrigin`, `rt::ToggleDepthOrigin`). If the depth start fixes RT08 without new acne elsewhere, make it the default (or use it whenever the TLAS hit is in front of depth).

- **0.5.176, RT08 fix, waiting for the in-game test.** 0.5.175's `[watch]` showed the lattice (record 22385) unchanged. Six probes at one panel spot (~18 m): the depth point sits ~12 cm (about 1%) behind our copy of the panel (instance 21552; the sun ray hits its back face at 0.12 m). Its LOD0 mesh index flips 14096/13949, but both have 626 triangles, so it's a re-stream, not a shape change. `ShadowRayOrigin`'s camera ray could stop on plain glass (the arch's glass in front of the panel) and fall back to the deeper depth point. Fix: the camera ray searches only [depth - tol, depth x 1.1 + 1] with tol = max(0.15, 5%), mask 0x01. If RT08 is steady, also look at why depth reconstruction is ~1% deep (projection or jitter in PerScene rows 13-16), since every fallback pixel still has that error.

- **RT08 investigation (lattice shadow lines jump on a wall panel, "as if the panel indents for a second"):** Numpad 3 (game shadows) stops it. Still jumps in the one-ray hit-distance view (so not the soft rays or the filter) and with reflections off. The alignment view stayed white (the RT copy of the panel matches depth within 2%). Theory: the lattice swaps detail levels (new instance records with simpler meshes). 0.5.175 run: probe a lattice shadow line on the panel with bVerboseLog=1, then read `[watch]` for the blocker going NOT SEEN / REJECTED / changing mesh when the lines jump.

- **0.5.174:** the RT03 diagnostics (`[mask]` readback, `[scene]`, `[watch]`, `[sun]`, `[shadowmaps]`) now run only with `[Debug] bVerboseLog=1` (`rt::VerboseLog()`, defined at the end of main.cpp).
- **0.5.173 confirmed in game (2026-11-29): RT03 and RT07 are fixed**, and distant New Atlantis buildings flicker less. Lesson: any ray that passes through some hits must not use ACCEPT_FIRST_HIT and then restart past the hit; re-trace for the nearest hit instead.
- **0.5.173, RT03 fix:** The 0.5.172 `[watch]` log showed the roof instance (record 39255, mesh 15565, 32 m, mask 0x1) identical every frame; only its TLAS slot changed (instances are packed in GPU order). Cause: `TraceSun` (and `LampShadowHit`) use ACCEPT_FIRST_HIT, which returns any hit, not the nearest. When that hit was a pass-through (giant hit-group-3 back face, or a self-hit), the retry set `TMin = hitT + 0.01` and skipped everything closer, including the roof. The TLAS layout changes with the instance order every frame, so which hit came first changed too. The probe uses closest hit, so it always said blocked. Fix: after the first pass-through hit, re-trace from the start with a closest-hit query and step forward in order. If RT03 is steady, remove or quiet the `[watch]`, `[scene]` and `[mask]` diagnostics, and re-test RT07 (flashing ceiling shadows, likely the same lamp-shadow bug).

- Installed in the dev mod: DLL 0.5.199, ini 0.5.194, ini 0.5.185, ini and esm 0.5.157 (the installed ini matches `dist/` again).
- **First regression run done (2026-11-28, 0.5.157, Ultra, RT Clean).** Results are in the record table in [docs/TESTING.md](docs/TESTING.md); the screenshots are in `Desktop\Starfield RT Tests\`.
  - Pink reflections after F8 came from render-size changes (every screenshot or alt-tab makes the game render one view at 2560x1440 with DLSS off). The buffers kept the larger size, and their size-dependent caches (glow memory, correction cache) went stale. **0.5.158** reallocates on any size change (at most once a second) and frees retired buffers after 3 s. They used to leak about 0.5 GB per alt-tab. Checked in game (2026-11-28): no pink after screenshots or alt-tabs. The VRAM line still rose (7.1 GB to 9.7 GB over 4 alt-tabs in about a minute), but it counts the game's own memory too. A longer alt-tab test is needed before calling the leak fixed.
  - RT03 "sunlight going crazy" (clip `Screen Recording 2026-11-28 230001.mp4`; Numpad 3 stops it). The area under the roof flips between sunlit and shaded every 1-2 s. The TLAS snapshots alternate between the right scene (about 105k instances, 5.6k within 50 m, the player's parts present) and a scene culled around a camera about 1 km away (86 within 50 m, no player parts). The build's camera comes from BlurY's table 3 (or the scene table's +34 copy), and sometimes it isn't the main view's. **0.5.159** reads the main view's camera on the CPU (the graphics table 3 PerScene at the reflection pass) and swaps it in when the two differ by more than 30 m, logged as `[camera]`. **Tested: still flipping.** `[camera]` only fired in menus (the "far" snapshots were menu frames). The probe of a sunlit wall (log at 23:07:27) found the sun ray blocked by the roof (instance 39386, ~24 m up), 144/144 grid samples blocked, and 0 frames without RT lighting. So the RT sun mask says shade, and the light comes from elsewhere. Main suspect: GI's last-frame image feedback under the skylight (bright frame, brighter GI, brighter frame), pulsing on a 1-2 s cycle. Clip `Screen Recording 2026-11-28 231207.mp4` (it ends at 23:12:07): it still flips with GI off, so GI is cleared. The bright phase looks like no sun shadow at all.
  - **Cause found (0.5.160):** `t_contactDataVa` (the ContactShadows CBV with the sun direction) was thread-local, so the RT sun pass was skipped ("contact-shadow constants not found") whenever ContactShadows and BlurY ran on different worker threads. With the game's cascades emptied (`bReplaceGameSunShadows=2`), those frames were fully lit. 0.5.160 shares the newest CBV across threads (this or last frame), only empties the cascades while the RT sun pass applied within the last 2 frames, and logs skip counts every 600 frames. **Tested: still flips**, and the 0.5.160 log shows no skipped frames, so that wasn't it either. Region brightness from clip 231207: sky and far corridor steady, people and floor under the roof jump between about 120 and 220 for seconds, including with GI off. So the RT shadow result changes. 0.5.161 logs `[sun]` lines: sun-direction jumps over 2 deg (the direction is the ContactShadows CBV row 5, camera space, rotated by the BlurY PerScene rows 13/16), and how often ContactShadows runs per frame. If the direction jumps, the fix is picking the right ContactShadows execution. If not, look at the TLAS for that roof (dedupe of the 51k "sharing a place" instances, BLAS replacement) using probes taken in the bright and dark phases.
  - **0.5.161 result (log 23:25-23:27):** the sun direction is steady (within 1 deg; the one 41 deg jump came at load), ContactShadows runs once per frame on the same thread, and no frames are skipped. Six probes at one floor spot under the roof (the first in a bright phase, per the owner) all show the sun ray blocked (by roof pieces whose instance and mesh ids change between probes: LOD swaps), 144/144 grid samples blocked. **So the RT sun mask is right on bright frames, and the extra light comes from a pass that doesn't use it.** GI is ruled out (it flips with GI off). Next: toggle Numpad 2 (RT lamps), Numpad 0 (reflections) and Ctrl+Numpad 0 (RR pause) while it flips, to find the pass. Also check what else Numpad 3 changes besides the sun pass (`ToggleSunShadows`: do lamps, reflections or the cascade drop depend on the sun mode?).
  - **Cause confirmed (2026-11-28):** with `bReplaceGameSunShadows=0`, RT03 is steady. Dropping every `ShadowMapInstance` run's draws also empties another light's shadow map (likely a shadowed spot or "sunbeam" light under the skylight), and that light shines through the roof. 0.5.162 logs `[shadowmaps]` lines (the depth texture, size and slices per run). Next: from that log, empty only the runs that draw the sun cascades and keep the rest.
  - 0.5.162 result: all runs use the same four 4096x4096 single-slice textures (about 8 runs per frame, about 2 per texture), so the other light shares the cascade textures. Its 80-line budget was spent while loading. 0.5.163 logs one line per run once RT is live, with every viewport set during the run. Expected: cascades are full 4096 viewports and focus/spot shadows are sub-rectangles. If so, drop draws only for full-texture viewports.
  - 0.5.163 result: wasted on loading frames again (the TLAS exists before fade-in). All 200 lines were "kept" runs with full 4096 viewports. 0.5.164 logs only emptied runs (40), with the viewports and the first 8 rows of every bound CBV (graphics and compute root CBVs and tables), to find an ortho (sun cascade) vs perspective (spot/focus) signature or another field that tells them apart.
  - **0.5.164 result (log 23:53):** all 40 emptied runs are orthographic, with one light rotation (rows 4-6 of the table 4 +0 CBV: (0.716, 0.425, -0.554), (0, 0.794, 0.608), (-0.698, 0.435, -0.568)) and four scales (0.00083, 0.0046, 0.014, 0.040). So they are the 4 cascades of one directional light, and **the "other light's shadow map" theory is wrong**: nothing but the sun cascades goes through ShadowMapInstance. Still certain: `=0` is steady, `=2` flips, and the RT trace (probe) says blocked on bright frames. New clue: the cascade light's elevation is about 34.6 deg, while the contact-shadow sun the RT pass uses is 30 deg with a different azimuth (the `[sun]` lines show the RT direction starting at elevation 34.6 and jumping to 30 at frame 1278). The game may light this area with a sun direction that the contact mask, and so the RT shadow, doesn't cover. Open options: (a) more rounds (log the lighting pass's sun direction vs the contact one; check the RT pass extent per frame); (b) for the beta, default `bReplaceGameSunShadows=0` (keep the game's cascades, RT adds detail on top via min), which is steady. **The owner chose (a), keep digging.**
  - 0.5.165: the `[mask]` readback (blur table +2, R8_UNORM, copied after the RT sun and denoise passes every 20 frames, 90 samples, read back 6 frames later). Compare the mask's lower-left shadowed share across samples with the flipping the owner sees. The first run produced nothing: the mask is R8_TYPELESS (format 60), and 0.5.165 only accepted R8_UNORM. 0.5.166 accepts any R8, but it still logged nothing (the sun pass applied normally). 0.5.167 logs each early exit once and the first successful copy. It showed that the copy works (2292x960, format 60) but Map failed: the read range was pitch x height, 12 B past the buffer. Fixed in 0.5.168.
  - **0.5.168 result (log 00:09-00:10): the RT mask itself flips.** Same spot, standing still: the lower-left third reads 100% shaded on some samples (frames 1720, 1780, 2140, 2240-2280) and about 50% on the rest. Maps: on the lit frames the left third (under the skylight) is lit, while the screen centre stays shaded in every sample (which is why every centre probe said "blocked"). So something above the left side drops in and out of the RT sun rays for seconds at a time.
  - Suspect: the phantom detector (`bPhantomDetect=2`, family 12 only, hysteresis at 16 of 32 samples), toggling a skylight pane between traced and mask 0x10. **Tested: still flips with `bPhantomDetect=0`** (lower-left 100% vs 49%), so it's not the detector. The installed ini is back to `dist/` defaults. Next (0.5.169): probes every second while the mask samples every 10 frames. The probe grid covers the whole screen with the same rays and TLAS; earlier probes always said all-blocked, even one in a bright phase. If a probe says blocked while the mask is lit at the same moment, the shadow pass differs from the probe (ray origin from TLAS vs depth, soft disc rays, the denoise filter, the vis-buffer layout). If the probe sees the left side unblocked, its SUSPECT and blocker lines name what dropped out.
  - **0.5.169 result (log 00:15-00:16): the shadow pass disagrees with its own probe.** The probes at frames 3135 and 3226 found 144/144 blocked; the masks at 3130/3140 and 3220/3230 have the lower-left about 50% shaded (58% of the whole screen at 3220). Same frame, TLAS and sun direction, so it's in RtSunShadow.hlsl: ShadowRayOrigin (TLAS camera-ray start vs depth fallback), the soft disc rays (8 rays, SunTanRadius, TMax = MaxDistance and ACCEPT_FIRST_HIT), or the denoise pass (StoreVis/LoadVis at lowSize, traceScale). 0.5.170 adds the sun mode to `[mask]` lines; next run: 15 s normal, then Ctrl+Numpad 3 (mode 4: one unfiltered ray, written straight to the mask) for 15 s, then Ctrl+Numpad 3 twice (mode 5 alignment, then back on). Mode 4 steady means the soft or denoise path is at fault; mode 4 flipping means the ray origin or trace.
  - **0.5.170 result (log 00:19-00:20):** mode 4 flips as well (lower-left 98%, 14%, 70%...). Its maps show the whole lower half switching between `+` (blocked 15-50 m up: the roof at ~24 m) and `.` (no hit), so the roof drops out of the TLAS on some frames. The one mode-5 sample was 98% aligned. Ruled out: dedupe (BuildInstances only counts duplicates), the instance limit (active x 1.25 + 4096), and BLAS builds (0 queued/failed/skipped/stale; "held" only means a retained streamed buffer). Rejection rules that could flip: the mesh from LOD entry 0 (`Lods.Load(id*80+4)`, which the game rewrites as it swaps detail levels) having no BLAS address, k > MaxExtent, MinAngle, CullDistance. 0.5.171 logs `[scene]` counts per frame (300 changes max, tagged with the counted frame, which is the readback frame minus kRing=3). Next: line up drops in the "within 50 m" count with lit `[mask]` frames. If they match, instrument BuildInstances for the roof instance (watch id, reason).
  - **0.5.171 result (log 00:24-00:25):** the counts are identical across frames 1650-1760 (103158 / 5664 / 43148) while the mask flips 48 -> 99 -> 48%. The roof stays in the scene; its instance changes. 0.5.172 adds `[watch]`: the probe's sun blocker (`WatchInstanceRecord`) is passed to BuildInstances in `UseSolidBits` bits 1+ (bit 0 is the SolidBits flag). The shader writes 64 B at Counter+3200 (seen, valid, LOD0 mesh, hit group / BLAS, k, flags / t, s / mask, slot, hit group, written), read back at readback+128, and logged on change. fix the detector (e.g. never mark objects that shadow lit, visible surfaces, or freeze bits for objects that flip). If it still flips, look at LOD swaps of the roof pieces (probe blockers changed ids between probes).
  - Note: the browser method for recordings fails while the app's browser pane is hidden (every frame is the first one). `py -3` with OpenCV (`cv2`) decodes them locally. The 225328 clip probably wasn't menu-only after all.
  - Still open from the run: RT03 sun too bright ("going crazy"), RT05 floor-reflection shapes (blocker 10), RT07 flashing ceiling shadows (new), RT08 panel shift (confirmed in the clean profile, so it's our bug).
  - **Performance on Ultra is the big beta risk:** GI 4-9 ms and sun shadow rays 4-8 ms outdoors. Outdoors, RT halves the rendered fps (RT03: 26-41 fps vs 57-86 with RT off).
- **0.5.157:** Ultra is the default again (owner's call), and each game run's log is archived to `SFSE\Logs\Starfield RT Logs\` at start-up (newest 30 kept).
- **Beta hardening in progress** (from the 2026-11-28 review). The plan:
  - Day 1, hardening. Done in 0.5.156: quiet log (`bVerboseLog`), a clean no-DXR path, a Streamline file check that switches RR off with an on-screen warning. (High was made the default here; 0.5.157 went back to Ultra.)
  - Day 2: clean MO2 profile (game + SFSE + Address Library + Streamline + RT), about 8 regression spots with F8 on/off, High/Ultra PERF numbers.
  - Day 3: packaging (FOMOD, readme, Streamline guide), video and screenshots.
  - Day 4: 0.6.0 beta on Nexus.
- **0.5.156 confirmed in game (2026-11-28):**
  - the Streamline check passed (all 2.14.16, nvngx_dlssd 310.9.16) and RR runs;
  - DXR tier 1.2;
  - no warnings;
  - a probe press is now about 750 lines, down from about 8,000. About half of that is the skinned-character dump.
- Confirmed in game:
  - 0.5.153: the night window reflection is dark (phantom detector limited to family 12, `bPhantomDetect=2`).
- Waiting for in-game results:
  - 0.5.152: the plant is less reflective and noisy; the dimpled metal panel is less noisy.
  - 0.5.154: the atrium tree no longer glows (leaves exempt from the gloss and strength boost).
  - Whether the Neon family 12 screen still glows.
- **Investigating: the wall panel's shadows shift as the camera moves** (recording `Screen Recording 2026-11-28 005434.mp4`, two probes).
  - The roof-lattice shadow on the main wall is stable, but the line pattern on the panel in front of it changes with the camera. A real shadow can't do that.
  - The probes: the panel is instance 21265 (family 0, material 21, solid, matches depth). Its sun ray is blocked by the roof lattice (instance 19479, 11 m up). Reflection weight 0.05-0.12, with roughness boosted from 0.51 to 0.28.
  - Asked the owner for two clips while strafing in front of the panel: one with Numpad 3 (the game's shadows), one with Numpad 0 (reflections off).
    - If Numpad 0 stops it: it's a reflection of the lattice shadow. Tone down the gloss or strength on rough dielectrics.
    - If Numpad 3 stops it: something in the sun pass depends on the camera. Check the bias per view distance, the drawn-solid glass mask, and the denoise filter.
- **Proposed, not built:** fade shadow changes over a few frames to hide pops when the model detail changes. Waiting on a clip.
- **Working tree:** 0.5.137-0.5.156 are uncommitted. The last commit and push was 0.5.136 (`073b7f7`). The owner decides when to commit.

## Next steps

Updated 2026-11-29 (end of session, 0.5.199 installed). Nothing since 0.5.136 is committed; the owner decides when.

1. **Soak run for the beta** (the gate for 0.6.0, see docs/PLAN.md): an hour on Ultra with save/loads, fast travel, menus, photo mode and a screenshot with Frame Generation on, then off. A screenshot on 0.5.187 hung the GPU (DLSS-mode-switch signature); still unreproduced.
2. **Recheck the old blockers on the current build:** MAST floor shadows (#10), Jemison distant shadows (#9), Neon walkway shadows (#8), NPC shadows (#6, now `[chars]` + Alt+Numpad . mark), the tram at night (#11), photo mode (#12).
3. **Tuning later (owner):** lamps at reflection hits (`fReflectionLocalLightScale` 0.5) and the 4x-probe cap on our own reflection shading.
4. **Known open:** 128 character-copy slots vs up to 480 nearby characters (far ones get no shadow, handovers); remaining minor pops after 0.5.184; RT05 floor-reflection shapes; outdoor performance on Ultra.
5. Update docs/PLAN.md "Where things stand" (still describes 0.5.154), then packaging and the Nexus page.

## Known weak spots in the code

- `src/main.cpp` (about 2,700 lines) mixes settings, hotkeys, PIX support, descriptor tracking and the pass hooks. `HookedExecute` alone is about 800 lines. Splitting it into modules (settings, input, pass hooks) is worth doing between test rounds, but it needs an in-game regression pass afterwards.
- `shaders/RtReflectDebug.hlsl` (about 2,800 lines) holds reflections, GI, lamps, glass and RR guides. Its name dates from the first debug view.
- Comments carry version tags (`// 0.5.121: ...`) as a running history. They're useful for archaeology but noisy. The CHANGELOG is the real history.
- Engine RVAs are hard-coded for 1.16.244 (`g_passes` in `main.cpp`). A game update breaks them, so the version check refuses to load on any other build.
- No automated tests: everything is verified in game. The probe, the debug views and the PERF lines are the test tools.
