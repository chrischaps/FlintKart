#!/usr/bin/env python3
"""
audio_mix.py — FlintKart's mix, measured (#84).

The mix is what the mixer says, not a table kept by hand. The sound playtest
(playtests/sound.rhai) drives a stepped race on Oval Plus and reads the
mixer at six named moments (the grid, lights out, top speed, a drift boost,
the final-lap call, the finish): the main track, each bus, and every sound
playing, after its volume, its distance from the ears and its pan, with the
listener's distance from the kart. This runs it and prints what it read.

Usage:
    python tools/audio_mix.py                  # run the playtest, print the mix
    python tools/audio_mix.py --write          # ...and rewrite docs/audio-mix.md
    python tools/audio_mix.py --report r.json  # read a playtest report instead
    python tools/audio_mix.py --json           # the measured moments as JSON
    python tools/audio_mix.py lap [out.wav]    # the same race through flint-player
                                               #   --frame-step --sound-out, checked
                                               #   against the playtest's meters
    python tools/audio_mix.py files            # each file's own loudness as mastered

The binaries: $FLINT and $FLINT_PLAYER, else engine/target/release/. The
playtest exits 1 when an assertion fails (a clip, a call played twice, a
missing sound under --strict); this prints the mix either way and exits
with it.
"""

import glob
import json
import math
import os
import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
RELEASE = ROOT / "engine" / "target" / "release"
EXE = ".exe" if os.name == "nt" else ""
FLINT = os.environ.get("FLINT", str(RELEASE / f"flint{EXE}"))
PLAYER = os.environ.get("FLINT_PLAYER", str(RELEASE / f"flint-player{EXE}"))
SCENE = "scenes/oval_plus.scene.toml"
DOC = ROOT / "docs" / "audio-mix.md"
MOMENTS = ["grid", "lights_out", "top_speed", "drift_boost", "final_lap", "finish"]
ABOUT = {
    "grid": "the countdown's first beep, the player revving, rivals idling under",
    "lights_out": "GO, the world ducked under the call, rivals coming up to full",
    "top_speed": "the first time the kart is at 97% of its top speed",
    "drift_boost": "a tier-3 drift let go: the boost, its kick, the engine pushed high",
    "final_lap": "the final-lap call over the race",
    "finish": "the finish sting and the lap call, the camera's slow-motion orbit",
}
# The playtest's own frame (PLAYTEST_STEP) and seed are flint-player's
# --frame-step ones, so `lap` records the race the playtest measured
FRAME_STEP = "0.016666666666666666"  # 1/60 exactly as a double; 0.016666667 is not, and the race drifts


def playtest_args(report):
    # pilot.rhai first: its entity is `playtest`, the name `lap` gives it,
    # so the scripts run in the same order in both and it is the same race
    return [FLINT, "--json", "playtest", SCENE, "--strict", "--timeout", "150",
            "--test-script", "playtests/pilot.rhai", "--test-script", "playtests/sound.rhai",
            "--input-script", "playtests/sound.input", "--report", str(report)]


def run_playtest(report):
    print(f"flint playtest {SCENE} (a stepped race, about 90 s)...", file=sys.stderr)
    r = subprocess.run(playtest_args(report), cwd=ROOT, capture_output=True, text=True,
                       encoding="utf-8", errors="replace")
    if not pathlib.Path(report).exists():
        sys.exit(f"the playtest wrote no report:\n{r.stdout[-2000:]}\n{r.stderr[-2000:]}")
    return r.returncode


def short(name):
    return pathlib.Path(name).stem


def who_label(s):
    w = s["who"]
    if w == "sfx":
        # sfx.rhai plays the player's own one-shots flat and a rival's placed
        return "rival" if s.get("placed") else "you"
    for p in ("player_", "ai1_", "ai2_", "ai3_", "ai4_", "ai5_"):
        if w.startswith(p):
            return "you" if p == "player_" else p[:-1]
    if w.endswith("_audio_ctrl"):
        return w[:-len("_audio_ctrl")]
    return w


def db(x):
    return "silent" if x <= -100 else f"{x:.1f}"


