// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
//
// audio > output and the app's own volume: which device a stored uid means, the menu's rows, the volume steps and
// curve. plain strings and numbers, no apple types, so --self-test can walk it over devices that are not plugged in
#pragma once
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
    return bad;
}

}
