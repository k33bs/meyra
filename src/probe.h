// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
//
// the probe (-probe 1, hidden, for tests): meyra films its own window through screencapturekit at 160x90 and counts
// what the window server really put together. the window server's view, not the panel's: tearing, scan-out and the
// panel's own refresh are not in it. the counting below is plain c++, so --self-test can feed it made-up timings.
// the capture itself is in probe.mm. method after macframegen's own-window probe, see THIRD_PARTY_NOTICES.md
#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

namespace probe {

void start(void *window);                 // the NSWindow. one attempt (one retry if the window is not listed yet), lines in the log
void stop();
void second(double refresh);              // the line a second, while it runs. refresh: the screen's
void rule(double from, double unit, double tolMs); // render thread, with -probe only: the renderer's gap rule from host time from on
struct Sample { double t = 0; int status = 0; bool same = false; }; // t: when the window server showed it, host seconds. same: picture as the update before
struct Rule { double from = 0, unit = 0, tol = 0; };                 // the renderer's "uneven" rule: whole numbers of unit (s) are even, give or take tol ms
std::vector<Sample> updates();            // with -frameLog: every update so far, for the join at quit
bool flagOn(const char *v);               // what -probe's value means: 1, yes, true, on (no, 0, off, absent: off)

// the window server's word on a sample: sck's SCFrameStatus numbers
enum { kComplete = 0, kIdle = 1, kBlank = 2, kSuspended = 3, kStarted = 4, kStopped = 5 };

// sck's display time is a mach absolute time, in ticks: 125/3 ns a tick on apple silicon, not 1. seconds on the clock
// CACurrentMediaTime reads
inline double ticksToSec(uint64_t ticks, uint32_t numer, uint32_t denom) { return denom ? (double)ticks * numer / denom / 1e9 : 0; }

// update: a complete (or started) sample, the window was put together again. that is not new content: a picture
// presented again counts too, hence fresh / same by the picture test. gaps by the renderer's rule (a whole number of
// units, give or take tol ms, is even), once over updates and once over fresh pictures. steps: update spacing in
// screen refreshes, [0] more than a quarter refresh off a whole number. over 0.5 s is a pause, not a gap
struct Count {
    int updates = 0, fresh = 0, same = 0, idle = 0, blank = 0, suspended = 0, stopped = 0;
    int gapN = 0, gapBad = 0; double gapMax = 0;
    int freshN = 0, freshBad = 0; double freshMax = 0;
    double sum = 0, sum2 = 0;
    int steps[5] = {};
    double mean() const { return gapN ? sum / gapN : 0; }
    double sd() const { if (gapN < 2) return 0; double m = mean(), v = sum2 / gapN - m * m; return v > 0 ? std::sqrt(v) : 0; }
};
struct Carry { double lastUpdate = 0, lastFresh = 0; }; // from one second to the next

inline bool uneven(double gapMs, double unitMs, double tolMs) {
    double steps = std::fmax(1, std::round(gapMs / unitMs));
    return std::fabs(gapMs - steps * unitMs) > tolMs;
}

// the rule in force at host time t (rules sorted by from). none yet: unit 0, nothing counted as uneven
inline Rule ruleAt(const std::vector<Rule> &rules, double t) {
    Rule r;
    for (const Rule &x : rules) { if (x.from > t) break; r = x; }
    return r;
}

// each gap by the rule in force when the later update was shown, as the renderer does it per frame
inline Count count(const std::vector<Sample> &s, Carry &c, const std::vector<Rule> &rules, double refresh) {
    Count k;
    for (const Sample &x : s) {
        if (x.status == kIdle) { k.idle++; continue; }
        if (x.status == kBlank) { k.blank++; continue; }
        if (x.status == kSuspended) { k.suspended++; continue; }
        if (x.status == kStopped) { k.stopped++; c = Carry(); continue; }
        if (x.status != kComplete && x.status != kStarted) continue;
        if (x.status == kStarted) c = Carry(); // a new stream: no gap back to the old one
        k.updates++;
        Rule ru = ruleAt(rules, x.t);
        double unit = ru.unit, tolMs = ru.tol;
        double g = (x.t - c.lastUpdate) * 1000;
        if (c.lastUpdate > 0 && g > 0 && g < 500) {
            k.gapN++; k.sum += g; k.sum2 += g * g;
            if (unit > 0 && uneven(g, unit * 1000, tolMs)) k.gapBad++;
            if (g > k.gapMax) k.gapMax = g;
            if (refresh > 0) {
                double r = g / (refresh * 1000), n = std::round(r);
                if (n < 1 || std::fabs(r - n) > 0.25) k.steps[0]++;
                else k.steps[n >= 4 ? 4 : (int)n]++;
            }
        }
        c.lastUpdate = x.t;
        if (x.same && x.status == kComplete) { k.same++; continue; }
        k.fresh++;
        double f = (x.t - c.lastFresh) * 1000;
        if (c.lastFresh > 0 && f > 0 && f < 500) {
            k.freshN++;
            if (unit > 0 && uneven(f, unit * 1000, tolMs)) k.freshBad++;
            if (f > k.freshMax) k.freshMax = f;
        }
        c.lastFresh = x.t;
    }
    return k;
}
inline Count count(const std::vector<Sample> &s, Carry &c, double unit, double tolMs, double refresh) { return count(s, c, {{0, unit, tolMs}}, refresh); }

// lateMs: the longest a sample waited from the window server's time to our handler. near queue depth (8) refreshes,
// sck likely dropped samples, which read as refreshes the window server skipped
inline std::string line(const Count &k, int noInfo, double lateMs) {
    char b[640];
    snprintf(b, sizeof b, "probe: %d updates (%d new, %d same) | uneven %d of %d, new pictures %d of %d, longest %.1f ms, new %.1f ms | "
             "spacing %.2f avg %.2f sd ms | refreshes 1:%d 2:%d 3:%d 4+:%d off grid %d | idle %d blank %d paused %d | handler late %.1f max ms%s",
             k.updates, k.fresh, k.same, k.gapBad, k.gapN, k.freshBad, k.freshN, k.gapMax, k.freshMax, k.mean(), k.sd(),
             k.steps[1], k.steps[2], k.steps[3], k.steps[4], k.steps[0], k.idle, k.blank, k.suspended, lateMs, noInfo ? (" | no info " + std::to_string(noInfo)).c_str() : "");
    return b;
}

// two 160x90 luma planes are the same picture when at most kOver samples are more than kBand levels apart (the band
// of the tolerant repeat test in cadence.h. one small thing changed still counts as new)
static const int kBand = 3, kOver = 2;
inline bool samePicture(const uint8_t *a, const uint8_t *b, int w, int h, size_t strideA, size_t strideB) {
    int over = 0;
    for (int y = 0; y < h; y++) {
        const uint8_t *pa = a + y * strideA, *pb = b + y * strideB;
        for (int x = 0; x < w; x++) if (std::abs(pa[x] - pb[x]) > kBand && ++over > kOver) return false;
    }
    return true;
}

// sck's error codes (SCError.h) as one log line. the probe never asks for permission and never tries again
inline std::string why(long code, bool stopped) {
    const char *w = code == -3801 ? "macos refused the capture (not allowed)" : code == -3802 ? "it failed to start" : code == -3803 ? "an entitlement is missing"
                  : code == -3817 ? "stopped by the user" : code == -3821 ? "stopped by the system" : nullptr;
    char b[200];
    if (w) snprintf(b, sizeof b, "probe: %s%s (%ld). off for this run, it never asks for permission", stopped && code != -3817 && code != -3821 ? "stopped: " : "", w, code);
    else snprintf(b, sizeof b, "probe: %serror %ld. off for this run, it never asks for permission", stopped ? "stopped, " : "", code);
    return b;
}

// the frame log at quit: which update showed each drawn frame. presented: per row, s (0 none); repeat: the row shows
// the same picture as the row before; up: updates in the same seconds, sorted.
// the nearest update only tells the offset modulo the update spacing: a window server time a refresh after metal's
// looks like 0. so, over a stretch of rows: base = the median of (nearest update - presented) within 50 ms; each
// candidate base + k refreshes, k -2..2, matches rows one to one within half a refresh and scores matched rows plus
// rows whose repeat agrees with the update's same. refreshes with nothing presented and repeats line up only at the
// true k. the best k settles it when it beats every other k by 4 x the square root of the evidence (rows that are a
// repeat or land on a same update), at least 3: above what flags that do not go together score by chance.
// the offset can move during a run (a full screen toggle may change how the window server stamps), so this is done per
// window of about 2000 rows (shorter runs: three overlapping halves). windows that settle must agree within a
// quarter refresh, else the offset moved: no pick, the columns stay empty. no window settles: the whole run is tried
// once, and a pick from it says it could not be checked per window
struct Joined {
    std::vector<int> m;         // per row the update's index, -1 none
    double offset = 0;          // s, update - presented
    int pairs = 0, k = 0;       // rows the median came from; refreshes from the nearest update's offset
    int windows = 0, settled = 0; // windows tried, and how many settled the refresh
    int lead = 0, margin = 0;   // the weakest settled window (or the whole run): best k's lead over the next, the margin it beat
    bool known = false;         // the refresh is settled: the columns are each row's own update
    bool moved = false;         // settled windows disagree: the offset moved during the run, no pick
    double modulo = 0;          // not known, not moved: the smallest step to a k scoring as well (0: refresh unknown)
    double lo = 0, hi = 0;      // moved: the lowest and highest settled window offsets
};
inline size_t nearest(const std::vector<Sample> &up, double t) {
    size_t i = std::lower_bound(up.begin(), up.end(), t, [](const Sample &s, double v) { return s.t < v; }) - up.begin();
    if (i == up.size() || (i > 0 && t - up[i - 1].t < up[i].t - t)) i--;
    return i;
}
struct JoinPick { bool any = false, settled = false; double base = 0, offset = 0, modulo = 0; int k = 0, lead = 0, margin = 0, pairs = 0; };
struct Joiner {
    const std::vector<double> &pres; const std::vector<bool> &rep; const std::vector<Sample> &up; double refresh, half;
    std::vector<int> taken; int gen = 0; // taken[j] == gen: update j matched in this pass
    Joiner(const std::vector<double> &p, const std::vector<bool> &r, const std::vector<Sample> &u, double rf)
        : pres(p), rep(r), up(u), refresh(rf), half(rf > 0 ? rf / 2 : 0.004), taken(u.size(), 0) {}
    // rows: indices of shown rows, [a, b). m: where to put the matches (null: score only). ev: rows with evidence
    int pass(const std::vector<int> &rows, size_t a, size_t b, double off, std::vector<int> *m, int &ev) {
        gen++; ev = 0;
        int score = 0;
        for (size_t r = a; r < b; r++) {
            int i = rows[r];
            size_t j = nearest(up, pres[i] + off);
            if (taken[j] == gen || std::fabs(up[j].t - pres[i] - off) > half) continue;
            taken[j] = gen;
            if (m) (*m)[i] = (int)j;
            bool rp = i < (int)rep.size() && rep[i];
            score += 1 + (rp == up[j].same);
            ev += rp || up[j].same;
        }
        return score;
    }
    JoinPick pick(const std::vector<int> &rows, size_t a, size_t b) {
        JoinPick P;
        std::vector<double> d;
        for (size_t r = a; r < b; r++) { double p = pres[rows[r]], e = up[nearest(up, p)].t - p; if (std::fabs(e) < 0.05) d.push_back(e); }
        if (d.empty()) return P;
        std::nth_element(d.begin(), d.begin() + d.size() / 2, d.end());
        P.any = true; P.base = d[d.size() / 2]; P.pairs = (int)d.size();
        int kn = refresh > 0 ? 2 : 0, sc[5] = {}, ev[5] = {};
        for (int k = -kn; k <= kn; k++) sc[k + 2] = pass(rows, a, b, P.base + k * refresh, nullptr, ev[k + 2]);
        int best = 0;
        for (int k = -kn; k <= kn; k++) if (sc[k + 2] > sc[best + 2] || (sc[k + 2] == sc[best + 2] && std::abs(k) < std::abs(best))) best = k;
        P.k = best; P.offset = P.base + best * refresh;
        P.margin = std::max(3, (int)std::ceil(4 * std::sqrt((double)ev[best + 2])));
        int next = 0;
        bool tie = false;
        for (int k = -kn; k <= kn; k++) if (k != best) {
            next = std::max(next, sc[k + 2]);
            if (sc[k + 2] > sc[best + 2] - P.margin) { double mo = std::abs(k - best) * refresh; if (!tie || mo < P.modulo) P.modulo = mo; tie = true; }
        }
        P.lead = sc[best + 2] - next;
        P.settled = kn > 0 && !tie;
        return P;
    }
};
inline Joined join(const std::vector<double> &presented, const std::vector<bool> &repeat, const std::vector<Sample> &up, double refresh) {
    Joined J;
    J.m.assign(presented.size(), -1);
    if (up.empty()) return J;
    std::vector<int> rows;
    for (size_t i = 0; i < presented.size(); i++) if (presented[i] > 0) rows.push_back((int)i);
    if (rows.empty()) return J;
    Joiner jo(presented, repeat, up, refresh);
    size_t n = rows.size(), W = 2000;
    std::vector<std::pair<size_t, size_t>> win;
    if (n >= 2 * W) { for (size_t a = 0;; a += W / 2) { if (a + W >= n) { win.push_back({n - W, n}); break; } win.push_back({a, a + W}); } }
    else if (n >= 400) win = {{0, n / 2}, {n / 4, n * 3 / 4}, {n / 2, n}};
    else win = {{0, n}};
    J.windows = (int)win.size();
    std::vector<double> offs;
    int lead = 1 << 30, margin = 0;
    for (auto &w : win) {
        JoinPick P = jo.pick(rows, w.first, w.second);
        if (!P.settled) continue;
        offs.push_back(P.offset);
        if (P.lead - P.margin < lead - margin) { lead = P.lead; margin = P.margin; }
    }
    JoinPick all = jo.pick(rows, 0, n); // the whole run: the base for k, and the pick when no window settles
    if (!all.any) return J;
    J.pairs = all.pairs;
    J.settled = (int)offs.size();
    int ev;
    if (!offs.empty()) {
        std::sort(offs.begin(), offs.end());
        J.lo = offs.front(); J.hi = offs.back();
        if (refresh > 0 && J.hi - J.lo > refresh / 4) { J.moved = true; J.offset = offs[offs.size() / 2]; J.lead = lead; J.margin = margin; return J; }
        J.known = true; J.offset = offs[offs.size() / 2]; J.lead = lead; J.margin = margin;
    } else if (all.settled) { J.known = true; J.offset = all.offset; J.lead = all.lead; J.margin = all.margin; }
    else { J.offset = all.offset; J.modulo = all.modulo; J.lead = all.lead; J.margin = all.margin; }
    J.k = refresh > 0 ? (int)std::lround((J.offset - all.base) / refresh) : 0;
    jo.pass(rows, 0, n, J.offset, &J.m, ev);
    return J;
}

// --self-test: prints each case, returns how many failed. made-up timings only
inline int selfTest() {
    int bad = 0;
    auto check = [&](const char *w, bool ok) { printf("%s %s\n", ok ? "ok  " : "FAIL", w); bad += !ok; };
    auto run = [](double t0, double dt, int n, std::vector<int> skip, std::vector<int> same) {
        std::vector<Sample> v;
        for (int i = 0; i < n; i++) {
            if (std::find(skip.begin(), skip.end(), i) != skip.end()) continue;
            Sample s; s.t = t0 + i * dt; s.same = std::find(same.begin(), same.end(), i) != same.end(); v.push_back(s);
        }
        return v;
    };
    const double r60 = 1 / 60.0, r120 = 1 / 120.0;
    { Carry c; Count k = count(run(10, r60, 60, {}, {}), c, r60, 4.5, r60);
      check("probe: 60 on 60, 60 updates, 59 gaps of one refresh, none uneven", k.updates == 60 && k.fresh == 60 && k.gapN == 59 && k.steps[1] == 59 && k.gapBad == 0 && std::fabs(k.mean() - 16.667) < 0.01 && k.sd() < 0.01);
      Count k2 = count(run(11, r60, 60, {}, {}), c, r60, 4.5, r60);
      check("probe: the next second counts the gap across the boundary", k2.gapN == 60); }
    { Carry c; Count k = count(run(10, r60, 60, {30}, {}), c, r60, 4.5, r60);
      check("probe: a refresh with no update is a 2-refresh step, even by the renderer's rule", k.updates == 59 && k.steps[2] == 1 && k.steps[1] == 57 && k.gapBad == 0 && std::fabs(k.gapMax - 33.33) < 0.01); }
    { Carry c; Count k = count(run(10, 2 * r60, 30, {}, {}), c, 2 * r60, 4.5, r60);
      check("probe: 30 on 60, every step 2 refreshes, even", k.updates == 30 && k.steps[2] == 29 && k.gapBad == 0); }
    { Carry c; Count k = count(run(10, r60, 60, {}, {20}), c, r60, 4.5, r60);
      check("probe: one update with the same picture, 59 new, one 33 ms gap between new pictures", k.updates == 60 && k.fresh == 59 && k.same == 1 && k.freshN == 58 && std::fabs(k.freshMax - 33.33) < 0.01 && k.gapMax < 17); }
    { Carry c; std::vector<Sample> v = run(10, r60, 10, {}, {}); v[5].t += 0.006;
      Count k = count(v, c, r60, 4.5, r60);
      check("probe: an update 6 ms late, two uneven gaps, two off the refresh grid", k.gapBad == 2 && k.steps[0] == 2); }
    { Carry c; Count k = count(run(10, r60, 60, {}, {}), c, r60, 4.5, r120);
      check("probe: 60 on a 120 hz screen, steps of 2 refreshes", k.steps[2] == 59); }
    { Carry c; std::vector<Sample> v; for (int i = 0; i < 60; i++) { Sample s; s.t = 10 + i * r60; s.status = kIdle; v.push_back(s); }
      Count k = count(v, c, r60, 4.5, r60);
      check("probe: a still window, idle samples only, no updates, no gaps", k.updates == 0 && k.idle == 60 && k.gapN == 0); }
    { Carry c; std::vector<Sample> v = run(10, r60, 5, {}, {}); Sample st; st.t = 10.2; st.status = kStopped; v.push_back(st);
      Sample s0; s0.t = 10.3; s0.status = kStarted; v.push_back(s0); Sample s1; s1.t = 10.3 + r60; v.push_back(s1);
      Count k = count(v, c, r60, 4.5, r60);
      check("probe: stopped and started again, no gap across the restart", k.stopped == 1 && k.updates == 7 && k.gapN == 5 && k.gapMax < 17); }
    { Carry c; Count k = count(run(10, 0.6, 3, {}, {}), c, r60, 4.5, r60);
      check("probe: updates over 0.5 s apart are a pause, not gaps", k.updates == 3 && k.gapN == 0); }
    { Carry c; Count k = count(run(10, 0.020, 50, {}, {}), c, 0, 4.5, r120);
      check("probe: variable refresh, 50 fps on a 120 hz screen, off the grid, no unit so nothing uneven", k.steps[0] == 49 && k.gapBad == 0); }
    { uint8_t a[160 * 90], b[160 * 90], p[192 * 90];
      std::fill(a, a + sizeof a, 100); std::fill(b, b + sizeof b, 103); std::fill(p, p + sizeof p, 100);
      bool band = samePicture(a, b, 160, 90, 160, 160);
      std::fill(b, b + sizeof b, 104);
      bool past = !samePicture(a, b, 160, 90, 160, 160);
      std::copy(a, a + sizeof a, b); b[7] = 200; b[900] = 0;
      bool two = samePicture(a, b, 160, 90, 160, 160);
      b[5000] = 0;
      bool three = !samePicture(a, b, 160, 90, 160, 160);
      check("probe: picture test, 3 levels off is the same, 4 is new, 2 samples changed same, 3 new, padded rows", band && past && two && three && samePicture(a, p, 160, 90, 160, 192)); }
    check("probe: mach ticks to seconds, 125/3 (apple silicon) and 1/1", std::fabs(ticksToSec(24000000, 125, 3) - 1.0) < 1e-12 && std::fabs(ticksToSec(1500000000, 1, 1) - 1.5) < 1e-12 && ticksToSec(5, 1, 0) == 0);
    check("probe: error lines say off and never asking", why(-3801, false) == "probe: macos refused the capture (not allowed) (-3801). off for this run, it never asks for permission"
          && why(-3821, true) == "probe: stopped by the system (-3821). off for this run, it never asks for permission"
          && why(-3802, true) == "probe: stopped: it failed to start (-3802). off for this run, it never asks for permission"
          && why(-1, false) == "probe: error -1. off for this run, it never asks for permission");
    { std::vector<Sample> up = run(10.004, r60, 10, {4}, {6}); // the window server 4 ms after metal, one refresh it never showed
      std::vector<double> pres; for (int i = 0; i < 10; i++) pres.push_back(10 + i * r60);
      std::vector<bool> rep(10); rep[6] = true;
      pres[2] = 0; // a frame metal never showed
      Joined J = join(pres, rep, up, r60);
      std::vector<int> &m = J.m;
      check("probe: frame log join, offset 4 ms, the unshown row and the refresh with no update stay empty",
            std::fabs(J.offset - 0.004) < 1e-9 && J.pairs == 9 && m[0] == 0 && m[2] == -1 && m[4] == -1 && m[5] == 4 && m[6] >= 0 && up[m[6]].same && m[9] == 8);
      Joined J2 = join(pres, rep, {}, r60);
      check("probe: frame log join with no updates matches nothing", J2.m == std::vector<int>(10, -1) && J2.pairs == 0 && !J2.known); }
    // made-up runs of 600 refreshes: the window server a fixed offset after metal. every: a refresh with nothing
    // presented now and then (no row, no update), seven: every 7th picture the same as the one before (row a repeat,
    // update same). own: rows on their own update
    auto jt = [](double P, double offMs, int every, bool seven, int step, int &own, int &rows) {
        std::vector<double> pres; std::vector<bool> rep; std::vector<Sample> up;
        for (int i = 0; i < 600; i += step) {
            if (every && i % every == 3) continue;
            pres.push_back(10 + i * P); rep.push_back(seven && i % 7 == 0);
            Sample u; u.t = 10 + i * P + offMs / 1000; u.same = seven && i % 7 == 0; up.push_back(u);
        }
        Joined J = join(pres, rep, up, P);
        own = 0; rows = (int)pres.size();
        for (size_t i = 0; i < J.m.size(); i++) own += J.m[i] == (int)i;
        return J;
    };
    { bool ok = true; int own, rows;
      for (double o : {0.0, 4.0, 7.0, 10.0, 16.7, -10.0}) { Joined J = jt(r60, o, 0, true, 1, own, rows); ok &= J.known && std::fabs(J.offset * 1000 - o) < 0.01 && own == rows; }
      for (double o : {7.0, 8.3}) { Joined J = jt(r120, o, 0, true, 1, own, rows); ok &= J.known && std::fabs(J.offset * 1000 - o) < 0.01 && own == rows; }
      check("probe: frame log join past half a refresh (60 hz: 0, 4, 7, 10, 16.7, -10 ms; 120 hz: 7, 8.3), repeats pick the refresh, every row on its own update", ok); }
    { bool ok = true; int own, rows;
      for (double o : {10.0, 16.7}) { Joined J = jt(r60, o, 40, false, 1, own, rows); ok &= J.known && std::fabs(J.offset * 1000 - o) < 0.01 && own == rows; }
      check("probe: frame log join, a refresh left out every 40 and no repeats: the holes pick the refresh (10, 16.7 ms)", ok); }
    { int own, rows; Joined J = jt(r60, 10, 0, false, 1, own, rows);
      check("probe: frame log join with nothing to tell refreshes apart (10 ms): known only modulo one refresh (10 or -6.67 said as such)",
            !J.known && std::fabs(J.modulo * 1000 - 16.667) < 0.01 && (std::fabs(J.offset * 1000 + 6.667) < 0.01 || std::fabs(J.offset * 1000 - 10) < 0.01));
      Joined J2 = jt(r60, 10, 0, false, 2, own, rows);
      check("probe: frame log join at 30 on 60 with nothing to tell apart: modulo two refreshes", !J2.known && std::fabs(J2.modulo * 1000 - 33.333) < 0.01); }
    // the offset moving during the run, and repeats that do not go with "same": never a pick (review, second pass)
    auto jg = [](double P, int n, auto offMs, auto rep, auto same) {
        std::vector<double> pres; std::vector<bool> rp; std::vector<Sample> up;
        for (int i = 0; i < n; i++) {
            pres.push_back(10 + i * P); rp.push_back(rep(i));
            Sample u; u.t = 10 + i * P + offMs(i) / 1000; u.same = same(i); up.push_back(u);
        }
        return join(pres, rp, up, P);
    };
    auto seventh = [](int i) { return i % 7 == 0; };
    { Joined J = jg(r60, 3600, [](int i) { return 20.0 * i / 3600; }, seventh, seventh);
      check("probe: frame log join, offset drifting 0 -> 20 ms over a minute: moved, no pick, columns empty",
            !J.known && J.moved && std::count(J.m.begin(), J.m.end(), -1) == 3600); }
    { Joined J = jg(r60, 3600, [](int i) { return i < 1440 ? 2.0 : 18.7; }, seventh, seventh);
      check("probe: frame log join, offset 2 ms then 18.7 ms after 40 % of the run: moved, no pick", !J.known && J.moved); }
    { int picked = 0, runs = 0;
      for (int n : {600, 3600, 36000}) for (double p : {0.3, 0.5}) for (uint32_t seed = 1; seed <= (n == 36000 ? 2u : 6u); seed++) {
          std::vector<char> a(n), b(n);
          uint32_t x = seed * 2654435761u;
          auto rnd = [&x]() { x = x * 1664525u + 1013904223u; return (x >> 8) / 16777216.0; };
          for (int i = 0; i < n; i++) { a[i] = rnd() < p; b[i] = rnd() < p; }
          Joined J = jg(r60, n, [](int) { return 10.0; }, [&a](int i) { return (bool)a[i]; }, [&b](int i) { return (bool)b[i]; });
          picked += J.known; runs++;
      }
      char w[160]; snprintf(w, sizeof w, "probe: frame log join, repeats and same unrelated (30 and 50 %%, 600 / 3600 / 36000 rows): no pick in %d of %d runs", runs - picked, runs);
      check(w, picked == 0); }
    { Carry c; std::vector<Rule> rules = {{0, r60, 4.5}, {10.51, 2 * r60, 4.5}}; // the renderer's rule changes half way
      Count k = count(run(10, r60, 60, {}, {}), c, rules, r60);
      check("probe: the gap rule applies per update: 60 on 60, the unit doubles at 10.5 s, the 29 gaps after are uneven", k.gapN == 59 && k.gapBad == 29); }
    check("probe: -probe 1, YES, true, on on; 0, NO, off, empty, absent off", flagOn("1") && flagOn("YES") && flagOn("true") && flagOn("on") && !flagOn("0") && !flagOn("NO") && !flagOn("off") && !flagOn("") && !flagOn(nullptr));
    return bad;
}

} // namespace probe
