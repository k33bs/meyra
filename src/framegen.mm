// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <VideoToolbox/VideoToolbox.h>
#include "framegen.h"
#include "flyhigh.h"
#include "blocks.h"
#include "mfxgen.h"
#include "detail.h"
#include "common.h"
#include "fit.h"
#include "guess.h"
#include <algorithm>
#include <atomic>
#include <cstdio>
#include <memory>
#include <os/lock.h>
#include <string>
#include <unistd.h>
#include <vector>

namespace renderer { bool deepNow(); }
namespace framegen {

static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
struct Req { CVPixelBufferRef prev, cur; uint64_t ticket; bool (^ready)(void); double asked; bool full, sd; CVPixelBufferRef fprev, fcur; }; // fprev, fcur: gendetail's, or null
static Req gReq;                          // under gLock
static std::atomic<bool> gPending{false};
static std::atomic<uint64_t> gWanted{0};
static CVPixelBufferRef gResult;          // under gLock, +1
static uint64_t gResultTicket;            // under gLock: the request gResult answers
static bool gResultBack;                  // under gLock: that request was handed back (metalfx generator)
static long gAtBack[4] = {-1, -1, -1, -1}; // under gLock: the any-rate pairs handed back last (two cuts in a row: both)
static int gAtBackAt;
static dispatch_semaphore_t gDone;
static dispatch_semaphore_t gTell;        // under gLock, see tellWhenDone
static std::atomic<double> gPeak{0}, gWaitPeak{0}, gLast{0};
static std::atomic<int> gWantW{0}, gWantH{0}, gReadyW{0}, gReadyH{0};
static std::atomic<int> gWantM{0}, gReadyM{0}; // which generator: 0 apple's, 1 and 2 the second one at its two working sizes
static std::atomic<int> gDetRun{0};       // gendetail: pairs in a row made full size since it last turned on (detailActs)
static std::atomic<double> gLastAsk{0};   // last time anyone asked for the session
static std::atomic<int> gState{0};        // 0 idle, 1 starting, 2 ready, 3 failed
static Stats gS;
static float gRing[120];                  // under gLock: the last generation times, for usualMs
static int gRingN, gRingAt;
static std::atomic<bool> gQuit{false};
static dispatch_semaphore_t gStopped;
static const double kIdleEnd = 3;         // seconds nobody asked before the session (and the neural engine) is let go
// any rate, see requestAt: the request waiting, the positions of the one being made that are still to come, the
// frames made. its times stay out of gRing and gPeak: those are the schedules' budget, and stay theirs
static const int kAtKeep = 32;            // two pairs' worth and some: takeAt lets the ones gone by go at once
struct AtReq { CVPixelBufferRef prev, cur; long pair; float t[kAtMax]; int n, how; double gap; uint64_t ticket; bool (^ready)(void); double asked; bool full, sd; CVPixelBufferRef fprev, fcur; };
static AtReq gAtReq;                      // under gLock
static std::atomic<bool> gAtPending{false};
static std::atomic<bool> gAtRelease{false}; // dropAt: the block generator's held pair goes, on the generator thread
static long gAtMaking = -1;               // under gLock
static float gAtLeft[kAtMax];
static int gAtLeftN;
struct AtRes { long pair; float t; CVPixelBufferRef pb; };
static AtRes gAt[kAtKeep];                // under gLock, +1 each
static int gAtN;
static uint64_t gAtEpoch;                 // under gLock: dropAt moves it on, a frame made for an older one is not kept
static dispatch_semaphore_t gAtDone;      // a frame was made, or a request ended
static float gAtRing[120];                // under gLock: request -> its frames, the worst against its own slot, ms
static double gAtRingT[120];              // and when each came in: a time no longer being measured ages out (pairMs)
static int gAtRingN, gAtRingAt;
static void ownStop() { flyhigh::stop(); blocks::stop(); mfxgen::stop(); } // the generators of our own, either may be up
// a request's frames go. f: gendetail's full size two, held only when it asked with them
static void let(CVPixelBufferRef prev, CVPixelBufferRef cur, CVPixelBufferRef fprev, CVPixelBufferRef fcur) {
    CFRelease(prev); CFRelease(cur);
    if (fprev) CFRelease(fprev);
    if (fcur) CFRelease(fcur);
}
static const double kVecWait = 1.0; // gendetail: after apple's call, the most its vectors are waited for, ms (they were always in by then)
// the frame log's figures (blocks::measuring()): the solve count, the second's sums under gLock
static const CFStringRef kFigKey = CFSTR("meyra.figures");
static long gPairSeq;                     // generator thread
static PairStats gPs;                     // under gLock
// genmulti (multiActs): apple's session's in-betweens (2: the quarter grid), a refusal until frame generation is let
// go (off for a few seconds), one for good (calls that never finish), the checked calls of this session that passed
// (3 end the check). only the output rate asks quarters: without it the session stays as 0.7.0's
static std::atomic<int> gReadyN{1};
static std::atomic<bool> gMultiNo{false}, gMultiDead{false};
static const char *gMultiWhy = "";        // fixed texts, set before gMultiNo; kept after it clears (the debug report)
static int gMultiOk;                      // generator thread
static double gGiveUpT[3] = {-99, -99, -99}; // generator thread: when the last three calls were given up on
static std::atomic<double> gCutT{0}, gQuarterT{0}, gAskQT{0}; // the last cut, call for quarters, renderer's ask for them
static float gAtRingQ[32];                // under gLock: gAtRing's times for calls for the quarters, the budget's floor (pairMs)
static double gAtRingQT[32];
static int gAtRingQN, gAtRingQAt;
static double gQShare;                    // under gLock: their share of the pairs (a mean, then over about the last 900)
static int gQSeen;
static bool gQFloor;                      // ... over 2 %, until under 1 %
static int multiN(int w, int h) { return gSet.genMulti && !gMultiNo && !gMultiDead && (long)w * h <= kMultiPx && gSet.rate ? 2 : 1; }

bool available() { // a function-local static: filled once, safely, whichever thread asks first (the capture thread does too)
    static const bool v = [] {
        if (@available(macOS 26.0, *)) return (bool)VTLowLatencyFrameInterpolationConfiguration.isSupported;
        return false;
    }();
    return v;
}

int picked() {
    int m = gSet.genModel;
    if (m == 4) return mfxgen::available() && !mfxgen::refused() ? 4 : 0; // 4: metalfx, macos 26, refused at runtime: apple's
    return m == 3 ? (blocks::refused() ? 0 : 3) : m && flyhigh::installed() ? m : 0; // 3 needs no files, only a start that worked
}

int model() { return guess::generator(gSet.genAhead && effFrameGen(), rateRuns(), renderer::deepNow(), blocks::refused(), picked()); }

const char *modelNote() { return gSet.genModel == 4 ? mfxgen::note() : gSet.genModel == 3 ? blocks::note() : gSet.genModel ? flyhigh::note() : ""; }

bool ready(int w, int h, int model) {
    gLastAsk = nowSec();
    gWantW = w; gWantH = h; gWantM = model;
    return gState == 2 && gReadyW == w && gReadyH == h && gReadyM == model;
}

// genFit's limit. the class queries are macos 27; the interpolator itself is 26, where the same is assumed. a session
// start refused over a smaller pixel count lowers it for this run (learnLimit, the generator's thread; read anywhere)
static fit::Limit gLimit;
static bool gLimitAsked;
static std::atomic<long> gLearnedPx{0}; // 0: none learned
fit::Limit limit() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gLimit = {1920, 1920L * 1080};
        if (@available(macOS 27.0, *)) {
            if (available()) {
                long d = (long)[VTLowLatencyFrameInterpolationConfiguration maximumDimensionForSpatialScaleFactor:1];
                long p = (long)[VTLowLatencyFrameInterpolationConfiguration maximumPixelCountForSpatialScaleFactor:1];
                if (d > 0 && p > 0) { gLimit = {(int)std::min(d, 16384L), p}; gLimitAsked = true; } // 0: not supported, keep the assumed one
            }
        }
    });
    fit::Limit l = gLimit;
    long p = gLearnedPx.load();
    if (p > 0 && p < l.px) l.px = p;
    return l;
}
bool limitLearned() { return gLearnedPx.load() > 0; }
const char *limitHow() { limit(); return limitLearned() ? "learned from its refusal" : gLimitAsked ? "asked" : "assumed: the system gave none"; }
void logLimit() { fit::Limit l = limit(); logLine("frame generation: apple's interpolator takes up to %d a side, %ld pixels (%s)", l.dim, l.px, limitHow()); }
// a session start at w x h refused with err: the pixel count it names (fit::refusedPx) becomes the limit, only ever
// lower. true: it named one
static bool learnLimit(NSError *err, int w, int h) {
    fit::Limit was = limit();
    long n = err ? fit::refusedPx(err.localizedDescription.UTF8String, (long)w * h) : 0;
    if (!n) return false;
    if (n < was.px) {
        gLearnedPx = n;
        fit::Limit l = limit();
        logPin("frame generation: apple's interpolator refused %dx%d, takes up to %d a side, %ld pixels here (learned from its refusal), fit larger sources %s",
               w, h, l.dim, l.px, gSet.genFit ? "fits to that" : "off");
    }
    return true;
}
// no padding asked at this size (measured on macos 27: multiples of 32, and 1920x1080). the render thread only,
// once per size: a configuration is made and asked, no session
bool sizeOk(int w, int h) {
    static int lastW, lastH;
    static bool lastOk;
    static std::vector<std::pair<long, bool>> seen;
    if (w == lastW && h == lastH) return lastOk;
    long key = (long)w << 20 | h;
    for (auto &k : seen) if (k.first == key) { lastW = w; lastH = h; return lastOk = k.second; }
    bool ok = false;
    if (@available(macOS 26.0, *)) {
        if (available()) {
            VTLowLatencyFrameInterpolationConfiguration *c = [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:w frameHeight:h numberOfInterpolatedFrames:1];
            NSDictionary *a = c.sourcePixelBufferAttributes;
            ok = c && a && ![a[(id)kCVPixelBufferExtendedPixelsRightKey] intValue] && ![a[(id)kCVPixelBufferExtendedPixelsBottomKey] intValue]
                 && ![a[(id)kCVPixelBufferExtendedPixelsLeftKey] intValue] && ![a[(id)kCVPixelBufferExtendedPixelsTopKey] intValue];
        }
    }
    if (seen.size() >= 64) seen.erase(seen.begin()); // the oldest goes: a few odd sources must not leave every later size asked again each tick
    seen.push_back({key, ok});
    lastW = w; lastH = h;
    return lastOk = ok;
}

