// pilot.rhai — the player's kart drives itself, for the sound playtest (#84)
//
// A closed-loop driver on the race's own track: once the lights go out it
// takes the player kart's `vehicle_input` (`vehicle.driver = "script"`) and
// steers by pure pursuit at a point 6 m + a third of the speed in seconds
// ahead on the centre line, holding a speed planned from the road's bend
// (a corner at what 15 m/s² of grip allows, braking at 12 m/s² ahead of it).
// It uses only the game's script API, so it runs as a playtest's
// `--test-script` and as an entity's script in a staged scene alike
// (`tools/audio_mix.py lap` records a lap's sound that way).
//
// It never touches the drift button: the playtest's input script holds
// ShiftLeft through a few corners, so the drift and its boost are the
// game's own, from the binding. It stops driving once the player has
// finished; race_manager rolls the kart from there as it does a player's.
//
// The player kart keeps no `ai_input`, so race_manager still finds it as
// the player, and the camera, the listener and every player-only sound
// (tyres, wind, surfaces) are the ones a player hears.

const LOOK_BASE = 6.0;     // m ahead at a standstill
const LOOK_PER_MS = 0.33;  // more metres ahead per m/s
const GRIP = 15.0;         // m/s² of cornering the plan allows
const BRAKE = 12.0;        // m/s² of braking the plan allows
const STEER_GAIN = 2.0;    // stick per radian off the nose

let path = [];      // the centre line, [x, z] every couple of metres
let plan = [];      // the speed wanted at each point
let spacing = 2.0;
let near = -1;      // the point nearest the kart
let taken = false;  // vehicle.driver handed to this script

fn build(track, top) {
    let n = 330;
    let pts = [];
    for i in 0..n {
        let p = spline_sample_at(track, i.to_float() / n.to_float());
        pts.push([p.x, p.z]);
    }
    let len = 0.0;
    for i in 0..n {
        let a = pts[i];
        let b = pts[(i + 1) % n];
        len += sqrt((b[0] - a[0]) * (b[0] - a[0]) + (b[1] - a[1]) * (b[1] - a[1]));
    }
    let gap = len / n.to_float();
    // The bend at each point: the heading change across five points
    let want = [];
    for i in 0..n {
        let a = pts[(i + n - 2) % n];
        let b = pts[i];
        let c = pts[(i + 2) % n];
        let h1 = atan2(b[0] - a[0], b[1] - a[1]);
        let h2 = atan2(c[0] - b[0], c[1] - b[1]);
        let dh = h2 - h1;
        while dh > 3.14159265 { dh -= 6.2831853; }
        while dh < -3.14159265 { dh += 6.2831853; }
        let k = abs(dh) / (2.0 * gap);
        let v = if k > 0.0001 { sqrt(global::GRIP / k) } else { top };
        want.push(min(v, top));
    }
    // Brake ahead of each corner: twice round, since the loop closes
    for pass in 0..2 {
        let i = n - 1;
        while i >= 0 {
            let next = want[(i + 1) % n];
            let most = sqrt(next * next + 2.0 * global::BRAKE * gap);
            if most < want[i] { want[i] = most; }
            i -= 1;
        }
    }
    #{ path: pts, plan: want, spacing: gap }
}

fn on_update() {
    let kart = get_entity("player_kart");
    let manager = get_entity("race_manager");
    let track = get_entity("track_path");
    if kart < 0 || manager < 0 || track < 0 { return; }
    let top = get_field(kart, "vehicle", "top_speed");
    if path.len() == 0 {
        let b = build(track, top + 4.0);
        path = b.path;
        plan = b.plan;
        spacing = b.spacing;
    }

    if get_field(manager, "race_state", "state") != "racing" { return; }
    if get_field(kart, "race_progress", "finish_time") > 0.0 {
        if taken {
            set_field(kart, "vehicle", "driver", "player");
            taken = false;
        }
        return;
    }
    if !taken {
        set_field(kart, "vehicle", "driver", "script");
        taken = true;
    }

    let n = path.len();
    let p = get_position(kart);
    // The nearest point: a search of the whole loop the first time and
    // after a respawn, else a little way either side of the last one
    let from = near - 6;
    let count = 30;
    if near < 0 { from = 0; count = n; }
    let best = 1e12;
    let found = near;
    for d in 0..count {
        let j = (from + d + n) % n;
        let dx = path[j][0] - p.x;
        let dz = path[j][1] - p.z;
        let dd = dx * dx + dz * dz;
        if dd < best { best = dd; found = j; }
    }
    near = found;
    if best > 400.0 { near = -1; }   // lost (a respawn): look again next frame

    let speed = get_field(kart, "kart_state", "speed");
    let yaw = get_field(kart, "kart_state", "yaw");
    if has_component(kart, "drift_state") {
        yaw += get_field(kart, "drift_state", "drift_angle");
    }
    let ahead = ((global::LOOK_BASE + global::LOOK_PER_MS * abs(speed)) / spacing).to_int();
    let target = path[(max(near, 0) + ahead) % n];
    let tx = target[0] - p.x;
    let tz = target[1] - p.z;
    let r = yaw * 3.14159265 / 180.0;
    let fx = -sin(r);
    let fz = -cos(r);
    let off = atan2(tx * fz - tz * fx, tx * fx + tz * fz);   // + is to the left
    let steer = clamp(-off * global::STEER_GAIN, -1.0, 1.0);

    let wanted = plan[(max(near, 0) + 3) % n];
    let throttle = 1.0;
    let brake = 0.0;
    if speed > wanted + 1.5 {
        throttle = 0.0;
        brake = clamp((speed - wanted) / 5.0, 0.15, 1.0);
    } else if speed > wanted {
        throttle = 0.3;
    }
    set_field(kart, "vehicle_input", "throttle", throttle);
    set_field(kart, "vehicle_input", "brake", brake);
    set_field(kart, "vehicle_input", "steer", steer);
}
