#!/usr/bin/env python3
"""
track_sound.py — the tracks sound like places, measured (#82).

For each race scene, one lap of playtests/places.rhai (with pilot.rhai
driving the player) on the game clock with no sound card: the crowd from
its loudest (passing the stands) to its quietest (the far side), with the
playtest's own assertions that it is a place and not a flat bed.

A track with a tunnel (dress_sound_stage's `rooms`) is played again with
every room's mix at 0 (a staged copy of the scene). A stepped race is the
same race both times, so the two differ only by the room:

- in the playtest's meters, the music and calls buses must match to the
  hundredth of a decibel all lap (the ring is the world bus's alone);
- through `flint-player --frame-step --sound-out` (a window, no sound card),
  wet minus dry is the ring itself, sample for sample: silence outside the
  tunnel, the room inside. It reports when the ring starts and ends against
  when the ears (the listener's nearest point on the road: the chase camera
  is behind the kart) were inside, and fails when it outlasts RING_GONE_S
  after the ears leave. The room's level can't be read off a bus's RMS: an
  equal-power reverb changes what a steady sound is, not how loud.

Usage:
    python tools/track_sound.py                       # all four race scenes
    python tools/track_sound.py lighthouse_bay        # one
    python tools/track_sound.py --json out.json       # ...and the traces, for plots
    python tools/track_sound.py --keep-wav DIR        # ...and keep the recordings

The binaries: $FLINT and $FLINT_PLAYER, else engine/target/release/. Exits 1
when a playtest assertion fails, a room never rings or outlasts the ears,
or the music or the calls move.
"""

import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
EXE = ".exe" if os.name == "nt" else ""
RELEASE = ROOT / "engine" / "target" / "release"
FLINT = os.environ.get("FLINT", str(RELEASE / f"flint{EXE}"))
PLAYER = os.environ.get("FLINT_PLAYER", str(RELEASE / f"flint-player{EXE}"))
SCENES = ["oval_plus", "lighthouse_bay", "mountain_switchback", "the_crossroads"]
RING_GONE_S = 1.0     # the issue's: the ring is gone within a second of leaving
SILENT_DB = -90.0     # wet minus dry under this (dBFS, 20 ms windows) is no ring
HOP_S = 0.02
FRAME_STEP = "0.016666666666666666"   # 1/60 as a double: the playtest's own step


def playtest(scene, report):
    args = [FLINT, "--json", "playtest", scene, "--strict", "--timeout", "150",
            "--test-script", "playtests/pilot.rhai", "--test-script", "playtests/places.rhai",
            "--report", str(report)]
    r = subprocess.run(args, cwd=ROOT, capture_output=True, text=True, encoding="utf-8", errors="replace")
    if not pathlib.Path(report).exists():
        sys.exit(f"{scene}: the playtest wrote no report:\n{r.stdout[-2000:]}\n{r.stderr[-2000:]}")
    d = json.loads(pathlib.Path(report).read_text(encoding="utf-8"))
    log = d.get("log", {})
    cols = log["trace_columns"]
    rows = []
    for k in sorted((k for k in log if k.startswith("trace.")), key=lambda k: int(k.split(".")[1])):
        rows += log[k]
    trace = [dict(zip(cols, row)) for row in rows]
    return r.returncode, d, log, trace


def staged(name, dry, pilot=False):
    """A copy of the race scene: with every room's mix at 0 (dress_sound_stage's
    rooms are t0, t1, mix, metres per t) when `dry`, and with the pilot as the
    `playtest` entity when `pilot`, so flint-player runs the playtest's race."""
    text = (ROOT / "scenes" / f"{name}.scene.toml").read_text(encoding="utf-8")
    if dry:
        m = re.search(r"\[entities\.dress_sound_stage\.sound_stage\]\nrooms = \[([^\]]*)\]", text)
        vals = [v.strip() for v in m.group(1).split(",") if v.strip()]
        for i in range(2, len(vals), 4):
            vals[i] = "0.0"
        text = text[:m.start(1)] + ", ".join(vals) + text[m.end(1):]
    if pilot:
        text += ("\n\n# track_sound.py: the playtest's pilot, as the playtest names it\n"
                 "[entities.playtest]\n[entities.playtest.script]\nsource = \"_track_sound_pilot.rhai\"\n")
    path = ROOT / "scenes" / f"_track_sound_{name}_{'dry' if dry else 'wet'}.scene.toml"
    path.write_text(text, encoding="utf-8")
    return path


