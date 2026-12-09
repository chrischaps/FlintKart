// sound.rhai — FlintKart's sound playtest (#84): what plays, how often, and
// how loud the whole race is, on the game clock with no sound card.
//
//   flint playtest scenes/oval_plus.scene.toml --strict --timeout 150 \
//     --test-script playtests/pilot.rhai --test-script playtests/sound.rhai \
//     --input-script playtests/sound.input --report <report.json>
//
// `python tools/audio_mix.py` runs exactly that and prints the measured mix.
// pilot.rhai drives the player's kart through three laps; sound.input revs
// it on the grid and holds the drift button through a few corners. The run
// is stepped (1/60 s), so it is the same race every time.
//
// It asserts:
//   - three countdown beeps and one GO by the time the lights are out;
//   - every rival's engine layers silent through the countdown (six engines
//     at once clipped the grid);
//   - the final-lap call once, the finish once, a lap call at each line;
//   - the loudest moment of the whole race under full scale (1.0).
// `--strict` fails the run on any sound or bus a script names that doesn't
// exist (the report's sound.unknown_sounds / unknown_buses).
//
// It also measures the mix at six named moments (the grid, lights out, top
// speed, a drift boost, the final-lap call, the finish): 0.5 s of the main
// track, each bus and each sound playing, after its volume and distance,
// with the listener's distance from the kart. They go to the report's log
// as `mix.<moment>`, and audio_mix.py makes a table of them.

const RIVALS = ["ai1", "ai2", "ai3", "ai4", "ai5"];
const LAYERS = ["engine_idle", "engine_mid", "engine_high"];
// The loudest a rival's engine layer may be set on the grid: rivals idle at
// engine_audio.rhai's GRID_RIVAL_GAIN (0.12) of a layer's full volume (at
// most 0.65, the high layer), under the player's engine, and come up to full
// over 2.5 s after GO (#79). Six engines at full on the grid clipped it.
const RIVAL_GRID_MAX = 0.078;
const WINDOW = 0.5;          // seconds each moment is measured over

let prev_state = "";
let go_at = -1.0;
let checked_go = false;
let loudest = 0.0;
let loudest_at = 0.0;
let loudest_bus = #{};
let over = 0;               // frames whose peak reached full scale
let moments = [];           // [name, start]: each measured for WINDOW
let open = #{};             // name -> accumulator while its window runs
let done = #{};             // name -> true once logged
let seen = #{ final_lap: 0, race_finish: 0, drift_boost: 0 };
let finished_at = -1.0;

fn level_db(x) {
    if x <= 0.000001 { return -120.0; }
    20.0 * ln(x) / ln(10.0)
}

fn round1(x) { (x * 10.0).round() / 10.0 }
fn round3(x) { (x * 1000.0).round() / 1000.0 }

fn dist(a, b) {
    if a == () || b == () { return -1.0; }
    sqrt((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y) + (a.z - b.z) * (a.z - b.z))
}

// One frame of a moment: the main track, every bus and every sound playing.
// Rhai hands a map to a function as a copy, so it gives the map back.
fn measure(acc) {
    let m = audio_level();
    acc.frames += 1;
    acc.peak = max(acc.peak, m.peak);
    acc.power += m.rms * m.rms;
    let kart = get_entity("player_kart");
    let ears = listener_position();
    let kp = get_drawn_position(kart);
    acc.ears += dist(ears, kp);
    acc.speed += get_field(kart, "kart_state", "speed");
    for b in audio_buses() {
        let l = bus_level(b.name);
        let e = acc.buses[b.name] ?? #{ peak: 0.0, power: 0.0 };
        e.peak = max(e.peak, l.peak);
        e.power += l.rms * l.rms;
        acc.buses[b.name] = e;
    }
    for s in playing_sounds(#{ kind: "all" }) {
        let l = ();
        let who = "";
        let at = ();
        if s.kind == "script" {
            l = sound_level(s.handle);
            if s.owner != () { who = entity_name(s.owner); }
        } else {
            l = audio_level(s.entity);
            who = entity_name(s.entity);
            at = get_world_position(s.entity);
        }
        let key = s.name + " @ " + who;
        let e = acc.sounds[key] ?? #{ name: s.name, who: who, kind: s.kind, bus: s.bus,
            placed: s.placed, peak: 0.0, power: 0.0, source: 0.0, frames: 0, away: 0.0 };
        e.peak = max(e.peak, l.peak);
        e.power += l.rms * l.rms;
        e.source += l.source_rms * l.source_rms;
        e.frames += 1;
        if s.placed && at != () { e.away += dist(at, ears); }
        acc.sounds[key] = e;
    }
    acc
}

