// menu.rhai — title, track select and paint select
//
//   title   the logo bobs over a drifting kart, a sunburst and confetti
//   select  one sticker card per track in ui/tracks.toml, each with a tilted
//           preview drawn from the track's own spline (height and all) and
//           a little kart dot lapping it
//   paint   pick the kart's paint from ui/paints.toml; the kart on screen
//           wears it as you browse; the choice is saved as `player_paint`
//           and hud.rhai paints the race kart with it
//
// The title also holds the Graphics setting (#57): a Low / Medium / High
// control under the start pill, changed with A/D (or the stick) or a tap,
// applied the moment it changes (scripts/lib/quality.rhai, config/quality.toml).
// Under it, the Sound setting (#78): MASTER, MUSIC and EFFECTS meters
// (scripts/lib/sound.rhai). W/S moves a sun ring between the two lines'
// controls, A/D changes the one it is on; a tap sets a meter's level or
// mutes it at its speaker.
//
// Then the launch: rev -> burst -> fade into the race scene.
// Drawn with scripts/lib/kit.rhai in the ui/theme.toml voice; the title's
// logo and version line are ui/main_menu.ui.toml elements.

import "kit" as kit;
import "menu_ground" as menu_ground;
import "quality" as quality;
import "scene_sound" as scene_sound;
import "sound" as sound;

// ── Core state ──
let screen = "title";           // "title" | "select" | "paint"
let orbit_angle = 0.0;
let select_index = 0;
let paint_index = 0;
let prev_steer_dir = 0;
let fade_alpha = 1.0;
// The sound fades with the picture between scenes (#83): a fade back is
// owed from on_scene_enter until the first frame not fading out
let sound_owed = false;
let scene_entered = true;
let menu_ui_handle = -1;
let menu_ui_loaded = false;
let prev_screen = "";
let touch_active = false;       // latches on after first touch/tap detected
let th = ();                    // kit::theme()
let tracks = [];                // ui/tracks.toml
let previews = [];              // per track: #{ main: [[x, y, h]...], extra: [[[x, y, h]...]...] }
let paints = [];                // ui/paints.toml
let screen_t = 0.0;             // since the current screen opened
let sel_t = 9.0;                // since the highlighted thing changed
let painted = -2;               // paint index last applied to the display kart

// ── Drifting kart ──
let kart_id = -1;
let wheel_fl_id = -1;
let wheel_fr_id = -1;
let wheel_rl_id = -1;
let wheel_rr_id = -1;
let driver_id = -1;
let driver_head_id = -1;
let donut_angle = 0.0;
let wheel_spin = 0.0;
let donut_dir = 1.0;
let donut_dir_blend = 1.0;
let kart_mode = "donut";       // "donut" or "straight"
let mode_timer = 0.0;
let mode_duration = 5.0;
let straight_x = 0.0;
let straight_z = 0.0;
let straight_vx = 0.0;
let straight_vz = 0.0;
let straight_yaw = 0.0;
let mode_blend = 0.0;          // 0 = donut, 1 = straight
let entities_found = false;
// The kart drives on the infield lawn (tools/menu_stage.py), which rolls by
// a metre over its longest runs, so each tyre reads the ground under it.
let lawn = ();                 // menu_ground::grid()
let ground_pitch = 0.0;        // the lawn's slope under the kart, degrees
let ground_roll = 0.0;
let wheel_drop = 0.173;        // origin to tyre bottom: 0.273 radius - 0.1 hub height
let dust_lift = 0.06;          // drift dust and sparks start just off the grass

// ── 3D particle emitters ──
let dust_l_id = -1;
let dust_r_id = -1;
let sparks_l_id = -1;
let sparks_r_id = -1;
let emitters_started = false;

// ── Background: confetti + speed lines ──
let particles = [];
let burst_rays = [];             // make_rays: the sunburst's fixed shape
let line_rot_angle = 0.0;
let reduce_motion = false;      // the settings toggle: a still burst, calmer confetti
let qt = ();                    // quality::table(), config/quality.toml
let gfx_tier = "";              // the Graphics choice: "auto" or a tier
let gfx_sel_t = 9.0;            // since it changed
let title_focus = 0;            // what A/D changes: 0 Graphics, 1..3 the master, music, effects meters
let snd = #{ master: 10, music: 10, sfx: 10 };  // sound::levels(), 0..10 each
let snd_bus = "";               // the bus last changed, and since when
let snd_t = 9.0;
let snd_hold = 0.0;             // A/D held on a meter: repeats after a beat

// ── Launch sequence ──
let launch_state = "none";
let launch_timer = 0.0;
let selected_scene_path = "";
let line_burst = 1.0;


fn on_scene_enter() {
    // Menus are tapped: keep the engine's touch stick and buttons away
    // (the race HUD brings them back).
    set_touch_controls(false);

    // Return-from-race routing
    let menu_screen = persist_get("menu_screen");
    if menu_screen == "select" {
        screen = "select";
    }
    persist_remove("menu_screen");

    fade_alpha = 1.0;
    scene_entered = true;
    // The mix comes back with the picture; the race left the music bus at
    // its own level, and the title's tune plays at the bus's full volume
    sound_owed = true;
    set_bus_volume("music", 1.0);
    launch_state = "none";
    launch_timer = 0.0;
    line_burst = 1.0;
    line_rot_angle = 0.0;
    reduce_motion = persist_get("reduce_motion") == true;
    entities_found = false;
    emitters_started = false;
    donut_dir = 1.0;
    donut_dir_blend = 1.0;
    kart_mode = "donut";
    mode_timer = 0.0;
    mode_duration = 5.0;
    mode_blend = 0.0;
    screen_t = 0.0;
    painted = -2;

    menu_ui_handle = load_ui("ui/main_menu.ui.toml");
    menu_ui_loaded = menu_ui_handle >= 0;
    prev_screen = "";
    particles = [];    // lazy init in on_draw_ui repopulates
    // The saved Graphics tier (or the device's default), to the engine. The
    // engine keeps it across scene loads; applying it again costs nothing.
    if qt == () { qt = quality::table(); }
    gfx_tier = quality::current(qt);
    quality::apply(qt, gfx_tier);
    snd = sound::levels();
}

fn on_init() {
    set_touch_controls(false);
    if qt == () { qt = quality::table(); }
    gfx_tier = quality::current(qt);
    quality::apply(qt, gfx_tier);
    // The player's volumes: the engine keeps them between runs; on Android
    // it keeps none, and the save hands them back
    sound::restore();
    snd = sound::levels();
    if !menu_ui_loaded {
        menu_ui_handle = load_ui("ui/main_menu.ui.toml");
        menu_ui_loaded = menu_ui_handle >= 0;
    }
}

