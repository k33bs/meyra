// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
#pragma once
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <string>

// capture -> (optional frame generation) -> levels -> dither removal -> upscale (metalfx, apple super resolution, fsr 1 or sgsr 1) -> sharpen -> screen.
// with enhance on a small net (nets.h) takes the upscaler's place, at any window size.
// the capture side only parks the newest frame; a dedicated render thread draws it.
namespace renderer {

struct Stats {
    int in = 0, nosignal = 0, late = 0, real = 0, repeats = 0, nearRepeats = 0, superseded = 0, drawn = 0, shown = 0;
    int gapN = 0, gapBad = 0; double gapMax = 0; // on-screen spacing between consecutive frames. bad = more than 4.5 ms off a whole number of frame times
    int notShown = 0;                            // presented but never reached the screen
    int rolled = 0;                              // frames with the picture shifted vertically, dropped
    int drained = 0;                             // frames left out because the display's queue had backed up: repeats in plain passthrough, generated frames
    int yielded = 0;                             // rateYield: made frames left out (or not asked) so the game frame after them keeps its refresh
    int gen = 0, genLate = 0, genSkipped = 0;    // generated frames shown, not ready in time, too much motion
    int aheadShown = 0, aheadHeld = 0, aheadHolesN = 0; double aheadHoles = 0, aheadGain = 0; // guess ahead: guesses shown (also in gen), of those the real frame again for a change of motion, their holes, the brake's gain summed
    int genNext = 0;                             // of those shown: not ready when due and put up when they came (genLateNext)
    int genBack = 0;                             // pairs the metalfx generator handed the real frame back for: no made frame, not late
    int sr = 0, srLate = 0;                      // frames through apple super resolution, frames that fell back to metalfx (scaler busy or late)
    double gpuSum = 0, gpuMax = 0; int gpuN = 0; // per drawn frame, all its command buffers
    double gpuBusy = 0;                          // the same, summed
    int net = 0, netKept = 0, netBare = 0;       // enhance net: times it ran, frames that got its kept work instead (enhanceReal, enhanceHold), generated frames with nothing kept to take
    double netPx = 0;                            // pixels through its passes: input pixels x passes, summed over the runs
    int noiseRaw = 0;                            // real frames shown unfiltered with the noise filter on (busy, not done in time)
    double convSum = 0; int convN = 0;           // 422 -> 420 conversion for the interpolator
    double tickMax = 0, drawableMax = 0, schedLateMax = 0;
    double toPresSum = 0; int toPresN = 0;       // real frame arrival -> present call
    double toGlassSum = 0, toGlassMax = 0, toGlassMin = 1e9; int toGlassN = 0; // real frame arrival -> on screen
    double lagSum = 0; int lagN = 0;             // capture time -> arrival, where the source knows its capture time
    int darkest = 255;                           // lowest sampled luma, shows which range the source really sends
    // the experimental switches, for their own log line
    int cuts = 0, flashes = 0;                   // cutTest: pairs called a cut, and pairs that looked like one and were a flash
    int repOver = 0; float repShift = 0;         // repeatTol: among the frames called repeats, the most samples over the band and the largest block shift
    double ptsJit = 0, ptsMargin = 0; int ptsIgnored = 0, ptsMoved = 0, ptsResets = 0; // ptsTime: mean deviation and margin in ms, samples ignored / followed / clock restarts since the source began
    // for the overlay's order line: how many of the drawn frames went through each stage (kDid*)
    int did[16] = {};
    // gpu ms per stage (kSt*), summed over the command buffers measured (stageN), and those buffers' whole gpu time.
    // on unless -stageTimes NO
    double stage[11] = {}, stageCb = 0; int stageN = 0;
    // content time: every frame shown carries the time of the content it shows (a real frame its own, a generated one
    // a + t · gap). step: how far content moved from one present to the next against how far apart the two were,
    // off = more than 2 ms apart. at the present call (call*) and on the glass. glass - content: every frame, not only real ones
    int callN = 0, callOff = 0; double callErr = 0, callMax = 0;
    int stepN = 0, stepOff = 0; double stepErr = 0, stepMax = 0;
    double cGlassSum = 0, cGlassMax = 0, cGlassMin = 1e9; int cGlassN = 0;
    int leftOut = 0;                             // samples of the delay left out for the audio (audioout::delaySample)
    double cNewSum = 0; int cNewN = 0;           // the same over frames whose content moved on from the one before: what audio and the delay go by (a held picture would add its age)
    // any rate (gSet.rate): slots presented as a real picture, a generated one, the nearer real one because the
    // in-between asked for was not made in time (late) or could not be asked for (fall: this generator makes the middle
    // only, or it is not up), the same picture again (held), and slots passed over because the render thread came late
    int slotReal = 0, slotGen = 0, slotLate = 0, slotFall = 0, slotHold = 0, slotSkip = 0;
    int slotMid = 0;                             // of slotFall: off the middle, with a generator that makes the middle only
};
// any rate: what the planner is doing, for the overlay and the log
struct RateInfo { bool on = false; int mode = 0, why = 0, rises = 0, steps = 0, late = 0, pauses = 0, held = 0; double num = 0, d = 0, budget = 0, period = 0, screen = 0, lag = -1, hz = 0, cushion = 0;
                  bool even = false; double speed = 0, level = 0; long counted = 0, byArrival = 0, capped = 0; // even: rateEvenLate's content clock runs (slots.h Clock): its speed now (usual gap / step), level (arrival - content), pictures by count, by arrival, held under the cushion // the planner's (slots.h), period: of the output. screen: its hz, when it took fewer slots than asked. lag: hand-over to glass as the drain saw it, -1 not on a screen. hz: the screen's refresh as measured (else its mode's), cushion: the delay held on purpose (rateCushion)
                  int net = 0, netTrips = 0; double netGpu = 0, netSlot = 0, netLate = 0, netAgain = 0;
                  bool catchUp = false; long caught = 0, lateOut = 0; // rateCatchUp acting (the planner has it), catch-ups so far, late pictures kept out of the peak // rateEnhanceMade: 0 off, 1 the net runs on made frames too, 2 idle (no net chosen), 3 stepped aside (the gpu p95 a frame and the slot in ms, the late share of made slots, s until it tries again; trips so far); 4 idle (the chain has no net after the interpolator)
                  int phase = 0, phaseK = 0; double phaseHeld = 0; }; // ratePhase: 0 off, 1 acting (every phaseK-th refresh, phaseHeld the share of slots that waited), 2 idle: not a whole 2 or more refreshes a slot, 3 idle: variable refresh, 4 idle: rate 2 lines up already, 5 idle: nothing on the glass yet
RateInfo rateInfo();
bool rateClock();                // the output rate runs and times its pictures by the capture clock (unless -rateClock NO)
// a generated frame, dither removal and the enhance net before the interpolator, dither removal, the net after dither
// removal / before it / after the upscaler, sharpening before the upscaler, upscalers by lastSize's numbers
// (kDidUp + 1 = metalfx ...), the net's picture filtered down to the window, sharpening
enum { kDidGen, kDidPreD, kDidPreE, kDidD, kDidE0, kDidE1, kDidE2, kDidSharpFirst, kDidUp, kDidDown = kDidUp + 6, kDidSharp, kDidN };
// kStBetween: what was encoded between two of our passes without being one, the enhance net and / or metalfx
enum { kStConvert, kStDither, kStEnhance, kStUpscale, kStBetween, kStShrink, kStSharpen, kStOverlay, kStStab, kStBands, kStClarity, kStN };
static_assert(kStN <= 11, "Stats::stage holds 11");

bool init(NSString *shaderSource, std::string &err);
CAMetalLayer *layer();
void startThread();
void stopThread();                   // at quit, before anything it uses goes away
void setScale(double backingScale);  // main thread, for the overlay size

// sources call these
void beginSource(double frameDur, bool sameSource); // before a source starts: forget the previous one (levels survive a restart of the same source)
void setFrameDur(double sec);
bool assuming30();
bool generatingNow();                // frame generation ran on the last tick (the source's format and size, the generator ready)
int aheadWhy();                      // guess ahead: guess::kActs, or why it does not act (guess::words), guess::kOff while it is off
int aheadHow();                      // guess ahead: the switches a guess is made with (blocks.h)
int aheadSelfTest(NSString *shaderSource); // --self-test: the still rule on a guess of a thing moving over still ground. prints, returns failures
int aheadPer();                      // guess ahead: refreshes of the screen in a signal tick, 1 while no guess goes up between ticks (guess::refreshesOf)
bool repeatAltLocked();
struct AltGuardStats { int n = 0, over = 0, blocked = 0; double sum = 0; float max = 0; }; // see renderer.mm gGuard
bool altGuardOn();                   // repeatAlt's guard: off with -repeatAltGuard NO
AltGuardStats altGuardTake();         // repeatAlt: the guard's figures since the last call (the log, once a second)              // repeatAlt: the rhythm is taken now
int assume30Turns();                 // assume30: how often the phase was turned since the last call
void applyColour();                  // main thread: gSet.colour changed
void applyDrawables();               // main thread: gSet.drawables changed
void signalChanged();                // the source's signal changed format: levels detection starts over
// capture thread, takes over the caller's +1. pts: the frame's timestamp on the capture device's own clock in seconds
// (any start, only its steps count), -1 without one
void submit(CVPixelBufferRef pb, double arrival, double captured, bool late, double pts = -1);
void noSignalFrame();

void clear();                        // put a black picture up once (signal lost, source stopped)
void setHud(id<MTLTexture> t);       // main thread, null hides
void setLabels(id<MTLTexture> t);    // main thread: the compare view's captions, as wide as the picture
std::string compareNames();          // the stages the compare view shows, left to right, joined by '|'. empty: not showing
void snapshot(NSString *path);       // save the next drawn frame as it leaves the chain (png, without overlay)
// replay numbers its frames, and tests ask for snapshots by number (hidden: -snapFrames 16,16g -snapDir DIR, from
// -snapFrom seconds on). 16 is that frame, 16g the generated frame shown just before it. saved as f016.png, f016g.png
static const CFStringRef kFrameKey = CFSTR("MeyraFrame");
void replayLoop(int n);              // replay source: the nth pass over its frames begins
int snapsLeft();                     // numbered snapshots still to be saved, -1 when none were asked for
int chainNow();                      // the chain as it runs right now (common.h), which a schedule or a missing part can make another than the one asked for
Stats takeStats();
bool fullRange();
// the letterbox crop (letterboxCrop) as drawn last: where the whole picture went (all, past the drawable's edges) and
// its part that shows (shown), drawable pixels, x y w h from the top left. w 0: no crop, the picture is at the fit
void cropRects(int all[4], int shown[4]);
// the sides-only stretch as drawn last: r, how many times wider than the fit the picture went (1: none), and the half
// width in the middle kept at the fit's scale. with cropRects' all: picture x (-1..1 across it at the fit) lands at
// y = x for |x| <= centre, else centre + m t + (r - 1) t^3 with t = (|x| - centre) / m, m = 1 - centre, sign kept, y
// in the fit's half widths from all's middle
void stretchNow(float &r, float &centre);
bool cropOn(); // the letterbox crop holds a band now (cropRects is also set by the stretch alone)
void lastSize(int &w, int &h, int &fitW, int &fitH, int &upscaler); // upscaler that ran last: 0 none or plain, 1 metalfx, 2 apple super resolution, 3 fsr 1, 4 sgsr 1, 5 hashed filters
std::string extraText(int which, const Stats &s); // enhanceReal (0), enhanceHold (1), superSample (2): "off", "acting: ..." or "idle: why"
int enhanceRan();                   // the enhance net the last frame went through, 0 = none (off, still starting, cannot run)
int bandState();                    // banding removal on the last frame shown: 0 off, 1 on, 2 idle: the picture is too small, -1 could not be set up
int clearState();                   // clarity, the same
bool stabRan();                     // stabilise steadied a frame in the last half second (it steps aside while frames are made)
double genBudgetMs();  // early schedule: how long after its real frame arrived a generated frame is due, as last planned
bool genLateRoom();    // genLateNext has room to act on this screen and schedule
int genSmallNow();    // the smaller size frames are being generated at (genSmall's number, with a 1080p source), 0 = full size
bool genSizeNow(int &w, int &h); // the size apple's interpolator is handed a copy at now (genSmall's or genFit's), false: the source's own
int genFitNow();      // genFit for the source now: 0 not asked or not needed, 1 fitted, -1 over the limit and no size found
bool detailNow();     // gendetail acts: genSmall 1 at work, the noise filter off (the shown real frames are then the raw ones it takes its detail from)
bool deepNow();                      // apple super resolution and frame generation are taking turns right now
int chromaRealNow();                 // chromaReal, what the last real frame was drawn from: 1 the 4:2:2 copy, 2 a 2vuy frame as it came (nothing to do), 3 a filtered picture,
                                     // 4 the source's own 4:2:0, 5 the copy, but apple super resolution's tiles are 4:2:0 again; 0 none yet
int cflState();                      // chromaLuma's shaders: 0 not asked for, 2 being built, 1 ready, -1 failed
int chromaFixState();                // chromaReal's fix pass of made frames (with chromaLuma's when that is on): the same states
bool cflNoView();                    // chromaLuma: a 2vuy frame in the last second took no rgba8 view and was read the plain way
int compareOrigNow();                // the compare view's original half: 1 the picture as converted (chromaReal, chromaLuma in it), 2 the raw frame the plain way, 0 none yet
int chromaSelfTest(NSString *shaderSource); // --self-test: colour from brightness and real frames' colour on made-up planes, toNV's 4:2:2 copy. prints, returns failures
int siteSelfTest(NSString *shaderSource); // --self-test: colour position and the exact 4:2:2 read on made-up frames. prints, returns failures
int comboSelfTest(NSString *shaderSource); // --self-test: the colour switches together (colour from brightness with colour position, the 4:2:2 copy, the fix pass). prints, returns failures
int buildSelfTest(NSString *shaderSource); // --self-test: show()'s choice of shader build, the build not ready, another ready, the build arriving. prints, returns failures
// colour position applies to the source's own 4:2:2 only. kind: 0 a capture device, 1 replay, 2 replay told to apply it
// (-chromaReplay YES). markNotOwn: a 2vuy frame that is not the device's own 4:2:2 (converted here or by macos)
void setSiteSource(int kind);
void markNotOwn(CVPixelBufferRef pb, int why); // why: 1 an rgb signal converted here, 4 2vuy macos made from another layout of the device
// the overlay's rows, as the last frame shown had them: 0 not set, 1 on, 2 setting up, -1 could not be set up, idle
// 3..8 (renderer.mm show(): position 3 rgb signal, 4 4:2:0 source, 5 replay, 6 passthrough, 8 macos converted; read once 3 colour from
// brightness in its place, 4 frames through 4:2:0, 6 passthrough, 7 no rgba8 view)
int siteSrcOf(int kind, OSType fmt, int mark); // pure: 0 the position applies, else why not (sitePosState's reasons, by setSiteSource's kind, the format, markNotOwn's why)
int sitePosState();
int readOnceState();
void fitSize(size_t dw, size_t dh, size_t W, size_t H, size_t &fw, size_t &fh); // the picture inside a drawable, as show() places it (centred)
float hudLocked();                   // hud lock: share of the picture locked at the last count, -1 while there is none

}