def table(moment):
    """The moment's sounds, loudest first, rivals' same layers folded together."""
    rows = {}
    for s in moment["sounds"]:
        who = who_label(s)
        rival = who.startswith("ai") and len(who) == 3
        key = (short(s["name"]), "rivals" if rival else who, s["bus"])
        e = rows.setdefault(key, {"name": key[0], "who": key[1], "bus": key[2], "power": 0.0,
                                  "peak": 0.0, "made": s["made_db"], "away": [], "n": 0})
        e["power"] += 10 ** (s["rms_db"] / 10)
        e["peak"] = max(e["peak"], 10 ** (s["peak_db"] / 20))
        e["made"] = max(e["made"], s["made_db"])
        if s["away_m"] >= 0:
            e["away"].append(s["away_m"])
        e["n"] += 1
    out = []
    for e in rows.values():
        out.append({
            "name": e["name"] + (f" x{e['n']}" if e["n"] > 1 else ""),
            "who": e["who"], "bus": e["bus"],
            "rms_db": round(10 * math.log10(e["power"]), 1) if e["power"] > 0 else -120.0,
            "peak_db": round(20 * math.log10(e["peak"]), 1) if e["peak"] > 0 else -120.0,
            "made_db": e["made"],
            "away_m": round(sum(e["away"]) / len(e["away"]), 1) if e["away"] else None,
        })
    out.sort(key=lambda r: -r["rms_db"])
    return out


def load(report):
    d = json.loads(pathlib.Path(report).read_text(encoding="utf-8"))
    log = d.get("log", {})
    moments = {m: log.get("mix." + m) for m in MOMENTS}
    return d, log, moments


def print_mix(d, log, moments):
    passed = (d.get("verdict") or {}).get("passed")
    print(f"FlintKart's mix, measured: {SCENE}, the sound playtest "
          f"({'passed' if passed and not d.get('failures') else 'FAILED'})\n")
    for name in MOMENTS:
        m = moments[name]
        if not m:
            print(f"== {name}: never came\n")
            continue
        buses = "  ".join(f"{b} {db(v['rms_db'])}/{db(v['peak_db'])}" for b, v in sorted(m["buses"].items()))
        print(f"== {name} at {m['at']:.2f} s ({ABOUT[name]})")
        print(f"   main {m['rms_db']:.1f} dBFS RMS, peak {m['peak_db']:.1f}   ears {m['ears_m']:.1f} m "
              f"from the kart   {m['speed']:.1f} m/s")
        print(f"   buses rms/peak: {buses}")
        print(f"   {'sound':<22}{'who':<14}{'bus':<7}{'heard':>7}{'peak':>7}{'made':>7}{'away':>7}")
        for r in table(m)[:10]:
            away = f"{r['away_m']:.1f}" if r["away_m"] is not None else "flat"
            print(f"   {r['name']:<22}{r['who']:<14}{r['bus']:<7}{r['rms_db']:>7.1f}{r['peak_db']:>7.1f}"
                  f"{r['made_db']:>7.1f}{away:>7}")
        print()
    lo = log.get("loudest", {})
    print(f"Loudest frame of the race: {lo.get('peak')} of full scale ({lo.get('peak_db')} dBFS) at "
          f"{lo.get('at')} s; {lo.get('frames_at_full_scale')} frames at full scale")
    lf = log.get("loudest_frame")
    if lf:
        top = ", ".join(f"{short(s['name'])} {s['peak']}" for s in lf["sounds"][:4])
        print(f"  playing then: {top}")
    print(f"Calls: {log.get('countdown_beeps')} beeps, {log.get('countdown_go')} GO, "
          f"{log.get('lap_calls')} lap, {log.get('final_lap_calls')} final lap, "
          f"{log.get('finish_calls')} finish; {log.get('drift_boosts')} drift boost(s)")
    for f in d.get("failures", []):
        print(f"FAILED: {f.get('message')}")