fn on_update() {
    let dt = delta_time();

    // ── Lazy entity lookup — retry until found ──
    if !entities_found {
        kart_id = get_entity("display_kart");
        wheel_fl_id = get_entity("display_wheel_fl");
        wheel_fr_id = get_entity("display_wheel_fr");
        wheel_rl_id = get_entity("display_wheel_rl");
        wheel_rr_id = get_entity("display_wheel_rr");
        driver_id = get_entity("display_driver");
        driver_head_id = get_entity("display_driver_head");
        dust_l_id = get_entity("display_dust_l");
        dust_r_id = get_entity("display_dust_r");
        sparks_l_id = get_entity("display_sparks_l");
        sparks_r_id = get_entity("display_sparks_r");
        if kart_id >= 0 {
            entities_found = true;
        }
    }

    // ── Start particle emitters once ──
    if entities_found && !emitters_started {
        if dust_l_id >= 0 { start_emitter(dust_l_id); }
        if dust_r_id >= 0 { start_emitter(dust_r_id); }
        if sparks_l_id >= 0 { start_emitter(sparks_l_id); }
        if sparks_r_id >= 0 { start_emitter(sparks_r_id); }
        emitters_started = true;
    }

    // ── Feature 1: Drifting kart donuts ──
    let speed_mult = 1.0;
    if launch_state == "rev" {
        let t = launch_timer / 0.8;
        if t > 1.0 { t = 1.0; }
        speed_mult = 1.0 + t * 1.5;
    } else if launch_state == "burst" || launch_state == "fade" {
        speed_mult = 2.5;
    }

    // ── Mode switching: donut ↔ straight ──
    if launch_state == "none" {
        mode_timer = mode_timer + dt;
        if mode_timer >= mode_duration {
            mode_timer = 0.0;
            let seed = donut_angle * 12.9898;
            let r = sin(seed) * 43758.5453;
            r = r - floor(r);

            if kart_mode == "donut" {
                // → straight: record position and tangent velocity
                kart_mode = "straight";
                mode_duration = 2.0 + r * 1.5;  // 2–3.5s
                let donut_r = 3.0;
                straight_x = donut_r * cos(donut_angle);
                straight_z = donut_r * sin(donut_angle);
                // Tangent direction of circle motion
                straight_vx = -sin(donut_angle) * donut_dir;
                straight_vz = cos(donut_angle) * donut_dir;
                // Travel heading (no drift offset)
                straight_yaw = donut_angle + 1.5708 * donut_dir;
            } else {
                // → donut: re-enter circle at current position angle
                kart_mode = "donut";
                mode_duration = 4.0 + r * 4.0;  // 4–8s
                // Place donut_angle so circle passes near current position
                let ax = straight_x;
                let az = straight_z;
                donut_angle = atan2(az, ax);
                // Pick a new donut direction
                let r2 = sin(seed * 78.233) * 23421.6;
                r2 = r2 - floor(r2);
                donut_dir = if r2 > 0.5 { 1.0 } else { -1.0 };
                donut_dir_blend = donut_dir;
            }
        }
    }

    // Smooth blends
    donut_dir_blend = donut_dir_blend + (donut_dir - donut_dir_blend) * dt * 3.0;
    let blend_target = if kart_mode == "straight" { 1.0 } else { 0.0 };
    mode_blend = mode_blend + (blend_target - mode_blend) * dt * 4.0;

    // ── Donut path (always ticking for smooth re-entry) ──
    donut_angle = donut_angle + dt * 1.5 * speed_mult * donut_dir_blend;
    let donut_r = 3.0;
    let circle_x = donut_r * cos(donut_angle);
    let circle_z = donut_r * sin(donut_angle);

    // ── Straight path ──
    let straight_speed = 8.0 * speed_mult;
    straight_x = straight_x + straight_vx * straight_speed * dt;
    straight_z = straight_z + straight_vz * straight_speed * dt;

    // ── Blend position ──
    let kart_x = circle_x + (straight_x - circle_x) * mode_blend;
    let kart_z = circle_z + (straight_z - circle_z) * mode_blend;

    // ── Blend body yaw ──
    let donut_yaw = donut_angle + (1.5708 + 0.5236) * donut_dir_blend;
    let body_yaw_rad = donut_yaw + (straight_yaw - donut_yaw) * mode_blend;
    let body_yaw_deg = body_yaw_rad * 57.2958;

    // ── Blend visual elements (drift lean/steer fade out during straight) ──
    let drift_factor = 1.0 - mode_blend;  // 1 in donut, 0 in straight

    wheel_spin = wheel_spin + dt * 400.0;
    if wheel_spin > 360.0 { wheel_spin = wheel_spin - 360.0; }

    // ── Ground: each tyre on the lawn ──
    // Local +Z = rear of kart. Y-rotation by body_yaw transforms local axes:
    //   local +Z -> world (sin(yaw), 0, cos(yaw))
    //   local +X -> world (cos(yaw), 0, -sin(yaw))
    let rear_dir_x = sin(body_yaw_rad);
    let rear_dir_z = cos(body_yaw_rad);
    let right_dir_x = cos(body_yaw_rad);
    let right_dir_z = -sin(body_yaw_rad);
    if lawn == () { lawn = menu_ground::grid(); }
    // wheel contacts: hubs at x = +-0.73, z = -1.0 (front) and 0.85 (rear)
    let fl_y = menu_ground::height(lawn, kart_x - right_dir_x * 0.73 - rear_dir_x, kart_z - right_dir_z * 0.73 - rear_dir_z);
    let fr_y = menu_ground::height(lawn, kart_x + right_dir_x * 0.73 - rear_dir_x, kart_z + right_dir_z * 0.73 - rear_dir_z);
    let rl_x = kart_x - right_dir_x * 0.73 + rear_dir_x * 0.85;
    let rl_z = kart_z - right_dir_z * 0.73 + rear_dir_z * 0.85;
    let rr_x = kart_x + right_dir_x * 0.73 + rear_dir_x * 0.85;
    let rr_z = kart_z + right_dir_z * 0.73 + rear_dir_z * 0.85;
    let rl_y = menu_ground::height(lawn, rl_x, rl_z);
    let rr_y = menu_ground::height(lawn, rr_x, rr_z);
    // the body follows the lawn's slope (+X pitch lifts the nose, +Z roll
    // lifts the right side), eased so the grid's facets don't twitch it
    let ease = clamp(10.0 * dt, 0.0, 1.0);
    let slope_pitch = atan(((fl_y + fr_y) - (rl_y + rr_y)) * 0.5 / 1.85) * 57.2958;
    let slope_roll = atan(((fr_y + rr_y) - (fl_y + rl_y)) * 0.5 / 1.46) * 57.2958;
    ground_pitch = ground_pitch + (slope_pitch - ground_pitch) * ease;
    ground_roll = ground_roll + (slope_roll - ground_roll) * ease;
    // the drift lean rolls the body over its outside tyres; lift it by what
    // the lean sinks them, so they stay on the grass and the inside ones lift
    let lean = -3.5 * donut_dir_blend * drift_factor;
    let kart_y = (fl_y + fr_y + rl_y + rr_y) * 0.25 + wheel_drop
        + 0.73 * abs(sin(lean / 57.2958));

    if kart_id >= 0 {
        set_position(kart_id, kart_x, kart_y, kart_z);
        set_rotation(kart_id, ground_pitch, body_yaw_deg, ground_roll + lean);
    }

    // Wheels: drift steer fades out during straight
    let wheel_steer = -25.0 * donut_dir_blend * drift_factor;
    if wheel_fl_id >= 0 { set_rotation(wheel_fl_id, wheel_spin, wheel_steer, 0.0); }
    if wheel_fr_id >= 0 { set_rotation(wheel_fr_id, wheel_spin, wheel_steer, 0.0); }
    if wheel_rl_id >= 0 { set_rotation(wheel_rl_id, wheel_spin, 0.0, 0.0); }
    if wheel_rr_id >= 0 { set_rotation(wheel_rr_id, wheel_spin, 0.0, 0.0); }

    // Driver: drift lean fades out, slight forward lean during straight
    if driver_id >= 0 {
        let lean_roll = -12.0 * donut_dir_blend * drift_factor;
        let lean_pitch = -5.0 - 3.0 * mode_blend;  // extra forward lean during boost
        set_rotation(driver_id, lean_pitch, 0.0, lean_roll);
    }
    // Head: looks into the donut and holds itself a little more level than
    // the body, with a cheerful bob
    if driver_head_id >= 0 {
        let head_yaw = -16.0 * donut_dir_blend * drift_factor;
        let head_roll = 6.0 * donut_dir_blend * drift_factor + sin(total_time() * 2.2) * 3.0;
        let head_pitch = 4.0 + sin(total_time() * 4.4) * 2.5;
        set_rotation(driver_head_id, head_pitch, head_yaw, head_roll);
    }

    // ── Position 3D particle emitters where the rear tyres meet the grass ──
    if dust_l_id >= 0 { set_position(dust_l_id, rl_x, rl_y + dust_lift, rl_z); }
    if dust_r_id >= 0 { set_position(dust_r_id, rr_x, rr_y + dust_lift, rr_z); }
    if sparks_l_id >= 0 { set_position(sparks_l_id, rl_x, rl_y + dust_lift, rl_z); }
    if sparks_r_id >= 0 { set_position(sparks_r_id, rr_x, rr_y + dust_lift, rr_z); }

    // Set emission rates — boost during straight, ramp up during launch
    let dust_rate = 25.0 + mode_blend * 40.0;
    let spark_rate = 35.0 + mode_blend * 45.0;
    if launch_state == "rev" {
        let t = launch_timer / 0.8;
        if t > 1.0 { t = 1.0; }
        dust_rate = dust_rate + t * 50.0;
        spark_rate = spark_rate + t * 45.0;
    } else if launch_state == "burst" {
        dust_rate = 80.0;
        spark_rate = 80.0;
    }
    // The Graphics tier thins the particles (config/quality.toml fx_density)
    let fx_k = quality::fx_density();
    dust_rate *= fx_k;
    spark_rate *= fx_k;

    // Boost spark colors: golden in donut, blue in straight
    if sparks_l_id >= 0 {
        let sr = 1.0 - mode_blend * 0.6;
        let sg = 0.85 - mode_blend * 0.25;
        let sb = 0.3 + mode_blend * 0.7;
        set_field(sparks_l_id, "particle_emitter", "color_start", [sr, sg, sb, 1.0]);
        set_field(sparks_r_id, "particle_emitter", "color_start", [sr, sg, sb, 1.0]);
        let er = 1.0 - mode_blend * 0.7;
        let eg = 0.4 + mode_blend * 0.2;
        let eb = 0.1 + mode_blend * 0.9;
        set_field(sparks_l_id, "particle_emitter", "color_end", [er, eg, eb, 0.0]);
        set_field(sparks_r_id, "particle_emitter", "color_end", [er, eg, eb, 0.0]);
    }

    if dust_l_id >= 0 { set_emission_rate(dust_l_id, dust_rate); }
    if dust_r_id >= 0 { set_emission_rate(dust_r_id, dust_rate); }
    if sparks_l_id >= 0 { set_emission_rate(sparks_l_id, spark_rate); }
    if sparks_r_id >= 0 { set_emission_rate(sparks_r_id, spark_rate); }

    // ── Camera: slow orbit tracking the drifting kart ──
    orbit_angle = orbit_angle + dt * 0.15;
    // (it keeps its height over the lawn below it, and looks at the kart)
    let cam_r = 8.0;
    let cam_x = sin(orbit_angle) * cam_r;
    let cam_z = cos(orbit_angle) * cam_r;
    set_camera_position(cam_x, menu_ground::height(lawn, cam_x, cam_z) + 3.45, cam_z);
    set_camera_target(kart_x, kart_y, kart_z);

    // Subtle bloom/exposure lift during straight boost
    if launch_state == "none" {
        set_post("bloom_intensity", 0.12 + mode_blend * 0.08);
        set_post("exposure", 1.15 + mode_blend * 0.10);
    }

    // FOV — widens during straight for speed feel, builds tension during launch
    let fov = 50.0 + mode_blend * 8.0;
    if launch_state == "rev" {
        let t = launch_timer / 0.8;
        if t > 1.0 { t = 1.0; }
        fov = 50.0 - t * 5.0;
    } else if launch_state == "burst" {
        let t = launch_timer / 0.3;
        if t > 1.0 { t = 1.0; }
        fov = 45.0 + t * 20.0;
    }
    set_camera_fov(fov);

    // ── Feature 4: Launch sequence timing ──
    if launch_state == "rev" {
        launch_timer = launch_timer + dt;
        let t = launch_timer / 0.8;
        if t > 1.0 { t = 1.0; }

        set_post("bloom_intensity", 0.12 + t * 0.23);
        set_post("exposure", 1.15 + t * 0.25);
        line_burst = 1.0 + t * 0.5;

        if launch_timer >= 0.8 {
            launch_state = "burst";
            launch_timer = 0.0;
            play_sound("audio/boost_whoosh.ogg", 0.4);
        }
    } else if launch_state == "burst" {
        launch_timer = launch_timer + dt;

        set_post("bloom_intensity", 0.5);
        set_post("vignette_enabled", true);
        set_post("vignette_intensity", 0.7);
        set_post("exposure", 1.6);
        line_burst = 3.0;

        if launch_timer >= 0.3 {
            launch_state = "fade";
            load_scene(selected_scene_path);
        }
    }

}