// What sounds at this frame, loudest first: a sound's level as it reaches
// its bus (after its volume and distance), the buses' and the main track's
fn snapshot(t, m) {
    let ears = listener_position();
    let list = [];
    for s in playing_sounds(#{ kind: "all" }) {
        let l = if s.kind == "script" { sound_level(s.handle) } else { audio_level(s.entity) };
        if l.peak < 0.01 { continue; }
        let who = if s.kind == "script" { if s.owner != () { entity_name(s.owner) } else { "" } } else { entity_name(s.entity) };
        list.push(#{ name: s.name, who: who, bus: s.bus, peak: round3(l.peak), placed: s.placed });
    }
    list.sort(|a, b| if a.peak > b.peak { -1 } else if a.peak < b.peak { 1 } else { 0 });
    let buses = #{};
    for b in audio_buses() { buses[b.name] = round3(bus_level(b.name).peak); }
    let kart = get_entity("player_kart");
    #{ at: round3(t), peak: round3(m.peak), buses: buses, sounds: list,
       speed: round1(get_field(kart, "kart_state", "speed")) }
}

// The moment's summary, as the report's `mix.<name>`: levels in dBFS
fn summary(name, start, now, acc) {
    let n = max(acc.frames, 1).to_float();
    let buses = #{};
    for k in acc.buses.keys() {
        let e = acc.buses[k];
        buses[k] = #{ peak_db: round1(level_db(e.peak)), rms_db: round1(level_db(sqrt(e.power / n))) };
    }
    let sounds = [];
    for k in acc.sounds.keys() {
        let e = acc.sounds[k];
        let f = max(e.frames, 1).to_float();
        if e.peak < 0.0001 { continue; }   // silent all window (-80 dBFS): a layer at 0, out of reach
        sounds.push(#{
            name: e.name, who: e.who, kind: e.kind, bus: e.bus, placed: e.placed,
            // over the whole window, so a sound that starts part-way reads quieter
            rms_db: round1(level_db(sqrt(e.power / n))),
            peak_db: round1(level_db(e.peak)),
            made_db: round1(level_db(sqrt(e.source / f))),
            away_m: if e.placed && e.kind != "script" { round1(e.away / f) } else { -1.0 },
            share: round3(e.frames.to_float() / n),
        });
    }
    #{
        at: round3(start),
        seconds: round3(now - start),   // game seconds: the finish runs slow
        frames: acc.frames,             // 1/60 s each: the mixer's clock, which doesn't slow
        peak: round3(acc.peak),
        peak_db: round1(level_db(acc.peak)),
        rms_db: round1(level_db(sqrt(acc.power / n))),
        ears_m: round1(acc.ears / n),
        speed: round1(acc.speed / n),
        buses: buses,
        sounds: sounds,
    }
}

