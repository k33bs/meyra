// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
#pragma once
#include <cmath>
// guess ahead, no wait (gSet.genAhead, experimental, session only): the tick schedule's other way round. a real frame
// goes up on its own tick, and until the next one comes the screen gets guesses of the frames past it, made from it and
// the real frame before (blocks::ahead). nothing waits for the next real frame, so real frames are on screen as soon as
// with frame generation off. the price: the guess is wrong for a moment when motion stops, starts or turns, and torn
// where something moves off ground it covered.
// plain c++, no clock, no metal: the renderer asks it per tick, --self-test feeds it made up ticks
namespace guess {

// why it does not act now, for the overlay and the log. 0: it acts
enum Why { kActs = 0, kOff, kGenOff, kPassthrough, kRate, kInTurns, kNotBlocks, kNotRunning, kNoCadence, kNoRoom, kCut, kThrough };
inline const char *words(int why) {
    switch (why) {
    case kActs: return "on";
    case kOff: return "off";
    case kGenOff: return "idle: needs frame generation";
    case kPassthrough: return "idle: passthrough";
    case kRate: return "idle: the output rate decides";
    case kInTurns: return "idle: super resolution in turns";
    case kNotBlocks: return "idle: block matching does not run here";
    case kNotRunning: return "idle: generator not running (starting, size)";
    case kNoCadence: return "idle: no steady frames now";
    case kNoRoom: return "idle: needs a screen at twice the frame rate";
    case kCut: return "idle: a cut, the real frame stays";
    case kThrough: return "idle: fast motion, real frames only";
    default: return "idle";
    }
}
// the gates that hold for a whole tick, in the order the overlay names them
struct Gate { bool on, gen, pass, rate, turns, blocks, running; };
inline int gate(const Gate &g) {
    return !g.on ? kOff : !g.gen ? kGenOff : g.pass ? kPassthrough : g.rate ? kRate : g.turns ? kInTurns : !g.blocks ? kNotBlocks : !g.running ? kNotRunning : kActs;
}

// refreshes of the screen in a tick of the signal: 2 for a 60 hz signal at 120 hz, 3, 4. 1 for everything else: a 60 hz
// screen, one not known yet, and one the signal does not divide (60 in 100 hz: 1.67). no refresh of the screen sits at a
// fixed place between two ticks there and the tick path has no grid of the screen's, so nothing goes up between ticks
static const int kMaxPer = 4;
inline int refreshesOf(double tick, double refresh) {
    if (!(tick > 0) || !(refresh > 0)) return 1;
    double r = tick / refresh, k = std::round(r);
    return k >= 2 && k <= kMaxPer && std::fabs(r / k - 1) < 0.01 ? (int)k : 1; // 1 %: 59.94 on 120.00 is 0.1 % off
}

// who makes the frames. a guess is always block matching's, whatever generator is picked: the pick stays as it is and is
// back once guess ahead is off, or while something else decides (an output rate, super resolution in turns). block
// matching refused (its size, memory): the pick too, and guess ahead says so
inline int generator(bool ahead, bool rate, bool turns, bool refused, int picked) { return ahead && !rate && !turns && !refused ? 3 : picked; }

// how far past the new real frame each guess is, in parts of the pair it was made from: one refresh over the refreshes
// since the real frame before, then two, and so on up to where the next real frame is due: the next tick for one that
// came a tick after the one before (60 fps), the tick after that for the others. 30 in 60: 1/2. 60 in 120: 1/2. 30 in
// 120: 1/4, 1/2, 3/4. after a dropped 30 fps frame (4 ticks) 1/4. over 4 ticks is too long a gap to go on from: none
static const int kMaxSteps = 2 * kMaxPer - 1;
inline int stepsOf(int ticks, int per, float *f) {
    if (ticks < 1 || ticks > 4) return 0;
    int n = (ticks > 1 ? 2 : 1) * per - 1;
    for (int i = 0; i < n; i++) f[i] = (i + 1) / (float)(per * ticks);
    return n;
}

// what to do. a new real frame: up now, and its guesses asked when the pair is calm (no cut) and the cadence fits. the
// guess for a repeat tick goes up on that tick (or the real frame again when it was not made in time), every other
// repeat shows the real frame again: half a step back where the game dropped a frame in motion. keep (gSet.aheadKeep, on
// unless turned off): for as long as one more game frame takes the last guess stays up instead. the guesses between ticks (per 2 and up) go up at a time of their own (nextTimed);
// one not made in time leaves up what is up
enum Act { kShowReal = 1, kAsk = 2, kShowGuess = 4, kShowAgain = 8 };
struct State { float f[kMaxSteps] = {}; int n = 0, at = 0, per = 1, span = 1, len = 2, threes = 0; bool up = false; int why = kActs; }; // n asked, at the next one, span: ticks to the next real frame, up: one was shown. why: kActs until a real frame says otherwise
inline void forget(State &s) { s.n = s.at = 0; s.up = false; }
// how long the pair counts (len, ticks). a 30 fps game whose frame comes a tick late moves its picture as far as in any
// other pair (measured on two recordings: 1.01 times its neighbours), so 3 ticks after a pair of 2 count as 2: by the
// clock the guess after it was a third of the pair, not half, and the brake took it for a camera at two thirds of its
// speed. the third 3 in a row is 20 fps, that counts as it is, as a gap in a 60 fps game does (not measured)
inline int lenOf(State &s, int ticks) { s.threes = ticks == 3 ? s.threes + 1 : 0; return s.len = ticks == 3 && s.threes < 3 && s.len == 2 ? 2 : ticks; }
inline int onNew(State &s, int ticks, int per, bool calm, bool through, bool acts) {
    forget(s);
    s.per = per; s.span = ticks > 1 ? 2 : 1;
    if (!acts) return kShowReal;
    int n = stepsOf(lenOf(s, ticks), per, s.f);
    s.why = through ? kThrough : !calm ? kCut : n ? kActs : ticks == 1 ? kNoRoom : kNoCadence;
    if (s.why != kActs) return kShowReal;
    s.n = n;
    return kShowReal | kAsk;
}
// the guess the nth repeat in a row shows, -1 none
inline int repeatStep(const State &s, int repeatRun) { int k = repeatRun * s.per - 1; return k < s.n ? k : -1; }
inline int onRepeat(State &s, int repeatRun, bool made, bool keep = false) {
    int k = repeatStep(s, repeatRun);
    if (k < 0 && keep && s.up && repeatRun < 2 * s.span) return 0;
    if (k < 0) { forget(s); return kShowAgain; }
    s.at = k + 1;
    if (made) { s.up = true; return kShowGuess; }
    return s.up ? 0 : kShowAgain; // one is up already: no step back to the real frame
}
// the next guess between two ticks: how long after its real frame, in ticks. 0: none, or the next one is a tick's
inline double nextTimed(const State &s) { return s.at < s.n && (s.at + 1) % s.per ? (s.at + 1) / (double)s.per : 0; }
inline int onTimed(State &s, bool made) {
    s.at++;
    if (made) s.up = true;
    return made ? kShowGuess : 0;
}

// how much of its step a guess goes (gSet.aheadStep, %), on top of the brake. less: every error smaller, the steps less even
inline float partOf(int pct) { return pct == 70 ? 0.7f : pct == 85 ? 0.85f : 1.0f; }
inline int stepPick(int pct) { return pct <= 77 ? 70 : pct <= 92 ? 85 : 100; }

// guess ahead acting with an enhance net on real frames only: a real frame gets the net, what moves in a guess does not, and
// the picture changes its brightness at the rate of the two (11 % of it, against 2 with the net on both or on neither)
inline bool netSplit(bool ahead, bool rate, bool net, bool realOnly) { return ahead && !rate && net && realOnly; }

// the brake (gSet.aheadBrake): a camera that slows gets a shorter step, before it stops. camera: the median motion of the
// picture over the pair. the ratio is this pair's camera along the last pair's direction over the last pair's speed:
// slower scales the step by the ratio (soft) or its square (strong), the other way round makes no step. never longer. a
// last pair under kBrakeMin has no direction to go by. both motions per unit of the pairs' lengths (State::len), so a
// late or a dropped frame is no change of speed. clear() where the pair before is not known: a cut, a start. the method is mirage-for-pxplay's
static const float kBrakeMin = 1.5f; // px from one real frame to the next
struct Brake {
    bool have = false; double x = 0, y = 0, len = 0; // the last pair's: per unit of time, and in px
    void clear() { have = false; }
    float gain(double dx, double dy, double span, int mode) { // px over the pair, the pair's length, 0 off 1 soft 2 strong
        if (!(span > 0)) { clear(); return 1; }
        double nx = dx / span, ny = dy / span, r = 1;
        if (have && len >= kBrakeMin) r = std::fmin(1, std::fmax(0, (nx * x + ny * y) / (x * x + y * y)));
        have = true; x = nx; y = ny; len = std::hypot(dx, dy);
        return (float)(mode == 2 ? r * r : mode == 1 ? r : 1);
    }
};

}
