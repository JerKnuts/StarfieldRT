"""Starfield RT soak report (0.5.205).

Reads a soak log written with [Soak] bSoakMonitor=1 and writes two reports next to it:
  Soak Report <log name>.md    plain text, for reading in an editor or by an assistant
  Soak Report <log name>.html  the same with charts, for a browser

Usage:
  py -3 tools\\soak_report.py                 newest soak log in the default log folder
  py -3 tools\\soak_report.py <soak log>      a specific log
  py -3 tools\\soak_report.py --list          list the soak logs found

Log line format: wall time | seconds since start | frame | tag | text
"""

import collections
import html
import math
import os
import re
import statistics
import sys

LOG_DIR = os.path.join(os.path.expanduser("~"), "Documents", "My Games", "Starfield", "SFSE", "Logs", "Starfield RT Logs")


def find_logs():
    if not os.path.isdir(LOG_DIR):
        return []
    logs = [os.path.join(LOG_DIR, f) for f in os.listdir(LOG_DIR) if f.startswith("Soak ") and f.endswith(".log")]
    return sorted(logs)


def parse(path):
    rows = []
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            parts = line.rstrip("\n").split(" | ", 4)
            if len(parts) < 5:
                continue
            wall, t, frame, tag, text = parts
            try:
                rows.append((wall.strip(), float(t), int(frame), tag.strip(), text))
            except ValueError:
                continue
    return rows


KV = re.compile(r"(\w+)=(\([^)]*\)|\S+)")


def hb_fields(text):
    out = {}
    for k, v in KV.findall(text):
        if v.startswith("("):
            try:
                out[k] = tuple(float(x) for x in v[1:-1].split(","))
            except ValueError:
                pass
            continue
        if "/" in v:
            a, _, b = v.partition("/")
            try:
                out[k] = float(a)
                out[k + "_of"] = float(b)
            except ValueError:
                out[k] = v
            continue
        try:
            out[k] = float(v)
        except ValueError:
            out[k] = v
    return out


def pct(values, p):
    if not values:
        return 0.0
    s = sorted(values)
    i = min(len(s) - 1, max(0, int(round(p / 100.0 * (len(s) - 1)))))
    return s[i]


def slope_per_hour(ts, vs):
    """Least-squares slope (units per hour)."""
    n = len(ts)
    if n < 10:
        return 0.0
    mt = sum(ts) / n
    mv = sum(vs) / n
    den = sum((t - mt) ** 2 for t in ts)
    if den <= 0:
        return 0.0
    return sum((t - mt) * (v - mv) for t, v in zip(ts, vs)) / den * 3600.0


