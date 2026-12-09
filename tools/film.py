"""The film play.chaps.dev shows a browser that can't run the game (#85).

The film is one take of the real Oval Plus race, played by an input script:
a lap recorded from the autopilot, replayed through the pad's own bindings.
`flint capture` films it on the game clock, so the take has the race's own
sound (Flint #2067) and two takes are the same frame for frame and sample
for sample.

    python tools/film.py record    # the autopilot drives; its inputs become
                                   #   web/film/kart-race.input.txt
    python tools/film.py capture   # flint capture web/film/kart-race.shots.toml
                                   #   --verify --encode mp4 (one take, twice)
    python tools/film.py web       # the take -> web/kart-race.mp4 and
                                   #   web/kart-poster.jpg, sized for the site

`capture` is the shot list's own command with the right folder and flags;
running `flint capture web/film/kart-race.shots.toml --encode mp4` from the
repository root does the same. Each step names the flint it runs
(`--flint`, else engine/target/release/flint.exe).

How a lap is recorded: a copy of the game under build/film/pilot/ gives the
player's kart a brain (a copy of ai_driver.rhai writing its kart's
vehicle_input and a `pilot_input` for drift and items) and a tape script
that logs, every frame, what the brain asked for. The copy is stepped
exactly as the capture steps (`--frame-step`, the same save, the same seed),
and the log becomes timed pad lines: the stick, the two triggers, the drift
shoulder and the item button, each turned back through its binding's dead
zone and the kart's steer curve so the vehicle reads what the brain wrote.
The brain draws no random numbers (its few draws become 0.5), so every
other script's draws are the ones the film's run makes. The replay is open
loop, so the tape also records where the kart was; `expect` lines in the
script hold the film's kart to the recorded lap, and a take that leaves it
fails.
"""
import argparse
import json
import math
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tomllib

ROOT = pathlib.Path(__file__).resolve().parent.parent
FILM = ROOT / "web" / "film"
SHOTS = FILM / "kart-race.shots.toml"
INPUT = FILM / "kart-race.input.txt"
SAVE = FILM / "seed"                   # the save every run starts from
BUILD = ROOT / "build" / "film"
STAGE = BUILD / "pilot"
TAKES = BUILD / "takes"
TAPE = BUILD / "tape.json"

# The bindings the script drives (config/input.toml) and the kart's shaping
# (prefabs/kart.prefab.toml): read at record time, so a change to either
# re-records right.
STEER_AXIS = "LeftStickX"
THROTTLE = "RightTrigger2"
BRAKE = "LeftTrigger2"
DRIFT = "LeftTrigger"
ITEM = "West"

PILOT_INPUT_SCHEMA = "pilot_input"

CTRL_ANCHOR = '        drift_input = is_action_pressed("drift");'
CTRL_HOOK = '''
        if has_component(me, "pilot_input") {  // FILM autopilot (#85)
            drift_input = get_field(me, "pilot_input", "drift");
        }'''

ITEM_ANCHOR = '    if is_action_just_pressed("use_item") {'
ITEM_HOOK = '''    {   // FILM autopilot (#85): the brain's item, where the player's goes
        let pk = get_entity("player_kart");
        if pk >= 0 && has_component(pk, "pilot_input") && get_field(pk, "pilot_input", "use_item") {
            set_field(pk, "pilot_input", "use_item", false);
            let held = get_field(pk, "item_holder", "held_item");
            if held != "none" {
                log("FILMITEM " + total_time() + " " + held);
                activate_item(pk, held);
                set_field(pk, "item_holder", "held_item", "none");
            }
        }
    }
'''

