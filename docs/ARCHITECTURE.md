# Architecture

How Starfield RT plugs into the game's renderer. Facts about the game's data (record layouts, pass bindings, material tables) are in [RT_FINDINGS.md](RT_FINDINGS.md); this page covers how the plugin uses them.

## The idea

Starfield ships leftover ray-tracing code, but the parts that build acceleration structures and run RT passes were stripped. The plugin builds its own **BLAS/TLAS of the live scene** from the engine's GPU geometry every frame. Then it runs its own compute passes, which trace against that scene with inline `RayQuery` (DXR 1.1). The results are written into the game's own render targets at the right moment, so the game's exposure, AO, fog and tone mapping still apply.

## Start-up

1. **SFSE load** (`src/main.cpp`):
   - checks the runtime is 1.16.244;
   - reads `StarfieldRT.ini`;
   - patches Starfield's import of `sl.interposer!D3D12CreateDevice` (`DeviceHooks.cpp`);
   - installs the Streamline hooks (`StreamlineHooks.cpp`).
2. **Device creation:**
   - wraps the descriptor-write calls, so any descriptor the game binds can be turned back into a resource and a GPU address (`rt::LookupGpuTable`);
   - turns on DRED when `bDred=1`.
3. **Render-pass hooks.** `InstallPassHooks` replaces the `Execute` slot of about 30 render-pass vtables (`g_passes` in `main.cpp`, RVAs for 1.16.244). `HookedExecute` runs before and after each one, records which root tables the pass bound, and triggers the plugin's work at fixed points.

## One frame

| After the game's pass | Plugin work | Code |
|---|---|---|
| `TiledDeferredContactShadowsBlurY` | Copy and skin geometry, build BLASes (budgeted per frame) and the TLAS, then trace sun shadows into the contact-shadow mask | `Blas.cpp` `BlasFrameUpdate`, `RtShadows.cpp` `RecordSunShadows` |
| `GatherIndirect` (Indirect#0) | Reflections over its specular target, GI over its diffuse target, RT lamps, and the DLSS-RR guide images | `Reflections.cpp` `RecordReflectionDebug`, `RecordGi`, `RecordDirectLights`, `RecordRrGuides` |
| `CompositeMomentBasedOIT` | Thin-glass reflections on top of the composited transparency, plus the GI screen capture for next frame | `Reflections.cpp` `RecordGlassReflections`, `RecordGiCapture` |
| `DeferredComposite` | Frame tick: hotkeys, profiler, Gameplay Options polling | `main.cpp` |

Other hooks:

- **The game's sun shadow cascade pass** has its draws dropped while RT shadows are on (`bReplaceGameSunShadows=2`).
- **The game's lamp pass** gets a swapped lamp list, so its lamps go dark while RT lamps are on.
- **The game's reflection-probe cube array** is replaced by a black cube in every descriptor heap (`SetCubemapBlanking`), so only RT reflections remain.

The plugin records into the game's own command lists and restores the compute state afterwards (`RestoreComputeState`). While a load is in progress, and for a short settle time after it, no RT pass runs (`SceneSettling`, `RtFadeIn`). Every save-load GPU hang so far happened in that window.

## The RT scene (`Blas.cpp`, `shaders/BuildInstances.hlsl`)

- **BLAS:**
  - one per rigid mesh, built from the engine's int16 positions and uint16 indices, after the mesh has been stable for a few frames;
  - from LOD entry 0, except vegetation (material family 3), which uses LOD entry 1 since 0.5.182 (`RecordMesh()` in `AlphaTest.hlsli`; every hit-mesh lookup goes through it). Entry 0 isn't always full detail: while the full-detail mesh is streamed out or not selected, the game points entry 0 at a lower level (one of entries 1-3), and our copy follows. (0.5.180 tried keeping the last full-detail mesh; it was reverted in 0.5.181. The reflection root signature is at the 64-DWORD limit, so any new root parameter there first needs the 27 root constants moved into a CBV);
  - skinned characters near the camera are re-skinned every frame (`SkinVertices.hlsl`) into their own BLASes.
- **TLAS:** rebuilt each frame on the GPU. `BuildInstances.hlsl` turns the game's instance records into DXR instance descriptors. It leaves out giant shells, objects too small on screen and objects too far away, and gives each instance a mask:

| Instance mask | Meaning | Traced by |
|---|---|---|
| 0x01 | solid | everything |
| 0x02 | glass (see-through) | sun (0x03) |
| 0x03 | glass the game also draws solid | sun, reflections |
| 0x04 | effects (smoke, haze) | thin-glass smoke pass |
| 0x08 | family 7 screens / holograms | reflections and GI (0x09) |
| 0x10 | glow cards, phantom objects (not drawn by the game) | phantom test only (0x11) |
| 0x20 | family 13 windows | glass passes |

- **Alpha test** (`shaders/AlphaTest.hlsli`): leaves, grass and fences use the game's own material tables and opacity textures inside the RayQuery loop.

## Shaders

All shaders are compute shaders, compiled by `tools/build_shaders.ps1` into `src/generated/*.h`. Several entry points share one file:

| File | Entry points |
|---|---|
| `BuildInstances.hlsl` | TLAS instance descriptors, masks, culling |
| `CopyGeometry.hlsl` | sanitized copies of mesh geometry before BLAS builds |
| `SkinVertices.hlsl` | skinning for characters in the RT scene |
| `RtSunShadow.hlsl` | `main` sun shadow rays, `Denoise` penumbra filter |
| `RtReflectDebug.hlsl` | reflections (`main`, `Resolve`, `ReflTemporal`), GI (`GiTrace`, `GiTemporal`, `GiResolve`, `GiCapture`), RT lamps (`DlCull`, `DlShade`, `LightCopy`), thin glass (`Glass`, `GlassScoreUpdate`, `GlassComposite`), RR guides (`RrGuides`) |
| `RtProbe.hlsl` | the Numpad . probe: what the centre ray and its sun ray hit |
| `MaskTestPattern.hlsl` | debug checker pattern in the shadow mask (`iMaskTest`) |

`RtReflectDebug.hlsl` holds the shared hit shading (`LoadSurface`, material and texture lookups, lamp evaluation). Its name dates from the first reflection debug view, so it isn't a debug-only shader.

## DLSS Ray Reconstruction (`StreamlineHooks.cpp`)

- The plugin hooks Starfield's Streamline imports. When DLSS is on and the inputs are ready, it runs DLSS-RR in place of DLSS-SR, using our guide images (albedo, normal and roughness, specular hit distance).
- The DLSS options are kept per viewport. That fixed the Frame Generation menu hang in 0.5.86.
- RR needs the Streamline 2.14.16 files with `sl.dlss_d.dll` and `nvngx_dlssd.dll` (310.9.16).

## Settings and the in-game menu

- `StarfieldRT.ini` holds every setting, documented inline. `ApplyQuality` maps the Low to Ultra levels onto the individual settings.
- `StarfieldRT.esm` (built by `tools/make_options_esm.py`) adds Gameplay Options entries backed by globals. The `SFRT_OptionsQuest` script (`papyrus/`) keeps them in sync, and the plugin polls the globals each frame.

## Diagnostics

- **Log:** `Documents\My Games\Starfield\SFSE\Logs\Starfield RT.log`, with `PERF` lines for GPU ms per stage.
- **Probe (Numpad .):** logs the centre ray's hit, its records and materials, the sun ray, and the reflection details.
- **DRED:** on a GPU crash, the faulting address plus labelled breadcrumbs for each plugin dispatch.
- **Hotkeys:** toggle each effect against the game's own (key map at the top of the ini). F8 switches everything off and on.
