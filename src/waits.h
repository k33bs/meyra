// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
//
// presentStats (log where frames wait, off: as before): where a frame spends the time between the present call and
// the glass, so a hole on the screen can be put down to our side (the call came late, the command buffer waited or
// ran long) or to the system's (done on the gpu in time, shown late: the compositor held it or its drawables).
// plain c++ on host seconds, no clock read, so --self-test feeds it made up presents. waits.mm holds the lock and the
// platform readers (cpu, threads, the window list). the method, a present's gpu end set against its presented time
// and the most presents out at once, is from protium (github.com/0xLeathery/protium, gpl-3.0); the split by
// commit -> gpu start, the hole verdicts and all the code here are meyra's own
#pragma once
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

namespace waits {

// one second's figures. ms unless said
struct Second {
    int calls = 0, shown = 0, notShown = 0, lost = 0, asked = 0, got = 0, outMax = 0;
    static const int kN = 512;
    float c2s[kN]; int nC2s = 0;             // commit -> gpu start of the presenting command buffer
    float e2g[kN]; int nE2g = 0;             // gpu end -> glass, shown presents only
    double runMax = 0, heldMax = 0;          // gpu start -> end; the drawable held by us, acquired -> commit
    int gaps[4] = {};                        // glass to glass, in refreshes: 1, 2, 3, 4 or more
    int holes = 0, call = 0, gpu = 0, held = 0, missed = 0; // holes and what each was put down to
    int leftOut = 0;                         // gaps as large as a hole, made by a frame left out on purpose (a drain, give way)
};

// a hole: a glass gap of at least 1.75 times the usual spacing that is also over it by 0.9 refreshes or more (0.75
// with a frame missing by the calls, kMissingOver), so one
// frame not shown is a hole at 60 on 60, 59.94 on 100, 120 on 120 and 60 on 120 (at 75 and 144 hz only some are),
// while a slip of one refresh at 60 on 120 or 30 on 60 is not (at 59.94 on 100 it looks the same as a lost frame and
// is one), nor is steady spacing (2-refresh gaps at 59.94 on 100, 3:2 at 24 on 60).
// the 59.94-on-60 beat's dropped repeat, every 17 s or so, is one too. under half a second (longer: a pause, no signal
// or a covered window, counted nowhere, as the t line's gaps). a gap that big after a frame meyra left out on purpose
// (a drain of the display's queue, a made frame giving way) is counted apart and excuses only its own frame's time; a
// repeat the early schedule does not show again excuses its time without being counted. "the usual spacing" is the
// caller's unit, or at an output rate's times n and source rate the calls' own (Book::usual). what made a hole, by the
// present that ended it:
//   held: it was done on the gpu and still waited for the glass more than the usual wait + 1.5 refreshes
//   gpu:  it got done late, more of that between commit and gpu end than in how late the call came
//   call: it got done late because the call came late (render thread slow, no frame to show, a drawable wait)
static const double kHoleUnits = 1.75, kHoleOver = 0.9, kHeldOver = 1.5, kCallLate = 0.2; // kCallLate: of a frame time, a call later than that is a late call
static const double kGridSlack = 0.05; // of a refresh: timing noise allowed when counting refreshes held
// with a frame missing by the calls, a gap of 1.75 spacings needs only 0.75 of a refresh over the spacing: presents
// a little slower than the screen (3 in 33 ms on 100 hz, 11.1 apart) make 20 ms gaps on time too, and a lost one's 20
// is 8.9 over, under 0.9 of a refresh
static const double kMissingOver = 0.75;
inline bool holeGap(double gap, double unit, double P) { return gap >= kHoleUnits * unit && gap - unit >= kHoleOver * P; }
// the longest glass gap on time frames give on a grid of P: the spacing rounded up to whole refreshes, and on a grid
// finer than the frames one refresh more for a frame that just missed its latch (59.94 on 100 hz: 20, 20, 10 and now
// and then 10, 30, 10, nothing late). on a grid as coarse as the frames (60 on 60) a missed latch is a frame shown
// twice, a hole. longer, or any long gap with a frame missing before it, is a hole; and so is a long gap whose frame,
// done in time, went up two refreshes or more after the earliest it could have (finish(): the compositor held it)
inline double slipGap(double unit, double P) { return (std::ceil(unit / P - 0.02) + (P < 0.9 * unit ? 1 : 0)) * P; }
inline bool holeHeld(double gap, double unit, double P) { return gap > slipGap(unit, P) + 0.5 * P; }

class Book {
    // unit: the caller's frame time, what a frame left out on purpose excuses. usual: the presents' usual spacing, what
    // the hole rule judges by (see commit). keep: a present that only keeps a still picture up
    struct Rec { unsigned id = 0; double acquire = 0, commit = 0, unit = 0, usual = 0, ex = 0, period = 0, gs = 0, ge = 0, pt = 0, g0 = 0, prevCommit = 0;
                 bool gpuIn = false, glassIn = false, hole = false, big = false, keep = false, sure = false; long left = 0, quiet = 0; int gapAt = -1, leftCounted = 0; char why = 0; };
    static const int kRing = 64;
    Rec r_[kRing];
    unsigned next_ = 1;
    int out_ = 0;
    double lastGlass_ = 0, lastCommit_ = 0;
    bool lastKeep_ = false;                     // the last shown present only kept a still picture up
    long left_ = 0, lastLeft_ = 0;              // frames left out on purpose so far; as far as the last shown present had seen
    long quiet_ = 0, lastQuiet_ = 0;            // of those, the ones not counted in the line (a repeat not shown again)
    float step_[16] = {}; int stepN_ = 0;       // call to call, under half a second, less the frames left out on purpose between
    double stepFor_ = 0, lastCall_ = 0;         // the caller's unit they were taken for; the last call
    long callLeft_ = 0; bool callKeep_ = false; // left_ at the last call, and whether it was a keep-alive
    float normal_[64] = {}; int normalN_ = 0;   // the wait after gpu end of presents that were not holes
    float toGlass_[16] = {}; int toGlassN_ = 0; // done -> glass of the last 16 presents that were not holes: recent, so a display
                                                // queue one frame deeper moves it too, and enough to span every phase on the grid
    Second s_;
    static void add(float *v, int &n, double x) { if (n < Second::kN) v[n++] = (float)x; }
    static double median(const float *ring, int count, double none) {
        int n = std::min(count, 64);
        if (n < 8) return none;
        float v[64]; memcpy(v, ring, sizeof v);
        std::nth_element(v, v + n / 2, v + n);
        return v[n / 2];
    }
    double normalWait(double P) const { return median(normal_, normalN_, 2 * P); }
    double shortestToGlass() const { // the shortest done -> glass of the last 16 presents that were not holes, -1 not known
        int n = std::min(toGlassN_, 16);
        if (n < 8) return -1;
        return *std::min_element(toGlass_, toGlass_ + n);
    }
    void finish(Rec &x) { // both handlers are back
        if (x.gs > 0 && x.ge >= x.gs) { // commit -> start and the run also for presents never shown (offscreen, covered)
            add(s_.c2s, s_.nC2s, (x.gs - x.commit) * 1000);
            s_.runMax = std::max(s_.runMax, (x.ge - x.gs) * 1000);
        }
        if (x.pt > 0 && x.ge > 0) {
            add(s_.e2g, s_.nE2g, (x.pt - x.ge) * 1000);
            double ready = std::max(x.ge, x.commit), wait = x.pt - std::max(ready, x.g0);
            // a long gap the grid could explain (one missed latch) is still a hole when the frame, done on the gpu in
            // time, then went up two refreshes or more after the earliest it could have: the compositor held it. the
            // earliest is the later of done + the shortest done -> glass of recent on-time frames (they land within one
            // refresh above it, where on the grid they were done decides which) and one refresh after the frame before
            // it (a frame pushed back by a late one before it is not held itself). a missed latch is one refresh after
            // that, a hold of two refreshes two, at every phase
            double toGlass = x.pt - ready, low = shortestToGlass();
            bool heldLong = low >= 0 && x.pt - std::max(ready + low, x.g0 + x.period) >= (2 - kGridSlack) * x.period;
            if (!x.hole && x.big && heldLong) x.hole = true;
            if (x.hole) {
                s_.holes++;
                double late = x.prevCommit > 0 ? x.commit - (x.prevCommit + x.usual) : 0; // how late the call came against the usual spacing
                if (heldLong || wait > normalWait(x.period) + kHeldOver * x.period) { s_.held++; x.why = 'h'; }
                else if (ready - x.commit > std::max(late, x.period)) { s_.gpu++; x.why = 'g'; }
                else if (late >= kCallLate * x.usual || x.prevCommit <= 0) { s_.call++; x.why = 'c'; }
                else { s_.missed++; x.why = 'm'; } // called on time (within 0.2 of a frame), done in time, no long wait: it missed its refresh
            } else { normal_[normalN_++ % 64] = (float)wait; toGlass_[toGlassN_++ % 16] = (float)toGlass; }
        } // no gpu times (the buffer failed): nothing to say
    } // the record stays until its slot is taken again: a handler out of order may take its verdict back
public:
    // the presents' usual spacing where the caller says they are not one a unit (learn: an output rate's times n or
    // source rate, which pass the screen's refresh): the mean of the middle half of the last 16 call to call steps (a
    // frame left out on purpose taken out of its step), never under the unit. the middle half: a lost present's double
    // step does not move it, and 3:2 (33 and 50 ms) gives 42, so a lost one (83) is still 1.75 of it. from 3 steps on;
    // fewer: not judged. -1: not known. elsewhere the unit is the spacing, so a render thread that keeps up with only
    // every other frame stays holes and is not learnt as the spacing
    double usual(double unit) const {
        int n = std::min(stepN_, 16);
        if (n < 3) return -1;
        float v[16]; memcpy(v, step_, sizeof v);
        std::sort(v, v + n);
        int lo = n / 4, hi = n - n / 4;
        double sum = 0;
        for (int i = lo; i < hi; i++) sum += v[i];
        return std::max(unit, sum / (hi - lo));
    }
    // a present call: when its drawable was got (0: not known), the commit, the caller's frame time and the screen's
    // refresh (0: not known); keep: it only keeps a still picture up at an output rate (a quarter second after the last
    // present), its gaps either side are not judged and its steps not counted; learn: see usual(). the id for the two
    // handlers, never 0
    unsigned commit(double acquire, double commit, double unit, double period, bool keep = false, bool learn = false) {
        unsigned id = next_++;
        if (!next_) next_ = 1;
        Rec &x = r_[id % kRing];
        if (x.id && !x.glassIn) { s_.lost++; out_--; } // 64 presents on and its presented handler never came: given up on
        x = Rec();
        // another unit: start over. learning switched on under the same unit keeps the steps from before (a rate on a 60 hz
        // screen): its first presents are judged by them, and the gap where the rate takes over is still judged at all
        if (!(stepFor_ > 0 && std::fabs(unit - stepFor_) <= 0.02 * stepFor_)) { stepN_ = 0; stepFor_ = unit; }
        // what a frame left out on purpose excuses: a frame time; where the spacing is learnt, one spacing (a drain at
        // source rate 30 leaves out a 33 ms present, not a refresh's worth)
        double ex = learn && usual(unit) > 0 ? usual(unit) : unit;
        double step = lastCall_ > 0 ? commit - lastCall_ - (left_ - callLeft_) * ex : -1;
        if (!keep && !callKeep_ && step > 0 && commit - lastCall_ < 0.5) step_[stepN_++ % 16] = (float)step;
        if (stepN_ > 1000000) stepN_ = 16 + stepN_ % 16;
        lastCall_ = commit; callLeft_ = left_; callKeep_ = keep;
        double us = learn ? usual(unit) : unit;
        x.id = id; x.acquire = acquire; x.commit = commit; x.unit = unit; x.usual = us > 0 ? us : unit; x.ex = ex; x.sure = us > 0; x.keep = keep; x.period = period; x.left = left_; x.quiet = quiet_;
        s_.calls++;
        if (acquire > 0) s_.heldMax = std::max(s_.heldMax, (commit - acquire) * 1000);
        out_++;
        s_.outMax = std::max(s_.outMax, out_);
        return id;
    }
    void gpu(unsigned id, double gs, double ge) {
        Rec &x = r_[id % kRing];
        if (x.id != id || x.gpuIn) return;
        x.gs = gs; x.ge = ge; x.gpuIn = true;
        if (x.glassIn) finish(x);
    }
    // the presented handler: pt 0 = not shown. handlers should come in the order the screen showed them; one that
    // comes after a newer one is taken as filling that one's gap
    void glass(unsigned id, double pt) {
        Rec &x = r_[id % kRing];
        if (x.id != id || x.glassIn) return;
        x.glassIn = true; x.pt = pt;
        out_ = std::max(0, out_ - 1);
        if (pt <= 0) s_.notShown++;
        else {
            s_.shown++;
            double P = x.period;
            auto bucket = [&](double g) { return std::min(3, std::max(0, (int)std::lround(g / P) - 1)); };
            if (lastGlass_ > 0 && pt > lastGlass_ && pt - lastGlass_ < 0.5 && P > 0) { // half a second and over: a pause (no signal, covered), as the t line's gaps
                double gap = pt - lastGlass_;
                x.gapAt = bucket(gap);
                s_.gaps[x.gapAt]++;
                bool big = x.sure && !x.keep && !lastKeep_ && holeGap(gap, x.usual, P); // a keep-alive's gaps, either side: a still picture
                // frames left out on purpose since the last one shown are counted, and excuse only their own units:
                // a real loss next to a drain is still a hole
                // up to 64: the early schedule's repeats on a 120 hz signal are 11 between two shows of a still picture
                int k = (int)std::min<long>(64, x.left - lastLeft_), kq = (int)std::min<long>(k, x.quiet - lastQuiet_);
                if (big && k > 0) { s_.leftOut += k - kq; x.leftCounted = k - kq; gap -= k * x.ex; }
                // a frame is missing since the last one shown when the calls span 1.75 units or more (a late call, a
                // present not made or not shown); else the gap must be longer than the grid makes for on-time frames
                double cstep = lastCommit_ > 0 ? x.commit - lastCommit_ - k * x.ex : x.usual;
                bool missing = cstep >= kHoleUnits * x.usual;
                bool lost = x.sure && !x.keep && !lastKeep_ && missing && gap >= kHoleUnits * x.usual && gap - x.usual >= kMissingOver * P;
                x.hole = (big && ((missing && holeGap(gap, x.usual, P)) || holeHeld(gap, x.usual, P))) || lost;
                x.big = big || lost; // finish() may still call it a hold (see there)
            }
            if (pt > lastGlass_) { // in screen order; one that comes back older than the last must not move the spacing back
                x.g0 = lastGlass_; x.prevCommit = lastCommit_;
                lastGlass_ = pt; lastCommit_ = x.commit; lastLeft_ = x.left; lastQuiet_ = x.quiet; lastKeep_ = x.keep;
            } else if (P > 0) { // out of order: this one was on the glass inside the gap of one shown before it (that
                Rec *N = nullptr;                    // gap's end): split in two, both halves judged. records stay until
                for (Rec &y : r_)                    // their slot is reused, so any order within 64 presents
                    if (&y != &x && y.id && y.glassIn && y.pt > pt && y.g0 > 0 && y.g0 < pt && (!N || y.pt < N->pt)) N = &y;
                if (N) {
                    if (N->gapAt >= 0 && s_.gaps[N->gapAt] > 0) s_.gaps[N->gapAt]--;
                    if (N->leftCounted) { s_.leftOut = std::max(0, s_.leftOut - N->leftCounted); N->leftCounted = 0; }
                    if (N->why && s_.holes > 0) { // counted already (both handlers were back)
                        s_.holes--;
                        int &c = N->why == 'h' ? s_.held : N->why == 'g' ? s_.gpu : N->why == 'm' ? s_.missed : s_.call;
                        if (c > 0) c--;
                        N->why = 0;
                    }
                    double before = pt - N->g0, after = N->pt - pt;
                    N->gapAt = after < 0.5 ? bucket(after) : -1;
                    if (N->gapAt >= 0) s_.gaps[N->gapAt]++;
                    N->hole = N->gapAt >= 0 && N->sure && !N->keep && holeGap(after, N->usual, P);
                    if (N->hole && N->gpuIn) { s_.holes++; s_.call++; N->why = 'c'; } // finished already: put down to the call
                    if (before < 0.5) { x.gapAt = bucket(before); s_.gaps[x.gapAt]++; x.hole = x.sure && !x.keep && holeGap(before, x.usual, P); }
                    x.g0 = N->g0; N->g0 = pt;
                }
            }
        }
        if (x.gpuIn) finish(x);
    }
    void asked(bool got) { s_.asked++; s_.got += got; }
    void leftOut(bool quiet = false) { left_++; quiet_ += quiet; } // a frame left out on purpose, before the next commit. quiet: excused, not counted in the line
    int out() const { return out_; }
    // the second's figures at now (s, the commits' clock). a present out for over a second with no presented handler is
    // given up on here (lost), so a stop of presenting does not leave a stale count in flight
    Second take(double now) {
        for (Rec &x : r_)
            if (x.id && !x.glassIn && x.commit < now - 1) { s_.lost++; out_ = std::max(0, out_ - 1); x.id = 0; }
        Second s = s_; s_ = Second(); s_.outMax = out_; return s;
    }
};

inline double pct(const float *v, int n, double q) { // q-th of n values, 0 for none
    if (n <= 0) return 0;
    float c[Second::kN]; memcpy(c, v, n * sizeof(float));
    int k = std::min(n - 1, (int)(q * n));
    std::nth_element(c, c + k, c + n);
    return c[k];
}
inline double most(const float *v, int n) { double m = 0; for (int i = 0; i < n; i++) m = std::max(m, (double)v[i]); return m; }

// the line's body, after "present "
inline std::string text(const Second &s) {
    char b[700];
    int n = snprintf(b, sizeof b, "%d calls, %d on the glass, %d not shown | commit->gpu start %.1f p95 %.1f max ms | gpu ran %.1f max ms | "
                     "gpu end->glass %.1f p95 %.1f max ms | drawable held %.1f max ms | most in flight %d | drawables asked %d got %d | "
                     "glass gaps in refreshes 1:%d 2:%d 3:%d 4+:%d | holes %d (late call %d, late gpu %d, held after the gpu %d)",
                     s.calls, s.shown, s.notShown, pct(s.c2s, s.nC2s, 0.95), most(s.c2s, s.nC2s), s.runMax, pct(s.e2g, s.nE2g, 0.95), most(s.e2g, s.nE2g),
                     s.heldMax, s.outMax, s.asked, s.got, s.gaps[0], s.gaps[1], s.gaps[2], s.gaps[3], s.holes, s.call, s.gpu, s.held);
    if (s.missed && n > 2 && n < (int)sizeof b) n += snprintf(b + n - 1, sizeof b - n + 1, ", missed its refresh %d)", s.missed) - 1; // inside the brackets, only when there are any
    if (s.leftOut && n > 0 && n < (int)sizeof b) n += snprintf(b + n, sizeof b - n, " | left out on purpose %d", s.leftOut);
    if (s.lost && n > 0 && n < (int)sizeof b) snprintf(b + n, sizeof b - n, " | %d never came back", s.lost);
    return b;
}

// -injectStall KIND:MS:EVERY[,KIND:MS:EVERY ...] (test, command line only): a known cause at a known time, to check
// that the lines above blame the right place. EVERY: every nth time the place is passed, or Ns every n seconds
enum Kind { kRender, kDrawable, kGlass, kGpu, kCapture, kAudio, kKinds };
static const char *const kKindName[kKinds] = {"render", "drawable", "glass", "gpu", "capture", "audio"};
struct Stall { int kind = -1; double ms = 0; int every = 0; double everySec = 0; };
// false and why on anything it does not take; n: how many were read (at most max)
inline bool parseStalls(const char *s, Stall *out, int max, int &n, std::string &why) {
    n = 0;
    if (!s || !*s) { why = "empty"; return false; }
    std::string all = s;
    size_t at = 0;
    while (at <= all.size()) {
        size_t e = all.find(',', at);
        std::string one = all.substr(at, e == std::string::npos ? std::string::npos : e - at);
        at = e == std::string::npos ? all.size() + 1 : e + 1;
        char kind[16] = {}, ev[16] = {}; double ms = 0; int used = 0;
        if (one.size() > 40 || sscanf(one.c_str(), "%15[a-z]:%lf:%15[0-9s]%n", kind, &ms, ev, &used) != 3 || used != (int)one.size()) { why = "want KIND:MS:EVERY, got \"" + one + "\""; return false; }
        Stall st;
        for (int k = 0; k < kKinds; k++) if (!strcmp(kind, kKindName[k])) st.kind = k;
        if (st.kind < 0) { why = std::string("unknown kind ") + kind + " (render, drawable, glass, gpu, capture, audio)"; return false; }
        if (!(ms >= 1 && ms <= 1000)) { why = "ms from 1 to 1000"; return false; }
        st.ms = ms;
        size_t l = strlen(ev);
        bool sec = l > 1 && ev[l - 1] == 's';
        if (sec) ev[l - 1] = 0;
        if (!*ev || strchr(ev, 's')) { why = "EVERY is a count or a count of seconds (Ns)"; return false; }
        long v = atol(ev);
        if (v < 1 || v > 100000) { why = "EVERY from 1 on"; return false; }
        if (sec) st.everySec = (double)v; else st.every = (int)v;
        if (n >= max) { why = "too many"; return false; }
        out[n++] = st;
    }
    return n > 0;
}
// the place is passed for the count-th time (from 1) at now (s): stall this time? last: when it last did (in, out)
inline bool due(const Stall &st, long count, double now, double &last) {
    if (st.every > 0) return count % st.every == 0;
    if (st.everySec > 0 && now - last >= st.everySec) { last = now; return true; }
    return false;
}

// made up presents (60 a second on a 120 hz screen unless said), 3 ms of gpu each, through a fifo compositor that shows
// a frame on the second refresh after it is done (its latch): the usual, a late command buffer, a held drawable, a late
// call, a frame not presented (by accident, or left out on purpose: the book is told)
struct Sim { double late = 0; int at = -1; int how = 0; bool swap = false; double U = 1 / 60.0, P = 1 / 120.0; double ph = 0; }; // how 1 gpu waited, 2 compositor held, 3 call late, 4 not presented, 5 left out on purpose, 6 shown late more after its latch; ph: the calls' phase on the grid, s
inline Second simulate(const Sim &m) {
    Book b;
    const double P = m.P, U = m.U, latch = 0.001;
    double prevEnd = 0, prevGlass = 0;
    struct Ev { unsigned id; double gs, ge, pt; } ev[200];
    int n = 0;
    auto back = [&](int i) { // the handlers of an earlier present, either way round
        if (m.swap && i % 2) { b.glass(ev[i].id, ev[i].pt); b.gpu(ev[i].id, ev[i].gs, ev[i].ge); }
        else { b.gpu(ev[i].id, ev[i].gs, ev[i].ge); b.glass(ev[i].id, ev[i].pt); }
    };
    for (int i = 0; i < 180; i++) {
        if ((m.how == 4 || m.how == 5) && i == m.at) { if (m.how == 5) b.leftOut(); continue; }
        double c = 1 + m.ph + i * U + (m.how == 3 && i >= m.at ? m.late : 0);
        unsigned id = b.commit(c - 0.0002, c, U, P);
        double gs = std::max(c + 0.0003, prevEnd) + (m.how == 1 && i == m.at ? m.late : 0), ge = gs + 0.003;
        prevEnd = ge;
        double ready = ge + latch;
        if (m.how == 2 && i == m.at) ready = std::max(ready, c + m.late);
        double pt = std::max((std::ceil(ready / P - 1e-6) + 1) * P + (m.how == 6 && i == m.at ? m.late : 0), prevGlass + P); // one a refresh at most, in order
        prevGlass = pt;
        ev[n++] = {id, gs, ge, pt};
        if (n >= 3) back(n - 3); // three in flight
    }
    back(n - 2); back(n - 1);
    return b.take(1 + 181 * U);
}

// presents at the given steps (repeated) as an output rate or the early schedule makes them: unit is what the app
// passes (an output rate: the refresh), 'k' in kinds a keep-alive, 's' a repeat not shown again (told quietly), 'd' a
// drain (told, counted); lose:
// that ordinary present (counted from 0) is not made and nobody is told. holes over the whole run, from 0.5 s on
inline Second cadence(const std::vector<double> &steps, const char *kinds, double unit, double P, int lose, bool learn, double secs = 4) {
    Book b;
    struct Ev { unsigned id; double gs, ge, pt; };
    std::vector<Ev> ev;
    double prevEnd = 0, prevGlass = 0, t = 1;
    int ord = 0;
    for (size_t i = 0; t < 1 + secs; i++) {
        char k = kinds && kinds[0] ? kinds[i % strlen(kinds)] : 'n';
        t += steps[i % steps.size()];
        if (k == 's') { b.leftOut(true); continue; }
        if (k == 'd') { b.leftOut(); continue; }
        if (k != 'k' && ord++ == lose) continue;
        unsigned id = b.commit(t - 0.0003, t, unit, P, k == 'k', learn);
        double gs = std::max(t + 0.0003, prevEnd), ge = gs + 0.003;
        prevEnd = ge;
        double pt = std::max((std::ceil((ge + 0.001) / P - 1e-6) + 1) * P, prevGlass + P);
        prevGlass = pt;
        ev.push_back({id, gs, ge, pt});
        if (ev.size() >= 3) { Ev &e = ev[ev.size() - 3]; b.gpu(e.id, e.gs, e.ge); b.glass(e.id, e.pt); }
    }
    for (size_t i = ev.size() >= 2 ? ev.size() - 2 : 0; i < ev.size(); i++) { b.gpu(ev[i].id, ev[i].gs, ev[i].ge); b.glass(ev[i].id, ev[i].pt); }
    return b.take(2 + secs);
}

// the app's side (waits.mm): the lock around one Book, the readers, the stalls
extern std::atomic<bool> gOn;                // presentStats, or on for this run (--log, -frameLog). see sync
inline bool on() { return gOn.load(std::memory_order_relaxed); } // one load on the hot paths, no call
void setRun(bool b);                         // on for this run only, never saved
void sync();                                 // gOn from the setting and the run: after either changes, and once a second
unsigned committed(double acquire, double commit, double unit, double period, bool keep = false, bool learn = false); // render thread, just before the commit. keep, learn: see Book::commit
void gpuDone(unsigned id, double gs, double ge); // the presenting command buffer's completed handler
void onGlass(unsigned id, double pt);        // the drawable's presented handler
void asked(bool got);                        // a nextDrawable call, and whether it gave one
void leftOut(bool quiet = false);            // a frame left out on purpose (a drain, a made frame not shown): its gap is no hole. quiet: a
                                             // repeat on the early schedule not shown again, excused but not counted in the line
std::string presentText();                   // the second's line body, and the next second starts
enum Role { kRoleCapture, kRoleAudio, kRoles };
void seen(int role);                         // the capture callback / the thread feeding sound passes by (only while on)
std::string cpuText();                       // the second's cpu line body, "" the first time
int cpuSelfTest();                           // --self-test: the cpu line's roles, pauses and the start over
void stallsInit(const char *arg);            // -injectStall, at launch
extern bool gStalling[kKinds];               // that kind was asked for: the places look at this before calling
double stall(int kind);                      // passes the place; sleeps when due (glass, gpu: only says how long), returns the ms, else 0
#ifdef __OBJC__
}
@protocol MTLCommandQueue;
namespace waits {
// -injectStall gpu: a command buffer on the queue that waits ms for an event, so the next one starts that late
void gpuStall(id<MTLCommandQueue> q, double ms);
#endif
// the window as the screen sees it (measured: with the refresh as presents land, which moves every second), and other
// apps' windows over ours (normal: how many, -1 unknown). the window list at most once a second
#ifdef __OBJC__
}
@class NSWindow;
namespace waits {
std::string windowText(NSWindow *w, bool measured);
std::string overlapText(NSWindow *w, int &normal);
#endif

inline int selfTest() {
    int bad = 0;
    auto check = [&](const char *what, bool ok) { printf("%s %s\n", ok ? "ok  " : "FAIL", what); bad += !ok; };
    Second u = simulate({0, -1, 0, true});
    check("present stats: the usual (done 1-2 refreshes before the glass, 3 drawables) is no hole, and nothing is blamed", u.holes == 0 && u.shown == 180 && u.gaps[1] >= 170 && most(u.e2g, u.nE2g) < 3 * 1000 / 120.0);
    { // the hole rule on glass gaps: one frame not shown is a hole on these screens, steady spacing and a one-refresh slip
      // are not (each: what, usual spacing, refresh, gap, hole)
        struct C { const char *what; double U, P, gap; bool hole; } cs[] = {
            {"60 on 60", 1 / 60., 1 / 60., 1 / 60., false}, {"60 on 60, one out", 1 / 60., 1 / 60., 2 / 60., true}, {"59.94 on 60, the beat", 1001 / 60000., 1 / 60., 2 / 60., true},
            {"60 on 120", 1 / 60., 1 / 120., 2 / 120., false}, {"60 on 120, a slip", 1 / 60., 1 / 120., 3 / 120., false}, {"60 on 120, one out", 1 / 60., 1 / 120., 4 / 120., true},
            {"59.94 on 100, 2 refreshes", 1001 / 60000., 1 / 100., 2 / 100., false}, {"59.94 on 100, one out", 1001 / 60000., 1 / 100., 3 / 100., true},
            {"59.94 on 100, 4 refreshes", 1001 / 60000., 1 / 100., 4 / 100., true}, {"120 on 120", 1 / 120., 1 / 120., 1 / 120., false},
            {"120 on 120, one out", 1 / 120., 1 / 120., 2 / 120., true}, {"30 on 60", 1 / 30., 1 / 60., 2 / 60., false}, {"30 on 60, a slip", 1 / 30., 1 / 60., 3 / 60., false},
            {"30 on 60, one out", 1 / 30., 1 / 60., 4 / 60., true}, {"60 on vrr 48-100", 1 / 60., 1 / 100., 1 / 60., false}, {"60 on vrr 48-100, one out", 1 / 60., 1 / 100., 2 / 60., true},
            {"60 on promotion", 1 / 60., 1 / 120., 1 / 60., false}, {"60 on promotion, one out", 1 / 60., 1 / 120., 2 / 60., true},
            {"24 on 60, 3 refreshes", 1 / 24., 1 / 60., 3 / 60., false}, {"24 on 60, one out", 1 / 24., 1 / 60., 5 / 60., true}};
        std::string wrong;
        for (auto &c : cs) if (holeGap(c.gap, c.U, c.P) != c.hole) wrong += std::string(", ") + c.what;
        check(("present stats: the hole rule on 20 screen and rate cases (one frame out is a hole on each, steady spacing and a slip are not)" + wrong).c_str(), wrong.empty());
    }
    { Second a = simulate({0, 90, 4, false, 1 / 60.0, 1 / 60.0}), d = simulate({0, 90, 5, false, 1 / 60.0, 1 / 60.0}), e = simulate({0, 90, 4, false, 1001 / 60000.0, 1 / 100.0}),
             f = simulate({0, -1, 0, false, 1001 / 60000.0, 1 / 100.0});
      char w[220];
      snprintf(w, sizeof w, "present stats: one frame not shown is a hole at 60 on 60 (%d) and 59.94 on 100 (%d, steady %d); left out on purpose it is counted apart (holes %d, left out %d)",
               a.holes, e.holes, f.holes, d.holes, d.leftOut);
      check(w, a.holes == 1 && e.holes == 1 && !f.holes && !d.holes && d.leftOut == 1 && !a.leftOut); }
    { // a frame that just misses its latch, nothing late in the call or on the gpu: on a grid finer than the frames (59.94
      // on 100 hz: 10, 30, 10 for 20, 20) no hole; at 60 on 60 a frame shown twice, a hole put down to the missed refresh.
      // a frame done on the gpu in time and held two refreshes more on 100 hz: a hole held after the gpu
        Second s100 = simulate({0.010, 90, 2, false, 1001 / 60000.0, 1 / 100.0}), s60 = simulate({0.016, 90, 2, false, 1001 / 60000.0, 1 / 60.0}),
               h100 = simulate({0.035, 90, 2, false, 1001 / 60000.0, 1 / 100.0});
        char w[260];
        snprintf(w, sizeof w, "present stats: a missed latch is no hole at 59.94 on 100 hz (%d), at 60 hz a hole that missed its refresh (%d, missed %d); a hold of 2 refreshes on 100 hz is held (%d, held %d)",
                 s100.holes, s60.holes, s60.missed, h100.holes, h100.held);
        check(w, !s100.holes && s60.holes == 1 && s60.missed == 1 && h100.holes == 1 && h100.held == 1);
    }
    { // a frame called and done in time, then held two refreshes more by the compositor, at every phase of the calls on
      // the grid: a hole held after the gpu on screens faster than the frames too (75 hz, 100 hz, 50 fps on 60 hz), where
      // the gap alone could be a missed latch
        struct G { const char *n; double U, P; } gs[] = {{"59.94 on 75", 1001 / 60000.0, 1 / 75.0}, {"59.94 on 100", 1001 / 60000.0, 1 / 100.0},
                                                         {"50 on 60", 1 / 50.0, 1 / 60.0}, {"60 on 60", 1 / 60.0, 1 / 60.0}}; // 60.00: 59.94 would cross its beat in the run
        std::string got;
        bool ok = true;
        for (auto &g : gs) {
            int holes = 0, held = 0;
            for (int k = 0; k < 20; k++) { Second s = simulate({2 * g.P, 90, 6, false, g.U, g.P, k * g.P / 20}); holes += s.holes; held += s.held; }
            ok &= holes == 20 && held == 20;
            got += std::string(got.empty() ? "" : ", ") + g.n + " " + std::to_string(held) + "/20";
        }
        check(("present stats: a hold of 2 refreshes after the gpu is a hole held after the gpu at every phase (" + got + ")").c_str(), ok);
    }
    { // presented handlers out of order: the older one must not move the spacing back, and takes back the newer's hole
      const double U = 1 / 60.0, P = 1 / 120.0;
      bool ok = true;
      for (int gpuLast = 0; gpuLast < 2; gpuLast++) { // the gpu handlers before the glass ones (the verdict is in already), or after
          Book b;
          unsigned id[40];
          for (int i = 0; i < 40; i++) { id[i] = b.commit(0, 1 + i * U, U, P); if (!gpuLast) b.gpu(id[i], 1 + i * U, 1.003 + i * U); }
          for (int i = 0; i < 40; i++) { int k = i % 10 == 4 ? i + 1 : i % 10 == 5 ? i - 1 : i; b.glass(id[k], 1.02 + k * U); }
          for (int i = 0; gpuLast && i < 40; i++) b.gpu(id[i], 1 + i * U, 1.003 + i * U);
          Second s = b.take(2);
          ok &= s.shown == 40 && !s.holes && !s.call && !s.gpu && !s.held && s.gaps[1] == 39 && !s.gaps[2] && !s.gaps[3];
      }
      check("present stats: handlers out of order make no hole and no long gap", ok); }
    { // seq per frame: n shown, d left out on purpose, x not presented; swaps: pairs of shown indexes whose presented
      // handlers come the other way round, r: three in reverse. 60 fps on a 60 hz screen
        const double U = 1 / 60.0;
        auto run = [&](const char *seq, std::initializer_list<int> swapAt, int rev3) {
            Book b;
            std::vector<std::pair<unsigned, double>> sh;
            for (int i = 0; seq[i]; i++) {
                if (seq[i] == 'd') { b.leftOut(); continue; }
                if (seq[i] == 'x') continue;
                unsigned id = b.commit(0, 1 + i * U, U, U);
                b.gpu(id, 1 + i * U, 1.003 + i * U);
                sh.push_back({id, 1.02 + i * U});
            }
            for (int k : swapAt) std::swap(sh[k], sh[k + 1]);
            if (rev3 >= 0) std::swap(sh[rev3], sh[rev3 + 2]);
            for (auto &e : sh) b.glass(e.first, e.second);
            return b.take(1 + std::strlen(seq) * U);
        };
        Second a = run("nnnnndxnnnnn", {}, -1), d2 = run("nnnnnddnnnnn", {}, -1), in = run("nnnnnxnnnnn", {4}, -1), r3 = run("nnnnnnnnnn", {}, 3),
               tw = run("nnnnnnnnnnnn", {2, 7}, -1);
        char w[260];
        snprintf(w, sizeof w, "present stats: a drain excuses only its own frame (drain then a loss: holes %d left out %d; two drains: holes %d left out %d)", a.holes, a.leftOut, d2.holes, d2.leftOut);
        check(w, a.holes == 1 && a.leftOut == 1 && !d2.holes && d2.leftOut == 2);
        int gs = r3.gaps[0] + r3.gaps[1] + r3.gaps[2] + r3.gaps[3], gt = tw.gaps[0] + tw.gaps[1] + tw.gaps[2] + tw.gaps[3];
        snprintf(w, sizeof w, "present stats: out of order, a loss inside a swapped pair is a hole (%d), three in reverse none (%d, %d gaps of 9), two swaps none (%d, %d gaps of 11)", in.holes, r3.holes, gs, tw.holes, gt);
        check(w, in.holes == 1 && !r3.holes && gs == 9 && r3.gaps[0] == 9 && !tw.holes && gt == 11 && tw.gaps[0] == 11);
    }
    { // presents not one a unit: the usual spacing comes from the calls. steady: no hole; one lost: one hole
        const double T = 1001 / 60000.0;
        struct K { const char *what; std::vector<double> steps; const char *kinds; double unit, P; bool learn = true; } ks[] = {
            {"source rate, 30 fps game, 60 hz (the refresh passed)", {2 * T}, "", 1 / 60.0, 1 / 60.0},
            {"source rate, 59.94 content, 120 hz", {T}, "", 1 / 120.0, 1 / 120.0},
            {"times 2, 59.94 a second on 100 hz", {T}, "", 1 / 100.0, 1 / 100.0},
            {"times 3, 30 fps game, 100 hz", {2 * T / 3}, "", 1 / 100.0, 1 / 100.0},
            {"source rate, 24p in 59.94 (3:2), 60 hz", {2 * T, 3 * T}, "", 1 / 60.0, 1 / 60.0},
            {"early schedule, 20 fps content (made, real, a repeat not shown)", {T, T - 0.012, T + 0.012}, "nsn", T, 1 / 60.0, false},
            {"early schedule, 24 fps content (3, 2 ticks)", {T, T - 0.012, T + 0.012, T, T}, "nsnnn", T, 1 / 60.0, false},
            {"control: every tick, 60 hz", {T}, "", T, 1 / 60.0, false}};
        std::string wrong;
        for (auto &k : ks) {
            Second a = cadence(k.steps, k.kinds, k.unit, k.P, -1, k.learn), l = cadence(k.steps, k.kinds, k.unit, k.P, 40, k.learn);
            if (a.holes || a.leftOut || l.holes != 1) wrong += std::string(", ") + k.what + " (" + std::to_string(a.holes) + " steady, " + std::to_string(l.holes) + " with a loss)";
        }
        check(("present stats: an output rate's and the early schedule's own spacing is no hole, one lost present is one, on 8 cadences" + wrong).c_str(), wrong.empty());
        // a still picture at an output rate: shown again every 0.25 s (keep-alives), then a new frame: no hole
        Second st = cadence({T, T, T, T, T, T, T, T, T, T, 0.25, 0.25, 0.25, 0.25}, "nnnnnnnnnnkkkk", 1 / 120.0, 1 / 120.0, -1, true);
        // the early schedule on a 120 hz signal, a still picture: 11 repeats not shown between two shows (the cap of 64)
        std::string still120 = "n" + std::string(11, 's');
        Second e120 = cadence({1 / 120.0}, still120.c_str(), 1 / 120.0, 1 / 120.0, -1, false), e120l = cadence({1 / 120.0}, still120.c_str(), 1 / 120.0, 1 / 120.0, 10, false);
        // source rate 30 on 100 hz with a drain every 20 presents: the drain excuses one spacing; a loss next to one is a hole
        std::string drain = std::string(19, 'n') + "d";
        Second d100 = cadence({2 * T}, drain.c_str(), 1 / 100.0, 1 / 100.0, -1, true), d100l = cadence({2 * T}, drain.c_str(), 1 / 100.0, 1 / 100.0, 37, true);
        // a capture stall of a quarter second at an output rate, not marked as a keep-alive: a hole
        Second q = cadence({T, T, T, T, T, T, T, T, T, T, T, T, T, T, T, T, T, T, T, 0.3}, "", 1 / 120.0, 1 / 120.0, -1, true);
        {
            char w2[300];
            snprintf(w2, sizeof w2, "present stats: a still picture on a 120 hz signal on the early schedule is no hole (%d), a loss there one (%d); a drain at source rate 30 on 100 hz none (%d, left out %d), a loss beside it one (%d); a quarter-second stall at a rate, unmarked, is a hole each time (%d)",
                     e120.holes, e120l.holes, d100.holes, d100.leftOut, d100l.holes, q.holes);
            int stalls = (int)(4 / (19 * T + 0.3)); // one in each cycle of 19 frames and the stall
            check(w2, !e120.holes && e120l.holes == 1 && !d100.holes && d100.leftOut > 0 && d100l.holes == 1 && q.holes >= stalls - 1 && q.holes <= stalls + 1);
        }
        // at rate 0 a render thread that steadily shows only every other frame is not learnt as the spacing: holes
        Second half = cadence({2 * T}, "", T, 1 / 60.0, -1, false);
        char w[200];
        snprintf(w, sizeof w, "present stats: keep-alives of a still picture at an output rate and the frame after them are no holes (%d); every other frame shown at rate 0 is a hole each (%d)", st.holes, half.holes);
        check(w, !st.holes && st.shown > 20 && half.holes > 100);
    }
    { Book b; // a failed command buffer: a gpu end and no start. no run time and no commit->start from it
      unsigned id = b.commit(0, 1, 1 / 60.0, 1 / 60.0); b.gpu(id, 0, 1.003); b.glass(id, 1.02);
      Second s = b.take(1.5);
      check("present stats: a command buffer with no gpu start adds no run time and no commit->start", s.runMax == 0 && s.nC2s == 0); }
    { Book b; // presenting stops with presents out: given up on after a second, the next second says 0 in flight
      for (int i = 0; i < 5; i++) b.commit(0, 1 + i / 60.0, 1 / 60.0, 1 / 120.0);
      Second s = b.take(1.5), t = b.take(2.5), z = b.take(3.5);
      check("present stats: presents that never come back are let go after a second, no stale count in flight", s.outMax == 5 && t.lost == 5 && z.outMax == 0 && b.out() == 0); }
    Second g = simulate({0.045, 90, 1, true}), h = simulate({0.045, 90, 2, false}), c = simulate({0.045, 90, 3, true});
    char w[200];
    snprintf(w, sizeof w, "present stats: a command buffer 45 ms late is a hole put down to the gpu (holes %d: call %d gpu %d held %d)", g.holes, g.call, g.gpu, g.held);
    check(w, g.holes == 1 && g.gpu == 1 && !g.held && !g.call && most(g.c2s, g.nC2s) > 40);
    snprintf(w, sizeof w, "present stats: done in time and shown 45 ms late is a hole held after the gpu (holes %d: call %d gpu %d held %d)", h.holes, h.call, h.gpu, h.held);
    check(w, h.holes == 1 && h.held == 1 && !h.gpu && !h.call && most(h.e2g, h.nE2g) > 40 && most(h.c2s, h.nC2s) < 1);
    snprintf(w, sizeof w, "present stats: a call 45 ms late is a hole of the call (holes %d: call %d gpu %d held %d)", c.holes, c.call, c.gpu, c.held);
    check(w, c.holes == 1 && c.call == 1 && !c.gpu && !c.held);
    check("present stats: the gap histogram counts 4+ refreshes for the hole", g.gaps[3] == 1 && h.gaps[3] == 1);
    { Book b; // in flight: three out, one back; one never back is given up on after 64 more
      unsigned a = b.commit(0, 1, 1 / 60.0, 1 / 120.0), x = b.commit(0, 1.01, 1 / 60.0, 1 / 120.0); b.commit(0, 1.02, 1 / 60.0, 1 / 120.0);
      b.glass(a, 1.03); b.gpu(x, 1.011, 1.012);
      Second s = b.take(1.03);
      bool ok = s.outMax == 3 && b.out() == 2;
      for (int i = 0; i < 70; i++) { unsigned k = b.commit(0, 2 + i / 60.0, 1 / 60.0, 1 / 120.0); b.gpu(k, 2 + i / 60.0, 2.001 + i / 60.0); b.glass(k, 2.02 + i / 60.0); }
      s = b.take(3.2);
      check("present stats: most in flight counts presents with no handler back, one that never comes back is let go", ok && s.lost == 2 && b.out() == 0); }
    { Second s; std::string t = text(s); // offscreen: nothing on the glass, no refresh known
      check("present stats: a second with nothing prints zeros, not garbage", t.find("0 calls, 0 on the glass") == 0 && t.find("nan") == std::string::npos); }
    { Book b; for (int i = 0; i < 10; i++) { unsigned k = b.commit(0, i / 60.0 + 1, 1 / 60.0, 0); b.gpu(k, 1, 1.001); b.glass(k, 0); }
      Second s = b.take(1.2); check("present stats: offscreen (no presented time, no refresh): all not shown, no gaps, no holes", s.notShown == 10 && !s.shown && !s.holes && !s.gaps[0] && !s.gaps[3]); }
    { Stall st[8]; int n; std::string why;
      bool ok = parseStalls("render:40:120", st, 8, n, why) && n == 1 && st[0].kind == kRender && st[0].ms == 40 && st[0].every == 120;
      ok &= parseStalls("drawable:30:2s,glass:50:3s,capture:25:90,audio:60:5s,gpu:45:7s", st, 8, n, why) && n == 5 && st[0].kind == kDrawable && st[0].everySec == 2 && st[1].kind == kGlass
            && st[2].kind == kCapture && st[2].every == 90 && st[3].kind == kAudio && st[3].ms == 60 && st[4].kind == kGpu;
      bool no = !parseStalls("render:40", st, 8, n, why) && !parseStalls("disk:40:10", st, 8, n, why) && why.find("unknown kind") == 0 && !parseStalls("render:0:10", st, 8, n, why)
                && !parseStalls("render:40:0", st, 8, n, why) && !parseStalls("render:40:10x", st, 8, n, why) && !parseStalls("render:40:s", st, 8, n, why)
                && !parseStalls("", st, 8, n, why) && !parseStalls("render:40:10,", st, 8, n, why) && !parseStalls("render:40:1s1", st, 8, n, why);
      double last = 0;
      parseStalls("render:40:120", st, 8, n, why);
      bool d = due(st[0], 120, 5, last) && !due(st[0], 121, 5, last);
      Stall s2; s2.everySec = 2; last = 0;
      d &= due(s2, 1, 2.5, last) && !due(s2, 2, 3, last) && due(s2, 3, 4.6, last);
      check("-injectStall: kinds, ms and every (a count or Ns) read, a list read, wrong ones refused with the reason, the count and the seconds due as asked", ok && no && d); }
    return bad;
}

}
