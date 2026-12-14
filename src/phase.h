// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
//
// ratePhase (experimental, off: 0.7.0): line up with the screen's refresh. plain c++ on seconds, no clock read, so
// --self-test walks it over drifting screens.
// when one output slot spans k >= 2 refreshes (60 fps on a 120 hz screen, fixed 30 on 60), a hand-over just before a
// refresh lands on that refresh or the next by a fraction of a ms of jitter, and while slots and screen drift apart
// it passes through that band every few seconds: 300-450 uneven frames a minute in the simulator. a hand-over closer
// than kLead to the next refresh waits until just after it, and so lands a whole refresh later than it would have (8.3
// ms at 120 hz). at one slot a refresh there is no clear place to wait for
// (the next slot is due there) and it did nothing in the simulator, so it acts only at whole k >= 2.
// the idea, a delay chosen against the refresh so the screen's samples stay off the half steps, is metalgoose's
// (github.com/Stallion77RepoOfficial/MetalGoose, gpl-3.0). this hold is meyra's own, none of its code
#pragma once
#include <algorithm>
#include <cmath>
#include <cstdio>

namespace phase {

// 4 ms. the band has to cover where the compositor takes a frame before its refresh (the latch), the gpu (p99 1.8 ms)
// and the hand-over's usual lateness (p90 0.13 ms). the latch is not measured: the 100 hz screen's recordings at 60 hz
// put it at about 1.3 ms or under, nothing is known at 120 hz. simulated at 120 hz, uneven steps a minute with the
// latch at 0.4 / 0.8 / 1.2 / 1.6 / 2.0 / 2.5 ms: lead 3 gives 37 / 37 / 38 / 81 / 169 / 291, lead 4 35 / 37 / 40 / 41 /
// 35 / 46 (off about 300). 3 falls off a cliff past a 1.2 ms latch, 4 holds to 2.5. the price: +2.3 ms delay against
// +1.3. -ratePhaseLead MS tries another on a screen
static const double kLead = 0.004;
// a held one goes this long after the refresh: the render thread's early wake (0.3 ms) still lands it after the refresh
static const double kPast = 0.0005;

// k when slots spacing apart sit on every k-th refresh of period P, within 1 % (0.6 % off still gained 4x in the
// simulator, 1.5 % 2.5x, 3 % 1.5x), else 0
inline int whole(double spacing, double P) {
    if (!(P > 0) || !(spacing > 0)) return 0;
    double r = spacing / P; int k = (int)std::lround(r);
    return k >= 2 && std::fabs(r - k) < 0.01 * k ? k : 0;
}
// the gate over a ring of the last 8 slot spacings (n: how many were ever put in): their median, so a times mode's
// longer gap after a dropped game frame does not close it. none before 8
inline int wholeOf(const float *ring, int n, double P) {
    if (n < 8) return 0;
    float g[8]; std::copy(ring, ring + 8, g);
    std::nth_element(g, g + 4, g + 8);
    return whole(g[4], P);
}
// where a slot would have gone up without the wait. give way (a made frame a quarter refresh late goes) and the drain
// (the call late) judge by this: the wait is ours, on purpose, not lateness
inline double unheld(double now, double wait, double T) { return std::fmax(now - wait, T); }
// where a slot is weighed: where it is planned to go up (its due, or the cap), not where the thread woke. a wake a
// little late must not flip the choice at the band's edge; a wake over 0.5 ms late is a real late slot and counts
inline double weighAt(double now, double T, double capAt) {
    double plan = std::fmax(T, capAt);
    return now > plan + 0.0005 ? now : plan;
}
// the wait to book for a slot weighed at at and held until until, gone up at now: never past until. a stall after the
// release is lateness, not wait (the late stat, give way, the drain and the frame log see it)
inline double booked(double now, double at, double until) { return until > 0 ? std::fmax(0, std::fmin(now, until) - at) : 0; }
// how long a hand-over at H waits: the refreshes at at + n P. 0 when the next one is kLead away or more, else until
// kPast after it
inline double hold(double H, double at, double P, double lead = kLead) {
    if (!(P > 0) || !(at > 0)) return 0;
    double v = at + std::ceil((H - at) / P) * P; // the next refresh, at or after H
    return v - H < lead ? v + kPast - H : 0;
}

// --self-test: prints each case, returns how many failed
inline int selfTest() {
    int bad = 0;
    auto check = [&](const char *what, bool ok) { printf("%s line up: %s\n", ok ? "ok  " : "FAIL", what); bad += !ok; };
    const double P = 1 / 120.0;
    check("2, 3, 4 refreshes a slot act, 59.94 on 120.000 too", whole(2 * P, P) == 2 && whole(3 * P, P) == 3 && whole(4 * P, P) == 4 && whole(1 / 59.94, P) == 2);
    check("idle: one a refresh, 60 on 100, 1.5 % off 2:1", !whole(P, P) && !whole(1 / 60.0, 1 / 99.85) && !whole(2.03 * P, P) && !whole(0, P) && !whole(P, 0));
    float two[8] = {2, 2, 4, 2, 2, 2, 2, 2}, one[8] = {1, 1, 2, 1, 1, 1, 1, 1};
    for (float &g : two) g *= (float)P;
    for (float &g : one) g *= (float)P;
    check("the gate over 8 spacings: a dropped game frame's double gap keeps k 2, one a refresh stays idle, none before 8",
          wholeOf(two, 8, P) == 2 && wholeOf(two, 50, P) == 2 && !wholeOf(one, 8, P) && !wholeOf(two, 7, P));
    check("give way and the drain: a made frame that waited 4.5 ms at 120 hz is on time (a quarter refresh is 2.1 ms)",
          unheld(1.0045, 0.0045, 1.0) - 1.0 < 0.25 * P && unheld(1.0045, 0, 1.0) - 1.0 > 0.25 * P);
    check("not near a refresh: no wait", hold(0.0, -1, P) == 0 && hold(1.0 + 0.004, 1.0, P) == 0 && hold(1.0 + P - kLead - 0.0001, 1.0, P) == 0);
    check("just inside the band: to 0.5 ms after the refresh", std::fabs(hold(1.0 + P - kLead + 0.0001, 1.0, P) - (kLead - 0.0001 + kPast)) < 1e-9);
    check("weighed where planned: a wake 0.3 ms late or early keeps the plan, 2 ms late counts",
          weighAt(1.0003, 1.0, 0) == 1.0 && weighAt(0.9997, 1.0, 0) == 1.0 && weighAt(1.002, 1.0, 0) == 1.002 && weighAt(1.0, 1.0, 1.001) == 1.001);
    check("the wait booked stops at the release: a 10 ms stall after it is late, not wait",
          std::fabs(booked(1.0135, 1.0, 1.0035) - 0.0035) < 1e-12 && std::fabs(booked(1.002, 1.0, 1.0035) - 0.002) < 1e-12 && booked(1.01, 1.0, 0) == 0);
    check("2 ms before a refresh: to 0.5 ms after it", std::fabs(hold(1.0 + P - 0.002, 1.0, P) - 0.0025) < 1e-9);
    check("on the refresh: to 0.5 ms after it", std::fabs(hold(1.0 + 3 * P, 1.0, P) - kPast) < 1e-9);
    // drift through the latch: slots k refreshes apart, 0.1 % slower or faster than the screen, over two passes. the
    // wait is chosen on the planned hand-over, the call then lands up to 0.3 ms either side of it. without the hold
    // that jitter flips hand-overs near the latch between refreshes (steps of k - 1 and k + 1 in a burst); with it
    // every step is k but one a pass, k + 1 when slower, k - 1 when faster, and no wait is longer than kLead + kPast
    for (int k = 2; k <= 4; k++)
        for (int dir = -1; dir <= 1; dir += 2) {
            double sp = k * P * (1 + dir * 0.001), at = 10.0, H0 = at + 0.004;
            int n = (int)(2 * P / (k * P * 0.001)), off = 0, offRaw = 0; long last = 0, lastRaw = 0; double worst = 0;
            for (int i = 0; i < n; i++) {
                double H = H0 + i * sp, j = (i % 3 - 1) * 0.0003; // planned, and the call's jitter -0.3, 0, +0.3 ms
                double w = hold(H, at, P), lat = 0.0008; // a refresh takes what came lat before it
                long r = (long)std::ceil((H + w + j + lat - at) / P), rr = (long)std::ceil((H + j + lat - at) / P);
                if (i && r - last != k) off++;
                if (i && rr - lastRaw != k) offRaw++;
                last = r; lastRaw = rr; worst = std::fmax(worst, w);
            }
            char what[128];
            snprintf(what, sizeof what, "k %d, %s: two wraps through the latch, %d uneven steps (without the hold %d), longest wait %.2f ms", k, dir > 0 ? "slower" : "faster", off, offRaw, worst * 1000);
            check(what, off == 2 && offRaw > 2 * off && worst <= kLead + kPast + 1e-9);
        }
    return bad;
}

} // namespace phase