def write_doc(d, log, moments):
    lines = [
        "# FlintKart's mix, measured",
        "",
        "Written by `python tools/audio_mix.py --write` from the sound playtest",
        "(`playtests/sound.rhai`, FlintKart #84): a stepped race on Oval Plus, the",
        "player's kart driven by `playtests/pilot.rhai`, read off the mixer at six",
        "moments. Don't edit it by hand; run the tool after a change to a volume, a",
        "bus or a generated sound, and commit what it writes.",
        "",
        "- **heard**: dBFS RMS over the moment's 0.5 s (game time) as the sound",
        "  reaches its bus: after its volume, its distance from the listener and its",
        "  pan. A sound that starts part-way reads quieter than its own level.",
        "- **peak**: the loudest frame's peak of it, in dBFS.",
        "- **made**: the same sound where it is made (its file times its volume),",
        "  before distance; **away**: metres from the listener (flat: not placed).",
        "- **ears**: the listener's distance from the kart. The listener is the",
        "  chase camera, so the player's own engine, tyres and placed one-shots are",
        "  heard from there, not from the seat.",
        "- Buses are `rms / peak` dBFS. `world` and `calls` are under `sfx`.",
        "",
    ]
    lo = log.get("loudest", {})
    lines += [
        f"**Loudest frame of the race:** {lo.get('peak')} of full scale "
        f"({lo.get('peak_db')} dBFS) at {lo.get('at')} s, "
        f"{lo.get('frames_at_full_scale')} frames at full scale. The playtest fails at 1.0.",
        "",
    ]
    lf = log.get("loudest_frame")
    if lf:
        lines.append("Playing in that frame (each sound's own peak into its bus): " + ", ".join(
            f"{short(s['name'])} ({who_label(s)}) {s['peak']}" for s in lf["sounds"][:6]) + ".")
        lines.append("")
    lines += [
        "| moment | at (s) | speed (m/s) | ears (m) | main rms | main peak | "
        + " | ".join(sorted(next(m for m in moments.values() if m)["buses"])) + " |",
        "|---|---:|---:|---:|---:|---:|" + "---:|" * len(next(m for m in moments.values() if m)["buses"]),
    ]
    for name in MOMENTS:
        m = moments[name]
        if not m:
            lines.append(f"| {name} | never came | | | | | |")
            continue
        buses = " | ".join(f"{db(v['rms_db'])} / {db(v['peak_db'])}" if v["rms_db"] > -100 else "silent"
                           for _, v in sorted(m["buses"].items()))
        lines.append(f"| {name} | {m['at']:.2f} | {m['speed']:.1f} | {m['ears_m']:.1f} | "
                     f"{m['rms_db']:.1f} | {m['peak_db']:.1f} | {buses} |")
    lines.append("")
    for name in MOMENTS:
        m = moments[name]
        if not m:
            continue
        lines += [f"## {name} ({m['at']:.2f} s)", "", ABOUT[name][0].upper() + ABOUT[name][1:] + f". Ears {m['ears_m']:.1f} m from the kart.", "",
                  "| sound | who | bus | heard | peak | made | away (m) |", "|---|---|---|---:|---:|---:|---:|"]
        for r in table(m):
            if r["rms_db"] < -60:
                continue
            away = f"{r['away_m']:.1f}" if r["away_m"] is not None else "flat"
            lines.append(f"| {r['name']} | {r['who']} | {r['bus']} | {r['rms_db']:.1f} | {r['peak_db']:.1f} | "
                         f"{r['made_db']:.1f} | {away} |")
        lines.append("")
    lines += [
        "## The calls",
        "",
        f"{log.get('countdown_beeps')} countdown beeps, {log.get('countdown_go')} GO, "
        f"{log.get('lap_calls')} lap calls (one at each line, the last under the finish), "
        f"{log.get('final_lap_calls')} final-lap call, {log.get('finish_calls')} finish. "
        f"The player finished in {log.get('player_finish_time')} s.",
        "",
    ]
    DOC.write_text("\n".join(lines), encoding="utf-8", newline="\n")
    (DOC.with_suffix(".json")).write_text(json.dumps({"log": log}, indent=1, sort_keys=True) + "\n",
                                          encoding="utf-8", newline="\n")
    print(f"wrote {DOC.relative_to(ROOT)} and {DOC.with_suffix('.json').relative_to(ROOT)}", file=sys.stderr)