# Runs after pilot_brain (names order the scripts) and before player_kart's
# controller, so it reads what the brain wrote this frame. In the pilot's run
# it first snaps the brain's stick and pedals to the values the pad path
# makes of a grid of positions (TABLES, measured by `calibrate`), so every
# frame of the lap is one the script can play back exactly: an open-loop
# replay off by an ulp drifts into another race within seconds.
TAPE_SCRIPT = """// FILM tape (#85): what the brain asked for, every frame
{tables}
fn on_update() {
    let k = get_entity("player_kart");
    if k < 0 { return; }
    let piloted = has_component(k, "pilot_input");
    if piloted && STEER.len() > 0 {
        let s = get_field(k, "vehicle_input", "steer");
        let i = (clamp(s, -1.0, 1.0) * GRID).round().to_int();
        set_field(k, "vehicle_input", "steer", STEER[i + GRID.to_int()]);
        let t = (clamp(get_field(k, "vehicle_input", "throttle"), 0.0, 1.0) * GRID).round().to_int();
        set_field(k, "vehicle_input", "throttle", THROTTLE[t]);
        let b = (clamp(get_field(k, "vehicle_input", "brake"), 0.0, 1.0) * GRID).round().to_int();
        set_field(k, "vehicle_input", "brake", BRAKE[b]);
    }
    let p = get_world_position(k);
    let m = get_entity("race_manager");
    log("FILMTAPE " + total_time()
        + " " + get_field(k, "vehicle_input", "throttle")
        + " " + get_field(k, "vehicle_input", "steer")
        + " " + get_field(k, "vehicle_input", "brake")
        + " " + (piloted && get_field(k, "pilot_input", "drift"))
        + " " + p.x + " " + p.y + " " + p.z
        + " " + get_field(k, "race_progress", "current_lap")
        + " " + get_field(k, "race_progress", "spline_t")
        + " " + get_field(m, "race_state", "state")
        + " " + get_field(k, "drift_state", "state")
        + " " + get_field(k, "drift_state", "tier")
        + " " + get_field(k, "item_holder", "held_item")
        + " " + get_field(k, "kart_state", "speed"));
}
"""
NO_TABLES = "let GRID = 1000.0;\nlet STEER = [];\nlet THROTTLE = [];\nlet BRAKE = [];"
GRID = 1000

PILOT_SCENE = '''

# FILM autopilot (#85): the player's kart drives itself, at its own speed
[prefabs.player.overrides.kart.vehicle]
driver = "script"
[prefabs.player.overrides.kart.pilot_input]
throttle = 0.0

[entities.pilot_brain]
[entities.pilot_brain.transform]
position = [0, 0, 0]
[entities.pilot_brain.ai_driver]
kart = "player_kart"
skill = 1.0
line_offset = 0.0
lookahead = 14.0
speed_factor = 1.0
cornering_caution = 0.05
color_r = 0.86
color_g = 0.16
color_b = 0.12
name = "YOU"
aggression = 0.6
route_risk = 0.5
item_patience = 0.0
rubber_band = 0.0
wobble = 0.0
[entities.pilot_brain.script]
source = "pilot_driver.rhai"

[entities.pilot_tape]
[entities.pilot_tape.transform]
position = [0, 0, 0]
[entities.pilot_tape.script]
source = "pilot_tape.rhai"
'''

# ai_driver's curvature is + one way and its steering (and the controller's
# drift_direction, the steering's sign) + the other, so the drift's gates,
# which multiply the two, never open: no AI kart drifts (found for #85). For the
# film's pilot they are turned round; once ai_driver is fixed these lines
# match nothing and are skipped.
DRIFT_FIX = [
    ("let still_bending = bend_soon * drift_dir > 0.10;",
     "let still_bending = -bend_soon * drift_dir > 0.10;"),
    ("(charge_tier < hold_tier && bend_soon * drift_dir > 0.03)",
     "(charge_tier < hold_tier && -bend_soon * drift_dir > 0.03)"),
    ("&& steering * bend_dir > 0.15 && block_along > 6.0",
     "&& -steering * bend_dir > 0.15 && block_along > 6.0"),
    ("if abs(steering) < 0.35 { steering = bend_dir * 0.35; }",
     "if abs(steering) < 0.35 { steering = -bend_dir * 0.35; }"),
]

SKIP = {"engine", ".git", ".claude", "build", "save", "logs", "web", "captures",
        "__pycache__", "renders", "docs"}


def flint_exe(args):
    exe = pathlib.Path(args.flint) if args.flint else ROOT / "engine" / "target" / "release" / "flint.exe"
    if not exe.exists():
        sys.exit(f"no flint at {exe}: build.bat, or --flint <path>")
    return exe


def read(path):
    return path.read_bytes().decode("utf-8").replace("\r\n", "\n")


def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8", newline="\n")