const char *status() {
    if (!available()) return "not available on this mac";
    switch (gState.load()) {
    case 1: return "starting";
    case 3: return "not working for this picture (off and on again retries)";
    default: return "";
    }
}

void request(CVPixelBufferRef prev, CVPixelBufferRef cur, bool (^ready)(void), bool full, bool sd, CVPixelBufferRef fullPrev, CVPixelBufferRef fullCur) {
    while (dispatch_semaphore_wait(gDone, DISPATCH_TIME_NOW) == 0) {} // drain old signals first
    CFRetain(prev); CFRetain(cur);
    if (!fullPrev || !fullCur) fullPrev = fullCur = NULL;
    if (fullPrev) { CFRetain(fullPrev); CFRetain(fullCur); }
    uint64_t t = ++gWanted;
    os_unfair_lock_lock(&gLock);
    Req old = gReq;
    bool had = gPending.exchange(true);
    gReq = {prev, cur, t, ready, nowSec(), full, sd, fullPrev, fullCur};
    os_unfair_lock_unlock(&gLock);
    if (had) let(old.prev, old.cur, old.fprev, old.fcur); // never got picked up
}

void cancel() { ++gWanted; }

void requestAt(CVPixelBufferRef prev, CVPixelBufferRef cur, long pair, const float *t, int n, int how, double gap, bool (^ready)(void), bool full, bool sd,
               CVPixelBufferRef fullPrev, CVPixelBufferRef fullCur) {
    if (n < 1) return;
    CFRetain(prev); CFRetain(cur);
    if (!fullPrev || !fullCur) fullPrev = fullCur = NULL;
    if (fullPrev) { CFRetain(fullPrev); CFRetain(fullCur); }
    AtReq r = {prev, cur, pair, {}, std::min(n, kAtMax), how, gap, gWanted.load(), ready, nowSec(), full, sd, fullPrev, fullCur}; // not ++: the pair being made is still wanted, cancel() ends both
    for (int i = 0; i < r.n; i++) r.t[i] = t[i];
    os_unfair_lock_lock(&gLock);
    AtReq old = gAtReq;
    bool had = gAtPending.exchange(true);
    gAtReq = r;
    os_unfair_lock_unlock(&gLock);
    if (had) let(old.prev, old.cur, old.fprev, old.fcur); // never got picked up
}

static bool near(const float *t, int n, float x) { for (int i = 0; i < n; i++) if (fabsf(t[i] - x) <= 0.02f) return true; return false; }

CVPixelBufferRef takeAt(long pair, float t, double graceMs) {
    double until = nowSec() + graceMs / 1000;
    while (dispatch_semaphore_wait(gAtDone, DISPATCH_TIME_NOW) == 0) {} // old signals: what they told of is in gAt, the look sees it. else the grace below spins
    for (;;) {
        os_unfair_lock_lock(&gLock);
        int best = -1;
        for (int i = 0; i < gAtN; i++)
            if (gAt[i].pair == pair && fabsf(gAt[i].t - t) <= 0.02f && (best < 0 || fabsf(gAt[i].t - t) < fabsf(gAt[best].t - t))) best = i;
        CVPixelBufferRef pb = best >= 0 ? gAt[best].pb : NULL;
        if (pb) { // shown content never goes back: older pairs and earlier positions of this one go too
            CVPixelBufferRef gone[kAtKeep];
            int w = 0, k = 0;
            float bt = gAt[best].t;
            for (int i = 0; i < gAtN; i++) {
                if (i == best) continue;
                if (gAt[i].pair < pair || (gAt[i].pair == pair && gAt[i].t < bt)) gone[k++] = gAt[i].pb;
                else gAt[w++] = gAt[i];
            }
            gAtN = w;
            os_unfair_lock_unlock(&gLock);
            for (int i = 0; i < k; i++) CFRelease(gone[i]);
            return pb;
        }
        // still to come: waiting, or being made and not done yet. apple's middle only counts once it is picked up
        bool coming = (gAtPending && gAtReq.pair == pair && near(gAtReq.t, gAtReq.n, t)) || (gAtMaking == pair && near(gAtLeft, gAtLeftN, t));
        os_unfair_lock_unlock(&gLock);
        double w = until - nowSec();
        if (!coming || w <= 0) return NULL;
        dispatch_semaphore_wait(gAtDone, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(w * NSEC_PER_SEC)));
    }
}

bool making() { os_unfair_lock_lock(&gLock); bool m = gAtMaking >= 0; os_unfair_lock_unlock(&gLock); return m; }

bool comingAfter(long pair, float t) {
    bool c = false;
    os_unfair_lock_lock(&gLock);
    for (int i = 0; i < gAtN && !c; i++) c = gAt[i].pair == pair && gAt[i].t > t + 0.02f;
    if (gAtPending && gAtReq.pair == pair) for (int i = 0; i < gAtReq.n && !c; i++) c = gAtReq.t[i] > t + 0.02f;
    if (gAtMaking == pair) for (int i = 0; i < gAtLeftN && !c; i++) c = gAtLeft[i] > t + 0.02f;
    os_unfair_lock_unlock(&gLock);
    return c;
}

static void outClear(); // the probe pair and the pairs kept out of the rings (below)
void dropAt() {
    AtRes old[kAtKeep];
    os_unfair_lock_lock(&gLock);
    int n = gAtN;
    memcpy(old, gAt, sizeof old);
    gAtN = 0;
    AtReq r = gAtReq;
    bool had = gAtPending.exchange(false);
    gAtEpoch++;
    for (long &p : gAtBack) p = -1; // the path starts over: its pair numbers do too
    gAtRingN = gAtRingAt = 0; // another generator or setting may follow: its own times
    gAtRingQN = gAtRingQAt = 0; gQShare = 0; gQSeen = 0; gQFloor = false;
    os_unfair_lock_unlock(&gLock);
    outClear(); // the new run counts its pairs from 0 again: an old mark would hit one of them
    gAtRelease = true;
    for (int i = 0; i < n; i++) CFRelease(old[i].pb);
    if (had) let(r.prev, r.cur, r.fprev, r.fcur);
}

// the 95th of the last 120 pairs. none made for 10 s: 0, the renderer's own guess. a stall's times (a budget 7 -> 10
// ms) stayed for good while nothing was made (fixed 60 on 60 fps: all real), d a period up for good. made now and
// then (a dip): the whole ring still, sparse pairs keep their measured time. after 10 s without, the next pair starts
// the ring over (see where it is written)
double pairMs() {
    float v[120], q[32];
    double newest = 0, now = nowSec();
    int nq = 0;
    os_unfair_lock_lock(&gLock);
    int n = gAtRingN;
    memcpy(v, gAtRing, sizeof v);
    for (int i = 0; i < n; i++) newest = fmax(newest, gAtRingT[i]);
    for (int i = 0; i < gAtRingQN; i++) if (now - gAtRingQT[i] < 60) q[nq++] = gAtRingQ[i];
    bool floor = gQFloor && nq >= 4;
    os_unfair_lock_unlock(&gLock);
    // genmulti: pairs with quarters take longer than the middle's. 7 of them in the last 120 or not moved the p95 up and
    // down by about 6 ms at 1536x864 (the delay and the sound with it). while they are over 2 % of the pairs (until
    // under 1 %) their own p95 is the floor: a steady few ms more (simulated: 16-17 ms instead of 10-16 at 1536x864)
    if (n < 20 || now - newest > 10) return 0;
    int k = n * 95 / 100;
    std::nth_element(v, v + k, v + n);
    double p = v[k];
    if (floor) { int j = (nq - 1) * 95 / 100; std::nth_element(q, q + j, q + nq); p = fmax(p, q[j]); }
    return p;
}

bool multiActs() { return gSet.genMulti && !gMultiNo && !gMultiDead && gState == 2 && gReadyM == 0 && gReadyN == 2; }
const char *multiNote() { return gMultiNo || gMultiDead ? gMultiWhy : ""; }
const char *multiLast() { return gMultiWhy; }
float quarterOf(float t) { return t <= 0.125f || t >= 0.875f ? -1 : roundf(t * 4) / 4; }
int quarters(const float *t, int n, float *q) {
    int m = 0;
    for (int i = 0; i < n; i++) {
        float x = quarterOf(t[i]);
        bool seen = x < 0;
        for (int j = 0; j < m && !seen; j++) seen = q[j] == x;
        if (!seen) q[m++] = x;
    }
    return m;
}
bool multiFits(double sinceMs, double callMs, double gapMs) { return sinceMs + callMs + 2 <= gapMs; }
// a call for some of the quarters against one for all three, its last frame out (bit 0: 1/4, 1: 1/2, 2: 3/4; 1/2
// alone is 0.7.0's middle call). measured at 1280x720 and 1536x864 alike: the middle comes first (3.6 / 7.0 ms), each
// quarter one step after it (6.6 / 13.6), 1/4 and 3/4 one after the other (9.8 / 20.3), the frames handed over in order
static const float kPart[8] = {0, 0.68f, 0.36f, 0.68f, 0.68f, 1, 0.68f, 1};
static int maskOf(const float *q, int n) { int m = 0; for (int i = 0; i < n; i++) m |= q[i] == 0.25f ? 1 : q[i] == 0.5f ? 2 : q[i] == 0.75f ? 4 : 0; return m; }
int multiPick(const float *q, int n, double sinceMs, double fullMs, double gapMs, float *out) {
    int want = maskOf(q, n), best = 0;
    for (int s = want; s; s = (s - 1) & want) { // every set of what was asked, the later quarters first: on a tie of size
        // and cost the later one stays (its slot is further on: 3/4 alone at 1536x864 is out about 1 ms after its slot
        // in a 60 fps gap, 1/4 alone 9 ms)
        int c = __builtin_popcount(s), b = __builtin_popcount(best);
        if (multiFits(sinceMs, fullMs * kPart[s], gapMs) && (c > b || (c == b && kPart[s] < kPart[best]))) best = s;
    }
    if (!best && (want & 2)) best = 2;
    int k = 0;
    for (int i = 0; i < 3; i++) if (best >> i & 1) out[k++] = 0.25f * (i + 1);
    return k;
}
static std::atomic<long> gCut[2];
void multiCut(int where) { gCut[where & 1]++; gCutT = nowSec(); }
void multiCuts(long &before, long &after) { before = gCut[0].exchange(0); after = gCut[1].exchange(0); }

