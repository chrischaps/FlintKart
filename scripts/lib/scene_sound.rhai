// scene_sound.rhai — the sound goes out and comes back with the picture (#83)
//
//     import "scene_sound" as scene_sound;
//
//     let sound_owed = false;                  // in the script's scope
//
//     fn on_scene_enter() { sound_owed = true; ... }
//
//     // in on_draw_ui, which runs every frame, paused or not:
//     let phase = transition_phase();
//     sound_owed = scene_sound::follow(phase, sound_owed, 0.4);
//
// A scene change fades the picture to black, loads, and fades it back
// (menu.rhai, hud.rhai: a second each way). The whole mix follows it on
// the master bus, `set_bus_volume("master", v, seconds)`, a fade the mixer
// runs itself (Flint #2071, #2074): evenly in decibels, whatever the frame
// rate, and on through a long loading frame. The engine stops the old
// scene's sounds at the load; by then they are already silent.
//
// The master is the game's own volume. The player's MASTER setting
// (`set_user_bus_volume`, #78) multiplies with it and is never touched.
//
// The one thing that must not happen is a scene left silent, so the fade
// back is owed from the moment a scene is entered and paid on the first
// frame that isn't fading out, whichever script draws it: a new scene's
// first frame, or the old scene's if the next one failed to load. A scene
// launched straight from its file owes nothing: the master starts at 1.

// The picture's fade in either direction, seconds of game time: the
// scripts end a transition's phase when transition_progress() reaches 1
fn transition_secs() { 1.0 }

// The shortest fade back worth hearing, for a first frame that arrives
// late in the picture's fade-in (a long load counts into it)
fn min_back_secs() { 0.25 }

// The main track's name. Given to set_bus_volume by name, not as a
// literal: `flint check`, and so `flint playtest --strict`'s preflight
// (the sound playtest, #84), reads a literal "master" there as an unknown
// bus and fails the run, though the engine takes it (Flint #2157). The
// runtime still checks the name. Put the literals back when #2157 lands.
fn main_track() { "master" }

// Out: the whole mix fades to silence over the picture's fade to black.
fn leave() {
    set_bus_volume(main_track(), 0.0, transition_secs());
}

// Back: the whole mix to the game's full volume over `secs`.
fn back(secs) {
    set_bus_volume(main_track(), 1.0, secs);
}

// Once a frame, with the transition's phase and whether a fade back is
// owed; returns whether one still is. Fades the sound out on the first
// frame of an exit, and back in over what is left of the picture's
// fade-in (`idle_secs` when there is no transition: a scene's own fade
// from black as it starts).
fn follow(phase, owed, idle_secs) {
    if phase == "exiting" {
        if !owed { leave(); }
        return true;
    }
    if owed {
        let secs = idle_secs;
        if phase == "entering" {
            secs = transition_secs() - max(transition_progress(), 0.0);
        }
        back(max(secs, min_back_secs()));
    }
    false
}