def shot():
    """The film's one shot, as the list says it."""
    data = tomllib.loads(read(SHOTS))
    cap, s = data.get("capture", {}), data["shot"][0]
    fps = s.get("fps", cap.get("fps", 30))
    return {"scene": s["scene"], "seconds": float(s["seconds"]), "fps": fps,
            "args": cap.get("args", []) + s.get("args", []), "id": s["id"]}


def fresh_save(into):
    """The film's save, copied where a run may write it."""
    if into.exists():
        shutil.rmtree(into)
    shutil.copytree(SAVE, into)
    return into


# ---------------------------------------------------------------- record

def stage():
    if STAGE.exists():
        shutil.rmtree(STAGE)
    STAGE.mkdir(parents=True)
    for p in ROOT.iterdir():
        if p.name in SKIP or p.name.startswith("render_"):
            continue
        if p.is_dir():
            shutil.copytree(p, STAGE / p.name, ignore=shutil.ignore_patterns("__pycache__"))
        else:
            shutil.copy2(p, STAGE / p.name)
    for sub in ("schemas", "packages"):
        shutil.copytree(ROOT / "engine" / sub, STAGE / "engine" / sub)

    ctrl = read(ROOT / "scripts" / "kart_controller.rhai")
    assert ctrl.count(CTRL_ANCHOR) == 1, "kart_controller's drift input line moved"
    write(STAGE / "scripts" / "kart_controller.rhai", ctrl.replace(CTRL_ANCHOR, CTRL_ANCHOR + CTRL_HOOK))
    items = read(ROOT / "scripts" / "item_manager.rhai")
    assert items.count(ITEM_ANCHOR) == 1, "item_manager's use_item line moved"
    write(STAGE / "scripts" / "item_manager.rhai", items.replace(ITEM_ANCHOR, ITEM_HOOK + ITEM_ANCHOR))
    brain = read(ROOT / "scripts" / "ai_driver.rhai").replace('"ai_input"', f'"{PILOT_INPUT_SCHEMA}"')
    # The brain must not draw from the scripts' one random stream, or every
    # draw after its first would differ from the film's run
    brain, draws = re.subn(r"\brandom\(\)", "0.5", brain)
    assert "random" not in re.sub(r"//.*", "", brain), "ai_driver draws random numbers another way"
    # ai_driver's drift compares the road's curvature with the steering and
    # the drift direction, whose signs run the other way, so no AI kart ever
    # starts a drift. The pilot gets the signs turned round (DRIFT_FIX).
    for old, new in DRIFT_FIX:
        if old not in brain:
            if new in brain:
                continue  # ai_driver has the fix itself now
            sys.exit(f"ai_driver.rhai changed: no `{old}` to turn round (DRIFT_FIX)")
        brain = brain.replace(old, new)
    write(STAGE / "scripts" / "pilot_driver.rhai", brain)
    write(STAGE / "scripts" / "pilot_tape.rhai", TAPE_SCRIPT.replace("{tables}", NO_TABLES))
    write(STAGE / "schemas" / "components" / f"{PILOT_INPUT_SCHEMA}.toml",
          read(ROOT / "schemas" / "components" / "ai_input.toml").replace("ai_input", PILOT_INPUT_SCHEMA))
    sc = shot()
    scene = read((FILM / sc["scene"]).resolve())
    assert "[prefabs.player.overrides.kart.vehicle]" not in scene
    write(STAGE / "scenes" / "_film_pilot.scene.toml", scene + PILOT_SCENE)
    # The film's scene with only the tape: what `check` replays the script in
    tape_only = PILOT_SCENE[PILOT_SCENE.index("[entities.pilot_tape]"):]
    write(STAGE / "scenes" / "_film_replay.scene.toml", scene + "\n\n# FILM tape (#85)\n" + tape_only)
    print(f"staged the pilot in {STAGE.relative_to(ROOT)} (the brain's {draws} random draws made 0.5)")