def hms(t):
    t = int(t)
    return "%d:%02d:%02d" % (t // 3600, t // 60 % 60, t % 60)


RECORD = re.compile(r"record (\d+) \(family (\d+), material (\d+), mesh (\d+)")


def svg_chart(title, series, width=900, height=160, unit=""):
    """series: list of (label, [(t, v)], colour)."""
    pts = [p for _, s, _ in series for p in s]
    if not pts:
        return ""
    t0 = min(p[0] for p in pts)
    t1 = max(p[0] for p in pts) or 1
    vmax = max(p[1] for p in pts) or 1
    vmax *= 1.05
    pad = 40
    out = ['<figure><figcaption>%s</figcaption><svg viewBox="0 0 %d %d" role="img">' % (html.escape(title), width, height)]
    out.append('<line x1="%d" y1="%d" x2="%d" y2="%d" class="axis"/>' % (pad, height - 20, width, height - 20))
    for frac in (0.5, 1.0):
        y = (height - 20) - frac * (height - 30)
        out.append('<line x1="%d" y1="%.1f" x2="%d" y2="%.1f" class="grid"/>' % (pad, y, width, y))
        out.append('<text x="2" y="%.1f" class="lbl">%.0f%s</text>' % (y + 4, vmax * frac, unit))
    out.append('<text x="%d" y="%d" class="lbl">%s</text>' % (pad, height - 4, hms(t0)))
    out.append('<text x="%d" y="%d" class="lbl" text-anchor="end">%s</text>' % (width, height - 4, hms(t1)))
    legend_x = pad + 10
    for label, s, colour in series:
        if not s:
            continue
        span = (t1 - t0) or 1
        coords = " ".join("%.1f,%.1f" % (pad + (t - t0) / span * (width - pad), (height - 20) - v / vmax * (height - 30)) for t, v in s)
        out.append('<polyline points="%s" fill="none" stroke="%s" stroke-width="1.3"/>' % (coords, colour))
        out.append('<text x="%d" y="12" class="lbl" fill="%s">%s</text>' % (legend_x, colour, html.escape(label)))
        legend_x += 10 + 7 * len(label)
    out.append("</svg></figure>")
    return "\n".join(out)


def main():
    args = sys.argv[1:]
    if args and args[0] == "--list":
        for p in find_logs():
            print(p)
        return
    path = args[0] if args else (find_logs() or [None])[-1]
    if not path or not os.path.isfile(path):
        print("No soak log found. Turn on [Soak] bSoakMonitor=1 in StarfieldRT.ini, play, then run this again.")
        print("Looked in: " + LOG_DIR)
        sys.exit(1)
    rows = parse(path)
    if not rows:
        print("The log has no readable lines: " + path)
        sys.exit(1)

    start_line = next((r for r in rows if r[3] == "START"), None)
    hbs = [(r[1], hb_fields(r[4])) for r in rows if r[3] == "HB"]
    duration = rows[-1][1]
    by_tag = collections.defaultdict(list)
    for r in rows:
        by_tag[r[3]].append(r)

    md = []
    w = md.append
    name = os.path.basename(path)
    w("# Starfield RT soak report: %s" % name)
    w("")
    if start_line:
        w(start_line[4])
        w("")
    live = [(t, h) for t, h in hbs if not h.get("load") and h.get("fade", 1) >= 1]
    w("- Run length: %s (%d heartbeats, %d with RT fully live, %d in loads or fade-in)." % (hms(duration), len(hbs), len(live), len(hbs) - len(live)))
    ended = rows[-1]
    w("- Last line: %s at %s (%s). If the game crashed, this is the last thing the plugin saw." % (ended[3], hms(ended[1]), ended[0]))
    w("")

    # ---------------- performance ----------------
    w("## Performance (RT live only)")
    fps = [h["fps"] for _, h in live if "fps" in h]
    low = [h["ms_1pct"] for _, h in live if "ms_1pct" in h]
    worst = [h["ms_max"] for _, h in live if "ms_max" in h]
    gpu = [h["gpu_rt"] for _, h in live if "gpu_rt" in h]
    if fps:
        w("- Rendered fps: average %.1f, median %.1f, worst 5%% of seconds %.1f, worst second %.1f." % (statistics.mean(fps), statistics.median(fps), pct(fps, 5), min(fps)))
        w("- 1%% low frame time (per second): median %.1f ms, worst %.1f ms. Longest single frame: %.0f ms." % (statistics.median(low), max(low), max(worst)))
    if gpu:
        w("- Plugin GPU time (sum of passes): average %.2f ms, 95th percentile %.2f ms, max %.2f ms." % (statistics.mean(gpu), pct(gpu, 95), max(gpu)))
        passes = ["blas", "tlas", "sun", "soft", "refl", "gi", "lamps", "glass", "capture", "guides"]
        parts = []
        for p in passes:
            v = [h.get("g_" + p, 0.0) for _, h in live]
            if v and max(v) > 0:
                parts.append("%s %.2f (p95 %.2f)" % (p, statistics.mean(v), pct(v, 95)))
        w("- Per pass, average ms: " + ", ".join(parts) + ".")
    cpu = [h["cpu_rt"] for _, h in live if "cpu_rt" in h]
    if cpu:  # 0.5.208
        cparts = []
        for p in ("scene", "skin", "tlas", "sun", "refl", "gi", "lamps", "glass", "soak"):
            v = [h.get("c_" + p, 0.0) for _, h in live]
            if v and max(v) > 0:
                cparts.append("%s %.2f" % (p, statistics.mean(v)))
        w("- Plugin CPU time per frame (render thread): average %.2f ms, worst frame %.1f ms; by section (skin and TLAS are parts of scene): %s." % (
            statistics.mean(cpu), max(h.get("cpu_max", 0) for _, h in live), ", ".join(cparts)))
    hitches = by_tag.get("HITCH", [])
    w("- Hitches (a frame over 3x the median and 50 ms): %d." % len(hitches))
    for r in sorted(hitches, key=lambda r: -float(re.search(r"took ([\d.]+)", r[4]).group(1)) if re.search(r"took ([\d.]+)", r[4]) else 0)[:10]:
        w("  - %s: %s" % (hms(r[1]), r[4]))
    w("")

    # ---------------- memory ----------------
    w("## Memory")
    # 0.5.207: the trend only counts once the game has settled (3 minutes after the first live second): start-up loading
    # alone took VRAM from 4 to 10 GB in the first test and showed up as a "leak".
    settle_t = (live[0][0] + 180.0) if live else 0.0
    settled = [(t, h) for t, h in live if t >= settle_t]
    if len(settled) < 60:
        w("- (The run is too short for a memory trend: it needs more than 4 minutes of live RT.)")
    for key, label in (("vram_mb", "VRAM in use"), ("ram_mb", "Game RAM (working set)"), ("blas_mb", "BLAS memory")):
        pts = [(t, h[key]) for t, h in live if h.get(key)]
        if len(pts) < 2:
            continue
        spts = [(t, h[key]) for t, h in settled if h.get(key)]
        sl = slope_per_hour([p[0] for p in spts], [p[1] for p in spts]) if len(spts) >= 60 else 0.0
        flag = " **<- keeps growing: possible leak**" if sl > 300 and len(spts) > 1200 else ""
        trend = ("trend after the first 3 minutes %+.0f MB per hour%s" % (sl, flag)) if len(spts) >= 60 else "no trend yet"
        w("- %s: start %.0f MB, end %.0f MB, peak %.0f MB, %s." % (label, pts[0][1], pts[-1][1], max(p[1] for p in pts), trend))
    budget = [h.get("vram_budget_mb", 0) for _, h in live if h.get("vram_budget_mb")]
    if budget:
        over = sum(1 for _, h in live if h.get("vram_budget_mb") and h.get("vram_mb", 0) > 0.95 * h["vram_budget_mb"])
        w("- Seconds with VRAM above 95%% of the budget: %d." % over)
    w("")

    # ---------------- stability ----------------
    w("## Stability")
    gpu_events = by_tag.get("GPU", [])
    removed = [r for r in gpu_events if "REMOVED" in r[4]]
    w("- GPU device removed: %s." % ("YES at " + ", ".join(hms(r[1]) for r in removed) + " (see the DRED report in Starfield RT.log)" if removed else "no"))
    w("- Scene builds skipped while waiting for the GPU: %d frames. Dark frames (no RT lighting): %d." % (
        int(sum(h.get("gpu_skip", 0) for _, h in hbs)), int(sum(h.get("dark", 0) for _, h in hbs))))
    rr = by_tag.get("RR", [])
    w("- Ray Reconstruction changes: %d." % len(rr))
    for r in rr[:15]:
        w("  - %s: %s" % (hms(r[1]), r[4]))
    loads = [r for r in by_tag.get("LOAD", []) if r[4].startswith("scene loading")]
    w("- Loads: %d." % len(loads))
    keys = by_tag.get("KEY", [])
    if keys:
        w("- Hotkeys and toggles during the run: %d (listed in the timeline below)." % len(keys))
    w("")

    # ---------------- shadows ----------------
    w("## Shadow pops and flicker (screen watcher)")
    pops = by_tag.get("POP", [])
    flick = by_tag.get("FLICKER", [])
    shim = by_tag.get("SHIMMER", [])
    light_tags = ("RPOP", "RFLICK", "GIPOP", "GIFLICK", "LPOP", "LFLICK")  # 0.5.208
    tot_pops = int(sum(h.get("pops", 0) for _, h in hbs))
    tot_flick = int(sum(h.get("flickers", 0) for _, h in hbs))
    tot_shim = int(sum(h.get("shimmer", 0) for _, h in hbs))
    hours = max(sum(1 for _, h in live) / 3600.0, 1e-6)
    seen = sum(h.get("tiles_seen", 0) for _, h in hbs)
    still = sum(h.get("tiles_still", 0) for _, h in hbs)
    w("- Watched frames: %d, %d of them steady enough to judge (%.0f%%)." % (seen, still, 100.0 * still / seen if seen else 0))
    w("- Detected: %d pops, %d flickers, %d shimmering tiles (%.0f pops and %.0f flickers per hour of live RT)." % (tot_pops, tot_flick, tot_shim, tot_pops / hours, tot_flick / hours))
    heads = [r for r in pops + flick + shim if r[4].startswith("#") and " render frame " in r[4]]
    light_heads = [r for t in light_tags for r in by_tag.get(t, []) if r[4].startswith("#") and " render frame " in r[4]]
    caused = collections.Counter()
    with_change = 0
    for r in heads:
        m = re.search(r"\((\d+) near and in view\)", r[4])
        if m and int(m.group(1)) > 0:
            with_change += 1
    w("- Of the %d detailed events, %d had a scene change near the camera in the same frames (the likely cause)." % (len(heads), with_change))
    # culprits named in the detail lines
    for r in pops + flick + shim:
        if r[4].startswith("#") and " render frame " not in r[4]:
            m = RECORD.search(r[4])
            wm = re.search(r"from the camera: (.*)$", r[4])
            what = re.sub(r"-?\d+ -> -?\d+", "", wm.group(1)).replace("was out: ", "").strip() if wm else "?"
            if m:
                caused[(m.group(2), m.group(3), what)] += 1
    if caused:
        w("- Scene changes named next to pops/flickers, by family, material and kind:")
        for (fam, mat, kind), n in caused.most_common(15):
            w("  - family %s material %s, %s: %d" % (fam, mat, kind, n))
    w("")

    # ---------------- probes ----------------
    w("## What the probes found")
    probes = by_tag.get("PROBE", [])
    blockers = collections.Counter()
    infront = collections.Counter()
    for r in probes:
        m = re.search(r"sun BLOCKED [\d.]+ m from the surface by record \d+ \(family (\d+), material (\d+), mesh (\d+), (\d+) tris, ~([\d.]+) m", r[4])
        if m and "(pop)" in r[4]:
            blockers[(m.group(1), m.group(2), m.group(3), m.group(4), m.group(5))] += 1
    for r in by_tag.get("SWEEP", []):
        for m in re.finditer(r"record (\d+) \(family (\d+), material (\d+), mesh (\d+), (\d+) tris, ~([\d.]+) m[^)]*\) placed at \([^)]*\) x(\d+) \(up to ([\d.]+) m in front", r[4]):
            infront[(m.group(2), m.group(3), m.group(4), m.group(5), m.group(6))] += int(m.group(7))
    w("- Auto probes at pops: %d. Sun blockers they found, most frequent first (family, material, mesh, triangles, size):" % sum(1 for r in probes if "(pop)" in r[4]))
    for k, n in blockers.most_common(15):
        w("  - family %s, material %s, mesh %s, %s tris, ~%s m: %d pop(s)" % (k + (n,)))
    sweeps = by_tag.get("SWEEP", [])
    w("- Sweeps: %d. Camera rays that hit an RT object IN FRONT of the visible surface (things the game doesn't draw there: phantoms, floating stand-ins):" % len(sweeps))
    if not infront:
        w("  - none")
    for k, n in infront.most_common(15):
        w("  - family %s, material %s, mesh %s, %s tris, ~%s m: %d sample(s)" % (k + (n,)))
    w("")

    # ---------------- scene churn ----------------
    # 0.5.207: hot spots: the same screen area flagged again and again from the same place
    hb_times = [t for t, _ in hbs]
    def cam_at(t):
        import bisect
        i = min(max(bisect.bisect_left(hb_times, t), 0), len(hbs) - 1) if hbs else -1
        c = hbs[i][1].get("cam") if i >= 0 else None
        return (round(c[0] / 5) * 5, round(c[1] / 5) * 5, round(c[2] / 5) * 5) if c and len(c) == 3 else None
    spots = collections.Counter()
    spot_kinds = collections.defaultdict(collections.Counter)
    for r in heads:
        m = re.search(r"at screen \(([\d.]+), ([\d.]+)\)", r[4])
        if not m:
            continue
        key = (cam_at(r[1]), round(float(m.group(1)) * 10) / 10, round(float(m.group(2)) * 10) / 10)
        spots[key] += 1
        spot_kinds[key][r[3]] += 1
    w("")
    w("## Hot spots (the same screen area flagged again and again from one place)")
    hot = [(k, n) for k, n in spots.most_common(10) if n >= 3]
    if not hot:
        w("- none")
    for (cam, u, v), n in hot:
        w("- %d events at screen (%.1f, %.1f), camera near %s: %s" % (n, u, v, cam, ", ".join("%s x%d" % kv for kv in spot_kinds[(cam, u, v)].items())))
    w("")

    w("## Scene changes near the camera (journal)")
    sums = collections.Counter()
    for _, h in live:
        for k in ("sc_appear", "sc_vanish", "sc_mesh", "sc_mask", "sc_group"):
            sums[k] += h.get(k, 0)
    w("- While live: %d joined, %d left, %d switched mesh, %d changed ray mask, %d changed hit group (objects within 60 m)." % (
        sums["sc_appear"], sums["sc_vanish"], sums["sc_mesh"], sums["sc_mask"], sums["sc_group"]))
    churn = collections.Counter()
    reasons = collections.Counter()
    for r in by_tag.get("CHANGE", []):
        m = RECORD.search(r[4])
        what = r[4].rsplit(": ", 1)[-1]
        if m:
            churn[(m.group(1), m.group(2), m.group(3))] += 1
        rm = re.search(r"\((?:was out: )?([a-z ]+)\)$", what)
        reasons[what.split(" (")[0] + (" / " + rm.group(1) if rm else "")] += 1
    if reasons:
        w("- Logged changes by kind and reason:")
        for k, n in reasons.most_common(12):
            w("  - %s: %d" % (k, n))
    if churn:
        w("- Records that changed most often (record, family, material): " + ", ".join("%s (%s/%s) x%d" % (k + (n,)) for k, n in churn.most_common(10)))
    # 0.5.207: CHURN lines (every journal entry, summed every 5 s)
    churn_kinds = collections.Counter()
    churn_objs = collections.defaultdict(set)
    for r in by_tag.get("CHURN", []):
        for m in re.finditer(r"\| (\d+) x family (\d+) material (\d+): (.*?) \((\d+) object\(s\), most: record (\d+)", r[4]):
            k = (m.group(2), m.group(3), m.group(4))
            churn_kinds[k] += int(m.group(1))
            churn_objs[k].add(m.group(6))
    if churn_kinds:
        w("- What keeps changing (all sizes, summed from the CHURN lines):")
        for (fam, mat, what), n in churn_kinds.most_common(12):
            w("  - family %s material %s, %s: %d (top records: %s)" % (fam, mat, what, n, ", ".join(sorted(churn_objs[(fam, mat, what)])[:5])))
    w("")

    # ---------------- 0.5.208: light watcher ----------------
    w("## Reflection, GI and lamp flicker (light watcher)")
    lseen = sum(h.get("light_seen", 0) for _, h in hbs)
    lstill = sum(h.get("light_still", 0) for _, h in hbs)
    w("- Watched frames: %d, %d steady enough to judge (lined up for camera turns)." % (lseen, lstill))
    for label, a, b in (("RT reflections", "rpops", "rflick"), ("GI", "gipops", "giflick"), ("lamp lighting", "lpops", "lflick")):
        w("- %s: %d jumps that stayed, %d that came back (flicker)." % (label, int(sum(h.get(a, 0) for _, h in hbs)), int(sum(h.get(b, 0) for _, h in hbs))))
    w("- Note: the game's own blinking lights and signs show up here too; check the pictures.")
    w("")

    # ---------------- 0.5.208: places ----------------
    w("## Events by place")
    places = [(r[1], r[4]) for r in by_tag.get("PLACE", [])]
    def place_at(t):
        cur = "(before the first place line)"
        for pt, name in places:
            if pt <= t:
                cur = name
            else:
                break
        return cur
    by_place = collections.defaultdict(collections.Counter)
    for r in heads + light_heads + by_tag.get("CHAR", []) + by_tag.get("HITCH", []) + by_tag.get("MARK", []):
        if r[3] == "MARK" and "user mark" not in r[4]:
            continue
        by_place[place_at(r[1])][r[3]] += 1
    if not by_place:
        w("- none")
    for name, cnt in sorted(by_place.items(), key=lambda kv: -sum(kv[1].values())):
        w("- %s: %s" % (name, ", ".join("%s x%d" % kv for kv in cnt.most_common())))
    w("")

    # ---------------- characters ----------------
    w("## Character shadows")
    chars = by_tag.get("CHAR", [])
    w("- Copies that exploded, collapsed or broke (CHAR): %d logged (%d counted)." % (len(chars), int(sum(h.get("char_anom", 0) for _, h in hbs))))
    for r in chars[:15]:
        w("  - %s: %s" % (hms(r[1]), r[4]))
    if live:
        ch = {k: int(sum(h.get(k, 0) for _, h in live)) for k in ("ch_gain", "ch_hand", "ch_drop", "ch_mesh", "ch_bad", "ch_alloc")}
        over = [h.get("skin_over", 0) for _, h in live]
        w("- Slot events while live: %d new copies, %d handovers, %d dropped, %d mesh changes, %d unusable meshes, %d allocation failures." % (
            ch["ch_gain"], ch["ch_hand"], ch["ch_drop"], ch["ch_mesh"], ch["ch_bad"], ch["ch_alloc"]))
        w("- Seconds with characters beyond the slots: %d (most at once: %d)." % (sum(1 for o in over if o > 0), max(over) if over else 0))
    w("")

    # ---------------- marks ----------------
    marks = by_tag.get("MARK", [])
    w("## Your marks (Alt+Numpad .)")
    if not marks:
        w("- none")
    for r in marks:
        w("- %s: %s" % (hms(r[1]), r[4]))
    w("")

    # ---------------- 0.5.208: pictures, settings, debug ----------------
    pics = by_tag.get("PICTURE", [])
    w("## Pictures (before / at / after, the area boxed in red)")
    if not pics:
        w("- none")
    for r in pics:
        w("- %s: %s" % (hms(r[1]), r[4]))
    w("")
    sets = by_tag.get("SETTINGS", [])
    if sets:
        w("## Settings")
        for r in sets:
            w("- %s" % r[4][:600])
        w("")
    dbg = by_tag.get("DEBUG", [])
    if dbg:
        w("## Debug lines")
        for r in dbg:
            w("- %s" % r[4])
        w("")

    # ---------------- timeline ----------------
    w("## Timeline (events, not heartbeats or sweeps)")
    for r in rows:
        if r[3] in ("HB", "SWEEP", "PROBE", "CHANGE", "MARK", "START", "CHURN", "SETTINGS", "DEBUG", "PICTURE"):
            continue
        if r[3] in ("POP", "FLICKER", "SHIMMER") + light_tags and not (r[4].startswith("#") and " render frame " in r[4]):
            continue
        w("- %s %s %s" % (hms(r[1]), r[3], r[4][:300]))

    text = "\n".join(md) + "\n"
    base = os.path.splitext(path)[0]
    folder, stem = os.path.split(base)
    md_path = os.path.join(folder, "Soak Report " + stem.replace("Soak ", "") + ".md")
    with open(md_path, "w", encoding="utf-8") as f:
        f.write(text)

    # ---------------- HTML ----------------
    per_min = collections.defaultdict(lambda: [0, 0, 0])
    for t, h in hbs:
        m = int(t // 60) * 60
        per_min[m][0] += h.get("pops", 0)
        per_min[m][1] += h.get("flickers", 0)
    for r in hitches:
        per_min[int(r[1] // 60) * 60][2] += 1
    mins = sorted(per_min)
    charts = [
        svg_chart("Rendered fps (per second)", [("fps", [(t, h.get("fps", 0)) for t, h in hbs], "#3b82f6")]),
        svg_chart("Plugin GPU ms (sum of passes) and the 1% low frame time", [
            ("gpu_rt ms", [(t, h.get("gpu_rt", 0)) for t, h in hbs], "#f59e0b"),
            ("1% low ms", [(t, h.get("ms_1pct", 0)) for t, h in hbs], "#ef4444")], unit=""),
        svg_chart("Memory (MB)", [
            ("VRAM", [(t, h.get("vram_mb", 0)) for t, h in hbs], "#8b5cf6"),
            ("RAM", [(t, h.get("ram_mb", 0)) for t, h in hbs], "#10b981"),
            ("BLAS", [(t, h.get("blas_mb", 0)) for t, h in hbs], "#64748b")]),
        svg_chart("Pops, flickers and hitches per minute", [
            ("pops", [(m, per_min[m][0]) for m in mins], "#ef4444"),
            ("flickers", [(m, per_min[m][1]) for m in mins], "#f59e0b"),
            ("hitches", [(m, per_min[m][2]) for m in mins], "#3b82f6")]),
    ]
    body = []
    for line in md:
        if line.startswith("# "):
            body.append("<h1>%s</h1>" % html.escape(line[2:]))
            body.append("\n".join(charts))
        elif line.startswith("## "):
            body.append("<h2>%s</h2>" % html.escape(line[3:]))
        elif line.startswith("  - "):
            body.append('<p class="sub">%s</p>' % html.escape(line[4:]))
        elif line.startswith("- ") and ": #" in line and ".png (frames" in line:
            m = re.search(r": ([^:]+\\[^\\]+\.png) \(frames", line)
            body.append("<p>%s</p>" % html.escape(line[2:]))
            if m:
                import urllib.parse
                body.append('<img src="%s" style="max-width:100%%;image-rendering:pixelated" loading="lazy">' % html.escape(urllib.parse.quote(m.group(1).replace("\\", "/"))))
        elif line.startswith("- "):
            body.append("<p>%s</p>" % html.escape(line[2:]).replace("**", ""))
        elif line:
            body.append("<p>%s</p>" % html.escape(line))
    page = """<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Starfield RT Soak Report</title><style>
:root{--bg:#fff;--fg:#1f2328;--mut:#656d76;--line:#d0d7de}
@media (prefers-color-scheme:dark){:root{--bg:#0d1117;--fg:#e6edf3;--mut:#8b949e;--line:#30363d}}
body{background:var(--bg);color:var(--fg);font:14px/1.5 system-ui,sans-serif;max-width:1000px;margin:0 auto;padding:16px}
h1{font-size:20px}h2{font-size:16px;margin-top:28px;border-bottom:1px solid var(--line)}
p{margin:4px 0}.sub{margin-left:20px;color:var(--mut);font-size:13px}
figure{margin:12px 0}figcaption{color:var(--mut);font-size:12px}svg{width:100%;height:auto}
.axis,.grid{stroke:var(--line)}.grid{stroke-dasharray:3 3}.lbl{fill:var(--mut);font-size:10px}
</style></head><body>""" + "\n".join(body) + "</body></html>"
    html_path = os.path.join(folder, "Soak Report " + stem.replace("Soak ", "") + ".html")
    with open(html_path, "w", encoding="utf-8") as f:
        f.write(page)
    print(text)
    print("Written: " + md_path)
    print("Written: " + html_path)


if __name__ == "__main__":
    main()
