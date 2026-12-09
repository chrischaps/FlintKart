// sound.rhai — the Sound setting: master, music and effects volume (#78)
//
//     import "sound" as sound;
//     sound::restore();                  // at start-up
//     let lv = sound::levels();          // #{ master: 0..10, music, sfx }
//     sound::set("music", 6);            // the player moved a meter
//     sound::draw_meter(...);            // the control
//
// The three are the player's own volumes in the engine (Flint #1217, #2071):
// set_user_bus_volume("master" | "music" | "sfx", v), heard times the
// game's set_bus_volume, so race_manager's music fades never overwrite
// them. "master" is the main track, everything at once.
//
// A meter has ten steps, and step n is heard at (n / 10)^2 of the bus: a
// squared taper, so each step sounds like about the same change (step 5 is
// -12 dB, where a straight line would put it at -6 dB and bunch the quiet
// end into the last two steps). The level is read back from the engine's
// volume, so the meter starts where the player left it.
//
// The engine keeps the volumes between runs (audio.toml beside the saves,
// localStorage on the web). On Android it finds no config directory, so
// the game keeps a copy too (`sound_master`, `sound_music`, `sound_sfx` in
// the persistent store) and restore() hands back any the engine lost.

// (kit is imported inside the drawing functions that use it)

fn buses() { ["master", "music", "sfx"] }

fn name(bus) {
    if bus == "master" { "MASTER" } else if bus == "music" { "MUSIC" } else { "EFFECTS" }
}

fn steps() { 10 }

// A step's volume, and the step a volume is nearest.
fn gain(level) {
    let f = level.to_float() / 10.0;
    (f * f * 10000.0).round() / 10000.0
}

fn level_of(v) {
    let l = (sqrt(max(v, 0.0)) * 10.0).round().to_int();
    max(min(l, 10), 0)
}

fn level(bus) { level_of(user_bus_volume(bus)) }

fn levels() {
    #{ master: level("master"), music: level("music"), sfx: level("sfx") }
}

// At start-up: any volume the save holds and the engine doesn't (Android,
// where the engine keeps none between runs) goes back to the engine.
fn restore() {
    for bus in buses() {
        let saved = persist_get("sound_" + bus);
        if type_of(saved) == "i64" { saved = saved.to_float(); }
        if type_of(saved) == "f64" && abs(saved - user_bus_volume(bus)) > 0.001 {
            log("[sound] " + bus + " back to " + saved + " from the save (the engine had " + user_bus_volume(bus) + ")");
            set_user_bus_volume(bus, saved);
        }
    }
}

// The player set `bus` to step `level`: to the engine and the save, and a
// tick at the new level (a one-shot rides sfx under master, so for those
// two the tick is the level itself; for music the music is playing).
// Returns the step, clamped.
fn set(bus, level) {
    let l = max(min(level, 10), 0);
    let g = gain(l);
    set_user_bus_volume(bus, g);
    persist_set("sound_" + bus, g);
    log("[sound] " + bus + " " + l + "/10 (" + g + ")");
    play_sound("audio/ui_hover.ogg", 0.5);
    l
}

// The step `dir` moves `level` to, clamped.
fn step(level, dir) { max(min(level + dir, 10), 0) }