def run_staged(exe, sc, scene, name, extra=(), ok_codes=(0,)):
    """A stepped run of a staged scene, as the capture steps the film's (a
    small window, no frames written); its log's text."""
    step = 1.0 / sc["fps"]
    save = fresh_save(BUILD / f"{name}-save")
    words = [str(exe), "play", scene,
             "--width", "480", "--height", "270", "--pixels-per-point", "1.000000",
             "--frame-step", f"{step:.9f}",
             "--exit-after", f"{sc['seconds'] - step * 0.5:.9f}",
             "--no-activate", *sc["args"], *extra]
    # the list's --save-dir names the film's save; a staged run's is a copy
    words = drop_flag(words, "--save-dir") + ["--save-dir", str(save)]
    env = dict(os.environ, RUST_LOG="warn,script=info,report=info")
    print(f"{name}:", " ".join(words[1:]))
    log = BUILD / f"{name}.log"
    with open(log, "w", encoding="utf-8") as f:
        r = subprocess.run(words, cwd=STAGE, env=env, stdout=f, stderr=subprocess.STDOUT)
    text = log.read_text(encoding="utf-8", errors="replace")
    if r.returncode not in ok_codes:
        sys.exit(f"the {name} run failed ({r.returncode}); see {log}")
    if re.search(r"(?i)\[script\] [1-9]\d* error|panicked", text):
        sys.exit(f"the {name} run had a script error; see {log}")
    return text


def run_pilot(exe, sc):
    return run_staged(exe, sc, "scenes/_film_pilot.scene.toml", "pilot")


def drop_flag(words, flag):
    out, skip = [], False
    for w in words:
        if skip:
            skip = False
            continue
        if w == flag:
            skip = True
            continue
        out.append(w)
    return out


def parse_tape(text):
    frames, items = [], []
    for line in text.splitlines():
        m = re.search(r"FILMTAPE (.*)$", line)
        if m:
            v = m.group(1).split()
            frames.append({"t": float(v[0]), "throttle": float(v[1]), "steer": float(v[2]),
                           "brake": float(v[3]), "drift": v[4] == "true",
                           "pos": [float(v[5]), float(v[6]), float(v[7])],
                           "lap": int(float(v[8])), "spline_t": float(v[9]), "state": v[10],
                           "drift_state": v[11], "tier": int(float(v[12])), "held": v[13],
                           "speed": float(v[14])})
        m = re.search(r"FILMITEM (\S+) (\S+)", line)
        if m:
            items.append({"t": float(m.group(1)), "item": m.group(2)})
    return frames, items


def binding(action, kind_key, name):
    """A binding's dead zone, from config/input.toml."""
    cfg = tomllib.loads(read(ROOT / "config" / "input.toml"))
    for b in cfg["actions"][action]["bindings"]:
        if b.get(kind_key) == name:
            return float(b.get("deadzone", 0.0)), float(b.get("scale", 1.0))
    sys.exit(f"config/input.toml binds no {name} to {action}")


def steer_curve():
    m = re.search(r"^steer_curve\s*=\s*([\d.]+)", read(ROOT / "prefabs" / "kart.prefab.toml"), re.M)
    return float(m.group(1)) if m else 1.0


def stick_for(steer, dz, curve):
    """The stick position the binding and curve turn into `steer`."""
    if steer == 0.0:
        return 0.0
    raw = min(abs(steer), 1.0) ** (1.0 / curve)
    return math.copysign(dz + raw * (1.0 - dz), steer)


def pull_for(value, dz):
    if value <= 0.0:
        return 0.0
    return dz + min(value, 1.0) * (1.0 - dz)


def fmt(x):
    return f"{x:.7f}".rstrip("0").rstrip(".") if x != 0 else "0"


class Pad:
    """The pad positions of the grid: the stick's 2 * GRID + 1 and each
    trigger's GRID + 1, as text, through the bindings' dead zones and the
    kart's steer curve, so position k makes about k / GRID of the vehicle's
    input."""

    def __init__(self):
        steer_dz, _ = binding("steering", "axis", STEER_AXIS)
        thr_dz, _ = binding("accelerate", "button", THROTTLE)
        brk_dz, _ = binding("brake", "button", BRAKE)
        curve = steer_curve()
        self.steer = [fmt(stick_for(k / GRID, steer_dz, curve)) for k in range(-GRID, GRID + 1)]
        self.throttle = [fmt(pull_for(k / GRID, thr_dz)) for k in range(GRID + 1)]
        self.brake = [fmt(pull_for(k / GRID, brk_dz)) for k in range(GRID + 1)]

    def steer_at(self, s):
        return self.steer[round(max(-1.0, min(1.0, s)) * GRID) + GRID]

    def throttle_at(self, v):
        return self.throttle[round(max(0.0, min(1.0, v)) * GRID)]

    def brake_at(self, v):
        return self.brake[round(max(0.0, min(1.0, v)) * GRID)]