def lap(wav, report=None):
    """The playtest's race through flint-player, stepped, its sound written to
    `wav`; then the file's levels at each moment beside the meters'."""
    import numpy as np
    import soundfile as sf
    scene = ROOT / "scenes" / "_sound_lap.scene.toml"
    pilot = ROOT / "scripts" / "_sound_pilot.rhai"
    pilot.write_text((ROOT / "playtests" / "pilot.rhai").read_text(encoding="utf-8"), encoding="utf-8")
    scene.write_text((ROOT / SCENE).read_text(encoding="utf-8") + (
        "\n\n# audio_mix.py lap: the sound playtest's pilot, as the playtest names it\n"
        "[entities.playtest]\n[entities.playtest.script]\nsource = \"_sound_pilot.rhai\"\n"),
        encoding="utf-8")
    save = tempfile.mkdtemp(prefix="sound_lap_save_")
    try:
        args = [PLAYER, str(scene.relative_to(ROOT)), "--frame-step", FRAME_STEP, "--exit-after", "88",
                "--input-script", "playtests/sound.input", "--sound-out", str(wav), "--save-dir", save]
        print("flint-player " + " ".join(args[1:]), file=sys.stderr)
        r = subprocess.run(args, cwd=ROOT, capture_output=True, text=True, encoding="utf-8", errors="replace",
                           env=dict(os.environ, RUST_LOG="info"))
        finish = [l for l in r.stderr.splitlines() if "player_kart finished" in l]
        print(finish[-1].split("script: ")[-1] if finish else "the player never finished", file=sys.stderr)
    finally:
        scene.unlink(missing_ok=True)
        pilot.unlink(missing_ok=True)
    x, sr = sf.read(str(wav), always_2d=True)
    peak = np.abs(x).max(axis=1)
    i = int(peak.argmax())
    print(f"{wav}: {len(x) / sr:.1f} s at {sr} Hz; loudest sample {peak[i]:.3f} at {i / sr:.3f} s; "
          f"{int((peak >= 1.0).sum())} samples at full scale")
    if report and pathlib.Path(report).exists():
        _, log, moments = load(report)
        print(f"\n{'moment':<12}{'at':>8}{'meter rms':>11}{'wav rms':>9}{'meter peak':>12}{'wav peak':>10}")
        for name in MOMENTS:
            m = moments[name]
            if not m:
                continue
            # the mixer runs a frame of sound a frame, so the slow-motion
            # finish holds more sound than its game seconds
            span = m["frames"] / 60.0 if "frames" in m else m["seconds"]
            a, b = int(m["at"] * sr), int((m["at"] + span) * sr)
            seg = x[a:b]
            rms = 20 * np.log10(np.sqrt(np.mean(seg ** 2)) + 1e-12)
            pk = 20 * np.log10(np.abs(seg).max() + 1e-12)
            print(f"{name:<12}{m['at']:>8.2f}{m['rms_db']:>11.1f}{rms:>9.1f}{m['peak_db']:>12.1f}{pk:>10.1f}")
        lo = log.get("loudest", {})
        print(f"\nloudest frame by the meter: {lo.get('peak')} at {lo.get('at')} s; "
              f"by the file: {peak[i]:.3f} at {i / sr:.3f} s")


def files():
    from audio_synth import AUDIO_DIR, loudest_window_rms, whole_rms
    import soundfile as sf
    print(f"{'file':<32}{'dBFS':>8}  (loudest 300 ms, high-passed; music: whole file)")
    for p in sorted(glob.glob(os.path.join(AUDIO_DIR, "*.ogg"))):
        x, _ = sf.read(p)
        name = os.path.basename(p)
        loud = whole_rms(x) if name.startswith("race_music") or name.startswith("menu_music") else loudest_window_rms(x)
        print(f"{name:<32}{loud:>8.1f}")


def main():
    args = sys.argv[1:]
    if args[:1] == ["files"]:
        files()
        return 0
    if args[:1] == ["lap"]:
        wav = pathlib.Path(args[1]) if len(args) > 1 else pathlib.Path(tempfile.gettempdir()) / "flintkart_lap.wav"
        report = args[args.index("--report") + 1] if "--report" in args else None
        lap(wav.resolve(), report)
        return 0
    if "--report" in args:
        report = args[args.index("--report") + 1]
        code = 0
    else:
        report = pathlib.Path(tempfile.gettempdir()) / "flintkart_sound_report.json"
        code = run_playtest(report)
    d, log, moments = load(report)
    if "--json" in args:
        print(json.dumps({"moments": moments, "log": {k: v for k, v in log.items() if not k.startswith("mix.")}},
                         indent=1))
    else:
        print_mix(d, log, moments)
    if "--write" in args:
        write_doc(d, log, moments)
    return code


if __name__ == "__main__":
    sys.exit(main())
