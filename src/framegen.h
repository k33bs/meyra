// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
#pragma once
#import <CoreVideo/CoreVideo.h>
#include <cstdint>
namespace fit { struct Limit; } // fit.h

// 30 -> 60 frame generation: one middle frame per real pair. by apple's low latency interpolator (macos 26+), or
// by the second generator (genModel 1, 2, flyhigh.h) when the user has its files, or by block matching (3, blocks.h)
namespace framegen {

bool available();                // os and hardware support it at all
void startThread();
void stopThread();                // at quit, after the render thread
int picked();                    // the generator chosen, as below without guess ahead
int model();                     // the generator in use: block matching while guess ahead makes the frames (guess::generator), else gSet.genModel, or 0 (apple's) while the second one's files are missing or the block generator is refused
const char *modelNote();         // "" or why the chosen generator is not the one in use
bool ready(int w, int h, int model = 0); // session up for this size and generator. asking starts (or restarts) the session
// 420v, both retained by us while needed. ready: the frames are still being written (gpu work, the noise filter),
// the thread waits, spinning, until it says yes. full, sd: range and matrix of the values (only the second generator asks).
// fullPrev, fullCur: gendetail (detail.h), the full size frames prev and cur were shrunk from; null: as without it
void request(CVPixelBufferRef prev, CVPixelBufferRef cur, bool (^ready)(void) = nil, bool full = false, bool sd = false,
             CVPixelBufferRef fullPrev = NULL, CVPixelBufferRef fullCur = NULL);
void cancel();                   // the pending request is no longer wanted
void tellWhenDone(dispatch_semaphore_t s); // once: signal s when the last request has been answered (or has failed)
bool done();                     // the last request has been answered
CVPixelBufferRef take(double graceMs); // the middle frame of the last request, +1, or null if not ready in time
bool handedBack();                // the last request got no frame because the metalfx generator handed back the real one
double peakMs();                 // slowly decaying max of recent generation times
double usualMs();                // the time 95 of 100 of the last 120 frames were made in, 0 before there are 20
double lastMs();                 // the last frame's
bool detailActs();               // gendetail made the last 20 pairs full size in a row, timed since it turned on (the budget's lower floor)
double waitPeakMs();             // the same for the time spent waiting on `ready`
const char *status();            // short text for the overlay
// genFit (fit.h): the largest frame apple's interpolator takes. macos 27 says (both class queries); before that the
// same as macos 27 says on an m4 max, 1920 a side and 1920x1080 in pixels, assumed. asked once. a session start
// refused over fewer pixels (an m1 pro on macos 26: 921600) lowers the pixels for the run
fit::Limit limit();
bool limitLearned();             // the pixels came from a refusal
const char *limitHow();          // "asked", "assumed: the system gave none" or "learned from its refusal"
void logLimit();                 // the limit into the log (once, at launch)
bool sizeOk(int w, int h);       // the interpolator asks for no padding at this size (its sourcePixelBufferAttributes). kept per size

// any rate (gSet.rate): one pair, a list of positions (0 prev, 1 cur), every frame kept by (pair, position) the moment
// it is made, nearest first in the order asked. the block generator (model 3) makes any position, how as in blocks.h
// (kTimeBlend: a cross-fade, no motion search). apple's (unless multiActs, below) and the second generator make 0.5 only, other positions are
// left out. a new request replaces one not yet picked up; the one being made goes on until it is cancelled. gap: the
// pair's content gap in seconds, positions after the first are due that much later per unit of t (see pairMs)
static const int kAtMax = 16;    // positions a request holds: 240 hz on 20 fps needs 9, times 8 in a dip more
void requestAt(CVPixelBufferRef prev, CVPixelBufferRef cur, long pair, const float *t, int n, int how, double gap, bool (^ready)(void) = nil, bool full = false, bool sd = false,
               CVPixelBufferRef fullPrev = NULL, CVPixelBufferRef fullCur = NULL); // fullPrev, fullCur: as request
CVPixelBufferRef takeAt(long pair, float t, double graceMs); // the frame nearest t (within 0.02), +1. null: not made, or not by then. older ones go
bool making();                   // any rate: a pair's frames are being made right now (the log, missed refreshes)
bool handedBackAt(long pair);     // the same for a pair of the any-rate path
bool comingAfter(long pair, float t); // a position of pair past t (by 0.02) is made, waiting or being made: not one replaced, dropped or failed
void dropAt();                   // every frame kept and the request waiting are let go (the path starts over or ends)
// guess ahead (guess.h): requestAt with blocks::kAhead in how asks for guesses past cur, at t = 1 + the step in parts of the
// pair (block matching only, another generator makes nothing for it), taken by takeAt. the pairs' numbers go up by one
// from a real frame to the next and skip one where the pair before is not to be gone by (a cut); gap: the pair's length.
// the brake (gSet.aheadBrake) shortens the step made, not the t it is taken by. aheadOf: what one was made with
struct Ahead { float holes; int turned; float gain; }; // blocks::lastHoles, lastTurned, the brake's 0..1
float aheadStepOf(float at, float gain); // the step made for a guess asked at t: what the brake left of it, times the strength pick
bool aheadOf(CVPixelBufferRef pb, Ahead &a);
double pairMs();                 // from a request to its frames, each against its own slot (made - asked - (t - t0) * gap): 95 of the last 120, 0 before 20

// genMulti, any rate with apple's generator: its session is made for the quarter grid (1/4, 1/2, 3/4) and a pair's
// quarters come from one call, each frame kept the moment it is out. every slot takes the nearest quarter, a slot
// within an eighth of a gap of a real frame the real frame. acts at 1536x864 and smaller only (1080p: all three take
// 32 of the 33 ms a pair has). the first calls are checked, a failure refuses it until frame generation is turned off and on
static const long kMultiPx = 1536 * 864;
bool multiActs();                // on, apple's session up with the quarter grid, not refused
const char *multiNote();         // "" or why it was refused (fixed text)
float quarterOf(float t);        // 0.25, 0.5, 0.75, or -1 within an eighth of 0 or 1
int quarters(const float *t, int n, float *q); // t mapped to quarters, the -1s left out, each once, in the order met
bool multiFits(double sinceMs, double callMs, double gapMs); // the drop rule: a pair's quarters only if the call is out 2 ms before the next pair
double multiMs();                // what a call for all three quarters takes here (the most of the last ones, decaying), for multiPick
// the drop rule's choice: of the quarters asked (q, n), the most whose call still fits (multiFits, its time fullMs times
// that set's share), the cheaper on a tie; the middle alone when none fits and it was asked (as without). to out, k back
int multiPick(const float *q, int n, double sinceMs, double fullMs, double gapMs, float *out);
// the drop rule's call time, as for all three: the 90th of the calls under 2 s old (up to 16; a session's first call
// and one after a pause are cold and not counted), none: guess (the size's)
struct CallTimes { float v[16]; double when[16]; int n = 0, at = 0; void add(double ms, double t); double get(double t, double guess) const; };
// the renderer's pick of the quarters a pair asks, pure (the self-test runs it the same way): multiPick with the call
// time above. of the pairs it cuts, one in kProbe goes ahead and measures again, with what the size's start value
// allows (guess), if that is more than the cut leaves (probeOk: not while detail acts, that pair's middle would come
// without it). cut, probe: what it did. out may be q
static const int kProbe = 30;
// shut: its last pick had no quarter. after: this pick is the first with one since (let through while it was shut:
// like a probe, kept out of the budget's rings)
struct MultiRule { CallTimes calls; int cutN = 0; bool shut = false, after = false; };
int multiRule(MultiRule &s, const float *q, int n, double t, double guess, double gapMs, bool probeOk, float *out, bool &cut, bool &probe);
void multiLearn(MultiRule &s, double ms, double t, double guess, bool cold, bool probe); // a finished call, ms as for all
// three: nothing from a cold one (the session's first, or after a pause), a probe's only when under the time in force
int multiAsk(const float *q, int n, double gapMs, long pair, bool probeOk, float *out); // the renderer's: multiRule on this session's
int multiNow();                  // the last second: 0 as asked, 1 some quarters cut for time, 2 only the middle (no time)
bool multiRecent();              // ... in the last second, while it acts (detail idles then)
const char *multiLast();         // the last refusal's reason, kept after it clears ("" none)
int multiParked();               // calls given up on and still running (their sessions wait to be ended)
void multiCut(int where);        // the drop rule cut a pair: 0 in the renderer before asking, 1 in here after the ready wait
void multiCuts(long &before, long &after); // and how often since the last read (the per-second log line)
int multiTest();                 // --self-test: the mapping per output mode and the drop rule

struct Stats { int n = 0; double sumMs = 0, maxMs = 0; int waitN = 0; double waitSum = 0, waitMax = 0; };
Stats takeStats();

// the frame log (blocks::measure on: renderer -frameLog), any rate with the block generator only. every made frame
// carries its pair's figures as an attachment. pair: solves counted since launch, from 1 (the path's own pair numbers
// start over with it, this does not); gapMs: the pair's content gap as asked (requestAt's gap); vx .. unfit as
// blocks::Figures, nan where the solve had none; fall: this frame's
struct Figures { long pair; float gapMs, vx, vy, len, err, unfit, fall; };
bool figuresOf(CVPixelBufferRef pb, Figures &f);
// for the log's "pairs" line: what was solved and made since the last call. gap: the first 64 gaps, ms
struct PairStats { int n = 0, nFig = 0, nGap = 0; float gap[64]; double lenSum = 0, lenMax = 0, vxSum = 0, vySum = 0, errSum = 0, unfitSum = 0;
                   int fallN = 0; double fallSum = 0, fallMax = 0; };
PairStats takePairStats();

}