def calibration_lines(pad, step):
    """One grid position a frame, on the stick and both triggers at once."""
    lines = []
    for j in range(2 * GRID + 1):
        t = f"{(j + 1) * step - step * 0.5:.6f}"
        lines.append(f"{t}  axis    {STEER_AXIS} {pad.steer[j]}")
        lines.append(f"{t}  pull    {THROTTLE} {pad.throttle[j % (GRID + 1)]}")
        lines.append(f"{t}  pull    {BRAKE} {pad.brake[j % (GRID + 1)]}")
    return lines


def exact(text):
    """A logged f32 as the f64 that holds it exactly, for a Rhai literal."""
    import numpy as np
    return repr(float(np.float32(float(text))))


def calibrate(exe, sc, pad):
    """What the vehicle reads at each grid position, measured: the input
    script plays the grid in the film's scene and the tape logs it."""
    step = 1.0 / sc["fps"]
    script = BUILD / "calibrate.input.txt"
    write(script, "\n".join(calibration_lines(pad, step)) + "\n")
    text = run_staged(exe, sc, "scenes/_film_replay.scene.toml", "calibrate",
                      ["--input-script", str(script)])
    raw = [ln.split("FILMTAPE ", 1)[1].split() for ln in text.splitlines() if "FILMTAPE " in ln]
    steer = [None] * (2 * GRID + 1)
    thr = [None] * (GRID + 1)
    brk = [None] * (GRID + 1)
    for v in raw:
        j = round(float(v[0]) / step) - 1   # frame j + 1 reads line j
        if not 0 <= j <= 2 * GRID:
            continue
        s, th, b = exact(v[2]), exact(v[1]), exact(v[3])
        k = j % (GRID + 1)
        for got, want, name in ((float(s), (j - GRID) / GRID, "steer"), (float(th), k / GRID, "throttle"),
                                (float(b), k / GRID, "brake")):
            if abs(got - want) > 1e-4:
                sys.exit(f"calibration: grid position {j} gave {name} {got}, not about {want}")
        steer[j] = s
        thr[k], brk[k] = th, b
    if None in steer or None in thr or None in brk:
        sys.exit("calibration: the tape missed some grid positions; see build/film/calibrate.log")
    off = max(abs(float(x) - (i - GRID) / GRID) for i, x in enumerate(steer))
    print(f"calibrated {len(steer)} stick and {len(thr)} trigger positions "
          f"(the stick's furthest from k/{GRID}: {off:.1e})")
    return ("let GRID = 1000.0;\n"
            f"let STEER = [{', '.join(steer)}];\n"
            f"let THROTTLE = [{', '.join(thr)}];\n"
            f"let BRAKE = [{', '.join(brk)}];")


def script_lines(frames, items, step, pad):
    """Pad lines at each frame's time, half a step early so the frame that
    should read a value is the first to see it."""
    lines = []
    last = {"steer": None, "thr": None, "brk": None, "drift": False}
    for f in frames:
        t = f"{max(f['t'] - step * 0.5, 0.0):.6f}"
        racing = f["state"] == "racing"
        s = pad.steer_at(f["steer"]) if racing else "0"
        th = pad.throttle_at(f["throttle"]) if racing else None
        b = pad.brake_at(f["brake"]) if racing else "0"
        if s != last["steer"]:
            lines.append(f"{t}  axis    {STEER_AXIS} {s}")
            last["steer"] = s
        if th is not None and th != last["thr"]:
            lines.append(f"{t}  pull    {THROTTLE} {th}")
            last["thr"] = th
        if b != last["brk"]:
            lines.append(f"{t}  pull    {BRAKE} {b}")
            last["brk"] = b
        d = f["drift"] and racing
        if d != last["drift"]:
            lines.append(f"{t}  {'press' if d else 'release'}   {DRIFT}")
            last["drift"] = d
    for it in items:
        t = it["t"] - step * 0.5
        lines.append(f"{t:.6f}  press   {ITEM}")
        lines.append(f"{t + 0.1:.6f}  release {ITEM}")
    return lines


