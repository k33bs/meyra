// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
//
// audio > output and the app's own volume: which device a stored uid means, the menu's rows, the volume steps and
// curve. plain strings and numbers, no apple types, so --self-test can walk it over devices that are not plugged in
#pragma once
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <string>
#include <vector>

namespace audioout {

struct Out { std::string name, uid, transport; int channels = 0; double rate = 0; }; // an output device as macos lists it
enum State { kAuto = 0, kChosen = 1, kGone = 2 }; // automatic; the chosen one, listed; the chosen one, not listed
struct Pick { int index = -1; State state = kAuto; };

// the stored uid against what is listed now. exact match only: two alike usb units differ in their uid's tail
inline Pick pick(const std::vector<Out> &l, const std::string &want) {
    Pick p;
    if (want.empty()) return p;
    for (size_t i = 0; i < l.size(); i++) if (l[i].uid == want) { p.index = (int)i; p.state = kChosen; return p; }
    p.state = kGone;
    return p;
}

// the names as the menu shows them: a second device with the same name gets " 2", a third " 3". never the uid
inline std::vector<std::string> titles(const std::vector<Out> &l) {
    std::vector<std::string> t;
    for (size_t i = 0; i < l.size(); i++) {
        int n = 1;
        for (size_t j = 0; j < i; j++) n += l[j].name == l[i].name;
        t.push_back(n > 1 ? l[i].name + " " + std::to_string(n) : l[i].name);
    }
    return t;
}

// a device that would not start (still connecting, held by another app) is tried again after 2, 4, 8 s, then every
// 30 s. a new object id (unplugged and back, reconnected) starts afresh. plain numbers: id is an AudioObjectID
struct Retry { unsigned id = 0; int fails = 0; double next = 0; };
inline double backoff(int fails) { return fails <= 0 ? 0 : fails == 1 ? 2 : fails == 2 ? 4 : fails == 3 ? 8 : 30; }
inline bool due(const Retry &r, unsigned id, double now) { return id != r.id || r.fails == 0 || now >= r.next; }
inline void failed(Retry &r, unsigned id, double now) {
    if (id != r.id) r = Retry{id, 0, 0};
    r.fails++;
    r.next = now + backoff(r.fails);
}

// audio > output: automatic, then every device. a chosen one that is gone stays, checked and greyed, so the choice
// shows as kept
struct Row { std::string title, cmd; bool on = false, enabled = true, sep = false; };
inline std::vector<Row> menuRows(const std::vector<Out> &l, const std::string &want) {
    std::vector<Row> r;
    Pick p = pick(l, want);
    r.push_back({"Automatic (System Default)", "audioout:", want.empty(), true, false});
    r.push_back({"", "", false, false, true});
    std::vector<std::string> t = titles(l);
    for (size_t i = 0; i < l.size(); i++) r.push_back({t[i], "audioout:" + l[i].uid, (int)i == p.index, true, false});
    if (p.state == kGone) r.push_back({"Chosen Output (Not Connected)", "audioout:" + want, true, false, false});
    return r;
}

// volume: the knob's place, 0 to 1 in 21 places (5 % a step). a step snaps to the places first, so 20 down and 20 up
// is exactly 1 again
inline float clampVol(float v) { return std::isfinite(v) ? fminf(1, fmaxf(0, v)) : 1; }
inline float step(float v, int dir) {
    long i = lround(clampVol(v) * 20) + (dir > 0 ? 1 : dir < 0 ? -1 : 0);
    return (float)(i < 0 ? 0 : i > 20 ? 20 : i) / 20;
}
// what the samples are multiplied by: the place cubed, so the steps sound about even (95 % -1.3 db, 50 % -18 db,
// 25 % -36 db). 1 stays exactly 1
inline float gain(float vol, bool mute) {
    if (mute) return 0;
    float v = clampVol(vol);
    return v * v * v;
}
inline int percent(float vol) { return (int)lround(clampVol(vol) * 100); }
// the line shown for 1.5 s after a volume key: a bar of 20 and the percentage
inline std::string bar(float vol, bool mute) {
    int n = (int)lround(clampVol(vol) * 20);
    std::string b;
    for (int i = 0; i < 20; i++) b += i < n ? "\xe2\x96\xae" : "\xe2\x96\xaf"; // ▮ ▯
    char t[64];
    if (mute) snprintf(t, sizeof t, "  muted (%d %%)", percent(vol));
    else snprintf(t, sizeof t, "  %d %%", percent(vol));
    return "volume  " + b + t;
}

// a device with more than two channels plays to the pair macos has as its stereo speakers (1-based, audio midi setup's
// configure speakers). one entry per device channel: which of our two goes there, -1 none. out of range: the first two
inline std::vector<int> stereoMap(int channels, int left, int right) {
    std::vector<int> m(channels > 0 ? channels : 0, -1);
    if (channels < 2) { if (channels == 1) m[0] = 0; return m; }
    if (left < 1 || right < 1 || left > channels || right > channels || left == right) left = 1, right = 2;
    m[left - 1] = 0; m[right - 1] = 1;
    return m;
}

// the picture's delay the sound aims at, once a second (app.mm -second). cur: what it aims at now (0: nothing yet),
// fig: this second's measured capture -> glass time, seconds. off (audioFollow): halfway to it each second, as always.
// on: more than kFollowJump off is taken at once (one fade and re-seek instead of a run of them), nearer still goes
// halfway. halfway too:
// - a figure past kFollowMost: no real delay is that long, it is a held picture's age or a frame held back. at once
//   it could go past what the sound buffer keeps, silent (0.7.0 goes halfway and only plays late)
// - a jump back the other way within kFollowBack figures of the last one, unless it is more than kFollowBackJump and
//   the first such: a figure taking turns 12 ms apart would get a fade a second, a one-second rise (100 ms) is
//   jumped up and back (figures, not seconds: a second with no figure does not count)
// - even out acting: its picture swings on purpose, taken at once the sound would chase the swing
// and a second without a new game frame keeps cur: after the window was hidden or covered, the first picture back on a
// still game reads as that picture's age (renderer.mm, the presented handler)
static const double kFollowJump = 0.010, kFollowMost = 0.5, kFollowBackJump = 0.020;
static const int kFollowBack = 2;
struct FollowState { int dir = 0, age = 1 << 20, rev = 0; }; // the last jump, up 1 or down -1, figures since, turns back in a row
inline double follow(double cur, double fig, bool on, bool real, bool even, FollowState &st) {
    if (!on) return cur > 0 ? cur + (fig - cur) * 0.5 : fig;
    st.age++;
    if (!real) return cur;
    if (cur <= 0) return fig;
    int dir = fig > cur ? 1 : -1;
    double d = fabs(fig - cur);
    bool back = d > kFollowJump && st.dir == -dir && st.age <= kFollowBack; // a move back, not the same figure again
    bool jump = !even && d > kFollowJump && fig <= kFollowMost && (!back || (d > kFollowBackJump && st.rev < 1));
    st.rev = back ? st.rev + 1 : 0;
    if (jump) { st.dir = dir; st.age = 0; return fig; }
    return cur + (fig - cur) * 0.5;
}

// the delay the sound aims at (audio.mm retarget): the floor at least, kMost at most. past kMost the ring (1.36 s, less
// its read guard and a large packet) cannot reach it and the sound went silent
static constexpr double kMost = 1.2;
inline double aim(double want, double floor) { return std::min(kMost, std::max(floor, want)); }

// audio > ride out sound stalls (audioCushion): sound delay held on purpose over the floor, so a capture callback that
// comes late on a busy mac (the packets wait, then come in a burst) is ridden out, not heard. a step's seconds
static constexpr double kCushion[4] = {0, 0.060, 0.100, 0.150};
static constexpr int kCushionAuto = 4; // automatic: no fixed step, the depth follows the stalls (see below)
inline int cushionStep(long v) { return v < 0 || v > kCushionAuto ? 0 : (int)v; }
inline double cushion(long step) { int s = cushionStep(step); return s == kCushionAuto ? 0 : kCushion[s]; }
// the arrival clock (audio.mm clockIn): whether a packet dev seconds off it counts toward starting the clock over.
// off (cushion 0): past 20 ms either way, as always. with a cushion a late packet is a stall to ride out, not a new
// stream, and does not count; an early one still does, a stall cannot make a packet early
inline bool restartVote(double dev, double cushion) { return fabs(dev) > 0.02 && (cushion <= 0 || dev < 0); }
// with a cushion, packets more than 20 ms late kLateRun times in a row (a third of a second at 60 /s), all within
// kSteady of each other, are a stream that comes later for good: the clock moves by the least lateness of the run and
// stays known, one fade and no gap. the backlog of a stall is late by less with every packet, however slowly it is let
// in: a run that fell by more than kSteady starts again from its last packet and moves nothing. (the longest stall in
// a recorded session, 283 ms, is 17 packets late in one burst)
static constexpr int kLateRun = 20;
static constexpr double kSteady = 0.010;
struct LateRun { int n = 0; double least = 0, most = 0; };
// a packet dev seconds off the clock: the seconds the clock moves by now, 0 mostly
inline double lateMove(LateRun &r, double dev) {
    if (dev <= 0.02) { r = LateRun(); return 0; }
    r.least = r.n ? fmin(r.least, dev) : dev;
    r.most = r.n ? fmax(r.most, dev) : dev;
    if (++r.n <= kLateRun) return 0;
    double m = r.most - r.least <= kSteady ? r.least : 0;
    r = m > 0 ? LateRun() : LateRun{1, dev, dev};
    return m;
}
// after the sound ran dry with a cushion (audio.mm play): it starts again only once this much is buffered past the
// point it starts at. half the cushion: the backlog of a stall comes in at once, a stall that lets the packets in one
// by one gives one gap, not a gap and a restart for each packet
inline double restartDepth(double cushion) { return cushion / 2; }

// ride out sound stalls > automatic: a depth held over the floor that follows the stalls seen, not a fixed step.
// - a packet past the margin late raises the target at once to its lateness + kAutoMargin, at most kAutoCap
// - while sound plays, the reader moves its depth toward the target by kAutoGrow a second of sound (0.1 %, about 1.7
//   cents): well under the steering's 0.5 %, so it never gets 5 ms off its aim and never re-seeks
// - a stall longer than the depth: fade out, and when the backlog is in (kAutoSpare buffered) pick up where it stopped,
//   nothing left out and nothing played twice, at most kAutoCap behind. the pause is the growth. the depth it picked up
//   at counts as lateness too (a source stamped with capture time shows no late packet)
// - once a second the target falls toward the largest lateness of the last kAutoHold seconds + the margin, at most
//   kAutoDown a second (0.1 % faster), never under kAutoLeast
// - a packet more than kAutoGap off its place is a gap in the source, not a stall: as no signal, nothing raised
// replays of recorded loaded and quiet sessions
static constexpr double kAutoLeast = 0.010, kAutoMargin = 0.020, kAutoCap = 0.150, kAutoGrow = 0.001, kAutoDown = 0.001, kAutoSpare = 0.010;
static constexpr double kAutoLate = 0.004; // what counts as late: past audio.mm's 4 ms margin
static constexpr double kAutoGap = 1.0;
static constexpr int kAutoHold = 300;
inline double autoRaise(double target, double late) { return late > kAutoLate ? fmax(target, fmin(kAutoCap, late + kAutoMargin)) : target; }
// the last kAutoHold seconds' largest lateness, a ring of per-second figures
struct AutoHold { double sec[kAutoHold] = {}; int at = 0; };
inline double autoFall(AutoHold &h, double lateSec, double target) {
    h.sec[h.at] = lateSec;
    h.at = (h.at + 1) % kAutoHold;
    double most = 0;
    for (double v : h.sec) most = fmax(most, v);
    double want = fmax(kAutoLeast, autoRaise(0, most));
    return want < target ? fmax(want, target - kAutoDown) : fmax(target, kAutoLeast);
}
// the reader's depth after secs of sound: toward the target, at most kAutoGrow a second either way
inline double autoStep(double depth, double target, double secs) {
    double d = kAutoGrow * secs;
    return depth < target ? fmin(target, depth + d) : fmax(target, depth - d);
}
// where the sound picks up after a dry fade: where it stopped, or no further back than the cap allows (ring frames)
inline double resumeAt(double stopped, double atCap) { return fmax(stopped, atCap); }
// the least delay with a reserve (retarget): the floor (seconds: how far ahead the output asks + one call + the margin),
// the cushion, and with any reserve one call more, since play()'s dry check looks two calls ahead; automatic adds the
// depth it holds. off: the floor as 0.7.0
inline double reserveFloor(double floor, double cushion, bool automatic, double call, double depth) {
    return floor + cushion + (cushion > 0 || automatic ? call : 0) + (automatic ? depth : 0);
}

// after a dry fade, the pick-up: `paused` s since the sound stopped, `depth` s it would hold over the floor if it picked
// up now. not before the pause has lasted kAutoSpare and the depth is the least: a pick-up on the very next call (the
// backlog's first packet lands at once) bought no depth, and the next packet as late faded it again
inline bool pickUpDue(double paused, double depth) { return paused >= kAutoSpare - 1e-9 && depth >= kAutoLeast - 1e-9; }

// where it starts again after a re-seek, an output switch or no signal (ring frames, larger = later): at the depth held
// (atDepth). with `last`, where it played to (-1: not known): never back over that. behind it: on from there, the depth
// less, at most to the least depth (atLeast). past it: as deep as the target (atTarget) without going back over it
inline double restartAt(double atDepth, double last, double atLeast, double atTarget) {
    if (last < 0) return atDepth;
    return last > atDepth ? fmin(last, atLeast) : fmax(atTarget, last);
}
// when even the least depth would play sound again (the floor, the picture's delay or the clock moved later by more
// than the depth): silent until it would not, up to kAutoWait (frames: most), instead of playing it twice. a longer
// move plays the difference again, as the fixed steps do. what is better to hear, a gap the size of the move or the
// move played twice, is not settled: 0.5 s waits for every move the picture's delay can make
static constexpr double kAutoWait = 0.5;
inline bool restartWaits(double atDepth, double last, double atLeast, double most) { return last >= 0 && last > atDepth && atLeast < last && last - atLeast <= most; }

// the floor retarget aims over (audio.mm), from the output's io figures: `floor` from the last call that played (seconds:
// how far ahead it asked + one call + the margin), `idleFloor` the same from the last call that stayed silent. call
// sizes in device frames: `asked` the io size meyra asked for (0: not known), `played` / `idle` of those calls (0: none).
// `waited`: silent half a second with the clock known and sound coming in.
// - an odd floor (under the margin: nothing played yet; over 60 ms) is 25 ms, as always. a floor measured on calls well
//   over the size asked (a device that kept its own, a bluetooth headset in its call mode) is kept up to 250 ms
// - the floor of the calls that played never comes when the output asks too far ahead for it (the first one is 4 ms,
//   before any call; or the io size grew since): silent half a second on calls well over the size asked, the silent
//   calls' own floor, if it is over: 2 ms, nothing played yet or the calls grew since; a clear 10 ms at the size it
//   last played, past any jitter of a call's timing
// at the size asked nothing here acts but the 25 ms of 0.7.0
inline double ioFloor(double floor, double idleFloor, double asked, double played, double idle, bool waited) {
    bool bigPlayed = asked > 0 && played > 1.5 * asked, bigIdle = asked > 0 && idle > 1.5 * asked;
    if (floor < 0.004 || floor > (bigPlayed ? 0.25 : 0.06)) floor = 0.025;
    double over = played == 0 || idle > 1.5 * played ? 0.002 : 0.010;
    if (bigIdle && waited && idleFloor > floor + over && idleFloor < 0.25) floor = idleFloor;
    return floor;
}

// renderer.mm presented handler: which presents are samples of the picture's delay for the sound. glassGap: seconds
// since the present before it that reached the glass (0: none before). wait: seconds from the frame's content (or its
// arrival) to when it was handed, less even out's level (delay on purpose, the figure takes it off too). left out:
// - the first present back after the window was hidden or covered: on a still game its "delay" is that picture's age
// - a frame meyra held back over half a second (frame generation waiting through a pause: 1.5 s seen). the next frame
//   is on time again, so its wait is no delay the sound should follow
static constexpr double kGlassGap = 0.150, kHeldBack = 0.5;
inline bool heldBack(double wait) { return wait >= kHeldBack; }
inline bool delaySample(double glassGap, double wait) { return glassGap < kGlassGap && !heldBack(wait); }

// --self-test: prints each case, returns how many failed. invented names and ids only
inline int selfTest() {
    int bad = 0;
    auto check = [&](const char *what, bool ok) { printf("%s audio out: %s\n", ok ? "ok  " : "FAIL", what); bad += !ok; };
    const std::vector<Out> l = {
        {"Alex\xe2\x80\x99s Desk Speakers", "AppleUSBAudioEngine:Acme:Desk Speakers:1a2b3c4d:1", "usb", 2, 48000},
        {"Studio Monitors", "TestMonitorDevice", "built-in", 2, 44100},
        {"Pat\xe2\x80\x99s Headphones", "0A-1B-2C-3D-4E-5F:output", "bluetooth", 2, 48000},
        {"Alex\xe2\x80\x99s Desk Speakers", "AppleUSBAudioEngine:Acme:Desk Speakers:1a2b3c4e:1", "usb", 2, 48000}, // a second alike unit
        {"Octo Interface", "TestOctoDevice", "usb", 8, 96000},
    };
    check("empty is automatic", pick(l, "").state == kAuto && pick(l, "").index == -1);
    bool each = true;
    for (size_t i = 0; i < l.size(); i++) { Pick p = pick(l, l[i].uid); each = each && p.state == kChosen && p.index == (int)i; }
    check("each uid picks its own device, the alike unit not taken for the other", each);
    std::vector<Out> less = {l[1], l[2]};
    check("a chosen device that is gone: automatic plays, the choice is kept", pick(less, l[0].uid).state == kGone && pick(less, l[0].uid).index == -1);
    std::vector<Out> back = {l[1], l[2], l[0]};
    check("listed again: chosen again, at its new place", pick(back, l[0].uid).state == kChosen && pick(back, l[0].uid).index == 2);
    check("no prefix match: a cut uid is not a device", pick(l, "AppleUSBAudioEngine:Acme:Desk Speakers").state == kGone);
    auto rows = menuRows(l, l[2].uid);
    bool r1 = rows.size() == l.size() + 2 && rows[0].cmd == "audioout:" && !rows[0].on && rows[1].sep && rows[4].on && rows[4].cmd == "audioout:0A-1B-2C-3D-4E-5F:output";
    int ons = 0; for (auto &r : rows) ons += r.on;
    check("menu: automatic, a line, every device, the chosen one checked, its uid whole", r1 && ons == 1);
    rows = menuRows(l, "");
    check("menu on automatic: only automatic checked", rows[0].on && [&] { for (size_t i = 1; i < rows.size(); i++) if (rows[i].on) return false; return true; }());
    rows = menuRows(less, l[0].uid);
    check("menu with the chosen one gone: listed last, checked, greyed", rows.back().title == "Chosen Output (Not Connected)" && rows.back().on && !rows.back().enabled && !rows[0].on);
    rows = menuRows(l, "");
    check("two devices with the same name: the second gets \" 2\", no uid in any title",
          rows[2].title == l[0].name && rows[5].title == l[0].name + " 2" && [&] { for (auto &r : rows) if (r.title.find("Acme") != std::string::npos || r.title.find("0A-1B") != std::string::npos) return false; return true; }());
    check("three alike: 1, 2, 3", titles({{"Box", "a", "usb"}, {"Other", "b", "usb"}, {"Box", "c", "usb"}, {"Box", "d", "usb"}}) == std::vector<std::string>({"Box", "Other", "Box 2", "Box 3"}));
    {
        Retry r;
        bool ok = due(r, 7, 0);                          // never failed: now
        failed(r, 7, 100);
        ok = ok && !due(r, 7, 101) && due(r, 7, 102);    // 2 s
        failed(r, 7, 102);
        ok = ok && !due(r, 7, 105) && due(r, 7, 106);    // 4 s
        failed(r, 7, 106);
        ok = ok && !due(r, 7, 113) && due(r, 7, 114);    // 8 s
        failed(r, 7, 114);
        ok = ok && !due(r, 7, 143) && due(r, 7, 144);    // then 30 s
        failed(r, 7, 144);
        ok = ok && !due(r, 7, 173) && due(r, 7, 174);    // and 30 s on
        ok = ok && due(r, 9, 145);                       // a new object id (reconnected): at once
        failed(r, 9, 145);
        ok = ok && r.fails == 1 && !due(r, 9, 146) && due(r, 9, 147); // and from the start of the back-off
        check("retry: 2, 4, 8, then every 30 s; a new device id at once and from the start", ok);
    }
    check("gain at 1 is exactly 1", gain(1, false) == 1.0f);
    check("gain muted is 0, at any place", gain(1, true) == 0 && gain(0.5f, true) == 0);
    bool mono = true;
    for (int i = 1; i <= 20; i++) mono = mono && gain(i / 20.f, false) > gain((i - 1) / 20.f, false);
    check("gain rises with every step", mono && gain(0, false) == 0);
    check("gain at 50 % is about -18 db", fabs(20 * log10(gain(0.5f, false)) + 18.06) < 0.1);
    float v = 1;
    for (int i = 0; i < 20; i++) v = step(v, -1);
    bool zero = v == 0;
    for (int i = 0; i < 20; i++) v = step(v, +1);
    check("20 down reach 0, 20 up are exactly 1 again", zero && v == 1.0f);
    check("ends hold: up at 1, down at 0", step(1, +1) == 1.0f && step(0, -1) == 0.0f);
    check("an off-grid value snaps on its first step", step(0.33f, +1) == 0.4f && step(0.33f, -1) == 0.3f);
    check("out of range and not a number clamp", step(7, -1) == 0.95f && gain(-1, false) == 0 && gain(NAN, false) == 1.0f);
    check("percent", percent(0.35f) == 35 && percent(1) == 100);
    check("level line", bar(0.4f, false).find(" 40 %") != std::string::npos && bar(0.4f, true).find("muted (40 %)") != std::string::npos);
    check("map: stereo device 0 1", stereoMap(2, 1, 2) == std::vector<int>({0, 1}));
    check("map: 8 channels, speakers on 3 and 4", stereoMap(8, 3, 4) == std::vector<int>({-1, -1, 0, 1, -1, -1, -1, -1}));
    check("map: a pair out of range takes the first two", stereoMap(4, 0, 9) == std::vector<int>({0, 1, -1, -1}) && stereoMap(4, 2, 2) == std::vector<int>({0, 1, -1, -1}));
    {
        // off: the 0.7.0 line exactly, over a series with a step, a still second and a held picture's age
        const double fig[] = {0.040, 0.041, 0.108, 0.108, 0.107, 0.040, 7.4, 0.040, 0.048, 0.033};
        double a = 0, b = 0;
        bool same = true;
        FollowState st;
        for (double f : fig) {
            a = a > 0 ? a + (f - a) * 0.5 : f;
            b = follow(b, f, false, f < 1, false, st);
            same = same && a == b;
        }
        check("follow off: halfway each second, bit for bit as before, a still second taken too", same);
        auto on1 = [](double cur, double f, bool real, bool even) { FollowState t; return follow(cur, f, true, real, even, t); };
        check("follow on: the first figure is taken as it is", on1(0, 0.04, true, false) == 0.04);
        check("follow on: a second without a new game frame keeps the aim", on1(0.08, 7.4, false, false) == 0.08 && on1(0.08, 0.2, false, true) == 0.08);
        check("follow on: 12 ms off is taken at once", on1(0.040, 0.052, true, false) == 0.052 && on1(0.108, 0.040, true, false) == 0.040);
        check("follow on: 8 ms off goes halfway", fabs(on1(0.040, 0.048, true, false) - 0.044) < 1e-12);
        check("follow on, even out acting: halfway also past 10 ms", fabs(on1(0.040, 0.108, true, true) - 0.074) < 1e-12);
        check("follow on: a figure past 0.5 s goes halfway, as off", fabs(on1(0.080, 1.52, true, false) - 0.80) < 1e-12 && on1(0.080, 0.5, true, false) == 0.5);
        // a series through follow, on and off side by side: aim moves past 5 ms (each a fade and re-seek) and the most
        struct Run { int moves = 0; double top = 0, last = 0, off = 0; bool same = true; }; // off: aim in force past 5 ms from that second's picture, s*s
        auto run = [](const std::vector<double> &figs, const std::vector<bool> &real) {
            Run r[2];
            for (int o = 0; o < 2; o++) {
                FollowState t; double c = 0, x = 0; FollowState u;
                for (size_t i = 0; i < figs.size(); i++) {
                    r[o].off += std::max(0.0, fabs((c > 0 ? c : figs[i]) - figs[i]) - 0.005);
                    double n = follow(c, figs[i], o == 1, i < real.size() ? real[i] : true, false, t);
                    r[o].moves += c > 0 && fabs(n - c) > 0.005; c = n; r[o].top = std::max(r[o].top, c);
                    x = follow(x, figs[i], false, true, false, u); r[o].same = r[o].same && x == c;
                }
                r[o].last = c;
            }
            return std::pair<Run, Run>(r[0], r[1]);
        };
        std::vector<double> step = {0.040, 0.040, 0.074, 0.108, 0.108, 0.108}, flip, flip25, spike, alt, ramp, still;
        std::vector<bool> stillReal;
        for (int i = 0; i < 85; i++) { flip.push_back(i % 2 ? 0.052 : 0.040); flip25.push_back(i % 2 ? 0.065 : 0.040); }
        for (int i = 0; i < 40; i++) spike.push_back(i == 20 ? 0.180 : 0.080);
        for (int i = 0; i < 120; i++) { int ph = i % 6; alt.push_back(ph < 2 ? 0.040 : ph == 2 ? 0.0575 : ph < 5 ? 0.075 : 0.0575); } // 40 / 75 ms every 3 s, turning mid-second
        for (int i = 0; i < 60; i++) ramp.push_back(0.040 + 0.002 * i);
        for (int i = 0; i < 40; i++) { still.push_back(i == 20 ? 1.52 : 0.080); stillReal.push_back(true); }
        auto rs = run(step, {}), rf = run(flip, {}), rf25 = run(flip25, {}), rk = run(spike, {}), ra = run(alt, {}), rr = run(ramp, {}), rt = run(still, stillReal);
        check("follow on: a step in mid-second costs two jumps, then it stays", rs.second.moves == 2 && rs.second.last == 0.108);
        check("follow on: 40 / 52 ms taking turns each second costs at most 3 fades", rf.second.moves <= 3);
        check("follow on: 80 -> 180 ms for one second: up and back, at most 3 fades, off the picture at most 15 % more than off", rk.second.moves <= 3 && rk.second.off <= rk.first.off * 1.15);
        check("follow on: 40 / 65 ms taking turns each second: off the picture at most 40 % more than off", rf25.second.off <= rf25.first.off * 1.4);
        check("follow on: 40 / 75 ms every 3 s costs no more fades than off", ra.second.moves <= ra.first.moves);
        check("follow on: a ramp of 2 ms a second is bit for bit off", rr.second.same);
        check("follow on: one frame held back 1.52 s goes no higher than off, inside the sound buffer", rt.second.top == rt.first.top && rt.second.top < 1.0);
    }
    check("aim: at least the floor, at most 1.2 s", aim(0.002, 0.01) == 0.01 && aim(0.08, 0.01) == 0.08 && aim(14.8, 0.01) == kMost);
    check("delay sample: a present one refresh after the last on the glass, handed 80 ms after its content, counts", delaySample(0.0167, 0.080));
    check("delay sample: the first present ever counts", delaySample(0, 0.040));
    check("delay sample: the first present back after 0.6 s off the glass does not", !delaySample(0.6, 0.040) && !delaySample(40.3, 0.040));
    check("delay sample: a frame handed 0.55 s after its content does not, one at 0.2 s does", !delaySample(0.0167, 0.55) && delaySample(0.0167, 0.2));
    check("delay sample: rate 0, a real frame held back 1.52 s is left out, one handed 30 ms after it came is not", heldBack(1.52) && !heldBack(0.030));
    {
        check("cushion: off 0, then 60, 100, 150 ms; out of range is off", cushion(0) == 0 && cushion(1) == 0.060 && cushion(2) == 0.100 && cushion(3) == 0.150 && cushion(4) == 0 && cushion(-1) == 0);
        bool same = true;
        for (int i = -400; i <= 400; i++) { double d = i * 0.0001 + 1e-7; same = same && restartVote(d, 0) == (fabs(d) > 0.02); }
        check("cushion off: a packet counts toward starting the clock over past 20 ms either way, as before", same);
        check("cushion on: a late packet never counts, an early one past 20 ms does", !restartVote(0.24, 0.06) && !restartVote(0.021, 0.15) && restartVote(-0.021, 0.06) && !restartVote(-0.019, 0.06));
        LateRun r;
        double moved = 0;
        for (int k = 0; k < 40; k++) moved += lateMove(r, fmax(0, 0.240 - k * 1001.0 / 60000)); // the backlog of a 240 ms stall, in a burst
        check("late run: the backlog of a 240 ms stall does not move the clock", moved == 0);
        bool still = true;
        for (double gap : {0.008, 0.010, 0.012, 0.016}) for (double s : {0.240, 0.283, 0.400}) {
            r = LateRun(); moved = 0;
            for (int k = 0; k < 200; k++) moved += lateMove(r, fmax(0, s - k * (1001.0 / 60000 - gap))); // let in one per gap
            still = still && moved == 0;
        }
        check("late run: the backlog of a 240 to 400 ms stall let in 8 to 16 ms apart does not move it either", still);
        r = LateRun(); moved = 0;
        int at = -1;
        for (int k = 0; k < 40; k++) { double m = lateMove(r, k % 3 ? 0.041 : 0.040); if (m && at < 0) at = k; moved += m; }
        check("late run: packets 40 ms late for good move the clock by 40 ms, once, after kLateRun of them", at == kLateRun && fabs(moved - 0.040) < 1e-12);
        r = LateRun();
        for (int k = 0; k < kLateRun; k++) lateMove(r, 0.05);
        check("late run: one packet on time ends the run", lateMove(r, 0.004) == 0 && r.n == 0 && lateMove(r, 0.05) == 0 && r.n == 1);
        check("restart: half the cushion buffered past the aim", restartDepth(0.100) == 0.050);
        check("automatic: step 4, no fixed ms; 5 is off", cushionStep(4) == kCushionAuto && cushion(4) == 0 && cushionStep(5) == 0);
        check("automatic: a packet 30 ms late raises the target to 50 ms, 3 ms late does nothing, 400 ms late stops at the cap",
              fabs(autoRaise(kAutoLeast, 0.030) - 0.050) < 1e-12 && autoRaise(kAutoLeast, 0.003) == kAutoLeast && autoRaise(kAutoLeast, 0.4) == kAutoCap &&
              autoRaise(0.120, 0.030) == 0.120);
        {
            AutoHold h;
            double t = autoRaise(kAutoLeast, 0.100), most = 0; // 120 ms
            t = autoFall(h, 0.100, t);
            bool held = true, slow = true;
            for (int s = 1; s < kAutoHold; s++) { double n = autoFall(h, 0, t); held = held && n == t; t = n; }
            int back = 0;
            for (int s = 0; s < 400 && t > kAutoLeast; s++, back++) { double n = autoFall(h, 0, t); slow = slow && t - n <= kAutoDown + 1e-12; most = fmax(most, t - n); t = n; }
            check("automatic: a 100 ms stall holds 120 ms for the hold, then falls 1 ms a second to 10 ms, no faster", held && slow && t == kAutoLeast && back >= 110 && back <= 111 && most > 0);
            check("automatic: never under 10 ms", autoFall(h, 0, 0) == kAutoLeast);
        }
        check("automatic: the depth moves 1 ms a second of sound toward the target, either way, and stops on it",
              fabs(autoStep(0.010, 0.050, 1.0) - 0.011) < 1e-12 && fabs(autoStep(0.050, 0.010, 1.0) - 0.049) < 1e-12 && autoStep(0.0499, 0.050, 1.0) == 0.050);
        check("automatic: picks up where it stopped, or at the cap's place if that is further on", resumeAt(1000, 900) == 1000 && resumeAt(800, 900) == 900);
        check("automatic: after a re-seek it starts at the depth, or where it played to if that is further on; silent while even the least depth would play it again",
              restartAt(900, -1, 1100, 700) == 900 && restartAt(900, 1000, 1100, 700) == 1000 && !restartWaits(900, 1000, 1100, 500) && !restartWaits(900, -1, 1100, 500) &&
              restartWaits(900, 1200, 1100, 500) && !restartWaits(900, 800, 1100, 500));
        check("automatic: a move longer than the wait plays the difference again from the least depth, as the fixed steps do",
              !restartWaits(900, 1700, 1100, 500) && restartAt(900, 1700, 1100, 700) == 1100);
        check("start floor: at the size asked only 0.7.0's 25 ms for an odd floor, whatever the silent calls say",
              ioFloor(0.015, 0.030, 128, 128, 128, true) == 0.015 && ioFloor(0.004, 0.015, 128, 0, 128, true) == 0.004 &&
              ioFloor(0.003, 0.015, 128, 0, 128, true) == 0.025 && ioFloor(0.075, 0.015, 128, 128, 128, true) == 0.025 &&
              ioFloor(0.015, 0.030, 0, 512, 512, true) == 0.015);
        check("start floor: nothing played on 512 frame calls: after half a second silent the silent calls' floor, not before",
              ioFloor(0.004, 0.0275, 128, 0, 512, true) == 0.0275 && ioFloor(0.004, 0.0275, 128, 0, 512, false) == 0.004);
        check("start floor: at the size it last played, a jitter of 3 ms changes nothing, a move of 15 ms does; calls that grew go on 2 ms",
              ioFloor(0.030, 0.033, 128, 512, 512, true) == 0.030 && ioFloor(0.030, 0.045, 128, 512, 512, true) == 0.045 &&
              ioFloor(0.030, 0.050, 128, 512, 1024, true) == 0.050 && ioFloor(0.030, 0.033, 128, 512, 1024, true) == 0.033);
        check("start floor: once 1536 frame calls play, the next second keeps their 75 ms floor (25 ms would stop it again); past 250 ms is odd",
              ioFloor(0.075, 0.075, 128, 1536, 1536, false) == 0.075 && ioFloor(0.30, 0.30, 128, 1536, 1536, true) == 0.025 &&
              ioFloor(0.025, 0.30, 128, 0, 1536, true) == 0.025);
        check("automatic: when the aim went on past where it played to, it starts as deep as the target, never back over what was played",
              restartAt(900, 800, 1100, 700) == 800 && restartAt(900, 600, 1100, 700) == 700);
        // the floor 15 ms. bluetooth (the sound already behind: the aim under the floor) pays the whole cushion; a wired
        // output under a picture 90 ms behind pays nothing at 60 ms, 25 ms at 100
        check("cushion as the least delay: on the floor it adds in full, under a later picture it is free up to that picture",
              aim(-0.078, 0.015 + cushion(1)) == 0.015 + 0.060 && aim(0.090, 0.015 + cushion(1)) == 0.090 && fabs(aim(0.090, 0.015 + cushion(2)) - 0.115) < 1e-12);
    }
    return bad;
}

}