// under gLock: keep a frame made. a pair's frames are wanted until its slots have gone by: three pairs back at most,
// and no more than kAtKeep (then the lowest pair and position goes: the first a slot passes). what goes is handed back
// to be let go outside the lock
static int keepAt(long pair, float t, CVPixelBufferRef pb, CVPixelBufferRef *out) {
    int w = 0, k = 0;
    for (int i = 0; i < gAtN; i++) { if (gAt[i].pair < pair - 3) out[k++] = gAt[i].pb; else gAt[w++] = gAt[i]; }
    gAtN = w;
    if (gAtN == kAtKeep) {
        int lo = 0;
        for (int i = 1; i < gAtN; i++) if (gAt[i].pair < gAt[lo].pair || (gAt[i].pair == gAt[lo].pair && gAt[i].t < gAt[lo].t)) lo = i;
        out[k++] = gAt[lo].pb;
        gAt[lo] = gAt[--gAtN];
    }
    gAt[gAtN++] = {pair, t, pb};
    return k;
}

void tellWhenDone(dispatch_semaphore_t s) {
    os_unfair_lock_lock(&gLock);
    gTell = s;
    os_unfair_lock_unlock(&gLock);
}
bool done() {
    os_unfair_lock_lock(&gLock);
    bool d = !gPending && gResultTicket == gWanted;
    os_unfair_lock_unlock(&gLock);
    return d;
}

CVPixelBufferRef take(double graceMs) {
    dispatch_semaphore_wait(gDone, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(graceMs * NSEC_PER_MSEC))); // a late frame must not push things around
    os_unfair_lock_lock(&gLock);
    CVPixelBufferRef mid = gResult;
    gResult = NULL;
    // a frame that finished after its take gave up is still lying here when the next pair is late too. it belongs
    // between two older frames: showing it would step motion backwards
    bool stale = mid && gResultTicket != gWanted;
    os_unfair_lock_unlock(&gLock);
    if (stale) { CFRelease(mid); mid = NULL; }
    return mid;
}

bool handedBack() { os_unfair_lock_lock(&gLock); bool b = gResultBack && gResultTicket == gWanted; os_unfair_lock_unlock(&gLock); return b; }
bool handedBackAt(long pair) { os_unfair_lock_lock(&gLock); bool b = false; for (long p : gAtBack) b |= p == pair; os_unfair_lock_unlock(&gLock); return b; }

double peakMs() { return gPeak; }
double usualMs() {
    float v[120];
    os_unfair_lock_lock(&gLock);
    int n = gRingN;
    memcpy(v, gRing, sizeof v);
    os_unfair_lock_unlock(&gLock);
    if (n < 20) return 0;
    int k = n * 95 / 100;
    std::nth_element(v, v + k, v + n);
    return v[k];
}
double lastMs() { return gLast; }
bool detailActs() { return gDetRun >= 20; }
double waitPeakMs() { return gWaitPeak; }

Stats takeStats() {
    os_unfair_lock_lock(&gLock);
    Stats s = gS;
    gS = Stats();
    os_unfair_lock_unlock(&gLock);
    return s;
}

PairStats takePairStats() {
    os_unfair_lock_lock(&gLock);
    PairStats s = gPs;
    gPs = PairStats();
    os_unfair_lock_unlock(&gLock);
    return s;
}

bool figuresOf(CVPixelBufferRef pb, Figures &f) {
    CFTypeRef d = pb ? CVBufferCopyAttachment(pb, kFigKey, NULL) : NULL;
    bool ok = d && CFGetTypeID(d) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)d) == sizeof f;
    if (ok) CFDataGetBytes((CFDataRef)d, CFRangeMake(0, sizeof f), (UInt8 *)&f);
    if (d) CFRelease(d);
    return ok;
}

// the frame log: a solve's figures into the second's sums, a made frame's onto it (before it is kept: the render
// thread reads them once it can take it) and its fall into the sums
static void pairSolved(const Figures &f, bool have) {
    os_unfair_lock_lock(&gLock);
    PairStats &s = gPs;
    s.n++;
    if (s.nGap < 64) s.gap[s.nGap++] = f.gapMs;
    if (have) { s.nFig++; s.lenSum += f.len; s.lenMax = fmax(s.lenMax, f.len); s.vxSum += f.vx; s.vySum += f.vy; s.errSum += f.err; s.unfitSum += f.unfit; }
    os_unfair_lock_unlock(&gLock);
}
static void frameMade(CVPixelBufferRef dst, const Figures &f) {
    CFDataRef d = CFDataCreate(NULL, (const UInt8 *)&f, sizeof f);
    if (d) { CVBufferSetAttachment(dst, kFigKey, d, kCVAttachmentMode_ShouldNotPropagate); CFRelease(d); }
    if (f.fall < 0) return;
    os_unfair_lock_lock(&gLock);
    gPs.fallN++; gPs.fallSum += f.fall; gPs.fallMax = fmax(gPs.fallMax, f.fall);
    os_unfair_lock_unlock(&gLock);
}

// guess ahead: what a guess was made with, onto it before it is kept, as the figures are
static const CFStringRef kAheadKey = CFSTR("meyra.ahead");
bool aheadOf(CVPixelBufferRef pb, Ahead &a) {
    CFTypeRef d = pb ? CVBufferCopyAttachment(pb, kAheadKey, NULL) : NULL;
    bool ok = d && CFGetTypeID(d) == CFDataGetTypeID() && CFDataGetLength((CFDataRef)d) == sizeof a;
    if (ok) CFDataGetBytes((CFDataRef)d, CFRangeMake(0, sizeof a), (UInt8 *)&a);
    if (d) CFRelease(d);
    return ok;
}
static void aheadMade(CVPixelBufferRef dst, float gain) {
    Ahead a = {blocks::lastHoles(), blocks::lastTurned(), gain};
    CFDataRef d = CFDataCreate(NULL, (const UInt8 *)&a, sizeof a);
    if (d) { CVBufferSetAttachment(dst, kAheadKey, d, kCVAttachmentMode_ShouldNotPropagate); CFRelease(d); }
}
float aheadStepOf(float at, float gain) { return (at - 1) * gain * guess::partOf(gSet.aheadStep); }
// the pair just solved against the one before it (generator thread): the brake's gain, 1 with no pair before or no camera.
// how loses the change-of-motion bits where the pairs are not neighbours or not the same length: not alike then
static float aheadPair(long pair, double gap, int &how) {
    static guess::Brake brake;
    static long last = -2;
    static double lastGap;
    bool next = pair == last + 1;
    if (!next) brake.clear();
    if (!next || fabs(gap - lastGap) > 0.01 * gap) how &= ~(blocks::kAccel | blocks::kTurnHold);
    last = pair; lastGap = gap;
    float x, y;
    if (blocks::camera(x, y)) return brake.gain(x, y, gap, gSet.aheadBrake);
    brake.clear();
    return 1;
}

