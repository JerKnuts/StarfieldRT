# Starfield RT: plan

Target: Starfield 1.16.244 (Steam), an SFSE plugin built with xmake, CommonLibSF and C++23. Hardware baseline: DXR 1.1 (inline RayQuery). Dev machine: RTX 5080, 3440x1440.

Goal: ray-traced **lighting (GI), shadows and reflections**. Reverse-engineering notes are in [RT_FINDINGS.md](RT_FINDINGS.md), and the design is in [ARCHITECTURE.md](ARCHITECTURE.md). For the current state and the next steps, see [HANDOFF.md](../HANDOFF.md).

## Where things stand (0.5.154, 2026-11-28)

Done and working in game:

- **Foundation:** BLAS/TLAS of the live scene, built from the engine's own GPU geometry, stable under streaming and save loads.
- **Sun shadows:** soft, alpha-tested, replacing the game's cascades.
- **Reflections:** glossy, at every roughness, including thin glass.
- **RT lamps:** shadows for the strongest 8 per pixel.
- **GI:** one bounce, with material emission and last-frame screen feedback.
- **DLSS Ray Reconstruction:** works with Frame Generation.
- **Gameplay Options menu:** Ray Tracing On/Off and Quality.

The beta (0.6.0) is on hold for the soak-test blockers below.

## Beta release: "Starfield RT - Beta 0.6" on Nexus (decided 2026-11-24)

Why: another modder is posting RT screenshots, so the first working release becomes the reference. Ship a clearly labelled beta, not a dev build. 0.6.0 is the beta (bump B per AGENTS.md).

1. **Open fixes.** Done (0.5.82).
2. **Frame Generation menu hang.** Fixed (0.5.86). See "Frame Generation hangs" below for later sightings.
3. **Soak test.** 0.5.205 adds the soak monitor and `tools/soak_report.py` for it (routine in docs/TESTING.md). One hour with everything on (Ultra): Neon, New Atlantis, outdoors, several save/loads, fast travel, menus and photo mode. Pass means no crash, hang or flicker, and a steady VRAM line. The first run (0.5.99) found the blockers below.
4. **Presets and defaults.** 0.5.92/0.5.94: the Gameplay Options menu has Ray Tracing On/Off plus Quality (Low to Ultra); F8 switches everything. Debug keys go in an "advanced" section of the guide. Fold the tuned values into the defaults.
5. **Performance numbers.** GPU ms per effect (PERF lines) and FPS per preset, in Neon and outdoors, for the Nexus page.
   - Neon, 3440x1440, DLSS Quality:

     | Setting | FG | Rendered frame |
     |---|---|---|
     | Ultra | off | 19-24 ms |
     | Ultra | on | 24-27 ms |
     | High | off | 16-19 ms |
     | Medium | off | 15-18 ms |
     | RT effects off | — | ~10 ms |

   - Medium saves almost nothing over High: make it cheaper or drop it.
   - Outdoors is still to do.
   - Recommend DLSS Quality, not DLAA.
6. **Packaging.**
   - Contents: StarfieldRT.dll, StarfieldRT.ini, StarfieldRT.esm, the script, and a readme.
   - **Set `[Soak] bSoakMonitor=0` in the shipped ini** (it is on in `dist/` for the soak run).
   - Streamline 2.14.16 requirement. Check what NVIDIA's licences allow us to bundle: Streamline is MIT, but `nvngx_*` has its own terms.
   - MO2/Vortex guide, including the Root Builder pitfall: mixed Streamline versions crash at start-up.
7. **Nexus page.** "Experimental beta" label, features, before/after shots, known issues, how to report (log path, F8 to compare), GPL-3.0 with a link to the source.
8. **Release.** Tag v0.6.0 on GitHub, only when the user says to push, then upload to Nexus.

## Beta blockers from the 2026-11-25 soak test (0.5.99)

Ultra, DLSS Quality, mostly FG on. Neon, then Jemison / MAST.

| # | Issue | State |
|---|---|---|
| 1 | Big slowdown: the RT scene went from 65k to 275k objects on the Neon walkways, and VRAM reached 97% in Jemison | 0.5.100-0.5.102 cut the scene size and added a VRAM guard. Short runs hold 25-31 ms; **a long run must confirm** |
| 2 | RT takes seconds to appear after a load | Good enough for the beta (0.5.103-0.5.106: fade-in, the game's shadows kept until then) |
| 3 | High too noisy | Fixed (0.5.107) |
| 4 | NPC hair very shiny | Fixed (0.5.108). Later: real values from the material table |
| 5 | Video screens should cast light and show in reflections | Parked (glow memory 0.5.109-0.5.118). Family 7 flipbook screens still fail; needs the family 7 material table |
| 6 | NPC shadows jumping around | Check in the next long run |
| 7 | Mannequin has no reflection | Fixed (0.5.120) |
| 8 | Random long shadows on the Neon walkways | Likely fixed (0.5.121: invisible glowing cards). Confirm |
| 9 | Distant building shadows in Jemison are wrong | Open (see the LOD notes in RT_FINDINGS) |
| 10 | Random shadows on the floor in MAST | Open. Next time: F8 to compare, then probe |
| 11 | Tram very bright at night in Jemison | Open: F8 fixes it, so RT causes it. Waiting on a per-effect toggle test |
| 12 | Photo mode blurry and laggy | Open |

## Open issues outside the blocker list

- **Sun shadows on the wall panel shift with the camera (2026-11-28, 0.5.154).** A real shadow can't do that. Waiting on clips with Numpad 3 (the game's shadows) and Numpad 0 (reflections off) to tell a shadow problem from a reflection one.
- **Untested in game:**
  - 0.5.152: plant and dimpled-panel reflections;
  - 0.5.154: atrium tree glow;
  - the Neon family 12 screen glow.