fn on_draw_ui() {
    let sw = screen_width();
    let sh = screen_height();
    let dt = delta_time();
    let time = total_time();
    let k = kit::scale();

    // ── Theme, tracks, previews and paints, once ──
    if th == () {
        if !menu_ui_loaded {
            menu_ui_handle = load_ui("ui/main_menu.ui.toml");
            menu_ui_loaded = menu_ui_handle >= 0;
        }
        th = kit::theme();
        if !th.ok { log_warn("menu: ui/theme.toml tokens missing; is ui/main_menu.ui.toml loaded?"); }
        let td = load_data("ui/tracks.toml");
        if td != () { tracks = td.tracks; }
        previews = [];
        for tr in tracks { previews.push(build_preview(tr)); }
        let pd = load_data("ui/paints.toml");
        if pd != () { paints = pd.paints; }
        let saved = persist_get("player_paint");
        if type_of(saved) == "i64" && saved >= 0 && saved < paints.len() { paint_index = saved; }
        let saved_track = persist_get("selected_track");
        let ti = 0;
        while ti < tracks.len() {
            if tracks[ti].scene == saved_track { select_index = ti; }
            ti += 1;
        }
    }
    if particles.len() == 0 {
        particles = make_particles(th, sw, sh);
    }
    if burst_rays.len() == 0 {
        burst_rays = make_rays(14);
    }

    // ── Transition phases ── the sound follows the picture (#83)
    let phase = transition_phase();
    sound_owed = scene_sound::follow(phase, sound_owed, 0.4);
    if phase == "exiting" {
        fade_alpha = transition_progress();
        draw_rect(0.0, 0.0, sw, sh, #{ color: [0.0, 0.0, 0.0, fade_alpha], layer: 30 });
        if fade_alpha >= 1.0 { complete_transition(); }
        return;
    }
    if phase == "entering" {
        fade_alpha = 1.0 - transition_progress();
        if transition_progress() >= 1.0 { complete_transition(); }
    }
    if scene_entered && phase == "idle" {
        fade_alpha = fade_alpha - dt * 2.5;
        if fade_alpha <= 0.0 {
            fade_alpha = 0.0;
            scene_entered = false;
        }
    }

    // ════════════════════════════════════════════════════════
    //  Background: the sunburst (layer 0) and confetti (layer 2)
    // ════════════════════════════════════════════════════════
    // The burst's hub sits behind the logo: wedges of light fan out from
    // under it, fade toward the edges and breathe; the launch spins them
    // up and flares them through line_burst.
    let rot_speed = if reduce_motion { 0.0 } else { 0.06 };
    if launch_state == "rev" {
        rot_speed = 0.06 + 0.5 * kit::clamp01(launch_timer / 0.8);
    } else if launch_state == "burst" || launch_state == "fade" {
        rot_speed = 0.9;
    }
    line_rot_angle = line_rot_angle + dt * rot_speed;
    let hub_x = sw / 2.0;
    let hub_y = sh * 0.23;
    let reach = sqrt(sw * sw + sh * sh) * 0.62;
    let flare = 1.0 + (line_burst - 1.0) * 0.6;
    let breathe = if reduce_motion { 0.0 } else { 1.0 };

    // A soft glow pooled behind the logo. Translucent fills read strong
    // over the scene, so every alpha here stays small.
    let sun = th.c.sun;
    let gr = sh * 0.17 * (0.75 + 0.25 * line_burst) * (1.0 + 0.04 * sin(time * 1.3) * breathe);
    draw_circle(hub_x, hub_y, gr * 1.3, #{ color: [sun[0], sun[1], sun[2], 0.010 * flare] });
    draw_circle(hub_x, hub_y, gr, #{ color: [sun[0], sun[1], sun[2], 0.014 * flare] });

    // Rays (make_rays): broad sun wedges and slim cream ones, each a little
    // off the even spacing and its own length. Two bands: a wedge from the
    // hub, then a fainter one tapering to a point. Rays pointing down start
    // below the kart, so it drives in clear air under the logo.
    let cream = th.c.cream;
    for ray in burst_rays {
        let ang = ray.ang + line_rot_angle;
        let down = max(sin(ang), 0.0);
        let r0 = sh * (0.10 + 0.26 * down * down);
        let len = reach * ray.len * (1.0 + 0.07 * sin(time * 0.8 + ray.ph) * breathe) * line_burst;
        let rm = r0 + (len - r0) * 0.5;
        let a = ray.a * flare;
        let c = if ray.major { sun } else { cream };
        let hw = ray.hw;
        let cl = cos(ang - hw);
        let sl = sin(ang - hw);
        let cr = cos(ang + hw);
        let sr = sin(ang + hw);
        draw_polygon([hub_x + cl * r0, hub_y + sl * r0, hub_x + cr * r0, hub_y + sr * r0,
                      hub_x + cr * rm, hub_y + sr * rm, hub_x + cl * rm, hub_y + sl * rm],
                     c[0], c[1], c[2], a, 0);
        draw_polygon([hub_x + cl * rm, hub_y + sl * rm, hub_x + cr * rm, hub_y + sr * rm,
                      hub_x + cos(ang) * len, hub_y + sin(ang) * len],
                     c[0], c[1], c[2], a * 0.6, 0);
    }

    // Confetti tumbles at three depths: strips and chips flip edge-on as
    // they fall (catching the light face-on), dots flutter. Near pieces are
    // bigger, brighter and faster; on the title they melt away over the logo.
    let logo_rx = sh * 0.36;
    let logo_ry = sh * 0.22;
    let spin_on = if reduce_motion { 0.0 } else { 1.0 };
    let fall_k = if reduce_motion { 0.5 } else { 1.0 };
    let pi = 0;
    while pi < particles.len() {
        let p = particles[pi];
        let depth = 0.55 + p.z * 0.75;
        p.y += p.fall * depth * fall_k * dt * k;
        p.x += sin(time * 1.1 + p.ph) * p.sway * depth * spin_on * dt * k;
        if p.y > sh + 30.0 {
            p.x = kit::hash01(time * 7.13 + pi * 3.71) * sw;
            p.y = -20.0;
        }
        particles[pi] = p;
        let a = 0.32 + p.z * 0.55;
        if screen == "title" {
            let dx = (p.x - hub_x) / logo_rx;
            let dy = (p.y - hub_y) / logo_ry;
            let away = (dx * dx + dy * dy - 0.55) / 0.6;
            if away < 1.0 { a *= 0.1 + 0.9 * max(away, 0.0); }
        }
        if a > 0.02 {
            let flip = if spin_on > 0.0 { cos(time * p.spin + p.ph) } else { 0.8 };
            let f2 = flip * flip;
            let shine = f2 * f2 * 0.45;    // face-on, it catches the light
            let c = p.c;
            let cr = c[0] + (cream[0] - c[0]) * shine;
            let cg = c[1] + (cream[1] - c[1]) * shine;
            let cb = c[2] + (cream[2] - c[2]) * shine;
            let sz = p.size * depth * k;
            if p.shape == 2 {
                draw_circle(p.x, p.y, sz * 0.42 * (0.85 + 0.15 * flip), #{ color: [cr, cg, cb, a], layer: 2 });
            } else {
                let rot = p.rot + time * p.twirl * spin_on;
                let hl = if p.shape == 0 { sz * 0.9 } else { sz * 0.5 };
                let hw = max(abs(flip) * (if p.shape == 0 { sz * 0.26 } else { sz * 0.42 }), 0.6);
                let ux = cos(rot) * hl;
                let uy = sin(rot) * hl;
                let vx = -sin(rot) * hw;
                let vy = cos(rot) * hw;
                draw_polygon([p.x + ux + vx, p.y + uy + vy, p.x + ux - vx, p.y + uy - vy,
                              p.x - ux - vx, p.y - uy - vy, p.x - ux + vx, p.y - uy + vy],
                             cr, cg, cb, a, 2);
            }
        }
        pi += 1;
    }

    // ── Screen bookkeeping ──
    if screen != prev_screen {
        if menu_ui_loaded {
            if screen == "title" { ui_show("title_screen"); } else { ui_hide("title_screen"); }
        }
        screen_t = 0.0;
        sel_t = 9.0;
        prev_screen = screen;
    }
    screen_t += dt;
    sel_t += dt;

    // The display kart wears the paint being looked at (or the saved one)
    let want_paint = if screen == "paint" { paint_index } else {
        let saved = persist_get("player_paint");
        if type_of(saved) == "i64" { saved } else { -1 }
    };
    if want_paint != painted && kart_id >= 0 && want_paint >= 0 && want_paint < paints.len() {
        let pc = paints[want_paint].color;
        set_material_override(kart_id, "paint", pc[0], pc[1], pc[2], 1.0);
        painted = want_paint;
    }

    let taps = [];
    let tc = tap_count();
    if tc > 0 || touch_count() > 0 { touch_active = true; }
    let ti = 0;
    while ti < tc {
        taps.push([tap_x(ti) * sw, tap_y(ti) * sh]);
        ti += 1;
    }
    let idle = launch_state == "none";

    // ════════════════════════════════════════════════════════
    //  TITLE
    // ════════════════════════════════════════════════════════
    if screen == "title" && menu_ui_loaded {
        let pulse = 1.0 + sin(time * 2.5) * 0.04;
        let logo_h = sh * 0.42 * pulse;
        let logo_w = logo_h * 1.5;
        ui_set_style("title_logo", "x", (sw - logo_w) / 2.0);
        ui_set_style("title_logo", "y", sh * 0.02 + sh * 0.42 * (1.0 - pulse) * 0.5);
        ui_set_style("title_logo", "width", logo_w);
        ui_set_style("title_logo", "height", logo_h);
        ui_set_style("version", "y", sh - 30.0 * k);
        ui_set_style("version", "font_size", th.t.sm * k);

        let label = if touch_active { "TAP TO START" } else { "PRESS ENTER" };
        let sc = 1.0 + 0.05 * sin(time * 4.0);
        let pw = 260.0 * k * sc;
        let ph = 54.0 * k * sc;
        kit::pill(th, (sw - pw) / 2.0, sh * 0.70 - ph / 2.0, pw, ph, th.c.sun, k, 1.0, 4);
        kit::label(th, sw / 2.0, sh * 0.70 - th.t.lg * k * sc * 0.62, label, th.t.lg * k * sc, th.c.ink, "center", 5);

        // The keyboard's focus: W/S moves it between Graphics and the three
        // meters (a sun ring shows it), A/D changes what it is on
        if idle && is_action_just_pressed("menu_down") && title_focus < 3 {
            title_focus += 1;
            play_sound("audio/ui_hover.ogg", 0.4);
        }
        if idle && is_action_just_pressed("menu_up") && title_focus > 0 {
            title_focus -= 1;
            play_sound("audio/ui_hover.ogg", 0.4);
        }
        let ring = !touch_active;

        // Graphics: AUTO · LOW · MEDIUM · HIGH under the start pill
        let gh = 40.0 * k;
        let gw = min(380.0 * k, sw - 200.0 * k);
        let gy = sh * 0.765;
        let lw = kit::measure("GRAPHICS", th.t.sm * k, th.f.label).width;
        let gx = (sw - gw + lw + 14.0 * k) / 2.0;
        kit::label(th, gx - 14.0 * k, gy + gh / 2.0 - th.t.sm * k * 0.62, "GRAPHICS", th.t.sm * k, th.c.cream, "right", 5);
        let gfx_run = quality::running(qt, gfx_tier);
        let segs = quality::draw_control(th, qt, gfx_tier, gfx_run, gx, gy, gw, gh, k, ring && title_focus == 0, gfx_sel_t, 4);

        // Sound: MASTER, MUSIC and EFFECTS meters on the line below (#78)
        let sy = gy + gh + 48.0 * k;
        let slw = kit::measure("SOUND", th.t.sm * k, th.f.label).width;
        let mgap = 12.0 * k;
        let mw = min(196.0 * k, (sw - 120.0 * k - slw - 2.0 * mgap) / 3.0);
        let sx = (sw - (3.0 * mw + 2.0 * mgap) + slw + 14.0 * k) / 2.0;
        kit::label(th, sx - 14.0 * k, sy + gh / 2.0 - th.t.sm * k * 0.62, "SOUND", th.t.sm * k, th.c.cream, "right", 5);
        let meters = [];
        let mi = 0;
        while mi < 3 {
            let bus = sound::buses()[mi];
            meters.push(sound::draw_meter(th, bus, snd[bus], sx + mi * (mw + mgap), sy, mw, gh, k,
                                          ring && title_focus == mi + 1,
                                          if bus == snd_bus { snd_t } else { 9.0 }, true, 4));
            mi += 1;
        }
        snd_t += dt;
        if !touch_active {
            // The keys, beside the row the focus is on
            let kw = kit::measure("A / D", th.t.sm * k, th.f.label).width + 28.0 * k;
            let ky = if title_focus == 0 { gy } else { sy };
            let kx = if title_focus == 0 { gx + gw } else { sx + 3.0 * mw + 2.0 * mgap };
            kit::hint(th, kx + 14.0 * k + kw / 2.0, ky + gh / 2.0 - (th.t.sm + 12.0) * k / 2.0, "A / D", k, 1.0, 5);
            let ww = kit::measure("W / S", th.t.sm * k, th.f.label).width + 28.0 * k;
            let wy = if title_focus == 0 { sy } else { gy };
            let wx = if title_focus == 0 { sx + 3.0 * mw + 2.0 * mgap } else { gx + gw };
            kit::hint(th, wx + 14.0 * k + ww / 2.0, wy + gh / 2.0 - (th.t.sm + 12.0) * k / 2.0, "W / S", k, 0.55, 5);
        }
        gfx_sel_t += dt;
        let blurb = if gfx_sel_t < 2.5 { quality::blurb(qt, gfx_tier) } else { "" };
        if blurb != "" && gfx_tier == "auto" { blurb += "  ·  now " + quality::label(qt, gfx_run); }
        if blurb != "" {
            let ba = kit::clamp01((2.5 - gfx_sel_t) / 0.4) * kit::clamp01(gfx_sel_t / 0.12);
            kit::hint(th, sw / 2.0, gy + gh + 10.0 * k, blurb, k, ba, 5);
        }

        // A tap on a segment picks that tier, one on a meter sets its level
        // (the speaker mutes); a tap anywhere else starts
        let pick = "";
        let snd_set = "";
        let snd_lv = -1;
        let start_taps = 0;
        let pad = #{ x: gx - lw - 30.0 * k, y: gy - 12.0 * k, w: gw + lw + 60.0 * k, h: gh + 24.0 * k };
        let spad = #{ x: sx - slw - 30.0 * k, y: sy - 12.0 * k, w: 3.0 * mw + 2.0 * mgap + slw + 60.0 * k, h: gh + 24.0 * k };
        for tp in taps {
            let si = quality::hit(segs, tp);
            let hit_meter = -1;
            let mj = 0;
            while mj < 3 {
                let tl = sound::tap_level(meters[mj], tp);
                if tl >= 0 && hit_meter < 0 {
                    hit_meter = mj;
                    snd_set = sound::buses()[mj];
                    snd_lv = if tl == 0 { -2 } else { tl };
                }
                mj += 1;
            }
            if si >= 0 { pick = qt.choices[si]; }
            else if hit_meter >= 0 { title_focus = hit_meter + 1; }
            else if !in_rect(pad, tp) && !in_rect(spad, tp) { start_taps += 1; }
        }
        // A finger dragged along a meter's bars
        let md = 0;
        while md < 3 && snd_set == "" {
            let b = sound::buses()[md];
            let dl = sound::drag_level(meters[md], sw, sh);
            if dl >= 0 && dl != snd[b] { title_focus = md + 1; snd_set = b; snd_lv = dl; }
            md += 1;
        }
        let raw = steer_dir();
        let dir = if raw != prev_steer_dir { raw } else { 0 };
        // On a meter, A/D held repeats after a beat
        if raw != 0 && raw == prev_steer_dir && title_focus > 0 {
            snd_hold += dt;
            if snd_hold > 0.38 { snd_hold -= 0.09; dir = raw; }
        } else {
            snd_hold = 0.0;
        }
        prev_steer_dir = raw;
        if idle && dir != 0 && title_focus == 0 && qt.choices.len() > 0 { pick = quality::step(qt, gfx_tier, dir); }
        if idle && dir != 0 && title_focus > 0 {
            let bus = sound::buses()[title_focus - 1];
            let nx = sound::step(snd[bus], dir);
            if nx != snd[bus] { snd_set = bus; snd_lv = nx; }
        }
        if idle && snd_set != "" {
            let lv = if snd_lv == -2 { sound::toggle_mute(snd_set, snd[snd_set]) }
                     else if snd_lv != snd[snd_set] { sound::set(snd_set, snd_lv) } else { -1 };
            if lv >= 0 {
                snd[snd_set] = lv;
                snd_bus = snd_set;
                snd_t = 0.0;
            }
        }
        if idle && pick != "" && pick != gfx_tier {
            gfx_tier = pick;
            gfx_sel_t = 0.0;
            quality::choose(qt, pick);
            play_sound("audio/ui_hover.ogg", 0.5);
        }

        if idle && (is_action_just_pressed("menu_confirm") || start_taps > 0) {
            screen = "select";
            play_sound("audio/ui_select.ogg", 0.5);
        }

    // ════════════════════════════════════════════════════════
    //  TRACK SELECT
    // ════════════════════════════════════════════════════════
    } else if screen == "select" {
        let n = tracks.len();
        kit::shout_c(th, sw / 2.0, sh * 0.10, "PICK A TRACK", th.t.h2 * k, th.c.sun,
                     kit::ease_out_back(screen_t / 0.4, th.m.overshoot), 1.0, 6);

        let gap = 28.0 * k;
        let cw = min(330.0 * k, (sw - 96.0 * k - (n - 1) * gap) / max(n, 1));
        let ch = min(380.0 * k, sh * 0.6);
        let x0 = (sw - (n * cw + (n - 1) * gap)) / 2.0;
        let y0 = sh * 0.20;
        let rects = [];
        let ci = 0;
        while ci < n {
            let selected = ci == select_index;
            let rise = kit::ease_out_back((screen_t - ci * 0.08) / 0.45, th.m.overshoot);
            let lift = if selected { 14.0 * k + sin(time * th.m.wobble_hz * 2.0) * 3.0 * k } else { 0.0 };
            let sc = if selected { kit::boing(sel_t, 0.05) } else { 0.95 };
            let w = cw * sc;
            let h = ch * sc;
            let x = x0 + ci * (cw + gap) + (cw - w) / 2.0;
            let y = y0 + (ch - h) / 2.0 - lift + (1.0 - rise) * sh;
            draw_card(th, k, tracks[ci], previews[ci], x, y, w, h, selected, time, 4);
            rects.push(#{ x: x, y: y, w: w, h: h });
            ci += 1;
        }

        let hint = if touch_active { "Tap a track, then tap it again" } else { "A/D to browse  ·  ENTER to choose  ·  BACKSPACE for title" };
        kit::hint(th, sw / 2.0, sh * 0.91, hint, k, 1.0, 6);
        let back = if touch_active { draw_back_pill(th, k) } else { #{ x: -1.0, y: -1.0, w: 0.0, h: 0.0 } };

        if idle && screen_t > 0.4 {
            if is_action_just_pressed("menu_back") {
                screen = "title";
                play_sound("audio/ui_back.ogg", 0.45);
            }
            let raw = steer_dir();
            let dir = if raw != prev_steer_dir { raw } else { 0 };
            prev_steer_dir = raw;
            if dir != 0 {
                let ns = max(min(select_index + dir, n - 1), 0);
                if ns != select_index {
                    select_index = ns;
                    sel_t = 0.0;
                    play_sound("audio/ui_hover.ogg", 0.45);
                }
            }
            let go_now = is_action_just_pressed("menu_confirm");
            for tp in taps {
                if in_rect(back, tp) {
                    screen = "title";
                    play_sound("audio/ui_back.ogg", 0.45);
                } else {
                    let ri = 0;
                    while ri < rects.len() {
                        if in_rect(rects[ri], tp) {
                            if ri == select_index { go_now = true; } else {
                                select_index = ri;
                                sel_t = 0.0;
                                play_sound("audio/ui_hover.ogg", 0.45);
                            }
                        }
                        ri += 1;
                    }
                }
            }
            if go_now && n > 0 {
                screen = "paint";
                play_sound("audio/ui_select.ogg", 0.5);
            }
        }

    // ════════════════════════════════════════════════════════
    //  PAINT SELECT
    // ════════════════════════════════════════════════════════
    } else if screen == "paint" {
        let n = paints.len();
        let tr = tracks[select_index];
        let accent = th.c[tr.accent];
        kit::shout_c(th, sw / 2.0, sh * 0.10, "PICK YOUR PAINT", th.t.h2 * k, th.c.sun,
                     kit::ease_out_back(screen_t / 0.4, th.m.overshoot), 1.0, 6);
        let tw = kit::measure(tr.name, th.t.md * k, th.f.label).width + 40.0 * k;
        kit::pill(th, (sw - tw) / 2.0, sh * 0.10 + 38.0 * k, tw, 30.0 * k, accent, k, 1.0, 5);
        kit::label(th, sw / 2.0, sh * 0.10 + 41.0 * k, tr.name, th.t.md * k, th.c.ink, "center", 6);

        // swatches
        let r = 28.0 * k;
        let step = 84.0 * k;
        let sx0 = sw / 2.0 - (n - 1) * step / 2.0;
        let sy = sh * 0.78;
        let rects = [];
        let pi2 = 0;
        while pi2 < n {
            let pc = paints[pi2].color;
            let c = [pc[0], pc[1], pc[2], 1.0];
            let pop = kit::ease_out_back((screen_t - pi2 * 0.05) / 0.35, th.m.overshoot);
            let selected = pi2 == paint_index;
            let rr = r * pop * (if selected { 1.3 * kit::boing(sel_t, 0.12) } else { 1.0 });
            let cx = sx0 + pi2 * step;
            if selected && pop > 0.5 {
                kit::arc(cx, sy, rr + 12.0 * k, 7.0 * k, 0.0, 360.0, th.c.ink, 4);
                kit::arc(cx, sy, rr + 12.0 * k, 4.0 * k, 0.0, 360.0, th.c.sun, 4);
            }
            if rr > 1.0 { kit::bubble(th, cx, sy, rr, c, k, 1.0, 5); }
            rects.push(#{ x: cx - step / 2.0, y: sy - step / 2.0, w: step, h: step });
            pi2 += 1;
        }
        if n > 0 {
            let pc = paints[paint_index].color;
            let wob = kit::boing(sel_t, 0.25);
            kit::shout_c(th, sw / 2.0, sh * 0.665, paints[paint_index].name.to_upper(), th.t.xl * k,
                         [pc[0], pc[1], pc[2], 1.0], wob, 1.0, 6);
        }

        // the go button
        let gw = 200.0 * k;
        let gh = 50.0 * k;
        let gsc = 1.0 + 0.04 * sin(time * 5.0);
        let go_r = #{ x: (sw - gw) / 2.0, y: sh * 0.875, w: gw, h: gh };
        kit::pill(th, go_r.x - (gsc - 1.0) * gw / 2.0, go_r.y - (gsc - 1.0) * gh / 2.0, gw * gsc, gh * gsc, th.c.mint, k, 1.0, 5);
        kit::shout_c(th, sw / 2.0, go_r.y + gh / 2.0 + 2.0 * k, "RACE!", th.t.lg * k * 1.2, th.c.cream, gsc, 1.0, 6);
        let hint = if touch_active { "Tap a paint, then RACE!" } else { "A/D to choose  ·  ENTER to race  ·  BACKSPACE for tracks" };
        kit::hint(th, sw / 2.0, sh * 0.10 + 76.0 * k, hint, k, 1.0, 6);
        let back = if touch_active { draw_back_pill(th, k) } else { #{ x: -1.0, y: -1.0, w: 0.0, h: 0.0 } };

        if idle && screen_t > 0.3 {
            if is_action_just_pressed("menu_back") {
                screen = "select";
                play_sound("audio/ui_back.ogg", 0.45);
            }
            let raw = steer_dir();
            let dir = if raw != prev_steer_dir { raw } else { 0 };
            prev_steer_dir = raw;
            if dir != 0 && n > 0 {
                paint_index = (paint_index + dir + n) % n;
                sel_t = 0.0;
                play_sound("audio/ui_hover.ogg", 0.45);
            }
            let go_now = is_action_just_pressed("menu_confirm");
            for tp in taps {
                if in_rect(back, tp) {
                    screen = "select";
                    play_sound("audio/ui_back.ogg", 0.45);
                } else if in_rect(go_r, tp) {
                    go_now = true;
                } else {
                    let ri = 0;
                    while ri < rects.len() {
                        if in_rect(rects[ri], tp) {
                            paint_index = ri;
                            sel_t = 0.0;
                            play_sound("audio/ui_hover.ogg", 0.45);
                        }
                        ri += 1;
                    }
                }
            }
            if go_now && screen == "paint" {
                persist_set("player_paint", paint_index);
                selected_scene_path = tr.scene;
                persist_set("selected_track", selected_scene_path);
                launch_state = "rev";
                launch_timer = 0.0;
                play_sound("audio/menu_launch.ogg", 0.5);
            }
        }
    }

    // ── Launch burst flash (above the UI, below the fade) ──
    if launch_state == "burst" {
        let bt = kit::clamp01(launch_timer / 0.3);
        let c = th.c.cream;
        draw_rect(0.0, 0.0, sw, sh, #{ color: [c[0], c[1], c[2], 0.5 * (1.0 - bt)], layer: 29 });
    }

    if fade_alpha > 0.01 {
        draw_rect(0.0, 0.0, sw, sh, #{ color: [0.0, 0.0, 0.0, fade_alpha], layer: 30 });
    }
}

// ════════════════════════════════════════════════════════════════════════
//  Helpers (no module state: everything arrives as a parameter)
// ════════════════════════════════════════════════════════════════════════

// -1 / 0 / +1 from the steering axis (A/D, arrows, stick).
fn steer_dir() {
    let s = action_value("steering");
    if s > 0.5 { 1 } else if s < -0.5 { -1 } else { 0 }
}

fn in_rect(r, p) {
    p[0] >= r.x && p[0] <= r.x + r.w && p[1] >= r.y && p[1] <= r.y + r.h
}

fn draw_back_pill(th, k) {
    let r = #{ x: th.sp.safe * k, y: th.sp.safe * k, w: 110.0 * k, h: 42.0 * k };
    kit::pill(th, r.x, r.y, r.w, r.h, th.c.panel, k, 1.0, 6);
    kit::label(th, r.x + r.w / 2.0, r.y + 10.0 * k, "< BACK", th.t.md * k, th.c.cream, "center", 7);
    r
}

// The sunburst's rays: angle, half-width (radians), length (a fraction of
// the screen's reach), breathing phase and alpha. Even rays are broad sun
// wedges, odd ones slim cream ones; all a little off the even spacing.
fn make_rays(n) {
    let out = [];
    let i = 0;
    while i < n {
        let s = i * 1.0 + 0.5;
        let major = i % 2 == 0;
        out.push(#{
            ang: i * (6.2832 / n) + (kit::hash01(s + 1.3) - 0.5) * 0.14,
            hw: if major { 0.05 + kit::hash01(s + 2.9) * 0.04 } else { 0.018 + kit::hash01(s + 3.7) * 0.014 },
            len: (if major { 0.78 } else { 0.5 }) + kit::hash01(s + 4.4) * 0.3,
            ph: s * 1.9,
            a: if major { 0.014 } else { 0.012 },
            major: major
        });
        i += 1;
    }
    out
}

// Confetti in the palette, one map per piece. shape 0 = strip, 1 = chip,
// 2 = dot; z is depth (0 far, 1 near), in three layers.
fn make_particles(th, sw, sh) {
    let cols = [th.c.sun, th.c.tomato, th.c.sky, th.c.grape, th.c.mint, th.c.cream];
    let out = [];
    let i = 0;
    while i < 42 {
        let s = i * 1.0 + 0.5;
        let r = kit::hash01(s + 3.3);
        out.push(#{
            x: kit::hash01(s) * sw,
            y: kit::hash01(s + 2.3) * (sh + 60.0) - 40.0,
            z: (i % 3) / 2.0 * 0.85 + kit::hash01(s + 1.7) * 0.15,
            shape: if r < 0.5 { 0 } else if r < 0.8 { 1 } else { 2 },
            fall: 34.0 + kit::hash01(s + 4.1) * 40.0,
            sway: 18.0 + kit::hash01(s + 5.7) * 30.0,
            ph: kit::hash01(s + 6.9) * 6.2832,
            spin: 2.0 + kit::hash01(s + 8.3) * 3.5,
            rot: kit::hash01(s + 9.1) * 6.2832,
            twirl: (kit::hash01(s + 9.7) - 0.5) * 3.0,
            size: 10.0 + kit::hash01(s + 10.3) * 7.0,
            c: cols[i % cols.len()]
        });
        i += 1;
    }
    out
}

// ── Track previews ──

// Sample a spline file's control points with Catmull-Rom: [[x, y, z]...].
// `closed` loops back to the start; an open spline is extended by its
// context_start / context_end points when it has them.
fn sample_spline(path, per_seg) {
    let d = load_data(path);
    if d == () { return []; }
    let cps = [];
    if d.spline.contains("context_start") { cps.push(d.spline.context_start); }
    for cp in d.control_points { cps.push(cp.position); }
    if d.spline.contains("context_end") { cps.push(d.spline.context_end); }
    let closed = d.spline.contains("closed") && d.spline.closed;
    let n = cps.len();
    if n < 2 { return []; }
    let out = [];
    let segs = if closed { n } else { n - 1 };
    let i = 0;
    while i < segs {
        let p0 = cps[if closed { (i + n - 1) % n } else { max(i - 1, 0) }];
        let p1 = cps[i % n];
        let p2 = cps[(i + 1) % n];
        let p3 = cps[if closed { (i + 2) % n } else { min(i + 2, n - 1) }];
        let s = 0;
        while s < per_seg {
            let t = s / (per_seg * 1.0);
            let t2 = t * t;
            let t3 = t2 * t;
            let pt = [];
            let a = 0;
            while a < 3 {
                pt.push(0.5 * (2.0 * p1[a] + (-p0[a] + p2[a]) * t
                    + (2.0 * p0[a] - 5.0 * p1[a] + 4.0 * p2[a] - p3[a]) * t2
                    + (-p0[a] + 3.0 * p1[a] - 3.0 * p2[a] + p3[a]) * t3));
                a += 1;
            }
            out.push(pt);
            s += 1;
        }
        i += 1;
    }
    if !closed { out.push(cps[n - 1]); }
    out
}

// Project a track for its card: a tilted look from the south with height
// lifted, normalised so the larger side spans 1. Each point is
// [x, y_road, y_ground].
fn build_preview(tr) {
    let tilt = 0.62;
    let lift = 1.4;
    let lines = [sample_spline(tr.spline, 8)];
    if tr.contains("extra") {
        for e in tr.extra { lines.push(sample_spline(e, 8)); }
    }
    let min_x = 1e9; let max_x = -1e9; let min_y = 1e9; let max_y = -1e9;
    let proj = [];
    for l in lines {
        let pl = [];
        for p in l {
            let px = p[0];
            let road = p[2] * tilt - p[1] * lift;
            let ground = p[2] * tilt;
            pl.push([px, road, ground]);
            min_x = min(min_x, px); max_x = max(max_x, px);
            min_y = min(min_y, min(road, ground)); max_y = max(max_y, max(road, ground));
        }
        proj.push(pl);
    }
    let span = max(max(max_x - min_x, max_y - min_y), 1.0);
    let cx = (min_x + max_x) / 2.0;
    let cy = (min_y + max_y) / 2.0;
    let out = [];
    for pl in proj {
        let nl = [];
        for p in pl { nl.push([(p[0] - cx) / span, (p[1] - cy) / span, (p[2] - cy) / span]); }
        out.push(nl);
    }
    #{ lines: out, w: (max_x - min_x) / span, h: (max_y - min_y) / span }
}

// Draw a preview into a box: ground shadow, stilts where the road is high,
// the road itself, a sun start mark and a kart dot lapping it.
fn draw_preview(th, pv, x, y, w, h, accent, time, k, layer) {
    if pv.lines.len() == 0 || pv.lines[0].len() < 2 { return; }
    let s = min((w - 30.0 * k) / max(pv.w, 0.01), (h - 30.0 * k) / max(pv.h, 0.01));
    let cx = x + w / 2.0;
    let cy = y + h / 2.0;
    let ink = th.c.ink;
    let li = 0;
    for l in pv.lines {
        let closed = li == 0;
        let road = [];
        let ground = [];
        for p in l {
            road.push([cx + p[0] * s, cy + p[1] * s]);
            ground.push([cx + p[0] * s, cy + p[2] * s]);
        }
        // ground shadow and stilts
        draw_polygon_outline(ground, ink[0], ink[1], ink[2], 0.35, 7.0 * k, closed, layer);
        let i = 0;
        while i < l.len() {
            if ground[i][1] - road[i][1] > 6.0 * k {
                draw_line(road[i][0], road[i][1], ground[i][0], ground[i][1], #{ color: [ink[0], ink[1], ink[2], 0.5], thickness: 2.0 * k, layer: layer });
            }
            i += 4;
        }
        if closed {
            draw_polygon_outline(road, ink[0], ink[1], ink[2], 1.0, 10.0 * k, true, layer);
            let c = th.c.cream;
            draw_polygon_outline(road, c[0], c[1], c[2], 1.0, 5.0 * k, true, layer);
        } else {
            draw_polygon_outline(road, ink[0], ink[1], ink[2], 1.0, 8.0 * k, false, layer);
            // dashed shortcut in sun
            let j = 0;
            let c = th.c.sun;
            while j + 1 < road.len() {
                if (j / 2) % 2 == 0 {
                    draw_line(road[j][0], road[j][1], road[j + 1][0], road[j + 1][1], #{ color: [c[0], c[1], c[2], 1.0], thickness: 4.0 * k, layer: layer });
                }
                j += 1;
            }
        }
        if closed {
            let n = road.len();
            kit::circle(road[0][0], road[0][1], 5.0 * k, ink, layer);
            kit::circle(road[0][0], road[0][1], 3.5 * k, th.c.sun, layer);
            let f = time * 0.09;
            let idx = floor((f - floor(f)) * n).to_int() % n;
            kit::circle(road[idx][0], road[idx][1] - 1.0 * k, 7.0 * k, ink, layer);
            kit::circle(road[idx][0], road[idx][1] - 1.0 * k, 5.0 * k, accent, layer);
        }
        li += 1;
    }
}

// Split text into lines no wider than max_w.
fn wrap(s, size, font, max_w) {
    let lines = [];
    let cur = "";
    for word in s.split(" ") {
        let tryl = if cur == "" { word } else { cur + " " + word };
        if cur != "" && kit::measure(tryl, size, font).width > max_w {
            lines.push(cur);
            cur = word;
        } else {
            cur = tryl;
        }
    }
    if cur != "" { lines.push(cur); }
    lines
}

// One track card: cream sticker, a dark preview window, tag, name, length
// and blurb. The selected card gets an accent halo.
fn draw_card(th, k, tr, pv, x, y, w, h, selected, time, layer) {
    let accent = th.c[tr.accent];
    if selected {
        kit::rect(x - 10.0 * k, y - 10.0 * k, w + 20.0 * k, h + 20.0 * k, kit::fade(accent, 0.9), th.s.radius * k + 10.0 * k, layer);
    }
    kit::sticker(th, x, y, w, h, th.c.cream, k, 1.0, layer);
    let pad = 12.0 * k;
    let ph = h * 0.54;
    let wx = x + pad;
    let wy = y + pad;
    let ww = w - pad * 2.0;
    let wr = th.s.radius_sm * k;
    kit::rect(wx - 2.0 * k, wy - 2.0 * k, ww + 4.0 * k, ph + 4.0 * k, th.c.ink, wr + 2.0 * k, layer + 1);
    kit::rect(wx, wy, ww, ph, th.c.panel, wr, layer + 1);
    draw_preview(th, pv, x + pad, y + pad, w - pad * 2.0, ph, accent, time, k, layer + 2);

    // tag sticker on the preview's corner
    let tag_w = kit::measure(tr.tag, th.t.xs * k, th.f.label).width + 20.0 * k;
    kit::pill(th, x + pad + 8.0 * k, y + pad + 8.0 * k, tag_w, 22.0 * k, accent, k, 1.0, layer + 3);
    kit::label(th, x + pad + 8.0 * k + tag_w / 2.0, y + pad + 11.0 * k, tr.tag, th.t.xs * k, th.c.ink, "center", layer + 4);

    // name, shrunk to fit
    let name = tr.name.to_upper();
    let size = th.t.lg * k * 1.15;
    while size > 12.0 && kit::measure(name, size, th.f.display).width > w - 32.0 * k { size -= 1.0; }
    let ny = y + pad + ph + 14.0 * k;
    kit::shout(th, x + w / 2.0, ny, name, size, accent, "center", 1.0, layer + 3);
    kit::label(th, x + w / 2.0, ny + size + 10.0 * k, tr.length, th.t.sm * k, th.c.quiet, "center", layer + 3);
    let by = ny + size + 34.0 * k;
    for line in wrap(tr.blurb, th.t.sm * k, th.f.label, w - 36.0 * k) {
        kit::label(th, x + w / 2.0, by, line, th.t.sm * k, th.c.ink, "center", layer + 3);
        by += th.t.sm * k * 1.35;
    }
}
