# Starlight - Starfield Ray Tracing 0.5.264

_Called "Starfield RT" (StarfieldRT.dll, GitHub repository StarfieldRT) before 0.5.264._

An SFSE plugin that adds ray-traced **shadows, reflections, lamps and global illumination** to Starfield, with optional **DLSS Ray Reconstruction**. It needs a DXR 1.1 GPU.

> **Status: development build, beta (0.6.0) in preparation.** Every effect works in game. The remaining work is soak-test fixes, performance and packaging. See [docs/PLAN.md](docs/PLAN.md) for the plan and [HANDOFF.md](HANDOFF.md) for where work stands right now.

## What works

| Effect | What it does | Toggle (NumLock on) |
|---|---|---|
| Sun shadows | Ray-traced, soft (several rays toward the sun's disc plus a penumbra filter), alpha-tested foliage and fences. They replace the game's shadow cascades | Numpad 3 |
| Reflections | Glossy RT reflections at every roughness, replacing the game's cubemaps. Lit by the sun, the game's lamps and emissive surfaces | Numpad 0 cycles off / on / debug views |
| Thin glass | RT reflections on windows and other see-through surfaces, with a smoke filter | Numpad 4 |
| RT lamps | Every lamp is lit by rays; the 8 strongest per pixel (Ultra) get ray-traced soft shadows | Numpad 2 compares with the game's lamps |
| GI | One-bounce diffuse GI, with material emission and last frame's lighting at hits | Numpad 1 cycles on / debug / off |
| DLSS Ray Reconstruction | NVIDIA's AI denoiser runs in place of DLSS-SR whenever DLSS is on. Works with Frame Generation | Ctrl+Numpad 0 pauses it |

- **F8** switches every RT effect off and back on, to compare with the game.
- Every hotkey shows a short message on screen. The full key map is at the top of `Starlight.ini`.

**Known limits:**
- The beta blockers in [docs/PLAN.md](docs/PLAN.md) are still open: VRAM over long sessions, some wrong distant shadows, a bright tram at night, and photo mode.
- Video screens don't yet cast light.
- Only the strongest lamps per pixel are shadowed.

## Requirements

- Starfield **1.16.244** (Steam). The plugin refuses to load on any other version.
- [SFSE](https://sfse.silverlock.org/)
- A GPU with DXR Tier 1.1 (NVIDIA RTX 20-series or newer, AMD RX 6000 or newer). Ray Reconstruction is NVIDIA only.
- For Ray Reconstruction: the NVIDIA Streamline **2.14.16** runtime with `sl.dlss_d.dll`, plus `nvngx_dlssd.dll` 310.9.16, installed over the game's own Streamline files. Every `sl.*.dll` must come from the same version: a mixed set crashes at start-up. Watch for MO2 Root Builder, which once caused exactly that.

## Install (Mod Organizer 2)

1. Put `Starlight.dll` and `Starlight.ini` in a mod at `SFSE\Plugins\`.
2. For the in-game options, put `Starlight.esm` at the mod's root and `Scripts\SFRT_OptionsQuest.pex` in its `Scripts\` folder. Both are in [dist/](dist/).
3. Enable the mod, tick `Starlight.esm` in the plugin list, and launch through SFSE.

## Settings

- **In game:** Settings > Gameplay Options > **Starlight - Ray Tracing** has two options. Both apply live, are saved with the game, and need `Starlight.esm`.
  - **Ray Tracing** (On / Off; Off is the same as F8).
  - **Ray Tracing Quality** (Low / Medium / High / Ultra).
- **Everything else:** `Starlight.ini`, next to the DLL. Every setting is explained in the file. The quality levels (`iReflectionQuality`, `iShadowQuality`) set the individual values unless they are `-1` (custom).

## Logs and reporting problems

- Plugin log: `Documents\My Games\Starfield\SFSE\Logs\Starlight.log`. It shows the settings, the scene size, `PERF` timing lines, and DRED reports after a GPU crash. Each game start moves the previous run's log to `Logs\Starlight Logs\`, named by the time that run ended. The newest 30 are kept.
- Crash logs: `Documents\My Games\Starfield\SFSE\Crashlogs\`
- **Numpad .** (probe) logs what the ray through the crosshair hits and what blocks its sunlight. Take a screenshot at the same moment.
- **Overlay** (**F7**, `[Overlay]`): a see-through, always-on-top window over the game with RT on/off, quality, fps, VRAM, RAM, the RT GPU time per pass, DLSS/RR/Frame Generation state, everything the soak monitor finds and every on-screen notification (newest first), and a second page (Ctrl+F7) listing every hotkey with its current setting. It never takes focus from the game; drag its title bar to move it (the position is saved), drag its bottom-right corner to resize it, and scroll with the mouse wheel. It needs borderless or windowed mode.
- **Soak monitor** (for long test runs, `[Soak] bSoakMonitor=1`): a second log, `Logs\Starlight Logs\Soak <start time>.log`, with a heartbeat every second (frame times, GPU time per pass, memory, scene and character counts), every shadow pop and flicker it sees on screen with what changed in the scene at that moment, automatic probes, hitches, loads and Ray Reconstruction changes. **Alt+Numpad .** marks a moment you saw something. `py -3 tools\soak_report.py` turns the newest soak log into a report (`.md` and `.html` next to the log).
- If something is missing, an on-screen warning says why once a save is loaded: a GPU without DXR 1.1 means RT stays off, and wrong Streamline files mean Ray Reconstruction stays off.

## Building

You need:
- Visual Studio 2022 Build Tools (MSVC);
- [xmake](https://xmake.io) 3.0 or newer;
- the Windows SDK 10.0.26100 (for `dxc.exe`).

CommonLibSF and the Streamline headers are vendored in [external/](external/). Build from **PowerShell** (in Git Bash, xmake picks MinGW):

```powershell
powershell -ExecutionPolicy Bypass -File tools\build_shaders.ps1   # HLSL -> src\generated\*.h
xmake f -p windows -a x64 -m release -y
xmake -y
```

Output: `build\windows\x64\release\Starlight.dll`. Re-run the shader step whenever a file in `shaders/` changes. The generated headers are committed, so a C++-only change doesn't need it.

The Gameplay Options plugin and its script are built from source too:

```powershell
py -3 tools\make_options_esm.py
& "C:\Program Files (x86)\Steam\steamapps\common\Starfield\Tools\Papyrus Compiler\PapyrusCompiler.exe" SFRT_OptionsQuest -i="papyrus;<base sources>" -o="dist\Scripts" -f="<base sources>\Starfield_Papyrus_Flags.flg" -op
```

`<base sources>` is `Scripts\Source`, extracted from the Creation Kit's `Tools\ContentResources.zip`.

## Repository layout

| Path | Contents |
|---|---|
| `src/` | The plugin (C++23). `main.cpp`: load, settings, pass hooks, hotkeys. `DeviceHooks`: D3D12 device and descriptor tracking, DRED. `Blas`: BLAS/TLAS. `RtShadows`: sun shadows and the probe. `Reflections`: reflections, GI, lamps, glass, RR guides. `StreamlineHooks`: DLSS-RR. `GpuTimer`: profiler |
| `src/generated/` | Compiled shaders as C headers (from `tools/build_shaders.ps1`; don't edit) |
| `shaders/` | HLSL compute shaders |
| `dist/` | Files that ship: the ini, the esm and the compiled script |
| `papyrus/` | Source of the options script |
| `tools/` | The shader build script, the esm generator, and the reverse-engineering scripts for PIX captures |
| `docs/` | [ARCHITECTURE.md](docs/ARCHITECTURE.md), [PLAN.md](docs/PLAN.md), [TESTING.md](docs/TESTING.md) (regression routine), [RT_FINDINGS.md](docs/RT_FINDINGS.md) (reverse-engineering notes) |
| `external/` | CommonLibSF (GPL-3.0) and the NVIDIA Streamline SDK headers (MIT) |

### Reverse-engineering tools

In `tools/`, run with `py -3 -I` on a PIX C++ export (`pixtool open-capture <capture.wpix> export-to-cpp <dir>`):

- `frame_map.py <export> [out.txt] [pso_names.tsv]`: the frame's passes, with their render targets and outputs.
- `pso_names.py <export> <shaderspc_dx12_105.fxp> [out.tsv]`: names every pipeline with Starfield's own shader technique names.
- `table_dump.py <export> <heap> <start> <count>`: which resources a descriptor table points at.
- `capture_data.py`: a library that reads resource contents out of an export.
- `extract_shader.py <export> <fxp> <pso> <out.dxbc>`: pulls a pipeline's shader out of the game's archive, for `dxc -dumpbin`.
- `cb_dump.py`, `records.py`, `mesh_dump.py`, `mesh_validate.py`, `scene_rebuild.py`, `pass_vtables.py`: decode and check Starfield's constant buffers, mesh and instance records, and render-pass vtables. They can also rebuild a captured scene as OBJ.

### Frame captures (PIX)

1. Install [PIX on Windows](https://devblogs.microsoft.com/pix/download/).
2. Disable ReShade-based mods (any `dxgi.dll` proxy, including leftovers in MO2's Overwrite).
3. Set `[Debug] bLoadPixGpuCapturer=1` and launch through MO2.
4. Press **F10** in game. The capture goes to `Documents\Starlight Captures\`.
5. Set `bLoadPixGpuCapturer` back to 0 afterwards.

## Versioning

`1.0.0` is the public launch. `0.B.0` marks a big step, such as the beta (0.6.0), and every other change bumps the last number. The rules are in [AGENTS.md](AGENTS.md), and the history is in [CHANGELOG.md](CHANGELOG.md).

## License

Starlight is free software under the **GNU General Public License v3.0** (see [LICENSE](LICENSE)). It has to be: it compiles in [CommonLibSF](https://github.com/Starfield-Reverse-Engineering/CommonLibSF), which is GPL-3.0.

Third-party code in this repository:

- `external/commonlibsf`: CommonLibSF, GPL-3.0 ([COPYING](external/commonlibsf/COPYING)).
- `external/streamline/include`: NVIDIA Streamline SDK headers, MIT ([license.txt](external/streamline/license.txt)).

Not included: the NVIDIA Streamline and DLSS runtime DLLs (get them from NVIDIA's Streamline SDK), and any game files. Starfield is a trademark of Bethesda Softworks. This project isn't affiliated with Bethesda or NVIDIA.