- **Shadow pops when the model detail changes.** Proposed: fade the shadow change over a few frames. Waiting on a clip.
- **RT water reflections (prototype since 0.5.236, left on, parked 2026-12-01).** Owner on 0.5.240: still hardly noticeable; water further out seems to reflect, up close not. Owner: if water reflections work, the version goes to 0.6.0. Next steps when resumed: probe (Numpad .) at close water to see the crosshair ring's WATER stage; check the depth test up close; sample the game's wave normals (Water pass graphics root 3 +29, 1024x1024x5 R8G8_SNORM) instead of the procedural ripples; glass in front of water; water when thin glass is off.

### Frame Generation hangs

- Fixed in 0.5.86: options are now kept per viewport, and RR runs only where they are valid.
- Later sightings:
  - 0.5.104: entering an interior. 0.5.105 holds RR during loads.
  - 0.5.122/0.5.123: after menus. Both followed a TLAS buffer growth. 0.5.124 allocates 262144 instances up front.
  - 0.5.123 added DRED labels on every plugin dispatch, so a hang report names our pass if it was ours.
- Watch for it in the soak test.

### Parked: thin-glass flicker under smoke in the Neon walkway (0.3.10)

- Numpad 4 removes it.
- Already tried: fallback margins (0.3.8-0.3.10).
- Ideas: switch off the untagged-window fallback, or fade the glass reflection by OIT coverage instead of a hard threshold.

## North star: the look of Cyberpunk 2077 with path tracing (set 2026-11-20)

Neon is the reference scene. Still missing, by visual impact:

1. **Every light shadowed (ReSTIR DI).** Only the 8 strongest lamps per pixel get a shadow ray today. Per-pixel reservoirs with spatial and temporal reuse would shadow all of them at a fixed cost. **This is the biggest gap.**
2. **Emissive surfaces as direct light sources.** Put emissive triangles in the light list that item 1 samples. This needs the family 7 material decoded.
3. **Multi-bounce GI with a world-space radiance cache** (a SHaRC-style hash grid).
4. **Sky light and sky visibility** for GI rays that escape.
5. **One combined path tracer feeding Ray Reconstruction raw**, instead of separate passes with their own filters.
6. **Characters:** facial morphs, hair, and more than about 25 at once.
7. **Transparents and fog lit by RT lights:** smoke, holograms, volumetric fog.
8. **Performance:** shader execution reordering, lower-resolution tracing with RR upscaling, per-pass budgets per preset.

Order: finish the beta, including a performance pass. Then items 1, 2, 3 and 5; each is a multi-session project.

## 1.0 requirement: per-effect settings (user decision 2026-11-25)

Gameplay Options gets on/off plus a quality level for each effect: reflections, thin-glass reflections, GI, RT lamps, sun shadows and Ray Reconstruction. The master Ray Tracing On/Off (same as F8) stays on top. Everything applies live and is saved with the game.

To build it:

- give each effect its own preset table in `ApplyQuality` (today GI, lamps, characters and scene range all follow the reflection level);
- add one GPOF and one global per effect in `tools/make_options_esm.py`, synced by `SFRT_OptionsQuest`;
- have the plugin poll each global;
- use new form ids so saved values never mismatch.

## Cross-cutting rules

- **Fail safe:** if anything expected is missing (pass, table, root signature), skip the effect and leave the game's look in place.
- **Version pinning:** RVAs are for 1.16.244, behind a runtime version check. Move to Address Library IDs where CommonLibSF has them.
- **Shaders:** HLSL, compiled with DXC by `tools/build_shaders.ps1` and embedded in the DLL as headers.
- **After adding a root parameter:** grep the log for "pipeline unavailable". A count mismatch silently disables a pass, as happened to sun shadows in 0.5.134-0.5.135.

## History (phases as first planned)

| Phase | Goal | Done in |
|---|---|---|
| 0 | Foundation: D3D12 hooks, frame map, BLAS/TLAS from engine geometry, debug ray view | 0.1.9-0.1.34 |
| 1 | RT sun shadows | 0.2.0 |
| 2 | RT reflections (R1-R5), glass (G1-G3) | 0.2.24-0.2.56 |
| 3 | RT GI (own per-pixel pass; Bethesda's probe compute is an empty stub in retail) | 0.3.0 |
| 4 | RT lamps | 0.4.0 |
| 5 | DLSS Ray Reconstruction | 0.5.5 |

The full history is in [CHANGELOG.md](../CHANGELOG.md).