// ── Drawing: the level meter, in the kit's voice ──
//
// A dark pill holding a speaker (the mute button: it wears waves for the
// level, or a cross at 0), the bus's name when `show_name`, then ten bars
// rising left to right, lit sun up to the level. The top lit bar springs
// when the level changes (`sel_t` since then). `focus` rings the meter in
// sun while the keyboard is on it, as quality::draw_control does.
// Returns #{ mute, bars }: the speaker's rect and the bars' rect, for taps
// (tap_level).
fn draw_meter(th, bus, level, x, y, w, h, k, focus, sel_t, show_name, layer) {
    import "kit" as kit;
    if focus {
        let g = 4.0 * k;
        let o = th.s.outline * k;
        kit::rect(x - g - o, y - g - o, w + (g + o) * 2.0, h + (g + o) * 2.0,
                  kit::fade(th.c.sun, 0.55 + 0.25 * sin(total_time() * 5.0)), h / 2.0 + g, layer);
    }
    kit::pill(th, x, y, w, h, th.c.panel, k, 1.0, layer);

    // The speaker, its centre a half-height in from the left
    let s = h * 0.5;
    let cx = x + h * 0.55;
    let cy = y + h / 2.0;
    let on = level > 0;
    let ic = if on { th.c.cream } else { th.c.quiet };
    kit::rect(cx - s * 0.5, cy - s * 0.17, s * 0.24, s * 0.34, ic, 1.5 * k, layer + 2);
    kit::poly([[cx - s * 0.28, cy - s * 0.17], [cx + s * 0.02, cy - s * 0.42],
               [cx + s * 0.02, cy + s * 0.42], [cx - s * 0.28, cy + s * 0.17]], ic, layer + 2);
    if on {
        let waves = if level >= 7 { 3 } else if level >= 4 { 2 } else { 1 };
        let i = 0;
        while i < waves {
            kit::arc(cx + s * 0.04, cy, s * (0.24 + 0.2 * i), 1.8 * k, 50.0, 130.0, ic, layer + 2);
            i += 1;
        }
    } else {
        let xc = cx + s * 0.46;
        let r = s * 0.22;
        kit::line(xc - r, cy - r, xc + r, cy + r, th.c.tomato, 2.4 * k, layer + 2);
        kit::line(xc - r, cy + r, xc + r, cy - r, th.c.tomato, 2.4 * k, layer + 2);
    }
    let mute = #{ x: x - 4.0 * k, y: y - 6.0 * k, w: h * 1.15 + 4.0 * k, h: h + 12.0 * k };

    // The name, then the bars in what is left
    let bx = x + h * 1.15;
    if show_name {
        let size = th.t.xs * k;
        let nc = if on { th.c.label } else { th.c.quiet };
        draw_text(bx, cy - size * 0.62, name(bus), size,
                  #{ font: th.f.label, color: nc, align: "left", layer: layer + 2, spacing: size * 0.06 });
        bx += kit::measure(name(bus), size, th.f.label).width + 10.0 * k;
    }
    let pad = h * 0.2;
    let bw_all = x + w - h * 0.45 - bx;
    let n = steps();
    let slot = bw_all / n;
    let bar_w = min(slot * 0.62, 7.0 * k);
    let top = y + pad;
    let bot = y + h - pad;
    let hh = bot - top;
    let i = 0;
    while i < n {
        let lit = i < level;
        let bh = hh * (0.18 + 0.82 * (i + 1).to_float() / n);
        let sc = if lit && i == level - 1 { kit::boing(sel_t, 0.18) } else { 1.0 };
        let ew = bar_w * sc;
        let eh = bh * sc;
        let bxi = bx + i * slot + (slot - ew) / 2.0;
        let c = if lit { th.c.sun } else { kit::fade(th.c.cream, 0.16) };
        kit::rect(bxi, bot - eh, ew, eh, c, min(ew / 2.0, 2.5 * k), layer + 1);
        i += 1;
    }
    let bars = #{ x: bx - slot * 0.5, y: y - 6.0 * k, w: bw_all + slot * 0.5 + h * 0.3, h: h + 12.0 * k, x0: bx, slot: slot };
    #{ mute: mute, bars: bars }
}

// The pause card's SOUND row: the three levels at a glance. A dark pill in
// thirds, as quality::draw_control's segments, each a name over a thin
// gauge filled sun to its level (a muted one reads quiet with an empty
// gauge).
fn draw_summary(th, lv, x, y, w, h, k, layer) {
    import "kit" as kit;
    kit::pill(th, x, y, w, h, th.c.panel, k, 1.0, layer);
    let pad = 5.0 * k;
    let n = 3;
    let sw = (w - pad * 2.0) / n;
    let size = th.t.xs * k;
    let i = 0;
    while i < n {
        let bus = buses()[i];
        let l = lv[bus];
        let sx = x + pad + i * sw;
        let c = if l > 0 { th.c.cream } else { th.c.quiet };
        draw_text(sx + sw / 2.0, y + h * 0.42 - size * 0.62, name(bus), size,
                  #{ font: th.f.label, color: c, align: "center", layer: layer + 2, spacing: size * 0.06 });
        let gw = sw - 22.0 * k;
        let gx = sx + 11.0 * k;
        let gy = y + h * 0.72;
        let gh = 3.0 * k;
        kit::rect(gx, gy, gw, gh, kit::fade(th.c.cream, 0.16), gh / 2.0, layer + 1);
        if l > 0 { kit::rect(gx, gy, gw * l.to_float() / steps(), gh, th.c.sun, gh / 2.0, layer + 2); }
        i += 1;
    }
}

// What a tap at `p` asks of a meter drawn with draw_meter (its returned
// rects): a step 1..10 for a bar (the one under it, or the last one past
// the end), 0 for the speaker, -1 when it missed. The caller turns 0 into
// a mute toggle (unmute()).
fn tap_level(m, p) {
    if m == () { return -1; }
    if in_rect(m.mute, p) { return 0; }
    let b = m.bars;
    if in_rect(b, p) {
        let i = ((p[0] - b.x0) / b.slot).floor().to_int() + 1;
        return max(min(i, 10), 1);
    }
    -1
}

// A finger held on a meter's bars: the step under it, or -1. So a finger
// dragged along the bars sets the level as it goes, a tick a step (the
// bars on the title are a fingertip wide, too narrow to aim a tap at one).
fn drag_level(m, sw, sh) {
    if m == () { return -1; }
    let b = m.bars;
    let i = 0;
    while i < touch_count() {
        let id = touch_id(i);
        let p = [touch_x(id) * sw, touch_y(id) * sh];
        if in_rect(b, p) {
            return max(min(((p[0] - b.x0) / b.slot).floor().to_int() + 1, 10), 1);
        }
        i += 1;
    }
    -1
}

// The speaker toggles: muted goes back to the level it had before (saved
// as `sound_<bus>_was`), else to 0.
fn toggle_mute(bus, level) {
    if level > 0 {
        persist_set("sound_" + bus + "_was", level);
        return set(bus, 0);
    }
    let was = persist_get("sound_" + bus + "_was");
    set(bus, if type_of(was) == "i64" && was > 0 { was } else { 10 })
}

fn in_rect(r, p) {
    p[0] >= r.x && p[0] <= r.x + r.w && p[1] >= r.y && p[1] <= r.y + r.h
}
