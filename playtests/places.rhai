// places.rhai — the tracks sound like places (#82): the crowd at the stands,
// a room in the tunnels. A playtest's test script beside pilot.rhai:
//
//   flint playtest scenes/lighthouse_bay.scene.toml --strict --timeout 150 \
//     --test-script playtests/pilot.rhai --test-script playtests/places.rhai \
//     --report <report.json>
//
// `python tools/track_sound.py` runs it on every race scene, and on a tunnel
// track runs it again with the rooms left dry, so the two traces differ only
// by the ring (a stepped race is the same race both times).
//
// Over the first lap after GO it traces, every frame: the game time, the
// kart's spline_t and the ears' (the listener's nearest point on the road:
// the chase camera is behind the kart, and it is the ears that are in a
// tunnel or not), the main track, the world, music and calls buses, every
// crowd as heard (after its volume, distance and pan) and the ears' distance
// to the nearest one, and the crowd's gain: heard over made, the level
// the ears' place gives it with the file's own swell taken out (the loop
// swells by 11 dB on its own). The trace goes to the report's log in 2 s pieces
// (`trace.<n>`, each a list of rows; `trace_columns` names them), with the
// tunnels' spans (`rooms`, from dress_sound_stage).
//
// It asserts that the crowd is a place, by its gain: loudest where the ears
// are near its stands, at least 12 dB down at its quietest, and never gone.
// The flat crowd from before (snd_crowd, measured the same way) fails. Whether a
// tunnel rings is judged against the dry run, by track_sound.py.

let crowds = [];        // the dressing's crowd sources
let track = -1;
let started = false;
let finished = false;
let half = false;       // the kart has passed spline_t 0.5 this lap
let rows = [];
let piece = 0;
let loudest = #{ db: -200.0, near: 0.0, t: 0.0 };
let quietest = #{ db: 200.0, near: 0.0, t: 0.0 };

fn level_db(x) {
    if x <= 0.000001 { return -120.0; }
    20.0 * ln(x) / ln(10.0)
}

fn r2(x) { (x * 100.0).round() / 100.0 }
fn r4(x) { (x * 10000.0).round() / 10000.0 }

fn dist(a, b) {
    sqrt((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y) + (a.z - b.z) * (a.z - b.z))
}

fn on_update() {
    let manager = get_entity("race_manager");
    let kart = get_entity("player_kart");
    if manager < 0 || kart < 0 || finished { return; }
    let now = total_time();

    if !started {
        if get_field(manager, "race_state", "state") != "racing" { return; }
        started = true;
        track = get_entity("track_path");
        // (snd_crowd: the flat crowd from before #82, so a scene from then
        // can be measured the same way, and fails)
        for e in find_entities_with("audio_source") {
            let n = entity_name(e);
            if n.starts_with("dress_crowd_") || n == "snd_crowd" { crowds.push(e); }
        }
        let rooms = [];
        let stage = get_entity("dress_sound_stage");
        if stage >= 0 {
            let r = get_field(stage, "sound_stage", "rooms");
            let i = 0;
            while i + 3 < r.len() {
                rooms.push(#{ t0: r[i], t1: r[i + 1], mix: r[i + 2] });
                i += 4;
            }
        }
        test_log("rooms", rooms);
        test_log("trace_columns", ["t", "spline_t", "ears_t", "main_db", "world_db", "music_db", "calls_db",
                                   "crowd_db", "crowd_gain_db", "crowd_near_m"]);
        test_log("crowds", crowds.map(|e| entity_name(e)));
    }

    let st = get_field(kart, "race_progress", "spline_t");
    let ears = listener_position();
    let ears_t = -1.0;
    if track >= 0 {
        let c = spline_closest_point(track, ears.x, ears.y, ears.z);
        if c != () { ears_t = c.t; }
    }
    let power = 0.0;
    let made = 0.0;
    let near = 1.0e9;
    for e in crowds {
        let l = audio_level(e);
        power += l.rms * l.rms;
        made += l.source_rms * l.source_rms;
        near = min(near, dist(ears, get_world_position(e)));
    }
    let crowd_db = level_db(sqrt(power));
    // What the ears' place does to the crowd, the file's own swell taken
    // out: heard over made (the file at its volume), so distance and pan
    // alone
    let gain_db = if made > 0.0 { level_db(sqrt(power)) - level_db(sqrt(made)) } else { -120.0 };
    rows.push([r4(now), r4(st), r4(ears_t), r2(level_db(audio_level().rms)), r2(level_db(bus_level("world").rms)),
               r2(level_db(bus_level("music").rms)), r2(level_db(bus_level("calls").rms)),
               r2(crowd_db), r2(gain_db), r2(near)]);
    if crowds.len() > 0 && made > 0.0 {
        if gain_db > loudest.db { loudest = #{ db: gain_db, heard_db: crowd_db, near: near, t: now }; }
        if gain_db < quietest.db { quietest = #{ db: gain_db, heard_db: crowd_db, near: near, t: now }; }
    }
    if rows.len() >= 120 {
        test_log("trace." + piece, rows);
        piece += 1;
        rows = [];
    }

    // One lap: past half-way, then back over the line
    if st > 0.5 && st < 0.9 { half = true; }
    if half && st < 0.1 {
        finished = true;
        if rows.len() > 0 { test_log("trace." + piece, rows); }
        test_log("crowd", #{ loudest: loudest, quietest: quietest });
        if crowds.len() > 0 {
            test_assert(loudest.db - quietest.db >= 12.0,
                `the crowd's gain is ${loudest.db - quietest.db} dB from its loudest to its quietest: a flat crowd, not a place`);
            test_assert(loudest.near < quietest.near,
                `the crowd is loudest ${loudest.near} m from its stands and quietest ${quietest.near} m away`);
            test_assert(quietest.db > -90.0, `the crowd is gone on the far side (${quietest.db} dB)`);
        }
        test_pass();
    }
}