def countdown_revs(frames, step):
    """What a person does on the grid: blips of the throttle on each light,
    held from the last. Only the engine's note and the body hear it: a
    countdown rev moves nothing (kart_controller's `rev_throttle`)."""
    go = next((f["t"] for f in frames if f["state"] == "racing"), None)
    if go is None:
        return []
    out = []
    for i, (at, held, amount) in enumerate([(go - 2.6, 0.35, 0.7), (go - 1.6, 0.35, 0.85),
                                             (go - 0.7, None, 1.0)]):
        if at <= 0:
            continue
        out.append(f"{at:.6f}  pull    {THROTTLE} {amount}")
        if held is not None:
            out.append(f"{at + held:.6f}  pull    {THROTTLE} 0")
    return out


def checks(frames, every=5.0):
    """`expect` lines that hold the film's kart to the recorded lap: within
    a few metres of where the pilot was."""
    out, next_t = [], every
    for f in frames:
        if f["t"] >= next_t and f["state"] == "racing":
            x, _, z = f["pos"]
            r = 4.0
            out.append(f"{f['t']:.6f}  expect  player_kart transform.position.x > {x - r:.2f}")
            out.append(f"{f['t']:.6f}  expect  player_kart transform.position.x < {x + r:.2f}")
            out.append(f"{f['t']:.6f}  expect  player_kart transform.position.z > {z - r:.2f}")
            out.append(f"{f['t']:.6f}  expect  player_kart transform.position.z < {z + r:.2f}")
            next_t += every
    return out


def record(args):
    exe = flint_exe(args)
    sc = shot()
    step = 1.0 / sc["fps"]
    stage()
    pad = Pad()
    tables = calibrate(exe, sc, pad)
    write(STAGE / "scripts" / "pilot_tape.rhai", TAPE_SCRIPT.replace("{tables}", tables))
    text = run_pilot(exe, sc)
    frames, items = parse_tape(text)
    if not frames:
        sys.exit("the tape is empty: the pilot logged nothing (see build/film/pilot.log)")
    write(TAPE, json.dumps({"step": step, "frames": frames, "items": items}))
    drifts = sum(1 for a, b in zip(frames, frames[1:]) if b["drift"] and not a["drift"])
    lines = script_lines(frames, items, step, pad) + countdown_revs(frames, step)
    lines.sort(key=lambda l: float(l.split()[0]))
    # Say what each item press throws, on the line before it
    for it in items:
        at = f"{it['t'] - step * 0.5:.6f}  press   {ITEM}"
        i = next(i for i, l in enumerate(lines) if l.startswith(at))
        lines.insert(i, f"# the {it['item']}")
    held = [] if args.no_checks else checks(frames)
    head = [
        "# The web film's lap (#85): Oval Plus, played on the script pad.",
        "# Written by `python tools/film.py record` from the autopilot's own lap;",
        "# don't edit by hand, record again. Times are game seconds at the",
        f"# shot's step ({step:.9f} s). The stick and triggers sit on a grid of",
        f"# 1/{GRID} steps, whose values through the bindings' dead zones and the",
        "# kart's steer curve were measured first; the pilot drove on those values,",
        "# so this replays its lap exactly. The expects hold the kart to that lap.",
        f"# {len(frames)} frames, {drifts} drifts, {len(items)} items: "
        + ", ".join(f"{i['item']} at {i['t']:.2f} s" for i in items),
        "",
    ]
    write(INPUT, "\n".join(head + lines + ([""] + held if held else [])) + "\n")
    print(f"wrote {INPUT.relative_to(ROOT)}: {len(lines)} pad lines, {len(held)} checks, "
          f"{drifts} drifts, items {[i['item'] for i in items]}")


def drift_moments(frames):
    """Each drift: when it started and ended, the tier it reached, and
    whether a boost followed."""
    out, cur = [], None
    for i, f in enumerate(frames):
        if f["drift_state"] in ("hop", "drifting") and cur is None:
            cur = {"from": f["t"], "tier": 0}
        if cur is not None:
            cur["tier"] = max(cur["tier"], f["tier"])
            if f["drift_state"] not in ("hop", "drifting"):
                cur["to"] = f["t"]
                cur["boost"] = f["drift_state"] == "boost"
                out.append(cur)
                cur = None
    return out


