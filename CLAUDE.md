# FlintKart

A kart racing game built with the Flint engine. Phase 1: single kart, Oval Plus track, 3-lap race with timer.

## Build & Run

```bash
build.bat          # Build engine (release)
play.bat           # Launch the game
render.bat         # Render scene snapshots for visual validation (no window)
```

## Development Workflow

Use the **edit -> render -> play** loop:

1. Edit scene (`scenes/oval_plus.scene.toml`), scripts (`scripts/*.rhai`), or models
2. Run `render.bat` to validate visually — produces PNG snapshots without launching a window
3. Run `play.bat` to test interactively with physics and input

To render manually with custom framing:
```bash
engine/target/release/flint render scenes/oval_plus.scene.toml --output test.png ^
  --schemas engine/schemas --schemas schemas --width 1280 --height 720 ^
  --no-grid --distance 15 --pitch 30 --target 0,1,5
```

## Project Structure

- `scenes/` - Scene files (TOML). Main scene: `oval_plus.scene.toml`
- `scripts/` - Rhai scripts: `kart_controller`, `kart_visuals`, `chase_camera`, `race_manager`, `hud`
- `splines/` - Track spline data (`oval_plus.spline.toml`)
- `models/` - GLB models (kart_body, kart_wheel, kart_light from `tools/generate_kart.py`; kart_driver, one `driver_head_<racer>` per racer and Wild's propeller topper from `tools/generate_driver.py`)
- `schemas/components/` - Game-specific ECS components (kart_physics, kart_state, race_progress, etc.)
- `textures/` - `road_*` surfaces from `tools/generate_road_textures.py` (asphalt with curbs and markings, barrier panels, verge grass), applied through `spline_mesh` `texture` / `normal_texture` / `texture_length`
- `tracks/` - Track recipes: `the_crossroads.track.toml` (branching builder) and `<track>.dress.toml` (set dressing)
- `tools/` - Asset generators (Python)
- `engine/` - Flint engine (git subtree)

## Engine Subtree Workflow

The engine lives at `engine/` as a git subtree. Remote: `engine` → `https://github.com/chrischaps/Flint.git`.

- **Engine's main branch is `main`** (not `master`). Always target `main` for engine pushes.
- **Routine engine changes**: push to `main` via `git subtree push --prefix=engine engine main`
- **Risky or diverged changes**: push to a feature branch and merge via PR
- If subtree push to `main` fails with non-fast-forward, push to a feature branch instead — do NOT force push
- **Pulling engine updates**: `git subtree pull --prefix=engine engine main --squash`

## Architecture

- Every kart drives on the engine's `vehicle` package (Flint ADR 0140, `[packages] vehicle = "*"`, FlintKart #71 / Flint #1630): the kart root is a dynamic body on four raycast wheels, stepped at the fixed 1/60 s rate, so it handles the same at any frame rate. Its tuning is the root's `vehicle` component (top speed, accel, turn rates, grip, `air_control = 1` so the hop steers, `air_drag = 0` so a hop or jump keeps its speed), read every step, so the F3 Vehicles panel or the inspector retunes a running race. AI overrides set `vehicle.top_speed` / `accel` and `driver = "script"`
- `kart_controller.rhai` is the game on top, through `vehicle_input`'s modifiers: drift (hop = a `push`, drifting = `grip_scale` / `turn_scale` / `slip_target`), boosts and item boost (`speed_bonus`, `accel_bonus`, the kick a `push`), spinout (`hold` + `spin`), slipstream, grass (`speed_scale`), wall scrapes (`spin`), respawns (`vehicle_place`) and the events. It writes `kart_state` from `vehicle_state` each frame, so the other scripts read what they always did. The player's driving comes from the bindings (`driver = "player"`); `ai_driver.rhai` writes `vehicle_input`'s `throttle` / `steer` / `brake` and keeps `drift` / `use_item` in `ai_input`. `kart_physics` holds only the game's tuning
- Kart is a parent entity (the physics body: `rigidbody`, a convex `collider` from `models/kart_collider.glb`, a stadium prism over the hubs: flat sides so karts don't ride up each other, round ends so one can turn against a wall; `python tools/generate_kart.py collider`, `vehicle`) with children: the four wheels (`vehicle_wheel`, posed by the package on their springs), the `body` (the mesh, which `kart_controller` rolls, pitches and squashes; the driver and lights ride it), the audio and the particles. The root rides 0.175 m over the road with the hubs 0.1 m above it, as the models are drawn. Moving a kart is `vehicle_place(id, x, y, z, yaw)`, which puts it there at rest at this frame's first step. Since Flint #1650 a script's `set_position` moves a dynamic body too, but keeps its speed and spin, and one written every frame holds the kart in place. The title screen's kart is kinematic, `menu.rhai`'s to move
- The race camera is the vehicle package's `chase_camera` on the player kart (#72, Flint #1631), a `[prefabs.player.overrides.kart.chase_camera]` in each race scene: it follows once a physics step, so the kart holds still in the shot at any frame rate, and its tuning (distance, height, FOV curve, lag, look-back) is that component's. `chase_camera.rhai` shapes it every frame through the modifiers (`offset` and `roll` for the drift, `fov_bonus` for boosts and the brake, `fov_kick`, `shake`) and keeps its own two shots, the countdown flyover and the finish orbit: for those it writes `release` (the engine camera places no eye and keeps following) and `set_listener_to_camera(true)`, so the ears go with the shot, and hands both back at GO. Occlusion fading and the post effects read the camera through `get_camera_position()`
- The driver is a body with a head on the neck pivot (`driver_head`) and an optional `driver_topper`. Each race scene picks a racer's helmet with a `driver_head.model` override; `kart_visuals.rhai` tints AI helmets and suits from `racer_info`, and springs the head on steering, acceleration and the `kart_bump` / `wall_hit` / `kart_landed` events. Euler degrees: +X tilts back, +Y turns left, +Z tilts left
- Track is a spline path (`spline` component) with swept cross-section meshes (`spline_mesh` component)
- A gap in a road is a control point's `gap_after = true` attr: `spline_point_attr(s, "gap_after", t) == true` and `spline_point_attr_span` (Flint #855 removed `spline_is_gap` / `spline_gap_at`). After an engine pull, `flint script check scripts --schemas engine/schemas --schemas schemas` must say no problems: a deprecated name works for one release, then is an unknown function
- Race state machine in `race_manager.rhai`: countdown -> racing -> finished
- `on_update()` is parameterless — use `delta_time()` API for frame delta
- Scene TOML uses `asset = "name"` without .glb extension (engine appends it)
- Graphics quality is runtime (#55): scripts call `set_quality(#{ render_scale, msaa, shadows, shadow_resolution, shadow_cascades, shadow_distance, post_process, bloom, ssao, ssao_samples, fog, volumetric })`, read `get_quality()` and `gpu_info().class`; `flint-player` and `flint render` take `--quality k=v,...` (the .bat files pass no extra flags). Post keys are caps on each scene's `[post_process]` and hold across track loads. Engine book: concepts/quality-settings.md
- Graphics tiers (#57): Low / Medium / High live in `config/quality.toml` (engine keys for `set_quality`, plus `fx_density` for particles and the #56 LOD dials). `scripts/lib/quality.rhai` applies them; the title screen (A/D or a tap) and the pause card's GRAPHICS row change them live. The choice is saved as `graphics_tier` (unset means Auto); a saved `"engine"` makes the scripts leave `--quality` / `dev_profile.toml` alone, which `tools/device_profile.py` uses for every non-tier lever. `kart_fx.rhai` and the menu kart scale emission by `fx_density`. `python tools/quality_snapshots.py` renders every tier; device levers `tier_low` / `tier_medium` / `tier_high` / `tier_auto`
- Auto quality (#58): the control's first choice and the default. `config/quality.toml`'s `[auto]` picks a first tier from `gpu_info()` (class, `start_platform` for the web), a target fps, and a floor and ceiling per class (mobile: 30 fps, Medium at most). `scripts/quality_governor.rhai` (an entity in every race scene, run from `on_draw_ui` because pause stops `on_update`) judges 2 s windows of racing by median frame time: two over budget steps down at once; 20 s of calm queues a step up that lands on the pause card or the next grid; a step up that fails within two windows is taken back and the calm wait doubles. It saves `auto_tier`, `auto_calm`, `auto_raise` and logs every decision as `[quality]` (`RUST_LOG=info`). A tier chosen by hand turns it off, so to pin a run (the finish harness, a profile) save `graphics_tier = "high"` in `save/persist.toml`

## Audio

- Every sound is generated: `tools/generate_audio.py` (driving, race, UI), `tools/generate_item_audio.py`, `tools/generate_music.py` (per-track music), all built on `tools/audio_synth.py`. Needs numpy, scipy, soundfile.
- Files are mastered to a loudness per category (`audio_synth.MIX`); script volumes set the mix. `python tools/audio_mix.py` prints what the player hears; keep its `MIX_TABLE` in step when a volume changes.
- `engine_audio.rhai` (one per kart) owns continuous loops: engine layers, tyres, surfaces, wall scrape, wind, AI Doppler and pass-bys. `sfx.rhai` (one per race scene) owns one-shots and listens for the glow-up events (`kart_bump`, `wall_hit`, `kart_landed`, `drift_tier`, `drift_boost`, `final_lap`). `kart_controller.rhai` fires all but `final_lap` (race_manager's): the bumps and wall hits from `vehicle_state`'s `contact` and `impact`, the landings and drift moments from its own state. `sfx.rhai`'s own derivation from kart state runs only when `kart_state.surface` is absent, so it no longer runs.
- Music is per scene (`snd_music.audio_source.file`, `bus = "music"`); race_manager's `MUSIC_VOL_*` hold for every track because the generator levels new pieces to `race_music.ogg`.
- The world has its own bus (#79): every scene declares `[audio.buses.world]` under `sfx` (the menu too, for the display kart). On it: the kart prefab's engine layers, the scene's tyre, surface, scrape, wind and crowd sources (`bus = "world"`), and the world's one-shots (`audio_mix.py`'s engine, surface, ambience and impact groups, the pass-bys and rivals' boosts: `sfx.rhai`'s `emit`, `item_manager.rhai`, `engine_audio.rhai`). Off it: the music, the UI, the cues told to the player (drift tiers, their boost, items gained) and the race calls, which have their own `calls` bus (countdown, GO, lap, final lap, finish: `race_manager.rhai`, `sfx.rhai`). The world ducks under `calls` (-6 dB, attack 0.03 s, so GO's peak 37 ms in lands on a world already down); with the rivals idling at 0.2 on the grid (`engine_audio.rhai`'s `GRID_RIVAL_GAIN`, up to full over 2.5 s after GO), that keeps lights out under full scale. `chase_camera.rhai` muffles it with speed (`set_bus_lowpass("world", ..)`; nothing touches the master low-pass now) and `hud.rhai` fades it to 0 over 0.2 s under the pause card and back on RESUME. A scene's bus is taken away at the next load, so nothing set on it reaches the menu. A new sound of the race goes on `world`; a new race scene declares the bus, or `flint check` warns `unknown-bus` and the sound plays on sfx.
- To hear the mix from inside a race (Flint #2076): the F3 **Audio** panel shows the buses (the game's volume, the player's, the duck, the low-pass, the level), every sound playing with who asked for it, its distance and what distance leaves of it, the one-shots refused or stolen, and any name that is no sound or bus. `--debug-mode audio` on `flint-player` or `flint render` draws each `audio_source`'s reach in the world (`min_distance` solid, `max_distance` dashed, in its bus's colour) and marks where each placed one-shot played. A run ends with `[sound]` lines: sounds started, the most at once, refused, stolen, by bus, and every unknown sound or bus. They go to the `report` log target, so a `RUST_LOG` filter must keep it (`RUST_LOG=info`, or add `report=info`).
- A run nobody should hear: `--mute` keeps the main track silent while every sound still plays, so a frame costs what it does in a race (Flint #2071, `tools/lod_bench.py run`). A `--frame-step` run mixes on the game clock with no device and needs no flag (#2067); `--sound-out x.wav` writes what it mixed. `--music-volume` / `--sfx-volume` now scale their bus for the whole run, under the game's own volumes.

## Tracks and Set Dressing

- Four tracks: Oval Plus (sunny stadium), Mountain Switchback (alpine golden hour), The Crossroads (harvest dusk), Lighthouse Bay (coast; `play_bay.bat`). The menu's list is `track_scenes` in `menu.rhai` plus a card in `ui/main_menu.ui.toml`.
- Each track's scenery comes from a recipe, `tracks/<track>.dress.toml`: `python tools/dress_track.py tracks/<track>.dress.toml`. It writes `models/dress_<track>_terrain.glb` (ground carved to run a hand under the road, painted texture), `models/dress_<track>_<n>.glb` (props merged by region) and the block between `# >>> set dressing` and `# <<< set dressing` in the scene. Edit the recipe, never the block.
- Distance LODs (#56): each chunk GLB holds three levels of its region (full; simplified; only props 2.2 m and taller, simplified more) and the terrain GLB holds 64-cell tiles at every 1st, 2nd and 4th grid point, each with a skirt on its inner edges. Every level is a primitive of one mesh with `extras.flint_lod` (engine: book's Rendering page), measured to its region's or tile's full-level box, so nothing within 70 m (props) or 90 m (ground) of the camera changes. A prop builds its far levels from the same seed (`gp.Lodded`; `DETAIL` lowers lathe sides and blob subdivisions and drops tiny parts). Tune with the recipe's `[lod]` table (`near`, `far`, `keep_height`, `terrain_tile`, `terrain_near`, `terrain_far`). Quality settings move the switches with Rhai `set_lod_scale` / `set_draw_distance_scale`. `python tools/lod_bench.py run|shots|still` measures a race and renders fixed-camera A/Bs (`FLINT_LOD_SCALE=1000` is full detail); `device_profile.py`'s `lod_full` / `lod_near` levers do the same on the phone.
- Props live in `tools/generate_props.py`. Every prop colours its faces from one shared palette texture, so a merged chunk is one draw call. Textured standalones (`prop_gantry`, `prop_billboard_*`, `prop_blimp`) are written by running the script.
- `tools/track_lib.py` samples splines exactly as the engine does; use it for anything placed relative to the road (`grid_slots` gives an on-road start grid with `kart_state.yaw`).
- Branching tracks: a branch's `spline_mesh` is swept the whole length of its spline, fork point to merge point (the engine has no skip ranges), so its ends lie on the main road. The junction is the union of the two slabs: the branch leaves at a shallow angle (~30°), and `build_branching_track.py` writes every branch point at the main road's height `tuck` (0.06 m) under it, so the main road hides it; it climbs only on its raised points. `python tools/check_branch_overlap.py` must pass (exit 0) after any change to a branch. `generate_crossroads_walls.py` cuts every wall and verge (the shortcut's included) where it would stand on another road; run it after the build tool. The scene has hand-tuned blocks the build tool doesn't know (driver heads, AI personalities, fog), so after a rebuild keep its splines and restore the scene, or carry those blocks over. See `docs/spikes/crossroads-junctions.md` (#35) and `docs/crossroads-stitch/` (#36).
- Nothing in the dressing collides. Physics knows only the road and walls, so scenery can't trap a kart.
- So the race camera can see what's in its way, the dresser also writes a `dress_camera_stage` entity (`camera_stage` component) into the block: boxes round the props, gantry legs and bridge decks within 110 m of the start/finish line, plus the ground's heights there. A prop sets `occluders` in `generate_props.py` when its bounds would block too much (the gantry's arch). `chase_camera.rhai` plans the countdown flyover against it (side, lift, pull-in) and pulls the finish orbit in when the line to the kart is blocked; walls and road it finds by raycast. Re-dress a track after moving anything near its line.
- Lighting per scene: a procedural `sky` entity (no scene uses a painted `skybox`), the `sun` light, `[post_process]` fog, and `track_info.fog_density`, which `chase_camera` uses for the live fog.
- The sky is never fogged, so distant ground fades to the fog colour while the sky behind it shows its own colour. Keep them equal at the horizon: there the sky is `mix(horizon_color, haze_color, haze_color.a)`, so after changing `fog_color` or `horizon_color`, solve `haze_color = (fog - (1 - a) * horizon) / a`. Every scene sets `dither_enabled` with `dither_intensity = 0.005` (one display step) to stop the sky's gradients banding.
- The title screen is set in the Oval Plus infield: `python tools/menu_stage.py` copies the oval's dressing and road into `main_menu.scene.toml` (between `# >>> menu stage` and `# <<< menu stage`) and writes `splines/menu_stage.spline.toml`, moved so the display kart's donuts sit on open lawn. It also writes `scripts/lib/menu_ground.rhai`, the lawn's height grid under the kart's runs (the dressing has no colliders to raycast), and `menu.rhai` sets each tyre on it. Rerun it after re-dressing Oval Plus; the menu's sky, fog and sun copy the oval's.
