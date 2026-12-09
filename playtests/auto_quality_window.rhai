// Auto quality's verdict on a window of frames (#64).
//
//   flint playtest playtests/blank.scene.toml --test-script playtests/auto_quality_window.rhai
//
// Each window is built as the governor builds one: paced delta_time()s, whole
// refreshes, pushed until they cover the 2 s window. The budget and the calm
// line are the governor's, from config/quality.toml's [auto] (over 1.2,
// calm_margin 1.05). Until #64 the verdict was the median, and the first
// case below, a game at 36 fps, read as calm.

import "quality" as quality;

const R60 = 1.0 / 60.0;     // one refresh of a 60 Hz display
const R30 = 2.0 / 60.0;     // two refreshes
const R20 = 3.0 / 60.0;     // three

// A window of `pattern` repeated until it covers `secs`: [frames, seconds]
fn window_of(pattern, secs) {
    let frames = [];
    let sum = 0.0;
    let i = 0;
    while sum < secs - 0.000001 {
        let dt = pattern[i % pattern.len()];
        frames.push(dt);
        sum += dt;
        i += 1;
    }
    [frames, sum]
}

fn judge(pattern, fps) {
    let w = window_of(pattern, 2.0);
    let st = quality::window_stats(w[0], w[1]);
    #{ stats: st, verdict: quality::window_verdict(st, 1.2 / fps, 1.05 / fps),
       text: quality::window_text(st) }
}

fn near(a, b) { (a - b).abs() < 0.0005 }

fn on_update() {
    // A third of the frames at 50 ms, the rest at 16.7, at a 60 fps target:
    // the issue's case. The median is one refresh; the game runs at 36 fps.
    let j = judge([R60, R60, R20], 60.0);
    test_log("third_at_50ms", j.text);
    test_assert(near(j.stats.median, R60), "the median of a third at 50 ms is one refresh");
    test_assert(near(j.stats.mean, (2.0 * R60 + R20) / 3.0), "the mean frame time is 27.8 ms");
    test_assert(j.verdict == "over", "a third of the frames at 50 ms is over budget at 60 fps, never calm");

    // Every arrangement of that mix: it is over wherever the long frames fall
    for pattern in [[R20, R60, R60], [R60, R20, R60], [R60, R60, R20, R60, R60, R20]] {
        test_assert(judge(pattern, 60.0).verdict == "over", "the same mix in another order is over");
    }

    // Like the desktop run in #64: 40% of the frames at 33.3 ms. Median 16.7, 43 fps
    let j = judge([R60, R30, R60, R30, R60], 60.0);
    test_log("forty_pct_at_33ms", j.text);
    test_assert(j.verdict == "over", "43 fps at a 60 fps target is over budget");

    // Fewer long frames: under the budget but over the calm line. No move
    let j = judge([R60, R60, R60, R60, R60, R60, R60, R60, R60, R30], 60.0);
    test_log("tenth_at_33ms", j.text);
    test_assert(j.verdict == "steady", "one frame in ten at 33 ms holds 60 fps's budget, but isn't calm");

    // A game at its target is calm
    let j = judge([R60], 60.0);
    test_log("all_at_16ms", j.text);
    test_assert(near(j.stats.fps, 60.0), "a window of single refreshes is 60 fps");
    test_assert(j.verdict == "calm", "60 fps at a 60 fps target is calm");

    // One hitch (under the stall line) in a calm window doesn't step down
    let w = window_of([R60], 1.8);
    w[0].push(0.2);
    let st = quality::window_stats(w[0], w[1] + 0.2);
    test_log("one_hitch", quality::window_text(st));
    test_assert(quality::window_verdict(st, 1.2 / 60.0, 1.05 / 60.0) == "steady",
                "one 200 ms hitch isn't over budget, but the window isn't calm");

    // The phone (30 fps target): 33.3 and 50 ms mixed. The median read
    // 33.3, under the 35 ms calm line, so a phone at 26 fps was pushed up
    let j = judge([R30, R30, R20], 30.0);
    test_log("phone_third_at_50ms", j.text);
    test_assert(near(j.stats.median, R30), "the phone's median is two refreshes");
    test_assert(j.verdict != "calm", "a phone at 26 fps is not calm at a 30 fps target");
    let j = judge([R30, R20], 30.0);
    test_log("phone_half_at_50ms", j.text);
    test_assert(j.verdict == "over", "a phone at 24 fps is over budget at a 30 fps target");
    let j = judge([R30], 30.0);
    test_assert(j.verdict == "calm", "a phone at 30 fps is calm at a 30 fps target");

    // An empty window judges nothing
    test_assert(quality::window_verdict(quality::window_stats([], 0.0), 0.02, 0.0175) == "steady",
                "an empty window is steady");

    test_pass();
}