// genmulti's check of the first calls: 8 rows of luma, evenly down the frame. a pair whose rows differ and are not
// flat says something; there each quarter must have been written (a sentinel goes in before the call), must not be a
// copy of either real frame on the rows that differ, and must not be flat
static const uint8_t kSent = 0x5b;
static const int kRows = 8;
template <class F> static bool rows(CVPixelBufferRef a, CVPixelBufferRef b, F f, bool write = false) { // f(k, row of a, of b or null, width): false stops
    CVOptionFlags fa = write ? 0 : kCVPixelBufferLock_ReadOnly;
    CVPixelBufferLockBaseAddress(a, fa);
    if (b) CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    size_t w = CVPixelBufferGetWidthOfPlane(a, 0), h = CVPixelBufferGetHeightOfPlane(a, 0), ra = CVPixelBufferGetBytesPerRowOfPlane(a, 0), rb = b ? CVPixelBufferGetBytesPerRowOfPlane(b, 0) : 0;
    if (b) w = std::min(w, CVPixelBufferGetWidthOfPlane(b, 0)), h = std::min(h, CVPixelBufferGetHeightOfPlane(b, 0));
    uint8_t *pa = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(a, 0), *pb = b ? (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b, 0) : NULL;
    bool go = pa && (!b || pb);
    for (int k = 0; k < kRows && go; k++) { size_t y = h * (2 * k + 1) / (2 * kRows); go = f(k, pa + y * ra, pb ? pb + y * rb : NULL, w); }
    if (b) CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(a, fa);
    return go;
}
static unsigned rowsDiff(CVPixelBufferRef a, CVPixelBufferRef b) { // bit k: row k differs
    unsigned m = 0;
    rows(a, b, [&](int k, uint8_t *x, uint8_t *y, size_t w) { if (memcmp(x, y, w)) m |= 1u << k; return true; });
    return m;
}
static bool flat(CVPixelBufferRef a) {
    int lo = 255, hi = 0;
    rows(a, NULL, [&](int, uint8_t *x, uint8_t *, size_t w) { for (size_t i = 0; i < w; i++) lo = std::min(lo, (int)x[i]), hi = std::max(hi, (int)x[i]); return true; });
    return hi - lo < 4;
}
static bool multiAsks(CVPixelBufferRef prev, CVPixelBufferRef cur) { return rowsDiff(prev, cur) && !flat(prev) && !flat(cur); }
static const char *multiBad(CVPixelBufferRef prev, CVPixelBufferRef cur, CVPixelBufferRef q) {
    unsigned d = rowsDiff(prev, cur), sent = 0;
    rows(q, NULL, [&](int k, uint8_t *x, uint8_t *, size_t w) { bool s = true; for (size_t i = 0; i < w && s; i++) s = x[i] == kSent; if (s) sent |= 1u << k; return true; });
    if (sent) return "a frame came back unwritten";
    if (!(rowsDiff(q, prev) & d) || !(rowsDiff(q, cur) & d)) return "a frame came back as a copy of a real one";
    if (flat(q)) return "a frame came back flat";
    return NULL;
}
static void multiRefuse(const char *why) {
    gMultiWhy = why;
    gMultiNo = true;
    logLine("frame generation: apple's makes only the middle here (every in-between: %s)", why);
}
void CallTimes::add(double ms, double t) { v[at] = (float)ms; when[at] = t; at = (at + 1) % 16; if (n < 16) n++; }
double CallTimes::get(double t, double guess) const {
    float x[16];
    int k = 0;
    for (int i = 0; i < n; i++) if (t - when[i] < 2) x[k++] = v[i];
    if (!k) return guess;
    std::sort(x, x + k);
    return x[(k - 1) * 9 / 10];
}
int multiRule(MultiRule &s, const float *q, int n, double t, double guess, double gapMs, bool probeOk, float *out, bool &cut, bool &probe) {
    float asked[3];
    n = std::min(n, 3);
    memcpy(asked, q, n * sizeof *q); // out may be q: multiPick writes it
    int k = multiPick(asked, n, 0, s.calls.get(t, guess), gapMs, out);
    cut = probe = false;
    if (k < n) {
        // a probe asks what the size's start value allows, none if that adds nothing (not all asked: at 1536x864, 60 fps
        // all three run late and slow the pair after)
        float pc[3];
        int kc = ++s.cutN % kProbe == 0 && probeOk ? multiPick(asked, n, 0, guess, gapMs, pc) : 0;
        if (kc > k) { probe = true; s.after = false; memcpy(out, pc, kc * sizeof *q); return kc; } // shut stays
        cut = true;
    }
    bool hasQ = false;
    for (int i = 0; i < k; i++) hasQ |= out[i] != 0.5f;
    s.after = s.shut && hasQ;
    s.shut = !hasQ;
    return k;
}
static MultiRule gRule;                   // under gLock: the drop rule's state, this session's
static double sizeGuess() { long px = (long)gReadyW * gReadyH; return px <= 1280 * 720 ? 10.5 : px <= 1344 * 768 ? 17 : 21; }
static double multiGuess() {
    double g = sizeGuess();
    os_unfair_lock_lock(&gLock);
    double v = gRule.calls.get(nowSec(), g);
    os_unfair_lock_unlock(&gLock);
    return v;
}
double multiMs() { return multiGuess(); }
// the pair the renderer's rule let through as a probe: framegen does not cut it either, and it counts as nothing else
// (not a quarter pair for the budget's floor, not "quarters made" for the overlay, not a reason for detail to idle)
static std::atomic<long> gProbePair{-1};
// a probe, or the first pair with quarters after the rule was shut: not in the budget's rings. two slots: the next
// such pair can be asked before the last one is out, and must not let it in (review r4)
struct OutPairs {
    std::atomic<long> p[2] = {{-1}, {-1}};
    std::atomic<int> at{0};
    void mark(long n) { p[at.fetch_add(1) & 1] = n; }
    bool has(long n) const { return p[0] == n || p[1] == n; }
};
static OutPairs gOutPair;
static void outClear() { gProbePair = -1; gOutPair.p[0] = -1; gOutPair.p[1] = -1; }
void multiLearn(MultiRule &s, double ms, double t, double guess, bool cold, bool probe) {
    if (cold || (probe && ms >= s.calls.get(t, guess))) return; // a probe may open the rule, not hold it shut
    s.calls.add(ms, t);
}
int multiAsk(const float *q, int n, double gapMs, long pair, bool probeOk, float *out) {
    double g = sizeGuess();
    bool cut, probe;
    os_unfair_lock_lock(&gLock);
    int k = multiRule(gRule, q, n, nowSec(), g, gapMs, probeOk, out, cut, probe);
    bool after = gRule.after;
    os_unfair_lock_unlock(&gLock);
    if (probe) gProbePair = pair;
    if (probe || after) gOutPair.mark(pair);
    if (cut) multiCut(0);
    if (!probe && (k > 1 || (k && out[0] != 0.5f))) gAskQT = nowSec();
    return k;
}
int multiNow() { double t = nowSec(); return t - gCutT > 1 ? 0 : t - gQuarterT > 1 ? 2 : 1; }
bool multiRecent() { return multiActs() && nowSec() - gAskQT < 1; }
// calls given up on, each with its session. ended once its last frame came (ending one under a call in flight crashes
// inside videotoolbox), 50 ms after that was seen. two still not done 3 s after they were given up: refused until
// relaunch (a slow one, given up on 100 ms after another, is not counted until then)
static NSMutableArray *gParkProc;         // generator thread
static std::vector<std::shared_ptr<struct MultiCall>> gParkCall;
static std::vector<double> gParkFin, gParkAt;
static std::atomic<int> gParkN{0};
int multiParked() { return gParkN; }

// genmulti: one call for the pair's quarters, each frame kept the moment it is out (frameOutputHandler), the renderer
// can take it then. those frames are read-only until the call is done (header: the processor may still read them):
// nothing writes to them, here or in the renderer (tags go on before the call). the loop waits for the last at most
// twice the call's usual time and 20 ms. a call that hangs gives the rest of the pair up, a frame after that is let go
struct MultiCall {
    CVPixelBufferRef dst[3] = {};
    float t[3] = {};
    double at[3] = {};                    // when each came out, 0 not
    int n = 0;
    bool gone = false;                    // under gLock: given up, keep nothing more
    bool hold = false;                    // a checked call: its frames are kept only once they pass
    std::atomic<bool> fin{false}, err{false};
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    ~MultiCall() { for (int i = 0; i < n; i++) CFRelease(dst[i]); }
};
API_AVAILABLE(macos(26.0))
static bool multiCall(VTFrameProcessor *proc, CVPixelBufferPoolRef pool, const AtReq &r, const float *at, int m, uint64_t epoch, double &worst, double wait, bool cold, std::shared_ptr<MultiCall> &hung) {
    auto c = std::make_shared<MultiCall>();
    if (r.pair != gProbePair) gQuarterT = nowSec(); // a probe says nothing about what is made (multiNow)
    bool check = gMultiOk < 3 && multiAsks(r.prev, r.cur); // the first calls of a session, on a pair that says something
    c->hold = check;
    NSMutableArray *ph = [NSMutableArray array], *dst = [NSMutableArray array];
    for (int i = 0; i < m && i < 3; i++) {
        if (CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &c->dst[i]) != kCVReturnSuccess) return false;
        c->t[i] = at[i]; c->n = i + 1;
        tag709(c->dst[i]);
        if (check) rows(c->dst[i], NULL, [](int, uint8_t *x, uint8_t *, size_t w) { memset(x, kSent, w); return true; }, true);
        [ph addObject:@(at[i])];
        [dst addObject:[[VTFrameProcessorFrame alloc] initWithBuffer:c->dst[i] presentationTimeStamp:CMTimeMake(lround(at[i] * 1000), 30000)]];
    }
    VTFrameProcessorFrame *fp = [[VTFrameProcessorFrame alloc] initWithBuffer:r.prev presentationTimeStamp:CMTimeMake(0, 30000)];
    VTFrameProcessorFrame *fc = [[VTFrameProcessorFrame alloc] initWithBuffer:r.cur presentationTimeStamp:CMTimeMake(1001, 30000)];
    VTLowLatencyFrameInterpolationParameters *p = fp && fc ? [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:fc previousFrame:fp interpolationPhase:ph destinationFrames:dst] : nil;
    if (!p || !proc) return false;
    long pair = r.pair;
    double t0 = nowSec();
    [proc processWithParameters:p frameOutputHandler:^(id<VTFrameProcessorParameters>, CMTime pts, BOOL last, NSError *e) {
        int i = 0;
        while (i < c->n && lround(c->t[i] * 1000) != pts.value) i++;
        if (e || i == c->n) c->err = true;
        else {
            CVPixelBufferRef gone[kAtKeep];
            int ng = 0;
            os_unfair_lock_lock(&gLock);
            c->at[i] = nowSec(); // read under the lock by the generator thread
            if (!c->gone && !c->hold) {
                for (int k = 0; k < gAtLeftN; k++) if (gAtLeft[k] == c->t[i]) { gAtLeft[k] = gAtLeft[--gAtLeftN]; break; }
                if (epoch == gAtEpoch) ng = keepAt(pair, c->t[i], (CVPixelBufferRef)CFRetain(c->dst[i]), gone); // made for a path that has since started over: not kept
            }
            os_unfair_lock_unlock(&gLock);
            for (int k = 0; k < ng; k++) CFRelease(gone[k]);
            dispatch_semaphore_signal(gAtDone);
        }
        if (last || e) { c->fin = true; dispatch_semaphore_signal(c->done); }
    }];
    // waited for asleep: this thread spinning while the call runs made it take 18 ms at 1280x720 instead of 10 (its
    // frames out at 13 and 18 instead of 7 and 10). between pairs it spins as before
    dispatch_semaphore_wait(c->done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(fmin(2 * multiGuess() + 20, 100) * NSEC_PER_MSEC)));
    double out[3];
    os_unfair_lock_lock(&gLock);
    bool fin = c->fin;
    c->gone = !fin;
    for (int i = 0; i < c->n; i++) out[i] = c->at[i];
    os_unfair_lock_unlock(&gLock);
    bool ok = fin && !c->err;
    double ms = 0;
    for (int i = 0; i < c->n && fin; i++) { // a call given up on: its times say nothing (not into the budget's ring)
        if (out[i] <= 0) { ok = false; continue; }
        worst = fmax(worst, (out[i] - r.asked - (c->t[i] - at[0]) * r.gap) * 1000);
        ms = fmax(ms, (out[i] - t0) * 1000);
    }
    if (ok) { // as for all three
        double g = sizeGuess();
        os_unfair_lock_lock(&gLock);
        multiLearn(gRule, ms / kPart[maskOf(c->t, c->n)], nowSec(), g, cold, r.pair == gProbePair);
        os_unfair_lock_unlock(&gLock);
    }
    if (check && ok) for (int i = 0; i < c->n && check; i++) if (const char *bad = multiBad(r.prev, r.cur, c->dst[i])) { multiRefuse(bad); check = false; ok = false; }
    if (check && ok) { // passed: its frames go to the renderer now, late for its first slots (three pairs a session)
        gMultiOk++;
        CVPixelBufferRef gone[kAtKeep * 2];
        int ng = 0;
        os_unfair_lock_lock(&gLock);
        for (int i = 0; i < c->n && epoch == gAtEpoch; i++) ng += keepAt(r.pair, c->t[i], (CVPixelBufferRef)CFRetain(c->dst[i]), gone + ng);
        os_unfair_lock_unlock(&gLock);
        for (int k = 0; k < ng; k++) CFRelease(gone[k]);
        dispatch_semaphore_signal(gAtDone);
    }
    // given up: a new session (this one is busy, see the loop). a slow call now and then (41 ms at 1280x720 was seen)
    // does not turn it off; three within 10 s do, until frame generation is let go
    if (!fin) {
        hung = c;
        double now = nowSec();
        gGiveUpT[0] = gGiveUpT[1]; gGiveUpT[1] = gGiveUpT[2]; gGiveUpT[2] = now;
        if (now - gGiveUpT[0] < 10) multiRefuse("three calls did not finish in time within 10 s, off until frame generation is off for a few seconds");
        else logLine("frame generation: apple's call for the quarters did not finish in time, a new session (every in-between)");
        gReadyW = gReadyH = 0;
    } else if (!ok && gMultiOk < 3 && !gMultiNo) multiRefuse("the call failed");
    os_unfair_lock_lock(&gLock);
    if (ok) { gS.sumMs += ms; gS.n++; if (ms > gS.maxMs) gS.maxMs = ms; gLast = ms; } // the overlay's generator time: the whole call
    if (r.ready) { gS.waitSum += wait; gS.waitN++; if (wait > gS.waitMax) gS.waitMax = wait; }
    os_unfair_lock_unlock(&gLock);
    return ok;
}

