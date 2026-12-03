# Builds build/tester/Starlight <version> Tester.zip: the current DLL, the dist ini with every key off but F8, Ultra only,
# soak monitor on (no event pictures, nothing on screen), overlay off, no esm (so the in-game Quality option does not exist), and a README for the tester.
# Run after a build: py -3 tools/make_tester.py
import os, re, shutil, zipfile
R = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))  # the project folder (tools/..)
ver = open(os.path.join(R, 'VERSION')).read().strip()
name = f"Starlight {ver} Tester"
out = os.path.join(R, 'build', 'tester', name)
if os.path.isdir(out):
    shutil.rmtree(out)
plug = os.path.join(out, 'SFSE', 'Plugins')
os.makedirs(plug)
shutil.copy2(os.path.join(R, r'build\windows\x64\release\Starlight.dll'), plug)

ini = open(os.path.join(R, r'dist\Starlight.ini'), 'rb').read().decode('utf-8-sig')
nl = '\r\n' if '\r\n' in ini else '\n'
ini = ini.replace('\r\n', '\n')
# every hotkey off except F8
n = 0
def off(m):
    global n
    if m.group(1) == 'iMasterToggleKey':
        return m.group(0)
    n += 1
    return f"{m.group(1)}=0"
ini = re.sub(r'^(i\w*Key)=\d+', off, ini, flags=re.M)
def setv(key, val):
    global ini
    pat = re.compile(rf'^{key}=.*$', re.M)
    assert len(pat.findall(ini)) == 1, key
    ini = pat.sub(f'{key}={val}', ini)
setv('iReflectionQuality', 4)
setv('iShadowQuality', 4)
setv('bStartAllOff', 0)
setv('bSoakMonitor', 1)
setv('iSoakPictureGapSeconds', -1)  # no event pictures: one log file per run to send
setv('bProfiler', 1)
setv('bVerboseLog', 0)
ini = ini.rstrip('\n') + '\n\n[Overlay]\n; Tester build: the overlay window is off.\nbOverlay=0\n'
head = f"""; ==== TESTER BUILD ({ver}) ====
; Ultra quality only, and F8 is the only key: it switches every RT effect off and back on, to compare with the game's
; own look. All other keys listed below are switched off in this build (set to 0).
; Logs: Documents\\My Games\\Starfield\\SFSE\\Logs\\Starlight.log, and the "Starlight Logs" folder next to it
; (earlier runs, and the soak monitor's "Soak <time>.log": performance every second, shadow and light pops, hitches).
; The soak monitor shows nothing on screen (the overlay is off).
; ============================

"""
ini = head + ini
open(os.path.join(plug, 'Starlight.ini'), 'wb').write(ini.replace('\n', nl).encode())

readme = f"""Starlight - Starfield Ray Tracing {ver} - tester build
=====================================================

Ray-traced shadows, reflections, global illumination and lamp lighting for Starfield.
This build runs at Ultra quality only. F8 is the only key.

REQUIREMENTS
- Starfield 1.16.244 (Steam). The plugin won't load on any other game version.
- SFSE (Starfield Script Extender), launch the game through it.
- Borderless or full-screen, DLSS upscaling recommended (Quality). DLAA works but costs a lot more.
- DLSS Ray Reconstruction (the denoiser) needs the NVIDIA Streamline 2.14.16 files installed over the game's own
  Streamline files (every sl.*.dll from the same version, plus nvngx_dlssd.dll). Without them RT still runs, Ray
  Reconstruction stays off and a message says so once a save is loaded: please mention it if you see that message.

INSTALL (Mod Organizer 2)
- Install this zip as a mod (it contains SFSE\\Plugins\\Starlight.dll and Starlight.ini) and enable it.
- Without MO2: copy the SFSE folder into the Starfield game folder (next to Starfield.exe).
- No plugin (.esm) is needed.

HOW TO TEST
- Load a save. RT is on from the start.
- F8 switches every RT effect off (the game's own look) and back on. Use it to compare the same spot both ways.
- Good places: Neon (lots of lamps and reflections), Jemison / New Atlantis (daylight, crowds), any interior.
- Things worth reporting, with a screenshot (RT on and off at the same spot) if you can:
  - frame rate with RT on vs off;
  - anything that looks wrong: flickering or popping shadows, missing or wrong shadows on people or objects,
    reflections that are too bright, too dark or show the wrong thing, light leaking through walls;
  - stutters, crashes, freezes.

WHAT TO SEND BACK
- Zip up and send these from Documents\\My Games\\Starfield\\SFSE\\Logs\\ :
  - Starlight.log (the current/last run);
  - the "Starlight Logs" folder. It holds earlier runs' logs and a "Soak <date time>.log" per game session:
    a background recorder (nothing on screen) that writes frame rate and RT timings every second and notes every
    shadow or lighting pop-in, flicker and stutter it detects. These are the most useful files.
- A run of 10-30 minutes in a few places is plenty. The recorder costs a few percent of performance.
- After a crash: the newest file in Documents\\My Games\\Starfield\\SFSE\\Crashlogs\\ (if you use a crash logger).
- Your GPU driver version, resolution, and DLSS / Frame Generation settings.
- Roughly when (time of day) and where you saw a problem, so it can be found in the log.

UNINSTALL
- Disable the mod (or delete SFSE\\Plugins\\Starlight.dll and Starlight.ini).
"""
open(os.path.join(out, 'README - Tester.txt'), 'wb').write(readme.replace('\n', '\r\n').encode())

z = os.path.join(R, 'build', 'tester', name + '.zip')
if os.path.exists(z):
    os.remove(z)
with zipfile.ZipFile(z, 'w', zipfile.ZIP_DEFLATED) as zf:
    for root, _, files in os.walk(out):
        for f in files:
            p = os.path.join(root, f)
            zf.write(p, os.path.relpath(p, out))
print('keys off:', n)
print(z, os.path.getsize(z))