def check(args):
    """The script played in the film's scene (plus the tape), against the
    pilot's lap: how far apart the two karts get, frame by frame."""
    exe = flint_exe(args)
    sc = shot()
    if not (STAGE / "scenes" / "_film_replay.scene.toml").exists() or args.stage:
        stage()
    wav = BUILD / "replay.wav"
    text = run_staged(exe, sc, "scenes/_film_replay.scene.toml", "replay",
                      ["--input-script", str(INPUT), "--sound-out", str(wav)], ok_codes=(0, 1))
    frames, _ = parse_tape(text)
    tape = json.loads(read(TAPE))["frames"]
    n = min(len(frames), len(tape))
    worst, worst_at, first_off = 0.0, 0.0, None
    steer_err = 0.0
    for a, b in zip(frames[:n], tape[:n]):
        d = math.dist(a["pos"], b["pos"])
        if d > worst:
            worst, worst_at = d, a["t"]
        if first_off is None and d > 0.05:
            first_off = a["t"]
        if b["state"] == "racing" and a["state"] == "racing":
            steer_err = max(steer_err, abs(a["steer"] - b["steer"]))
    held = re.search(r"\[input\] (\d+) of (\d+) checks held", text)
    print(f"{n} frames compared (tape {len(tape)}, replay {len(frames)})")
    print(f"  the karts part by {worst:.3f} m at most (at {worst_at:.2f} s); "
          f"first past 5 cm at {first_off if first_off is None else round(first_off, 2)}")
    print(f"  the vehicle's steer differs by {steer_err:.2e} at most")
    if held:
        print(f"  [input] {held.group(1)} of {held.group(2)} checks held")
    for name, fr in (("pilot", tape), ("replay", frames)):
        ds = drift_moments(fr)
        print(f"  {name}: {len(ds)} drifts, " + ", ".join(
            f"{d['from']:.1f}s tier {d['tier']}{' BOOST' if d.get('boost') else ''}" for d in ds))
    for name, fr in (("pilot", tape), ("replay", frames)):
        used = [f"{b['t']:.2f}s {a['held']}" for a, b in zip(fr, fr[1:])
                if a["held"] != "none" and b["held"] == "none"]
        print(f"  {name} items used:", ", ".join(used) or "none")
    laps = [ln.split("INFO script: ")[-1] for ln in text.splitlines() if re.search(r"_kart lap \d", ln)]
    print("  laps:", laps)
    peak, clamped = sound_peak(wav)
    print(f"  sound: peak {peak:.2f} dBFS, {clamped} sample frames at full scale"
          + (" (clipped: lower the list's --sfx-volume / --music-volume)" if clamped else ""))


def sound_peak(wav):
    """A mix's peak in dBFS and how many sample frames sit at full scale,
    where the mixer clamped them (Kira holds its output to +-1)."""
    import numpy as np
    import soundfile as sf
    data, _ = sf.read(str(wav), dtype="float32")
    a = np.abs(data).max(axis=1) if data.ndim > 1 else np.abs(data)
    return 20 * math.log10(max(float(a.max()), 1e-12)), int((a >= 0.9999).sum())


# ---------------------------------------------------------------- capture

def capture(args):
    exe = flint_exe(args)
    fresh_save(BUILD / "save")
    words = [str(exe), "capture", str(SHOTS.relative_to(ROOT)), "--encode", "mp4", "--strict"]
    if args.verify:
        words.append("--verify")
    if args.scale:
        words += ["--scale", str(args.scale)]
    print(" ".join(words[1:]))
    env = dict(os.environ, RUST_LOG=os.environ.get("RUST_LOG", "warn,script=info,report=info"))
    sys.exit(subprocess.run(words, cwd=ROOT, env=env).returncode)


# ---------------------------------------------------------------- web

def probe(path):
    r = subprocess.run(["ffprobe", "-v", "error", "-show_entries",
                        "stream=codec_type,codec_name,width,height,r_frame_rate,duration,bit_rate,sample_rate,channels",
                        "-of", "json", str(path)], capture_output=True, text=True, check=True)
    return json.loads(r.stdout)["streams"]