def record(name, dry, seconds, wav):
    pilot = ROOT / "scripts" / "_track_sound_pilot.rhai"
    pilot.write_text((ROOT / "playtests" / "pilot.rhai").read_text(encoding="utf-8"), encoding="utf-8")
    scene = staged(name, dry, pilot=True)
    save = tempfile.mkdtemp(prefix="track_sound_save_")
    try:
        args = [PLAYER, str(scene.relative_to(ROOT)), "--frame-step", FRAME_STEP, "--exit-after", f"{seconds:.0f}",
                "--sound-out", str(wav), "--save-dir", save]
        subprocess.run(args, cwd=ROOT, capture_output=True, text=True, encoding="utf-8", errors="replace")
    finally:
        scene.unlink(missing_ok=True)
        pilot.unlink(missing_ok=True)
        shutil.rmtree(save, ignore_errors=True)
    if not wav.exists():
        sys.exit(f"{name}: flint-player wrote no {wav}")


def residue(wet_wav, dry_wav):
    """wet minus dry in 20 ms windows, dBFS, with the dry mix's own level."""
    import numpy as np
    import soundfile as sf
    w, sr = sf.read(str(wet_wav), always_2d=True)
    d, _ = sf.read(str(dry_wav), always_2d=True)
    n = min(len(w), len(d))
    hop = int(HOP_S * sr)
    k = (n // hop) * hop
    level = lambda x: 20 * np.log10(np.sqrt(np.mean(x[:k].reshape(-1, hop, x.shape[1]) ** 2, axis=(1, 2))) + 1e-12)
    return level(w[:n] - d[:n]), level(d[:n]), level(w[:n])


def span(t, a, b):
    return a <= t <= b if a <= b else (t >= a or t <= b)


def rooms_heard(trace, rooms, res_db, dry_db):
    out = []
    for room in rooms:
        inside = [r["t"] for r in trace if span(r["ears_t"], room["t0"], room["t1"])]
        if not inside:
            out.append({**room, "entered": None})
            continue
        t_in, t_out = inside[0], inside[-1]
        lo, hi = int((t_in - 1.5) / HOP_S), min(int((t_out + 4.0) / HOP_S), len(res_db))
        on = [i for i in range(max(lo, 0), hi) if res_db[i] > SILENT_DB]
        entry = {**room, "entered": t_in, "left": t_out, "inside_s": t_out - t_in, "ring_from": None}
        if on:
            peak = max(on, key=lambda i: res_db[i])
            entry.update(ring_from=on[0] * HOP_S, ring_to=(on[-1] + 1) * HOP_S, peak_db=float(res_db[peak]),
                         under_mix_db=float(dry_db[peak] - res_db[peak]),
                         gone_after_s=max(0.0, (on[-1] + 1) * HOP_S - t_out))
        out.append(entry)
    return out


def main():
    args = sys.argv[1:]
    dump = keep = None
    if "--json" in args:
        i = args.index("--json")
        dump = args[i + 1]
        del args[i:i + 2]
    if "--keep-wav" in args:
        i = args.index("--keep-wav")
        keep = pathlib.Path(args[i + 1])
        keep.mkdir(parents=True, exist_ok=True)
        del args[i:i + 2]
    names = args or SCENES
    failed = False
    everything = {}
    tmp = pathlib.Path(tempfile.mkdtemp(prefix="track_sound_"))
    for name in names:
        print(f"{name}: one lap...", file=sys.stderr)
        code, _, log, trace = playtest(f"scenes/{name}.scene.toml", tmp / f"{name}.json")
        failed |= code != 0
        crowd = log.get("crowd", {})
        rooms = log.get("rooms", [])
        entry = {"trace": trace, "crowd": crowd, "rooms": rooms, "crowds": log.get("crowds", [])}
        lo, hi = crowd.get("quietest", {}), crowd.get("loudest", {})
        print(f"\n{name}  ({'pass' if code == 0 else 'FAIL'}, {len(trace)} frames)")
        if hi:
            print(f"  crowd's gain (distance and pan; heard level beside it)"
                  f"\n    nearest  {hi['db']:6.1f} dB ({hi['heard_db']:6.1f} dBFS heard), {hi['near']:5.0f} m from its stands"
                  f"\n    farthest {lo['db']:6.1f} dB ({lo['heard_db']:6.1f} dBFS heard), {lo['near']:5.0f} m away"
                  f"  ({hi['db'] - lo['db']:.1f} dB apart)")
        if rooms:
            dry_scene = staged(name, dry=True)
            try:
                _, _, _, dry_trace = playtest(str(dry_scene.relative_to(ROOT)), tmp / f"{name}_dry.json")
            finally:
                dry_scene.unlink(missing_ok=True)
            by_t = {r["t"]: r for r in dry_trace}
            for k in ("music_db", "calls_db"):
                moved = max((abs(r[k] - by_t[r["t"]][k]) for r in trace if r["t"] in by_t), default=0.0)
                entry[k + "_moved"] = moved
                ok = moved < 0.05
                failed |= not ok
                print(f"  {k[:-3]} bus: {moved:.2f} dB at most from the dry run{'' if ok else '  (MOVED)'}")
            # through flint-player: the ring itself, wet minus dry
            seconds = trace[-1]["t"] + 3.0
            print(f"{name}: recording {seconds:.0f} s wet and dry...", file=sys.stderr)
            wavs = [(keep or tmp) / f"{name}_{v}.wav" for v in ("wet", "dry")]
            record(name, False, seconds, wavs[0])
            record(name, True, seconds, wavs[1])
            res_db, dry_db, wet_db = residue(*wavs)
            entry["residue"] = {"hop": HOP_S, "ring_db": res_db.round(1).tolist(), "dry_db": dry_db.round(1).tolist(),
                                "wet_db": wet_db.round(1).tolist()}
            outside = [x for i, x in enumerate(res_db) if not any(
                r.get("ring_from") is not None and r["ring_from"] <= i * HOP_S <= r["ring_to"]
                for r in rooms_heard(trace, rooms, res_db, dry_db))]
            heard = rooms_heard(trace, rooms, res_db, dry_db)
            entry["rooms_heard"] = heard
            for r in heard:
                if r["entered"] is None or r["ring_from"] is None:
                    print(f"  room t {r['t0']}-{r['t1']}: " + ("the ears never went in" if r["entered"] is None
                                                             else "no ring"))
                    failed = True
                    continue
                ok = r["gone_after_s"] <= RING_GONE_S
                failed |= not ok
                print(f"  room t {r['t0']}-{r['t1']} (mix {r['mix']}): ears inside {r['entered']:.2f}-{r['left']:.2f} s "
                      f"({r['inside_s']:.2f} s); ring {r['ring_from']:.2f}-{r['ring_to']:.2f} s, "
                      f"peak {r['peak_db']:.1f} dBFS ({r['under_mix_db']:.1f} dB under the mix), "
                      f"gone {r['gone_after_s']:.2f} s after the ears left{'' if ok else '  (TOO LONG)'}")
            rest = max(outside, default=-240.0)
            print("  elsewhere the two recordings are the same to the sample" if rest < -200 else
                  f"  elsewhere wet minus dry is at most {rest:.0f} dBFS")
        everything[name] = entry
    if dump:
        pathlib.Path(dump).write_text(json.dumps(everything), encoding="utf-8")
        print(f"\ntraces: {dump}", file=sys.stderr)
    shutil.rmtree(tmp, ignore_errors=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
