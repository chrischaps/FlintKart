# FlintKart's mix, measured

Written by `python tools/audio_mix.py --write` from the sound playtest
(`playtests/sound.rhai`, FlintKart #84): a stepped race on Oval Plus, the
player's kart driven by `playtests/pilot.rhai`, read off the mixer at six
moments. Don't edit it by hand; run the tool after a change to a volume, a
bus or a generated sound, and commit what it writes.

- **heard**: dBFS RMS over the moment's 0.5 s (game time) as the sound
  reaches its bus: after its volume, its distance from the listener and its
  pan. A sound that starts part-way reads quieter than its own level.
- **peak**: the loudest frame's peak of it, in dBFS.
- **made**: the same sound where it is made (its file times its volume),
  before distance; **away**: metres from the listener (flat: not placed).
- **ears**: the listener's distance from the kart. The listener is the
  chase camera, so the player's own engine, tyres and placed one-shots are
  heard from there, not from the seat.
- Buses are `rms / peak` dBFS. `world` and `calls` are under `sfx`.

**Loudest frame of the race:** 0.929 of full scale (-0.6 dBFS) at 26.333 s, 0 frames at full scale. The playtest fails at 1.0.

Playing in that frame (each sound's own peak into its bus): drift_boost_3 (you) 0.44, race_music (snd_music) 0.282, wind_rush (snd_wind) 0.222, kart_bump (you) 0.191, engine_high (ai4) 0.14, engine_high (ai3) 0.112.

| moment | at (s) | speed (m/s) | ears (m) | main rms | main peak | calls | music | sfx | world |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| grid | 1.00 | 0.2 | 7.7 | -18.0 | -1.6 | -20.4 / -5.0 | -24.0 / -13.6 | -19.1 / -3.2 | -24.8 / -8.1 |
| lights_out | 4.03 | 3.6 | 9.1 | -16.1 | -3.5 | -18.4 / -3.1 | -21.5 / -9.9 | -17.5 / -3.4 | -25.3 / -12.2 |
| top_speed | 18.87 | 29.4 | 10.8 | -14.8 | -3.2 | silent | -19.7 / -7.7 | -17.0 / -5.0 | -17.0 / -5.0 |
| drift_boost | 26.02 | 22.3 | 10.6 | -12.9 | -0.6 | silent | -19.4 / -7.5 | -14.2 / 0.2 | -16.8 / -4.4 |
| final_lap | 58.07 | 29.5 | 11.0 | -15.9 | -2.2 | -16.1 / -3.1 | -85.3 / -68.9 | -15.9 / -2.2 | -28.6 / -18.2 |
| finish | 83.93 | 26.2 | 8.8 | -15.6 | -1.5 | -17.1 / -3.2 | -21.5 / -9.0 | -16.9 / -2.5 | -28.9 / -16.1 |

## grid (1.00 s)

The countdown's first beep, the player revving, rivals idling under. Ears 7.7 m from the kart.

| sound | who | bus | heard | peak | made | away (m) |
|---|---|---|---:|---:|---:|---:|
| countdown_beep | race_manager | calls | -20.4 | -5.0 | -19.6 | flat |
| engine_mid | you | world | -24.0 | -13.1 | -20.1 | 7.5 |
| race_music | snd_music | music | -24.0 | -13.6 | -24.0 | flat |
| engine_idle | you | world | -26.7 | -10.7 | -22.6 | 7.5 |
| engine_idle x5 | rivals | world | -33.8 | -26.8 | -34.5 | 12.1 |
| crowd_ambient | dress_crowd_0 | world | -34.3 | -20.9 | -29.8 | 43.5 |
| engine_high | you | world | -54.5 | -32.3 | -33.2 | 7.5 |
| crowd_ambient | dress_crowd_1 | world | -56.2 | -43.0 | -29.8 | 166.3 |

## lights_out (4.03 s)

GO, the world ducked under the call, rivals coming up to full. Ears 9.1 m from the kart.

| sound | who | bus | heard | peak | made | away (m) |
|---|---|---|---:|---:|---:|---:|
| countdown_go | race_manager | calls | -18.4 | -3.1 | -18.4 | flat |
| race_music | snd_music | music | -21.5 | -9.9 | -21.4 | flat |
| engine_mid | you | world | -23.9 | -15.0 | -19.3 | 9.0 |
| engine_idle x5 | rivals | world | -30.4 | -22.9 | -33.5 | 5.9 |
| engine_high | you | world | -32.7 | -19.2 | -26.9 | 9.0 |
| crowd_ambient | dress_crowd_0 | world | -34.5 | -21.9 | -30.6 | 53.0 |
| engine_mid x5 | rivals | world | -39.5 | -28.0 | -41.5 | 5.9 |
| tire_roll | you | world | -54.7 | -40.4 | -45.6 | 9.1 |
| crowd_ambient | dress_crowd_1 | world | -58.8 | -45.5 | -30.6 | 157.8 |

## top_speed (18.87 s)

The first time the kart is at 97% of its top speed. Ears 10.8 m from the kart.

| sound | who | bus | heard | peak | made | away (m) |
|---|---|---|---:|---:|---:|---:|
| engine_high x3 | rivals | world | -19.1 | -16.0 | -19.2 | 8.2 |
| race_music | snd_music | music | -19.7 | -7.7 | -19.7 | flat |
| kart_bump | you | world | -23.1 | -8.4 | -22.8 | flat |
| engine_high | you | world | -25.0 | -19.1 | -19.2 | 11.1 |
| wind_rush | snd_wind | world | -26.4 | -13.5 | -26.4 | flat |
| tire_roll | you | world | -40.1 | -27.9 | -27.5 | 11.2 |
| crowd_ambient | dress_crowd_0 | world | -47.9 | -34.0 | -29.9 | 119.7 |
| crowd_ambient | dress_crowd_1 | world | -56.0 | -44.4 | -29.9 | 165.4 |

## drift_boost (26.02 s)

A tier-3 drift let go: the boost, its kick, the engine pushed high. Ears 10.6 m from the kart.

| sound | who | bus | heard | peak | made | away (m) |
|---|---|---|---:|---:|---:|---:|
| drift_boost_3 | you | sfx | -18.8 | -4.5 | -18.3 | flat |
| race_music | snd_music | music | -19.4 | -7.5 | -19.4 | flat |
| engine_high x2 | rivals | world | -21.0 | -16.7 | -19.2 | 9.7 |
| wind_rush | snd_wind | world | -22.2 | -9.1 | -22.1 | flat |
| engine_high | you | world | -24.7 | -18.7 | -19.2 | 10.8 |
| drift_tier_3 | you | sfx | -25.1 | -10.5 | -25.0 | flat |
| kart_bump | you | world | -25.6 | -10.7 | -22.2 | flat |
| position_change | you | sfx | -33.8 | -15.7 | -30.1 | flat |
| ai_passby | rivals | world | -35.3 | -19.3 | -30.6 | flat |
| crowd_ambient | dress_crowd_1 | world | -39.1 | -26.2 | -31.7 | 29.3 |
| tire_roll | you | world | -42.3 | -29.7 | -30.4 | 10.9 |
| tire_skid | you | world | -46.0 | -23.9 | -37.2 | 10.9 |
| crowd_ambient | dress_crowd_0 | world | -59.0 | -45.6 | -31.7 | 189.6 |

## final_lap (58.07 s)

The final-lap call over the race. Ears 11.0 m from the kart.

| sound | who | bus | heard | peak | made | away (m) |
|---|---|---|---:|---:|---:|---:|
| final_lap | you | calls | -18.4 | -7.1 | -18.4 | flat |
| lap_complete | race_manager | calls | -20.0 | -7.0 | -19.9 | flat |
| engine_high | you | world | -25.2 | -19.3 | -19.2 | 11.4 |
| wind_rush | snd_wind | world | -26.1 | -14.1 | -26.0 | flat |
| crowd_ambient | dress_crowd_0 | world | -33.1 | -20.5 | -30.6 | 46.7 |
| tire_roll | you | world | -41.0 | -28.5 | -27.8 | 11.5 |
| crowd_ambient | dress_crowd_1 | world | -59.8 | -46.5 | -30.6 | 163.3 |

## finish (83.93 s)

The finish sting and the lap call, the camera's slow-motion orbit. Ears 8.8 m from the kart.

| sound | who | bus | heard | peak | made | away (m) |
|---|---|---|---:|---:|---:|---:|
| race_finish | race_manager | calls | -18.0 | -4.3 | -18.0 | flat |
| race_music | snd_music | music | -21.5 | -9.0 | -21.5 | flat |
| engine_high | you | world | -23.5 | -16.8 | -19.2 | 8.9 |
| lap_complete | race_manager | calls | -24.5 | -7.0 | -22.7 | flat |
| wind_rush | snd_wind | world | -31.0 | -16.8 | -31.0 | flat |
| crowd_ambient | dress_crowd_0 | world | -33.4 | -18.7 | -30.8 | 42.0 |
| tire_roll | you | world | -37.0 | -23.1 | -28.7 | 8.9 |
| crowd_ambient | dress_crowd_1 | world | -59.5 | -44.4 | -30.8 | 168.1 |

## The calls

3 countdown beeps, 1 GO, 3 lap calls (one at each line, the last under the finish), 1 final-lap call, 1 finish. The player finished in 79.9 s.