fn on_update() {
    let t = total_time();
    let manager = get_entity("race_manager");
    let kart = get_entity("player_kart");
    if manager < 0 || kart < 0 { return; }
    let state = get_field(manager, "race_state", "state");

    // ── The whole race: the loudest frame on the main track and each bus ──
    let m = audio_level();
    if m.peak > loudest {
        loudest = m.peak;
        loudest_at = t;
        if m.peak > 0.85 { test_log("loudest_frame", snapshot(t, m)); }
    }
    if m.peak >= 1.0 {
        over += 1;
        if over <= 5 { test_log("full_scale_" + over, snapshot(t, m)); }
    }
    for b in audio_buses() {
        let p = bus_level(b.name).peak;
        if p > (loudest_bus[b.name] ?? 0.0) { loudest_bus[b.name] = p; }
    }

    // ── The countdown: rivals silent, three beeps and a GO ──
    if state == "countdown" {
        // From the first frame, which reads the prefab's own volumes (an
        // idle at 0.6 there sounded six karts at once for 20 ms, #79)
        for r in global::RIVALS {
            for l in global::LAYERS {
                let v = audio_volume(get_entity(r + "_" + l));
                test_assert(v <= global::RIVAL_GRID_MAX + 0.0001,
                    `${r}_${l} plays at ${v} on the grid (at most ${global::RIVAL_GRID_MAX})`);
            }
        }
        if t >= 1.0 && !done.contains("grid") && !open.contains("grid") { moments.push(["grid", t]); }
    }
    if state == "racing" && prev_state == "countdown" {
        go_at = t;
        moments.push(["lights_out", t]);
    }
    if go_at >= 0.0 && !checked_go && t >= go_at + 0.1 {
        checked_go = true;
        let beeps = sounds_started("audio/countdown_beep.ogg");
        let gos = sounds_started("audio/countdown_go.ogg");
        test_log("countdown_beeps", beeps);
        test_log("countdown_go", gos);
        test_assert(beeps == 3, `${beeps} countdown beeps by the start, not 3`);
        test_assert(gos == 1, `${gos} GO calls by the start, not 1`);
    }
    prev_state = state;

    // ── The race's moments ──
    if state == "racing" && !done.contains("top_speed") && !open.contains("top_speed") {
        let top = get_field(kart, "vehicle", "top_speed");
        if get_field(kart, "kart_state", "speed") >= top * 0.97 { moments.push(["top_speed", t]); }
    }
    let boosts = sounds_started("audio/drift_boost_1.ogg") + sounds_started("audio/drift_boost_2.ogg")
        + sounds_started("audio/drift_boost_3.ogg");
    let boosting = get_field(kart, "drift_state", "state") == "boost";
    if boosting && !done.contains("drift_boost") && !open.contains("drift_boost") {
        moments.push(["drift_boost", t]);
    }
    let fl = sounds_started("audio/final_lap.ogg");
    if fl > seen.final_lap { seen.final_lap = fl; moments.push(["final_lap", t]); }
    let fin = sounds_started("audio/race_finish.ogg");
    if fin > seen.race_finish {
        seen.race_finish = fin;
        finished_at = t;
        moments.push(["finish", t]);
    }

    // Open what started this frame, measure what's open, close what's done
    for mo in moments {
        if !done.contains(mo[0]) && !open.contains(mo[0]) {
            open[mo[0]] = #{ start: mo[1], frames: 0, peak: 0.0, power: 0.0, ears: 0.0, speed: 0.0,
                buses: #{}, sounds: #{} };
        }
    }
    moments = [];
    for name in open.keys() {
        let acc = measure(open[name]);
        open[name] = acc;
        if t >= acc.start + global::WINDOW - 0.0001 {
            test_log("mix." + name, summary(name, acc.start, t, acc));
            done[name] = true;
            open.remove(name);
        }
    }

    // ── The end: two seconds past the finish, everything counted ──
    if finished_at >= 0.0 && t >= finished_at + 2.0 {
        let laps = sounds_started("audio/lap_complete.ogg");
        let total = get_field(kart, "race_progress", "total_laps");
        test_log("lap_calls", laps);
        test_log("final_lap_calls", seen.final_lap);
        test_log("finish_calls", seen.race_finish);
        test_log("drift_boosts", boosts);
        test_log("player_finish_time", round3(get_field(kart, "race_progress", "finish_time")));
        test_log("loudest", #{ peak: round3(loudest), peak_db: round1(level_db(loudest)),
            at: round3(loudest_at), frames_at_full_scale: over });
        let lb = #{};
        for k in loudest_bus.keys() { lb[k] = round3(loudest_bus[k]); }
        test_log("loudest_bus", lb);
        test_assert(seen.final_lap == 1, `the final-lap call played ${seen.final_lap} times, not once`);
        test_assert(seen.race_finish == 1, `the finish played ${seen.race_finish} times, not once`);
        // One for every line crossing, the last one's under the finish's
        test_assert(laps == total, `${laps} lap calls for ${total} laps, not ${total}`);
        test_assert(loudest < 1.0,
            `the mix reached ${round3(loudest)} of full scale at ${round3(loudest_at)} s (${over} frames)`);
        for name in ["grid", "lights_out", "top_speed", "drift_boost", "final_lap", "finish"] {
            test_assert(done.contains(name), `the ${name} moment never came`);
        }
        test_pass();
    }
}
