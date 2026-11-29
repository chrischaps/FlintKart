// kart_controller.rhai — the game's half of a kart
//
// The engine's vehicle package drives the kart (Flint ADR 0140): the root
// is a dynamic body on four raycast wheels, stepped at the fixed physics
// rate, so it handles the same at 30 and 144 frames a second. It reads
// vehicle_input, which the player's bindings (vehicle.driver = "player")
// or ai_driver.rhai fill, and writes vehicle_state. Walls and other karts
// are Rapier contacts.
//
// This script keeps what is FlintKart's, and says it through the input's
// modifiers, which go back to neutral after each frame's steps:
//   - Drift: hop (a push up), drifting (less grip, a tighter turn, the nose
//     held off the travel heading, a little bleed), three charge tiers that
//     build faster steering into the drift, and a boost with a kick.
//   - Items: the item boost, and a spinout (the brakes held, a spin rate).
//   - Slipstream: 3-15 m behind another kart, a little more top speed.
//   - Surface: road, curb or offroad from what the wheels stand on; grass
//     lowers the cap and the grip.
//   - Off-track, fallen and pinned respawns, through vehicle_place.
//   - The events kart_bump, wall_hit, kart_landed and drift_* (docs/glow-up.md).
//   - A spring-damper body attitude (roll, pitch, squash) on the body child,
//     which carries the mesh, the driver and the lights.
// kart_state stays the kart's state for the other scripts: it is written
// here each frame from vehicle_state.

let me = self_entity();
let body = -1;

// Per-kart state that only this script needs (callbacks see module lets)
let att_roll = 0.0;
let att_roll_v = 0.0;
let att_pitch = 0.0;
let att_pitch_v = 0.0;
let att_squash = 0.0;
let att_squash_v = 0.0;
let air_time = 0.0;
let hop_air = false;
let hop_wait = 0.0; // the hop leaves from the ground: give it time to leave
let prev_wall_contact = false;
let wall_cooldown = 0.0;
let prev_contact_entity = -1;
let bump_last = #{}; // when each pair last fired kart_bump, so rubbing doesn't spam it
let ever_grounded = false; // the drop onto the grid at spawn is not a landing
let stuck_time = 0.0;
let respawn_wait = 0.0; // a vehicle_place lands at the next step: don't place twice
let fall_speed = 0.0; // the last airborne frame's downward speed, for a landing
let steering = 0.0; // the rack the kart's visuals turn, following the input

// Shortest signed turn from one heading to another, in (-180, 180].
// (wrap_angle alone returns 0-360, so a small right turn reads as ~359°.)
fn angle_delta(d) {
    let a = wrap_angle(d);
    if a > 180.0 { a - 360.0 } else { a }
}

// A kart_physics field, or its default when an older scene leaves it out
fn tune(id, field, fallback) {
    let v = get_field(id, "kart_physics", field);
    if v == () { fallback } else { v }
}

// A vehicle field, or its default
fn vtune(id, field, fallback) {
    let v = get_field(id, "vehicle", field);
    if v == () { fallback } else { v }
}

// Adds a velocity change in the kart's frame (x right, y up, z forward) to
// the push the next step applies, so two kicks in one frame both land
fn add_push(id, x, y, z) {
    let p = get_field(id, "vehicle_input", "push");
    if p == () { p = [0.0, 0.0, 0.0]; }
    set_field(id, "vehicle_input", "push", [p[0] + x, p[1] + y, p[2] + z]);
}

fn on_init() {
    let me = self_entity();
    // The body child the attitude moves: the prefab's "<prefix>_body"
    for c in get_children(me) {
        if has_component(c, "model") && !has_component(c, "vehicle_wheel") {
            body = c;
            break;
        }
    }
    // An AI kart's driving comes from ai_driver.rhai, never the bindings
    if has_component(me, "ai_input") {
        set_field(me, "vehicle", "driver", "script");
    }
}