// runs on its own thread that spins while frame generation is on: if that thread sleeps between frames the core winds
// down and the same call takes ~19 ms instead of ~11, which misses the 16.7 ms tick. a sleeping realtime thread was
// tried too: 15-17 ms. so this costs one core while frame generation is on, and nothing while it is off.
// the session (and with it the neural engine) is only started while someone asks for it, and closed after a few idle seconds.
API_AVAILABLE(macos(26.0))
static void loop() {
    VTFrameProcessor *proc = nil;
    CVPixelBufferPoolRef dstPool = NULL;
    int fails = 0, restarts = 0; // calls that failed in a row, and sessions restarted over it
    bool detUp = false, detWas = false, detAtWas = false; // gendetail: its sessions are up / the last pair was asked with it, early and any rate (its times are its own)
    int pairsHere = 0; double pairDone = 0; // genmulti: any-rate pairs of this session, the last one's end (a cold call: multiCall)
    while (!gQuit) {
        int stuck = 0;
        for (size_t i = 0; i < gParkCall.size(); i++) { // genmulti: a call given up on is done: its session can end now
            if (!gParkCall[i]->fin) { stuck += nowSec() - gParkAt[i] > 3; continue; }
            if (!gParkFin[i]) { gParkFin[i] = nowSec(); continue; }
            if (nowSec() - gParkFin[i] < 0.05) continue;
            [(VTFrameProcessor *)gParkProc[i] endSession];
            [gParkProc removeObjectAtIndex:i]; gParkCall.erase(gParkCall.begin() + i); gParkFin.erase(gParkFin.begin() + i); gParkAt.erase(gParkAt.begin() + i); i--;
            gParkN = (int)gParkCall.size();
        }
        if (stuck >= 2 && !gMultiDead) { gMultiDead = true; multiRefuse("two calls given up on were still running 3 s later, off until meyra is started again"); }
        if (detUp && (!gSet.genDetail || gReadyM)) { detail::stop(); detUp = false; } // turned off, or not apple's generator
        if (gAtRelease.exchange(false) && gReadyM == 3) blocks::release();
        double idle = nowSec() - gLastAsk.load();
        int ww = gWantW, wh = gWantH, wm = gWantM;
        if (idle > kIdleEnd) {
            gMultiNo = false; gGiveUpT[0] = gGiveUpT[1] = gGiveUpT[2] = -99; // genmulti: frame generation was let go, the next use checks again
            if (detUp) { detail::stop(); detUp = false; }
            if (gReadyM) { ownStop(); gReadyM = 0; if (dstPool) { CVPixelBufferPoolRelease(dstPool); dstPool = NULL; } }
            if (proc) {
                [proc endSession];
                proc = nil;
                if (dstPool) { CVPixelBufferPoolRelease(dstPool); dstPool = NULL; }
            }
            gState = 0; gReadyW = gReadyH = 0; // also after a failed start, so the next use tries again
            fails = restarts = 0;
            flyhigh::retry(); // a start can fail over a busy gpu, not only over its files: the next use looks again
            blocks::retry();
            mfxgen::retry();
            usleep(20000);
            continue;
        }
        bool other = ww != gReadyW || wh != gReadyH || wm != gReadyM;
        int nf = multiN(ww, wh); // apple's session's in-betweens: genmulti turned on or off restarts it like a new size
        if (!wm && ww > 0 && nf != gReadyN) other = true;
        if (ww > 0 && other && wm) {
            // the second generator. files that turn out unusable are refused in there, model() is then 0 and the
            // render thread asks for apple's on its next frame. 3: the block generator, refused when it cannot start
            @autoreleasepool {
                if (proc) { [proc endSession]; proc = nil; }
                if (dstPool) { CVPixelBufferPoolRelease(dstPool); dstPool = NULL; }
                gState = 1;
                double t0 = nowSec();
                ownStop();
                bool ok = wm == 4 ? mfxgen::start(ww, wh) : wm == 3 ? blocks::start(ww, wh) : flyhigh::start(ww, wh, wm == 2 ? 720 : 480);
                if (ok) {
                    NSDictionary *a = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), (id)kCVPixelBufferWidthKey: @(ww),
                                        (id)kCVPixelBufferHeightKey: @(wh), (id)kCVPixelBufferIOSurfacePropertiesKey: @{}, (id)kCVPixelBufferMetalCompatibilityKey: @YES};
                    CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)a, &dstPool);
                    ok = dstPool != NULL || (wm == 3 && blocks::refuse("no output buffers")); // 3: apple's takes over
                    if (!ok && wm == 4) mfxgen::refuse("no output buffers"); // 4: apple's takes over
                }
                gReadyW = ww; gReadyH = wh; gReadyM = wm;
                os_unfair_lock_lock(&gLock); gRingN = gRingAt = 0; os_unfair_lock_unlock(&gLock); gPeak = 0; // another generator or size: its times are its own
                gState = ok ? 2 : 3;
                fails = 0; // not restarts: this is also where a session is started again after 30 failed frames
                const char *why = ok ? "" : wm == 4 ? mfxgen::note() : wm == 3 ? blocks::note() : flyhigh::note();
                logLine("frame generation %s for %dx%d, %s (%.0f ms)%s%s", ok ? "ready" : "unavailable", ww, wh, wm == 4 ? "metalfx generator" : wm == 3 ? "block generator" : wm == 2 ? "second generator at 720 lines" : "second generator at 480 lines",
                        (nowSec() - t0) * 1000, *why ? ": " : "", why);
            }
            continue;
        }
        if (ww > 0 && other && !(gState == 3 && ww == gReadyW && wh == gReadyH && wm == gReadyM && nf == gReadyN)) {
            @autoreleasepool {
                if (gReadyM) { ownStop(); gReadyM = 0; }
                if (detUp) { detail::stop(); detUp = false; }
                if (proc) { [proc endSession]; proc = nil; }
                if (dstPool) { CVPixelBufferPoolRelease(dstPool); dstPool = NULL; }
                gState = 1;
                double t0 = nowSec();
                VTLowLatencyFrameInterpolationConfiguration *cfg = [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:ww frameHeight:wh numberOfInterpolatedFrames:nf];
                NSError *e = nil;
                proc = [VTFrameProcessor new];
                bool ok = cfg && [proc startSessionWithConfiguration:cfg error:&e];
                // over this mac's limit (macos 26 says it only here, with a yes): not ready, and genFit fits to it
                bool over = learnLimit(e, ww, wh);
                if (over && ok) [proc endSession];
                ok &= !over;
                if (ok) {
                    NSMutableDictionary *a = [cfg.destinationPixelBufferAttributes mutableCopy];
                    a[(id)kCVPixelBufferWidthKey] = @(ww);
                    a[(id)kCVPixelBufferHeightKey] = @(wh);
                    CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)a, &dstPool);
                    ok = dstPool != NULL;
                }
                gReadyW = ww; gReadyH = wh; gReadyN = nf; gMultiOk = 0;
                os_unfair_lock_lock(&gLock); gRule = {}; os_unfair_lock_unlock(&gLock);
                pairsHere = 0;
                os_unfair_lock_lock(&gLock); gRingN = gRingAt = 0; os_unfair_lock_unlock(&gLock); gPeak = 0;
                gState = ok ? 2 : 3;
                if (!ok) proc = nil;
                logLine("frame generation %s for %dx%d%s (%.0f ms)%s%s", ok ? "ready" : "unavailable", ww, wh, nf == 2 ? ", every in-between" : "", (nowSec() - t0) * 1000,
                        e ? ": " : "", e ? e.localizedDescription.UTF8String : "");
                if (!ok && nf == 2 && !over) multiRefuse("its session did not start"); // the next turn starts the usual one
            }
            continue;
        }
        if (gAtPending.load(std::memory_order_relaxed)) { // any rate: one pair, its positions one after the other
            os_unfair_lock_lock(&gLock);
            if (!gAtPending.exchange(false)) { os_unfair_lock_unlock(&gLock); continue; } // dropAt let it go in between
            AtReq r = gAtReq;
            bool any = gReadyM == 3; // the block generator. the others: the middle, once
            float at[kAtMax];
            int m = 0;
            for (int i = 0; i < r.n && (any || !m); i++) if (any || fabsf(r.t[i] - 0.5f) <= 0.02f) at[m++] = any ? r.t[i] : 0.5f;
            bool mq = !any && !gReadyM && gReadyN == 2 && !gMultiNo && gState == 2; // genmulti: every quarter asked, in one call (multiCall)
            if (mq) m = quarters(r.t, r.n, at);
            gAtMaking = r.pair; gAtLeftN = m;
            memcpy(gAtLeft, at, sizeof at);
            uint64_t epoch = gAtEpoch;
            bool det = r.fprev && !gReadyM && gSet.genDetail; // gendetail turned on or off: the pair times start over, as the early path's
            if (det != detAtWas) { gAtRingN = gAtRingAt = 0; detAtWas = det; }
            os_unfair_lock_unlock(&gLock);
            @autoreleasepool {
                double wait = 0;
                if (r.ready && m) { // as below
                    while (!r.ready() && gWanted == r.ticket && nowSec() - r.asked < 0.05) {}
                    wait = (nowSec() - r.asked) * 1000;
                }
                // genmulti's drop rule, once the frames are ready: only the quarters whose call is out 2 ms before the
                // next pair is due (the pair's gap after it was asked), the most that fit (multiPick), else the middle
                // alone if asked, as without. the renderer asks by the same rule, this catches a pair that waited
                if (mq && (m > 1 || (m && at[0] != 0.5f))) {
                    float pick[3];
                    int k = multiPick(at, m, (nowSec() - r.asked) * 1000, multiGuess(), r.gap * 1000, pick);
                    if (k < m && r.pair != gProbePair) { // a probe the renderer let through goes ahead
                        m = k; memcpy(at, pick, k * sizeof pick[0]);
                        multiCut(1);
                        os_unfair_lock_lock(&gLock); gAtLeftN = m; memcpy(gAtLeft, at, sizeof at); os_unfair_lock_unlock(&gLock);
                    }
                }
                bool sizeOk = gState == 2 && (int)CVPixelBufferGetWidth(r.cur) == gReadyW && (int)CVPixelBufferGetHeight(r.cur) == gReadyH;
                bool ok = sizeOk && m && gWanted == r.ticket, tried = false;
                double worst = -1; // made - asked - (t - t0) * gap: each frame against its own slot, the worst of the pair
                double solveMs = 0; // the overlay's generator time: the pair's first frame carries the solve (the old path's had it inside)
                if (ok && any) { tried = true; double ts = nowSec(); ok = blocks::solve(r.prev, r.cur, r.full, r.sd, !(r.how & blocks::kTimeBlend), r.how); solveMs = (nowSec() - ts) * 1000; }
                const bool ahead = any && (r.how & blocks::kAhead);
                float gain = ahead && ok ? aheadPair(r.pair, r.gap, r.how) : 1;
                bool measure = any && blocks::measuring(); // the frame log only
                Figures fig = {};
                if (measure && ok) {
                    blocks::Figures b;
                    bool have = blocks::lastFigures(b);
                    fig = {++gPairSeq, (float)(r.gap * 1000), have ? b.vx : NAN, have ? b.vy : NAN, have ? b.len : NAN, have ? b.err : NAN, have ? b.unfit : NAN, -1};
                    pairSolved(fig, have);
                }
                bool quarters = false; // a call for the quarters: its time goes into their ring too (pairMs)
                if (mq && ok && gWanted == r.ticket && (m > 1 || (m && at[0] != 0.5f))) {
                    std::shared_ptr<MultiCall> hung;
                    tried = true; quarters = true;
                    // cold: the session's first pair, or one after a pause (3 gaps without a pair): apple's is slow to wake,
                    // its time says nothing about the next calls (first calls of 14-20 ms where 13.6 is usual at 1536x864)
                    bool cold = !pairsHere || nowSec() - pairDone > 3 * r.gap;
                    ok = multiCall(proc, dstPool, r, at, m, epoch, worst, wait, cold, hung); m = 0; // the loop below: the middle alone, as without
                    // a call given up on is still running: a session ended under it crashes when its frames come (tried).
                    // it is parked with its call and ended once that is done (multiReclaim); a new session takes over
                    if (hung) {
                        if (!gParkProc) gParkProc = [NSMutableArray new];
                        [gParkProc addObject:proc]; gParkCall.push_back(hung); gParkFin.push_back(0); gParkAt.push_back(nowSec()); gParkN = (int)gParkCall.size();
                        proc = nil;
                    }
                }
                for (int i = 0; i < m && ok && gWanted == r.ticket; i++) {
                    double t = nowSec();
                    // back-pressure: a newer pair waits and this one has taken longer than its gap. the rest of this
                    // one is dropped (those slots show what is up) so the newer is not replaced unmade: before, every
                    // second pair at 4k with 16 positions was skipped whole
                    if (i > 0 && gAtPending.load(std::memory_order_relaxed) && r.gap > 0 && t - r.asked > r.gap) break;
                    CVPixelBufferRef dst = NULL, gone[kAtKeep];
                    int ng = 0;
                    if (CVPixelBufferPoolCreatePixelBuffer(NULL, dstPool, &dst) != kCVReturnSuccess) { ok = false; break; }
                    tag709(dst);
                    tried = true;
                    if (any) {
                        ok = ahead ? blocks::ahead(aheadStepOf(at[i], gain), dst, r.how) : blocks::frame(at[i], dst, r.how);
                        if (ok && ahead) aheadMade(dst, gain);
                        if (ok && measure) { fig.fall = ahead ? -1 : blocks::lastFall(); frameMade(dst, fig); }
                    } else if (gReadyM) ok = gReadyM == 4 ? mfxgen::generate(r.prev, r.cur, dst) : flyhigh::generate(r.prev, r.cur, dst, r.full, r.sd);
                    else {
                        VTFrameProcessorFrame *fp = [[VTFrameProcessorFrame alloc] initWithBuffer:r.prev presentationTimeStamp:CMTimeMake(0, 30000)];
                        VTFrameProcessorFrame *fc = [[VTFrameProcessorFrame alloc] initWithBuffer:r.cur presentationTimeStamp:CMTimeMake(1001, 30000)];
                        VTFrameProcessorFrame *fd = [[VTFrameProcessorFrame alloc] initWithBuffer:dst presentationTimeStamp:CMTimeMake(500, 30000)];
                        VTLowLatencyFrameInterpolationParameters *p = [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:fc previousFrame:fp interpolationPhase:@[@0.5f] destinationFrames:@[fd]];
                        bool dd = r.fprev && gSet.genDetail && (detUp = detail::up(gSet.genTrust)) && detail::begin(r.prev, r.cur, r.fprev, r.fcur, gSet.genTrust); // as below
                        ok = p && proc && [proc processWithParameters:p error:nil];
                        if (dd && !ok) detail::drop();
                        if (CVPixelBufferRef big = dd && ok ? detail::finish(dst, kVecWait) : NULL) { tag709(big); CFRelease(dst); dst = big; }
                    }
                    if (!ok && gReadyM == 4 && mfxgen::declined()) { tried = false; os_unfair_lock_lock(&gLock); gAtBack[gAtBackAt++ % 4] = r.pair; os_unfair_lock_unlock(&gLock); } // handed back the newer frame: no frame, no failure
                    double now = nowSec(), ms = (now - t) * 1000;
                    os_unfair_lock_lock(&gLock);
                    for (int k = 0; k < gAtLeftN; k++) if (gAtLeft[k] == at[i]) { gAtLeft[k] = gAtLeft[--gAtLeftN]; break; }
                    bool keep = ok && epoch == gAtEpoch; // made for a path that has since started over: not kept
                    if (keep) ng = keepAt(r.pair, at[i], dst, gone);
                    if (ok) { ms += solveMs; solveMs = 0; gS.sumMs += ms; gS.n++; if (ms > gS.maxMs) gS.maxMs = ms; gLast = ms; }
                    if (ok) worst = fmax(worst, (now - r.asked - (at[i] - at[0]) * r.gap) * 1000);
                    if (r.ready && i == 0) { gS.waitSum += wait; gS.waitN++; if (wait > gS.waitMax) gS.waitMax = wait; }
                    os_unfair_lock_unlock(&gLock);
                    for (int k = 0; k < ng; k++) CFRelease(gone[k]);
                    if (!keep) CFRelease(dst);
                    dispatch_semaphore_signal(gAtDone);
                }
                if (tried) { pairsHere++; pairDone = nowSec(); } // genmulti: the next pair's call is warm
                // a probe, or a pair let through while the rule was shut: cold, and with 1/4 + 3/4 asked the only ones,
                // they would set the delay for every pair (18.7-19.8 ms against 13.6 when open, review): in neither ring
                if (worst >= 0 && !(mq && gOutPair.has(r.pair))) {
                    os_unfair_lock_lock(&gLock);
                    double now = nowSec(); // the last one 10 s back or more: the ring aged out (pairMs), its times are not
                    // brought back by the first new pair (a stall's 10 ms for 2-4 s more)
                    if (gAtRingN && now - gAtRingT[(gAtRingAt + 119) % 120] > 10) gAtRingN = gAtRingAt = 0;
                    gAtRing[gAtRingAt] = (float)worst; gAtRingT[gAtRingAt] = now; gAtRingAt = (gAtRingAt + 1) % 120; if (gAtRingN < 120) gAtRingN++;
                    if (quarters) { gAtRingQ[gAtRingQAt] = (float)worst; gAtRingQT[gAtRingQAt] = now; gAtRingQAt = (gAtRingQAt + 1) % 32; if (gAtRingQN < 32) gAtRingQN++; }
                    if (mq) { gQShare += ((quarters ? 1 : 0) - gQShare) / std::min(++gQSeen, 900); gQFloor = gQShare > 0.02 || (gQFloor && gQShare >= 0.01); }
                    os_unfair_lock_unlock(&gLock);
                }
                if (!ok && tried && fails == 0) logLine("frame generation: a frame failed (%s, any rate)", any ? "block generator" : gReadyM == 4 ? "metalfx generator" : gReadyM ? "second generator" : "apple's");
                if (ok) fails = restarts = 0; // as below
                else if (tried && ++fails >= 30) {
                    fails = 0;
                    if (++restarts > 2) { gState = 3; logLine("frame generation: keeps failing, stopped until it is turned off and on"); }
                    else { gReadyW = gReadyH = 0; logLine("frame generation: 30 frames failed in a row, starting a new session"); }
                }
                os_unfair_lock_lock(&gLock);
                gAtMaking = -1; gAtLeftN = 0;
                os_unfair_lock_unlock(&gLock);
                let(r.prev, r.cur, r.fprev, r.fcur);
                dispatch_semaphore_signal(gAtDone);
            }
            continue;
        }
        if (!gPending.load(std::memory_order_relaxed)) {
            if (!effFrameGen() || gState != 2) usleep(5000); // nothing to stay hot for
            continue;                                       // otherwise spin, see above
        }
        os_unfair_lock_lock(&gLock);
        Req r = gReq;
        gPending = false;
        os_unfair_lock_unlock(&gLock);
        @autoreleasepool {
            // spinning, not sleeping, for the same reason as above. 50 ms: something broke, go on with what is there
            double wait = 0;
            if (r.ready) {
                while (!r.ready() && gWanted == r.ticket && nowSec() - r.asked < 0.05) {}
                wait = (nowSec() - r.asked) * 1000;
            }
            gWaitPeak = fmax(wait, gWaitPeak.load() * 0.995);
            // gendetail asked with this pair: its sessions start here, outside the time taken. turned on or off, the
            // times so far are another call's (the schedules' budget), they start over as for another size
            bool det = r.fprev && !gReadyM && gSet.genDetail;
            if (det != detWas) { os_unfair_lock_lock(&gLock); gRingN = gRingAt = 0; os_unfair_lock_unlock(&gLock); gPeak = 0; detWas = det; gDetRun = 0; }
            if (det) det = detUp = detail::up(gSet.genTrust);
            double t = nowSec();
            CVPixelBufferRef dst = NULL;
            bool ok = false, tried = false;
            bool back = false;
            bool sizeOk = gState == 2 && (int)CVPixelBufferGetWidth(r.cur) == gReadyW && (int)CVPixelBufferGetHeight(r.cur) == gReadyH;
            if (sizeOk && gReadyM && gWanted == r.ticket && CVPixelBufferPoolCreatePixelBuffer(NULL, dstPool, &dst) == kCVReturnSuccess) {
                tag709(dst);
                tried = true;
                ok = gReadyM == 3 ? blocks::generate(r.prev, r.cur, dst, r.full, r.sd, (gSet.genSmallFast ? blocks::kSmall : 0) | (gSet.genSides ? blocks::kSides : 0) | (gSet.genOutline ? blocks::kStill | blocks::kBand | blocks::kBorder : 0) | (gSet.genSharp ? blocks::kCrisp | blocks::kDetail : 0)) : gReadyM == 4 ? mfxgen::generate(r.prev, r.cur, dst) : flyhigh::generate(r.prev, r.cur, dst, r.full, r.sd);
                if (!ok && gReadyM == 4 && mfxgen::declined()) { tried = false; back = true; } // handed back the newer frame (a change of scene): no frame, no failure
                else if (!ok && fails == 0) logLine("frame generation: a frame failed (%s)", gReadyM == 3 ? "block generator" : gReadyM == 4 ? "metalfx generator" : "second generator");
            } else if (sizeOk && gWanted == r.ticket && CVPixelBufferPoolCreatePixelBuffer(NULL, dstPool, &dst) == kCVReturnSuccess) {
                tag709(dst);
                VTFrameProcessorFrame *fp = [[VTFrameProcessorFrame alloc] initWithBuffer:r.prev presentationTimeStamp:CMTimeMake(0, 30000)];
                VTFrameProcessorFrame *fc = [[VTFrameProcessorFrame alloc] initWithBuffer:r.cur presentationTimeStamp:CMTimeMake(1001, 30000)];
                VTFrameProcessorFrame *fd = [[VTFrameProcessorFrame alloc] initWithBuffer:dst presentationTimeStamp:CMTimeMake(500, 30000)];
                VTLowLatencyFrameInterpolationParameters *p = [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:fc previousFrame:fp interpolationPhase:@[@0.5f] destinationFrames:@[fd]];
                NSError *err = nil;
                tried = true;
                bool dd = det && detail::begin(r.prev, r.cur, r.fprev, r.fcur, gSet.genTrust); // the vectors are made beside apple's call
                ok = p && [proc processWithParameters:p error:&err];
                if (!ok && fails == 0) logLine("frame generation: a frame failed%s%s", err ? ": " : "", err ? err.localizedDescription.UTF8String : "");
                if (dd && !ok) detail::drop();
                CVPixelBufferRef big = dd && ok ? detail::finish(dst, kVecWait) : NULL;
                if (big) { tag709(big); CFRelease(dst); dst = big; } // else the small one, as without it
                if (det) gDetRun = big ? std::min(gDetRun + 1, 1000) : 0;
            }
            // a session can start fine and then fail every frame. it still said "ready" then and nothing was generated:
            // start a new one, and give up (visible in the overlay) if that keeps failing too
            if (ok) fails = restarts = 0;
            else if (tried && ++fails >= 30) {
                fails = 0;
                if (++restarts > 2) { gState = 3; logLine("frame generation: keeps failing, stopped until it is turned off and on"); }
                else { gReadyW = gReadyH = 0; logLine("frame generation: 30 frames failed in a row, starting a new session"); }
            }
            double ms = (nowSec() - t) * 1000;
            bool keep = ok && gWanted == r.ticket;
            os_unfair_lock_lock(&gLock);
            CVPixelBufferRef old = gResult;
            gResult = keep ? dst : NULL;
            gResultTicket = r.ticket;
            gResultBack = back;
            if (ok) { gS.sumMs += ms; gS.n++; if (ms > gS.maxMs) gS.maxMs = ms; gPeak = fmax(ms, gPeak.load() * 0.995); gLast = ms; }
            if (ok) { gRing[gRingAt] = (float)ms; gRingAt = (gRingAt + 1) % 120; if (gRingN < 120) gRingN++; }
            if (r.ready) { gS.waitSum += wait; gS.waitN++; if (wait > gS.waitMax) gS.waitMax = wait; }
            dispatch_semaphore_t tell = gTell;
            gTell = nil;
            os_unfair_lock_unlock(&gLock);
            if (tell) dispatch_semaphore_signal(tell);
            if (old) CFRelease(old);
            if (dst && !keep) CFRelease(dst);
            let(r.prev, r.cur, r.fprev, r.fcur);
            dispatch_semaphore_signal(gDone);
        }
    }
    if (gReadyM) ownStop();
    if (detUp) detail::stop();
    if (proc) [proc endSession];
    if (dstPool) CVPixelBufferPoolRelease(dstPool);
    os_unfair_lock_lock(&gLock);
    Req r = gReq;
    bool had = gPending.exchange(false);
    CVPixelBufferRef res = gResult;
    gResult = NULL;
    os_unfair_lock_unlock(&gLock);
    if (had) let(r.prev, r.cur, r.fprev, r.fcur);
    if (res) CFRelease(res);
    dropAt();
    dispatch_semaphore_signal(gStopped);
}