def web(args):
    sc = shot()
    take = TAKES / sc["id"] / "main.mp4"
    if not take.exists():
        sys.exit(f"no take at {take}: python tools/film.py capture")
    out = ROOT / "web" / "kart-race.mp4"
    tmp = BUILD / "kart-race.web.mp4"
    # The site's film: 30 fps and about 1.2 Mb/s, as the first film was,
    # and AAC at 128 kb/s. The take is mixed at a quarter (the list's
    # --sfx-volume / --music-volume) so nothing in it clamps; here the race's
    # loudest moment is brought to -1 dBFS, a gain and nothing else, so the
    # dynamics are the game's. The scene's first 4 ms hold a load click
    # (every sound for one block before the scripts set its level), which a
    # 0.1 s fade-in takes out and the gain doesn't count; a 0.4 s fade-out
    # meets it at the loop.
    wav = TAKES / sc["id"] / "main" / "sound.wav"
    gain, peak = peak_gain(wav, skip=FADE_IN)
    seconds = sc["seconds"]
    af = ["-af", f"afade=t=in:d={FADE_IN},afade=t=out:st={seconds - FADE_OUT:.3f}:d={FADE_OUT},"
                 f"volume={gain:.2f}dB"]
    two_pass = BUILD / "x264pass"
    common = ["-i", str(take), "-vf", "fps=30", "-c:v", "libx264", "-preset", "slow",
              "-b:v", args.video_kbps + "k", "-pix_fmt", "yuv420p",
              "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709",
              "-color_range", "tv"]
    subprocess.run(["ffmpeg", "-y", "-v", "error", *common, "-pass", "1", "-passlogfile", str(two_pass),
                    "-an", "-f", "mp4", os.devnull], check=True)
    subprocess.run(["ffmpeg", "-y", "-v", "error", *common, "-pass", "2", "-passlogfile", str(two_pass),
                    *af, "-c:a", "aac", "-b:a", "128k", "-movflags", "+faststart", str(tmp)], check=True)
    shutil.copy2(tmp, out)
    # The poster: a frame of the same take
    poster = ROOT / "web" / "kart-poster.jpg"
    subprocess.run(["ffmpeg", "-y", "-v", "error", "-ss", f"{args.poster_at:.3f}", "-i", str(take),
                    "-frames:v", "1", "-q:v", "3", str(poster)], check=True)
    for s in probe(out):
        print(" ", {k: s[k] for k in s if k != "index"})
    print(f"wrote {out.relative_to(ROOT)} ({out.stat().st_size / 1e6:.2f} MB), "
          f"{poster.relative_to(ROOT)} ({poster.stat().st_size / 1e3:.0f} kB, at {args.poster_at} s)"
          + f"; the sound {gain:+.2f} dB, its peak {peak:.2f} to -1 dBFS")


FADE_IN = 0.1
FADE_OUT = 0.4


def peak_gain(wav, skip=0.0):
    """dB that brings the take's peak, after its first `skip` seconds, to
    -1 dBFS; and that peak."""
    import numpy as np
    import soundfile as sf
    data, sr = sf.read(str(wav), dtype="float32")
    data = data[int(skip * sr):]
    peak = float(np.max(np.abs(data))) if data.size else 0.0
    if peak <= 0:
        return 0.0, -math.inf
    db = 20 * math.log10(peak)
    return -1.0 - db, db


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--flint", help="the flint.exe to run (default engine/target/release/flint.exe)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("record")
    r.add_argument("--no-checks", action="store_true", help="write no expect lines")
    k = sub.add_parser("check", help="replay the script beside the tape and compare")
    k.add_argument("--stage", action="store_true", help="stage the copy afresh first")
    c = sub.add_parser("capture")
    c.add_argument("--verify", action="store_true", help="film it twice and compare")
    c.add_argument("--scale", type=float, help="a fraction of the size, for a preview")
    w = sub.add_parser("web")
    w.add_argument("--video-kbps", default="1150")
    w.add_argument("--poster-at", type=float, default=9.0)
    a = ap.parse_args()
    {"record": record, "check": check, "capture": capture, "web": web}[a.cmd](a)


if __name__ == "__main__":
    main()