fn on_update() {
    let me = self_entity();
    let dt = delta_time();
    if dt <= 0.0 { return; }
    if dt > 0.05 { dt = 0.05; } // a hitch must not explode the springs

    // Tuning: the drive's own, and the game's
    let max_speed = vtune(me, "top_speed", 30.0);
    let grip_road = vtune(me, "grip", 9.0);
    let gravity = -9.81 * get_field(me, "rigidbody", "gravity_scale");
    let steer_response = vtune(me, "steer_response", 7.0);
    let grip_drift = tune(me, "drift_grip", 3.5);
    let grip_offroad = tune(me, "offroad_grip", 4.0);
    let offroad_factor = tune(me, "offroad_speed_factor", 0.6);
    let hop_speed = tune(me, "hop_speed", 4.5);

    // What the last fixed step saw
    let vel = get_field(me, "vehicle_state", "velocity");
    let vx = vel[0];
    let vy = vel[1];
    let vz = vel[2];
    let yaw = get_field(me, "vehicle_state", "yaw");
    let yaw_rate = get_field(me, "vehicle_state", "yaw_rate");
    let grounded = get_field(me, "vehicle_state", "grounded");
    let input_enabled = get_field(me, "kart_state", "input_enabled");
    let was_grounded = get_field(me, "kart_state", "grounded");

    let pos = get_position(me);
    let px = pos["x"];
    let py = pos["y"];
    let pz = pos["z"];

    // ── Surface ──
    // Road chunks are children of a spline_mesh entity. Within a metre of
    // the road's edge is "curb" (a rumble, no slowdown); anything that is not
    // a road mesh is "offroad". Two wheels on the road keep it road.
    let track_eid = get_entity("track_path");
    let wheels = vehicle_wheels(me);
    let surface = "air";
    let snx = 0.0;
    let sny = 0.0;
    let snz = 0.0;
    let on_road = 0;
    let down = 0;
    let road_ent = -1;
    for w in wheels {
        if !w.contact { continue; }
        down += 1;
        snx += w.normal[0];
        sny += w.normal[1];
        snz += w.normal[2];
        let road = w.ground;
        if road >= 0 && has_component(road, "spline_chunk") {
            road = get_parent(road);
        }
        if road >= 0 && has_component(road, "spline_mesh") {
            on_road += 1;
            road_ent = road;
        }
    }
    if down > 0 {
        surface = if on_road >= 2 || on_road == down { "road" } else { "offroad" };
        let nl = sqrt(snx * snx + sny * sny + snz * snz);
        if nl > 0.001 { snx /= nl; sny /= nl; snz /= nl; }
    } else {
        sny = 1.0;
    }
    if surface == "road" && road_ent >= 0 {
        let road_w = get_field(road_ent, "spline_mesh", "width");
        let road_spline = get_entity(get_field(road_ent, "spline_mesh", "spline"));
        if road_w != () && road_w > 3.0 && road_spline >= 0 {
            let rc = spline_closest_point(road_spline, px, py, pz);
            if rc != () && sqrt(rc["dist_sq"]) > road_w * 0.5 - 1.0 {
                surface = "curb";
            }
        }
    }

    // ── Drift state, read ──
    let drift_state = "none";
    let drift_angle = 0.0;
    let drift_direction = 0.0;
    let drift_timer = 0.0;
    let boost_tier = 0;
    let boost_time_remaining = 0.0;
    let boost_speed_bonus = 0.0;
    let hop_timer = 0.0;
    let charge = 0.0;
    let charge_tier = 0;
    if has_component(me, "drift_state") {
        drift_state = get_field(me, "drift_state", "state");
        drift_angle = get_field(me, "drift_state", "drift_angle");
        drift_direction = get_field(me, "drift_state", "drift_direction");
        drift_timer = get_field(me, "drift_state", "drift_timer");
        boost_tier = get_field(me, "drift_state", "boost_tier");
        boost_time_remaining = get_field(me, "drift_state", "boost_time_remaining");
        boost_speed_bonus = get_field(me, "drift_state", "boost_speed_bonus");
        hop_timer = get_field(me, "drift_state", "hop_timer");
        let c = get_field(me, "drift_state", "charge");
        if c != () { charge = c; }
        let t = get_field(me, "drift_state", "tier");
        if t != () { charge_tier = t; }
    }

    // Speed and slip along the travel heading (the nose plus the drift
    // angle), as kart_state has always had them
    let tf = forward_from_yaw(yaw + drift_angle);
    let tr = right_from_yaw(yaw + drift_angle);
    let speed = vx * tf["x"] + vz * tf["z"];
    let lat = vx * tr["x"] + vz * tr["z"];

    // ── Input ──
    // The player's driving the package filled from the bindings; an AI's
    // ai_driver.rhai wrote. Drift is the game's own button either way.
    let is_ai = has_component(me, "ai_input");
    let drift_input = false;
    if is_ai {
        drift_input = get_field(me, "ai_input", "drift");
    } else if input_enabled {
        drift_input = is_action_pressed("drift");
    } else {
        // Countdown and finish: the player's kart rolls on its own
        set_field(me, "vehicle_input", "throttle", 0.0);
        set_field(me, "vehicle_input", "brake", 0.0);
        set_field(me, "vehicle_input", "steer", 0.0);
    }
    // The drift button is the hop, never the package's handbrake
    set_field(me, "vehicle_input", "handbrake", false);
    let throttle = get_field(me, "vehicle_input", "throttle");
    let brake_amount = get_field(me, "vehicle_input", "brake");
    let steer_in = get_field(me, "vehicle_input", "steer");

    // The rack the visuals turn: toward the input at steer_response locks a
    // second, back to centre half again as fast
    let steer_rate = steer_response;
    if abs(steer_in) < abs(steering) { steer_rate = steer_response * 1.5; }
    steering = steering + clamp(steer_in - steering, -steer_rate * dt, steer_rate * dt);

    // ── Spinout ──
    // An item hit: the brakes held, the inputs ignored, and a fast spin
    let spinout_on = false;
    if has_component(me, "item_holder") {
        spinout_on = get_field(me, "item_holder", "spinout_active");
        if spinout_on {
            set_field(me, "vehicle_input", "hold", true);
            set_field(me, "vehicle_input", "spin", get_field(me, "item_holder", "spinout_yaw_speed"));
            drift_input = false;
            steering = 0.0;
        } else {
            set_field(me, "vehicle_input", "hold", false);
        }
    }

    let abs_steering = abs(steer_in);
    let abs_speed = abs(speed);

    // ── Drift State Machine ──
    if drift_state == "none" {
        // NONE → HOP: drift held + grounded + speed > 8 + steering > 0.3
        if drift_input && grounded && abs_speed > 8.0 && abs_steering > 0.3 {
            drift_state = "hop";
            hop_timer = 0.18;
            drift_direction = if steer_in < 0.0 { -1.0 } else { 1.0 };
            drift_angle = 0.0;
            drift_timer = 0.0;
            charge = 0.0;
            charge_tier = 0;
            boost_tier = 0;
            // The hop: a real little jump off the springs
            add_push(me, 0.0, hop_speed, 0.0);
            hop_air = true;
            hop_wait = 0.3;
            att_squash_v = att_squash_v - 3.0;
            fire_event_data("drift_start", #{ kart: me, x: px, y: py, z: pz });
        }
    } else if drift_state == "hop" {
        hop_timer = hop_timer - dt;
        // Build drift angle gently during hop (10 deg/s)
        drift_angle = drift_angle + drift_direction * 10.0 * dt;
        if hop_timer <= 0.0 {
            drift_state = "drifting";
            drift_timer = 0.0;
        }
        // If drift released during hop, cancel
        if !drift_input {
            drift_state = "none";
            drift_angle = 0.0;
            drift_direction = 0.0;
            fire_event_data("drift_boost", #{ kart: me, tier: 0 });
        }
    } else if drift_state == "drifting" {
        drift_timer = drift_timer + dt;

        // Steering modulates drift angle (8°–25° range): into the drift
        // tighter, counter-steer wider
        let steer_into = steering * drift_direction;
        let target_angle = if steer_into > 0.0 { 15.0 + steer_into * 10.0 } else { 15.0 + steer_into * 7.0 };
        let angle_target = drift_direction * target_angle;
        drift_angle = drift_angle + (angle_target - drift_angle) * clamp(3.5 * dt, 0.0, 1.0);

        // Charge: steering into the drift charges up to half again faster,
        // counter-steering half as fast; grass barely charges at all
        let charge_rate = 1.0 + 0.5 * steer_into;
        if surface == "offroad" { charge_rate = charge_rate * 0.25; }
        charge = charge + charge_rate * dt;

        let new_tier = 0;
        if charge >= tune(me, "drift_tier3", 2.8) {
            new_tier = 3;
        } else if charge >= tune(me, "drift_tier2", 1.6) {
            new_tier = 2;
        } else if charge >= tune(me, "drift_tier1", 0.75) {
            new_tier = 1;
        }
        if new_tier > charge_tier {
            charge_tier = new_tier;
            fire_event_data("drift_tier", #{ kart: me, tier: charge_tier });
        }
        boost_tier = charge_tier;

        // Release drift → BOOST or NONE
        if !drift_input {
            if boost_tier >= 1 {
                drift_state = "boost";
                if boost_tier == 1 {
                    boost_speed_bonus = tune(me, "boost_speed_1", 5.0);
                    boost_time_remaining = tune(me, "boost_time_1", 0.5);
                } else if boost_tier == 2 {
                    boost_speed_bonus = tune(me, "boost_speed_2", 8.0);
                    boost_time_remaining = tune(me, "boost_time_2", 0.85);
                } else {
                    boost_speed_bonus = tune(me, "boost_speed_3", 11.0);
                    boost_time_remaining = tune(me, "boost_time_3", 1.25);
                }
                // The kick: part of the bonus lands the instant you let go
                if speed > 0.0 {
                    add_push(me, 0.0, 0.0, boost_speed_bonus * tune(me, "boost_kick", 0.4));
                }
                att_pitch_v = att_pitch_v + 8.0 + boost_tier.to_float() * 4.0; // nose lifts
            } else {
                drift_state = "none";
                drift_angle = 0.0;
                drift_direction = 0.0;
            }
            fire_event_data("drift_boost", #{ kart: me, tier: boost_tier });
            charge = 0.0;
            charge_tier = 0;
        }

        // Cancel if speed drops too low
        if drift_state == "drifting" && abs_speed < 3.0 {
            drift_state = "none";
            drift_angle = 0.0;
            drift_direction = 0.0;
            charge = 0.0;
            charge_tier = 0;
            boost_tier = 0;
            fire_event_data("drift_boost", #{ kart: me, tier: 0 });
        }
    } else if drift_state == "boost" {
        boost_time_remaining = boost_time_remaining - dt;
        // Drift angle eases back to 0
        drift_angle = drift_angle * (1.0 - clamp(8.0 * dt, 0.0, 1.0));
        if abs(drift_angle) < 0.5 { drift_angle = 0.0; }
        if boost_time_remaining <= 0.0 {
            drift_state = "none";
            drift_angle = 0.0;
            drift_direction = 0.0;
            boost_speed_bonus = 0.0;
            boost_tier = 0;
        }
    }

    // ── Slipstream ──
    // Tucked in 3-15 m behind another kart, the air ahead is already
    // moving: a little more top speed, the closer the more. It builds over
    // about half a second and fades faster, so threading through a pack
    // doesn't flicker it.
    let draft = get_field(me, "kart_state", "draft");
    if draft == () { draft = 0.0; }
    let draft_now = 0.0;
    let draft_speed = tune(me, "draft_speed", 3.0);
    if grounded && speed > 12.0 && !spinout_on && draft_speed > 0.0 {
        let df = forward_from_yaw(yaw);
        for other in find_entities_with("kart_state") {
            if other != me {
                let op = get_position(other);
                let ox = op["x"] - px;
                let oz = op["z"] - pz;
                let along = ox * df["x"] + oz * df["z"];
                let side = abs(ox * df["z"] - oz * df["x"]);
                if along > 3.0 && along < 15.0 && side < 1.6 && abs(op["y"] - py) < 2.0 {
                    let d = 1.0 - (along - 3.0) / 12.0;
                    if d > draft_now { draft_now = d; }
                }
            }
        }
    }
    let draft_rate = if draft_now > draft { 2.0 } else { 4.0 };
    draft = draft + (draft_now - draft) * clamp(draft_rate * dt, 0.0, 1.0);

    // ── The modifiers: how the game shapes the drive ──
    let speed_bonus = draft_speed * draft;
    let accel_bonus = 0.0;
    let grip = grip_road;
    let turn_scale = 1.0;
    if drift_state == "drifting" || drift_state == "hop" { grip = grip_drift; }
    if drift_state == "drifting" {
        turn_scale = 1.2;
        // The tyres slide and the nose is off the travel, which costs the
        // physics kart more than the arcade's 0.6 m/s² bleed did: this drive
        // gives it back, so a drift keeps the speed it always kept
        accel_bonus += tune(me, "drift_drive", 5.0);
    }
    if drift_state == "boost" {
        speed_bonus += boost_speed_bonus;
        accel_bonus += boost_speed_bonus * 0.5;
    }
    let item_boost_on = false;
    if has_component(me, "item_holder") {
        item_boost_on = get_field(me, "item_holder", "item_boost_active");
        if item_boost_on {
            speed_bonus += 10.0;
            accel_bonus += 12.0;
        }
    }
    // Hills: the arcade kart's speed never felt a slope, only its height
    // did. A physics body does: uphill pulls it back, downhill pushes it on.
    // slope_hold is the share of that pull the drive gives back (1: the
    // arcade kart's flat-world feel, 0: the hill as physics has it)
    let slope_hold = tune(me, "slope_hold", 1.0);
    if grounded && slope_hold > 0.0 {
        let fw = get_field(me, "vehicle_state", "forward");
        accel_bonus += slope_hold * -gravity * fw[1];
    }
    let speed_scale = 1.0;
    if surface == "offroad" {
        speed_scale = offroad_factor;
        if grip > grip_offroad { grip = grip_offroad; }
    }
    set_field(me, "vehicle_input", "speed_bonus", speed_bonus);
    set_field(me, "vehicle_input", "accel_bonus", accel_bonus);
    set_field(me, "vehicle_input", "speed_scale", speed_scale);
    set_field(me, "vehicle_input", "turn_scale", turn_scale);
    set_field(me, "vehicle_input", "grip_scale", if grip_road > 0.0 { grip / grip_road } else { 1.0 });
    set_field(me, "vehicle_input", "slip_target", drift_angle);

    // ── Off-track respawn (Trike 7270966) — three conditions:
    //   1. Fell through the world (py < -10)
    //   2. Grounded on a non-track surface (terrain, infield) — detected by
    //      being grounded but >10m from the track spline
    //   3. Pinned: throttle down, going nowhere, for 4 s (wedged in a
    //      corner of walls). Put back on the track a little way ahead, so
    //      nothing can stop a race from finishing.
    respawn_wait -= dt;
    let needs_respawn = py < -10.0;
    // The nearest road: the canonical loop, or on a branching track a
    // branch (The Crossroads shortcut) when the kart is out on one
    let road_eid = track_eid;
    let road_closest = ();
    if track_eid >= 0 {
        road_closest = spline_closest_point(track_eid, px, py, pz);
        if road_closest != () && road_closest["dist_sq"] > 100.0 && has_component(track_eid, "track_graph") {
            let seg_names = get_field(track_eid, "track_graph", "segment_names").split(",");
            for seg_name in seg_names {
                let seg = get_entity(seg_name);
                if seg >= 0 && !get_field(seg, "segment_info", "is_canonical") {
                    let c = spline_closest_point(seg, px, py, pz);
                    if c != () && c["dist_sq"] < road_closest["dist_sq"] {
                        road_closest = c;
                        road_eid = seg;
                    }
                }
            }
        }
    }
    if !needs_respawn && road_closest != () {
        if grounded && road_closest["dist_sq"] > 100.0 {
            needs_respawn = true;
        }
    }
    if grounded && throttle > 0.5 && abs(speed) < 1.5 && !spinout_on {
        stuck_time = stuck_time + dt;
    } else {
        stuck_time = 0.0;
    }
    let respawn_ahead = 0.0;
    if stuck_time > 4.0 {
        needs_respawn = true;
        respawn_ahead = 0.015; // of a lap: 10-13 m, past whatever held it
        stuck_time = 0.0;
    }

    let respawned = false;
    if needs_respawn && respawn_wait <= 0.0 {
        let rx = 0.0;
        let ry = 2.0;
        let rz = 5.0;
        let ryaw = yaw;
        if road_eid >= 0 && road_closest != () {
            let respawn_t = road_closest["t"] + respawn_ahead;
            if road_eid != track_eid {
                // A branch is an open spline, shorter than a lap: scale
                // the step, and stay short of its end (t wraps to its start)
                let span = get_field(road_eid, "segment_info", "progress_end")
                    - get_field(road_eid, "segment_info", "progress_start");
                if span > 0.01 { respawn_t = road_closest["t"] + respawn_ahead / span; }
                if respawn_t > 0.98 { respawn_t = 0.98; }
            }
            if respawn_t >= 1.0 { respawn_t = respawn_t - 1.0; }
            // If the nearest point is inside a gap, respawn at the landing zone
            let gap = spline_point_attr_span(road_eid, "gap_after", respawn_t);
            if gap != () && gap["value"] == true {
                respawn_t = gap["end_t"];
            }
            let sample = spline_sample_at(road_eid, respawn_t);
            if sample != () {
                rx = sample["x"];
                ry = sample["y"] + 1.0;
                rz = sample["z"];
                ryaw = rad_to_deg(atan2(-sample["fwd_x"], -sample["fwd_z"]));
            }
        }
        vehicle_place(me, rx, ry, rz, ryaw);
        respawn_wait = 0.25;
        speed = 0.0;
        lat = 0.0;
        drift_state = "none";
        drift_angle = 0.0;
        drift_direction = 0.0;
        charge = 0.0;
        charge_tier = 0;
        respawned = true;
        // Let race_manager accept the progress jump
        set_field(me, "kart_state", "respawned", true);
    }

    // ── Contacts: walls and other karts ──
    // The package reports what the chassis touches (other than the road
    // under its wheels) and how hard the hit was as it began.
    let contact = get_field(me, "vehicle_state", "contact");
    let contact_entity = get_field(me, "vehicle_state", "contact_entity");
    let n = get_field(me, "vehicle_state", "contact_normal");
    let impact = get_field(me, "vehicle_state", "impact");
    let other_kart = contact && contact_entity >= 0 && has_component(contact_entity, "kart_state");
    let wall_contact = contact && !other_kart;
    let fresh = contact && contact_entity != prev_contact_entity;
    let wall_impact = if wall_contact && fresh { impact } else { 0.0 };
    let br = right_from_yaw(yaw);
    if other_kart && fresh && impact > 1.0 {
        // Once a contact and a pair (by the lower id), at most every 0.4 s
        let key = "" + contact_entity;
        let last = -1.0;
        if bump_last.contains(key) { last = bump_last[key]; }
        if me < contact_entity && total_time() - last > 0.4 {
            bump_last[key] = total_time();
            let op = get_position(contact_entity);
            fire_event_data("kart_bump", #{
                kart: me, other: contact_entity,
                x: (px + op["x"]) * 0.5, y: py + 0.5, z: (pz + op["z"]) * 0.5,
                strength: clamp(impact / 12.0, 0.0, 1.0)
            });
        }
        // A shove reads in the body
        att_roll_v = att_roll_v - (n[0] * br["x"] + n[2] * br["z"]) * clamp(impact, 0.0, 10.0) * 3.0;
    }
    prev_contact_entity = if contact { contact_entity } else { -1 };

    wall_cooldown = wall_cooldown - dt;
    if wall_impact > 1.5 && wall_cooldown <= 0.0 && (!prev_wall_contact || wall_impact > 4.0) {
        fire_event_data("wall_hit", #{
            kart: me, x: px - n[0] * 0.8, y: py + 0.5, z: pz - n[2] * 0.8,
            strength: clamp(wall_impact / 15.0, 0.0, 1.0)
        });
        wall_cooldown = 0.3;
        // Jolt the body away from the side that hit
        let side = n[0] * br["x"] + n[2] * br["z"];
        att_roll_v = att_roll_v - side * clamp(wall_impact, 0.0, 15.0) * 4.0;
    }
    prev_wall_contact = wall_contact;

    // Scrape: a glancing kart (nose within ~45° of the wall) turns to run
    // along it, toward whichever way along the wall is nearer the nose, as
    // the arcade kart always has. A square hit just bounces. The turn is a
    // spin the yaw assist holds this frame; steering away from the wall
    // turns harder than the scrape does.
    if wall_contact && (abs(speed) > 2.0 || throttle > 0.5) && !spinout_on && drift_state != "drifting" {
        let wl = sqrt(n[0] * n[0] + n[2] * n[2]);
        if wl > 0.001 {
            let wnx = n[0] / wl;
            let wnz = n[2] / wl;
            let bf = forward_from_yaw(yaw);
            let into = bf["x"] * wnx + bf["z"] * wnz;
            if into < 0.0 && into > -0.7 {
                let tx = bf["x"] - wnx * into;
                let tz = bf["z"] - wnz * into;
                if sqrt(tx * tx + tz * tz) > 0.2 {
                    let along_yaw = rad_to_deg(atan2(-tx, -tz));
                    let dy = angle_delta(along_yaw - yaw);
                    let spin = dy * tune(me, "wall_align", 5.0);
                    let steer_turn = -steer_in * 90.0;
                    if steer_turn * spin > 0.0 && abs(steer_turn) > abs(spin) { spin = steer_turn; }
                    set_field(me, "vehicle_input", "spin", spin);
                }
            }
        }
    }

    // ── Landings ──
    hop_wait -= dt;
    if !grounded {
        air_time = air_time + dt;
        fall_speed = max(0.0, -vy);
    } else if !was_grounded && air_time > 0.1 {
        let land_speed = if fall_speed > 0.0 { fall_speed } else { clamp(air_time * -gravity, 0.0, 20.0) };
        let strength = clamp(land_speed / 12.0, 0.0, 1.0);
        att_squash_v = att_squash_v + 2.0 + strength * 10.0;
        att_pitch_v = att_pitch_v - strength * 25.0;
        if !hop_air && ever_grounded {
            fire_event_data("kart_landed", #{ kart: me, x: px, y: py, z: pz, strength: strength });
        }
    }
    if grounded {
        air_time = 0.0;
        fall_speed = 0.0;
        if hop_wait <= 0.0 { hop_air = false; }
        ever_grounded = true;
    }

    // ── Body attitude ──
    // Roll from cornering (outward), pitch from accelerating and braking,
    // and squash from landings, each a damped spring so the body settles
    // with a little bounce. Curbs and grass rumble it. It is the body
    // child's: the physics body under it leans on its own springs.
    let spring = tune(me, "spring", 140.0);
    let damper = tune(me, "damper", 13.0);
    let a_lat = 0.0;
    let a_long = 0.0;
    if grounded && !spinout_on && !respawned {
        a_lat = -speed * deg_to_rad(yaw_rate);               // centripetal, + = toward the right
        a_long = get_field(me, "vehicle_state", "accel_long"); // + = speeding up
    }
    let max_roll = tune(me, "max_roll", 6.0);
    let max_pitch = tune(me, "max_pitch", 6.0);
    // The body's weight swings to the outside of the turn: a right-hander
    // lifts the right side (negative roll)
    let roll_target = clamp(-a_lat * tune(me, "roll_per_g", 0.25), -max_roll, max_roll);
    let pitch_target = clamp(a_long * tune(me, "pitch_per_g", 0.3), -max_pitch, max_pitch);

    if grounded && abs(speed) > 4.0 {
        if surface == "curb" {
            att_roll_v = att_roll_v + (random() - 0.5) * 60.0 * dt * abs(speed) * 0.25;
            att_squash_v = att_squash_v + (random() - 0.3) * 6.0 * dt * abs(speed) * 0.25;
        } else if surface == "offroad" {
            att_roll_v = att_roll_v + (random() - 0.5) * 30.0 * dt * abs(speed) * 0.25;
            att_pitch_v = att_pitch_v + (random() - 0.5) * 30.0 * dt * abs(speed) * 0.25;
        }
    }

    att_roll_v = att_roll_v + (spring * (roll_target - att_roll) - damper * att_roll_v) * dt;
    att_roll = clamp(att_roll + att_roll_v * dt, -max_roll * 1.5, max_roll * 1.5);
    att_pitch_v = att_pitch_v + (spring * (pitch_target - att_pitch) - damper * att_pitch_v) * dt;
    att_pitch = clamp(att_pitch + att_pitch_v * dt, -max_pitch * 1.5, max_pitch * 1.5);
    att_squash_v = att_squash_v + (spring * (0.0 - att_squash) - damper * att_squash_v) * dt;
    att_squash = clamp(att_squash + att_squash_v * dt, -0.4, 1.0);
    if respawned {
        att_roll = 0.0; att_roll_v = 0.0;
        att_pitch = 0.0; att_pitch_v = 0.0;
        att_squash = 0.0; att_squash_v = 0.0;
    }
    if body >= 0 {
        // +X lifts the nose, +Z tilts left: roll is positive dipping right
        set_rotation(body, att_pitch, 0.0, -att_roll);
        // Squash: the body sits down and spreads a little (stretches on a hop)
        let sq = att_squash;
        set_field(body, "transform", "scale", [1.0 + sq * 0.06, 1.0 - sq * 0.14, 1.0 + sq * 0.06]);
    }

    // ── State for the other scripts ──
    let fwd = forward_from_yaw(yaw);
    set_field(me, "kart_state", "speed", speed);
    set_field(me, "kart_state", "lateral_speed", lat);
    set_field(me, "kart_state", "velocity_x", vx);
    set_field(me, "kart_state", "velocity_y", vy);
    set_field(me, "kart_state", "velocity_z", vz);
    set_field(me, "kart_state", "forward_x", fwd["x"]);
    set_field(me, "kart_state", "forward_y", 0.0);
    set_field(me, "kart_state", "forward_z", fwd["z"]);
    set_field(me, "kart_state", "grounded", grounded);
    set_field(me, "kart_state", "surface_normal_x", snx);
    set_field(me, "kart_state", "surface_normal_y", sny);
    set_field(me, "kart_state", "surface_normal_z", snz);
    set_field(me, "kart_state", "yaw", yaw);
    set_field(me, "kart_state", "wall_impact", wall_impact);
    set_field(me, "kart_state", "wall_contact", wall_contact);
    set_field(me, "kart_state", "draft", draft);
    set_field(me, "kart_state", "surface", surface);

    // Visual state for kart_visuals.rhai, kart_fx.rhai and the audio
    set_field(me, "kart_visual_state", "steering", steering);
    set_field(me, "kart_visual_state", "braking", brake_amount > 0.1 && speed > 1.0);
    set_field(me, "kart_visual_state", "reversing", speed < -0.5);
    set_field(me, "kart_visual_state", "throttle", abs(throttle));
    set_field(me, "kart_visual_state", "roll", att_roll);
    set_field(me, "kart_visual_state", "pitch", att_pitch);
    set_field(me, "kart_visual_state", "squash", clamp(att_squash, 0.0, 1.0));

    // Countdown revving: read throttle for audio even when input disabled (player only)
    if !input_enabled && !is_ai {
        let rev_throttle = clamp(action_value("accelerate"), 0.0, 1.0);
        set_field(me, "kart_visual_state", "throttle", rev_throttle);
    }

    // Wheel spin for anything that reads it: ~208 deg per meter (r=0.275)
    let ws = get_field(me, "kart_visual_state", "wheel_spin");
    ws += speed * 208.0 * dt;
    ws = ws % 360.0;
    set_field(me, "kart_visual_state", "wheel_spin", ws);

    // Write drift state
    if has_component(me, "drift_state") {
        if drift_state != "hop" && drift_state != "drifting" { charge_tier = 0; }
        set_field(me, "drift_state", "state", drift_state);
        set_field(me, "drift_state", "drift_angle", drift_angle);
        set_field(me, "drift_state", "drift_direction", drift_direction);
        set_field(me, "drift_state", "drift_timer", drift_timer);
        set_field(me, "drift_state", "boost_tier", boost_tier);
        set_field(me, "drift_state", "boost_time_remaining", boost_time_remaining);
        set_field(me, "drift_state", "boost_speed_bonus", boost_speed_bonus);
        set_field(me, "drift_state", "hop_timer", hop_timer);
        set_field(me, "drift_state", "tier", charge_tier);
        set_field(me, "drift_state", "charge", charge);
    }
}