void startThread() {
    gDone = dispatch_semaphore_create(0);
    gAtDone = dispatch_semaphore_create(0);
    if (!available()) return;
    if (@available(macOS 26.0, *)) {
        gStopped = dispatch_semaphore_create(0);
        NSThread *th = [[NSThread alloc] initWithBlock:^{ loop(); }];
        th.qualityOfService = NSQualityOfServiceUserInteractive;
        th.name = @"frame generation";
        [th start];
    }
}

// --self-test: genmulti's snapping, the quarters each output mode asks of a pair, and the drop rule
int multiTest() {
    int bad = 0;
    char w[160];
    auto check = [&](const char *what, bool ok) { printf("%s %s\n", ok ? "ok  " : "FAIL", what); bad += !ok; };
    const float in[] = {0.05f, 0.125f, 0.13f, 1 / 3.f, 0.37f, 0.4f, 0.6f, 0.63f, 2 / 3.f, 0.87f, 0.875f, 0.95f}, want[] = {-1, -1, .25f, .25f, .25f, .5f, .5f, .75f, .75f, .75f, -1, -1};
    bool ok = true;
    for (int i = 0; i < 12; i++) ok &= quarterOf(in[i]) == want[i];
    check("every in-between: a slot takes the nearest quarter, within an eighth of a real frame the real one", ok);
    { OutPairs o; o.mark(5); o.mark(6); bool two = o.has(5) && o.has(6); o.mark(7);
      check("every in-between: a probe still out when the next kept-out pair is asked stays out of the budget, the third pushes the first out",
            two && !o.has(5) && o.has(6) && o.has(7) && !o.has(-2)); }
    gProbePair = 9; gOutPair.mark(9); gOutPair.mark(10);
    dropAt(); // the output rate starts over: its pair ids start at 0 again
    check("every in-between: starting over forgets the probe pair and the pairs kept out", gProbePair == -1 && !gOutPair.has(9) && !gOutPair.has(10));
    auto set = [](const float *t, int n) { float q[kAtMax]; int m = quarters(t, n, q); std::sort(q, q + m); std::string s; for (int i = 0; i < m; i++) s += (i ? " " : "") + std::to_string((int)lround(q[i] * 4)) + "/4"; return s; };
    const float x2[] = {.5f}, x3[] = {1 / 3.f, 2 / 3.f}, x4[] = {.25f, .5f, .75f};
    check("every in-between, times 2: 1/2 (one call, as without)", set(x2, 1) == "2/4");
    check("every in-between, times 3: 1/4 and 3/4 (the thirds' nearest, a twelfth of a gap off)", set(x3, 2) == "1/4 3/4");
    check("every in-between, times 4: 1/4, 1/2, 3/4", set(x4, 3) == "1/4 2/4 3/4");
    { // following the gap (times 2): as many as the gap is long. a usual gap, one and a half (50 ms at 30 fps), two, three
        std::string got;
        for (double g : {1.0, 1.5, 2.0, 3.0}) {
            int n = (int)lround(g * 2);
            float t[kAtMax];
            for (int i = 1; i < n; i++) t[i - 1] = (float)i / n;
            got += (got.empty() ? "" : ", ") + set(t, n - 1);
        }
        snprintf(w, sizeof w, "every in-between, times 2 following the gap, gaps 1, 1.5, 2, 3: %s", got.c_str());
        check(w, got == "2/4, 1/4 3/4, 1/4 2/4 3/4, 1/4 2/4 3/4");
    }
    // every refresh at H from F fps: the slots' positions in each pair, at every phase of the refreshes against the
    // frames (32 steps of a refresh). at most 3 quarters a pair, no slot further than an eighth of a gap from what it shows
    for (int F : {30, 60})
        for (int H : {60, 100, 120, 144}) {
            double err = 0, err0 = 0;
            int most = 0, used = 0, used0 = 0; // 0: in step (a refresh on a real frame, as the planner's lattice puts it)
            for (int o = 0; o < 32; o++) {
                long pair = -1;
                float t[kAtMax];
                int n = 0;
                for (int k = 0; k <= 2 * H; k++) {
                    double c = (k + o / 32.0) / H * F, ph = c - floor(c);
                    long p = (long)floor(c);
                    if (p != pair || k == 2 * H) {
                        float q[kAtMax];
                        int m = quarters(t, n, q);
                        most = std::max(most, m);
                        for (int i = 0; i < m; i++) used |= 1 << (int)lround(q[i] * 4), used0 |= o ? 0 : 1 << (int)lround(q[i] * 4);
                        pair = p; n = 0;
                    }
                    if (ph < 1e-9) continue; // on a real frame
                    float qx = quarterOf((float)ph);
                    double e = fabs(ph - (qx > 0 ? qx : ph < 0.5 ? 0 : 1));
                    err = fmax(err, e);
                    if (!o) err0 = fmax(err0, e);
                    if (n < kAtMax) t[n++] = (float)ph;
                }
            }
            std::string q;
            for (int i = 1; i < 4; i++) if (used >> i & 1) q += (q.empty() ? "" : " ") + std::to_string(i) + "/4";
            snprintf(w, sizeof w, "every in-between, every refresh at %d hz from %d fps: %s, at most %d a pair, off by up to %.3f of a gap (%.3f in step)", H, F, q.empty() ? "none" : q.c_str(), most, err, err0);
            bool exp = most <= 3 && err <= 0.125 + 1e-6;
            if (H == F) exp &= !used0; // in step every refresh a real frame
            if (F == 30 && H == 60) exp &= used0 == 1 << 2 && used == (1 << 1 | 1 << 2 | 1 << 3) && err0 < 1e-6; // in step 1/2 only; out of step (even late frames) 1/4 and 3/4
            if (F == 30 && H == 120) exp &= most == 3 && err0 < 1e-6;
            if (F == 30 && H == 100) exp &= fabs(err0 - 0.1) < 1e-6 && most == 3;
            check(w, exp);
        }
    // the drop rule: 1 ms after the ask, a call of 11 ms fits a 33 ms gap and not a 16.7 ms one, nor 25 ms after the ask
    check("every in-between, drop rule: quarters only while the call is out 2 ms before the next pair",
          multiFits(1, 11, 33.4) && !multiFits(1, 22, 16.7) && !multiFits(25, 11, 33.4) && multiFits(1, 13.6, 16.7) && !multiFits(1, 13.8, 16.7));
    { // the drop rule's choice: the most quarters that fit, the middle alone as a last resort, never more than asked
        const float all[3] = {0.25f, 0.5f, 0.75f}, outer[2] = {0.25f, 0.75f}, mid[1] = {0.5f};
        float o[3];
        int a = multiPick(outer, 2, 0, 9.84, 33.4, o);    // 30 fps at 1280x720: both
        int b = multiPick(all, 3, 0, 20.3, 16.7, o);      // 60 fps at 1536x864: two of three (13.8 ms)
        bool bmid = b == 2 && (o[0] == 0.5f || o[1] == 0.5f);
        int c = multiPick(outer, 2, 0, 20.3, 16.7, o);    // 1/4 and 3/4 there: one of them
        bool cone = c == 1 && o[0] != 0.5f;
        int d = multiPick(outer, 2, 25, 9.84, 33.4, o);   // asked 25 ms late: nothing fits, no middle asked
        int e = multiPick(all, 3, 25, 9.84, 33.4, o);     // the middle alone (3.5 ms)
        bool emid = e == 1 && o[0] == 0.5f;
        int f = multiPick(all, 3, 40, 9.84, 33.4, o);     // too late for anything: the middle, as without
        bool fmid = f == 1 && o[0] == 0.5f;
        int g = multiPick(mid, 1, 0, 9.84, 33.4, o);
        check("every in-between, drop rule: the most quarters that fit, else the middle if asked", a == 2 && bmid && cone && d == 0 && emid && fmid && g == 1);
    }
    { // the drop rule does not latch shut (review): 400 pairs at a gap through multiRule, as the renderer asks, all three
        // wanted. a call's time as for all three: usual, else slow for the pairs in slow (the first is cold, not learnt,
        // as framegen does). of the last 200, how many asked what the usual time allows (a probe counts too); and how
        // many asked all three where the usual time does not allow it
        // probeMs: what a probe measures (0: as the others); ends: 1/4 + 3/4 asked, not all three
        struct Case { double gap, usual, guess; std::vector<std::pair<int, double>> slow; int from, to; double spell, probeMs = 0; bool ends = false; };
        auto run = [](const Case &c, int &over) {
            MultiRule s;
            const float all[3] = {0.25f, 0.5f, 0.75f}, ends[2] = {0.25f, 0.75f};
            const float *ask = c.ends ? ends : all;
            int n = c.ends ? 2 : 3;
            float o[3], right[3];
            int kr = multiPick(ask, n, 0, c.usual, c.gap, right), good = 0, calls = 0;
            over = 0;
            for (int p = 0; p < 400; p++) {
                double t = p * c.gap / 1000;
                bool cut, probe;
                int k = multiRule(s, ask, n, t, c.guess, c.gap, true, o, cut, probe);
                if (k > 1 || (k && o[0] != 0.5f)) {
                    double ms = p >= c.from && p < c.to ? c.spell : c.usual;
                    for (auto &x : c.slow) if (x.first == p) ms = x.second;
                    if (probe && c.probeMs) ms = c.probeMs;
                    multiLearn(s, ms, t, c.guess, !calls++, probe); // the first is cold
                }
                if (p >= 200) { good += probe || (k == kr && !memcmp(o, right, k * sizeof o[0])); over += k == 3 && kr < 3; }
            }
            return good;
        };
        { // the renderer passes out == q: a probe must still ask what it picked from all it was asked (review of the fix)
            MultiRule s;
            for (int i = 0; i < 3; i++) multiLearn(s, 40, 0, 10.5, false, false); // 40 ms for all three, the start value 10.5
            float q[3] = {0.25f, 0.5f, 0.75f};
            int probes = 0, full = 0;
            for (int p = 0; p < kProbe * 2; p++) {
                float w[3] = {0.25f, 0.5f, 0.75f};
                bool cut, probe;
                int k = multiRule(s, w, 3, 0, 10.5, 16.7, true, w, cut, probe); // only the middle fits, but for probes
                if (probe) { probes++; full += k == 3 && !memcmp(w, q, sizeof q); }
            }
            check("every in-between, drop rule: a probe asks what it picked, also when out is q", probes == 2 && full == 2);
        }
        { // a pair let through after the rule was shut is marked (kept out of the budget's rings), the next one not
            MultiRule s;
            for (int i = 0; i < 3; i++) multiLearn(s, 40, 0, 21, false, false); // 1536x864, 40 for all three: shut
            const float ends[2] = {0.25f, 0.75f};
            float o[3];
            bool cut, probe, ok = true;
            ok &= multiRule(s, ends, 2, 0.1, 21, 16.7, false, o, cut, probe) == 0 && s.shut && !s.after;
            ok &= multiRule(s, ends, 2, 2.1, 21, 16.7, false, o, cut, probe) == 1 && !s.shut && s.after; // 2 s old: the start value
            ok &= multiRule(s, ends, 2, 2.12, 21, 16.7, false, o, cut, probe) == 1 && !s.after;
            check("every in-between, drop rule: the first pair after it was shut is kept out of the budget, the next counts", ok);
        }
        int o1, o2, o3, o4, o5, o6, o7, o8, o9, o10;
        // the review's cases, as times for all three (a 3/4-alone call / 0.68): 1280x720 at 60 fps one 15.2 ms call;
        // 1536x864 at 30 fps one 31.9; 1536x864 at 60 fps a slow second call (17.7 for 3/4 alone, the first is cold) and
        // a 21.7 later; 1344x768 at 60 fps a slow second call (18.5); a slow spell of 100 calls that ends; a slow
        // machine (15.2 every call at 1280x720, 60 fps: never all three but for probes)
        int a = run({16.7, 9.8, 10.5, {{4, 15.2}}, 0, 0, 0}, o1);
        int b = run({33.4, 20.3, 21, {{40, 31.9}}, 0, 0, 0}, o2);
        int c = run({16.7, 20, 21, {{0, 30}, {1, 26}, {100, 31.9}}, 0, 0, 0}, o3);
        int d = run({16.7, 16.5, 17, {{0, 30}, {1, 27.2}}, 0, 0, 0}, o4);
        int e = run({33.4, 20.3, 21, {}, 20, 120, 31.9}, o5);
        int f = run({16.7, 15.2, 10.5, {}, 0, 0, 0}, o6);
        int g = run({16.7, 20, 21, {{150, 26}, {151, 26}}, 0, 0, 0}, o7); // two slow in a row: the 90th leaves them out
        int h = run({16.7, 20, 21, {{100, 26}, {101, 26}, {102, 26}}, 0, 0, 0}, o8); // three: cut until they are 2 s old
        check("every in-between, drop rule through the renderer's rule: one slow call, a cold one or a slow spell does not shut it",
              a >= 190 && b >= 190 && c >= 190 && d >= 190 && e >= 190 && g >= 190 && h >= 170);
        check("every in-between, drop rule: a machine too slow for all three asks them only on probes", f >= 190 && o6 <= 200 / kProbe + 1);
        // review, final pass: 1536x864 at 60 fps, 1/4 + 3/4 asked, a slow first second shuts it and every probe measures
        // 23 (slow as they were, 22-25): the probes must not hold it shut once the slow calls are 2 s old
        int i = run({16.7, 20, 21, {}, 0, 60, 23, 23, true}, o9);
        check("every in-between, drop rule: slow probes do not hold it shut", i >= 190);
        // and a machine that slow (32 every call, 1/4 + 3/4): mostly cut, it opens now and then on the start value
        int j = run({16.7, 32, 21, {}, 0, 0, 0, 0, true}, o10);
        check("every in-between, drop rule: a machine too slow for 1/4 + 3/4 stays mostly cut", j >= 190);
    }
    return bad;
}

void stopThread() {
    if (!gStopped || gQuit.exchange(true)) return;
    dispatch_semaphore_wait(gStopped, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
}

}
