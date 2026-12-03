# Project maintenance rules

Read [HANDOFF.md](HANDOFF.md) first: it has the current state, paths, commands and the debugging playbook.

## Git

- **Never commit or push unless the owner says so in plain words**, and don't offer to. Commits go straight to `main` of the public repo.

## Versioning (`A.B.C`)

- `1.0.0` is the public launch. Until then the major number stays `0`.
- Bump **B** (`0.B.0`) for a big step forward, such as finishing a phase in [docs/PLAN.md](docs/PLAN.md), the beta (0.6.0), or a major new capability. Reset C to 0.
- Bump **C** (`0.B.C`) for **every** other update: fixes, diagnostics, tweaks, refactors. Every rebuild that changes behavior gets a new C.
- Keep these in sync on every bump: `VERSION`, `set_version` in `xmake.lua`, the version heading in `README.md`, a new `CHANGELOG.md` entry, and the "Current state" in `HANDOFF.md`.
- Always rebuild after a bump so the DLL's embedded version matches, then copy it to `C:\GTS\mods\Starfield RT (Dev)\SFSE\Plugins\`. Copy `dist\Starlight.ini` too when it changed. Only install while Starfield is closed.
- After every build, also rebuild the tester zip: `py -3 tools/make_tester.py` (writes `build/tester/Starlight <version> Tester.zip`), and delete the older tester zips and folders in `build/tester/`.

## Changelog

- Add a dated entry at the top of `CHANGELOG.md` for every version, newest first.
- Say what changed and why, in plain language. Mention crashes fixed and anything the tester should check in-game.

## Docs

- `README.md`: what works, how to install, how to build, where the logs are. Keep it current.
- `HANDOFF.md`: current state, what is being tested, next steps. **Update it with every version bump and whenever an investigation changes direction**, so someone else can pick up the work cold.
- `docs/ARCHITECTURE.md`: how the plugin hooks the frame. Update it when a pass, hook or instance mask changes.
- `docs/RT_FINDINGS.md`: reverse-engineering notes about the game.
- `docs/PLAN.md`: the roadmap, beta checklist and open issues.
- `OPEN ISSUES.txt`: the owner's running list of every open issue, plus recently closed ones and a testing reference. **Update it with every version**: add new problems, move fixed ones to "RECENTLY CLOSED" with the version, and keep the "As of version" line current.

## Build

- Build from PowerShell (Git Bash makes xmake pick MinGW):
  - if anything in `shaders/` changed: `powershell -ExecutionPolicy Bypass -File tools\build_shaders.ps1`;
  - then `xmake f -p windows -a x64 -m release -y`;
  - then `xmake -y`.
- Output: `build/windows/x64/release/Starlight.dll`.
- After adding a root parameter or changing a shader's bindings, check the log for "pipeline unavailable" on the next run.

## Notes

- Target runtime is Starfield 1.16.244 only. The plugin refuses to load on any other version.
- Use `py -3` for Python (`python` is a Store stub that hangs).
