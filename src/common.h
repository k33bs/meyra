// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
#pragma once
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#include <atomic>
#include <string>
#include <vector>

double nowSec();                         // CACurrentMediaTime, host clock in seconds
double sinceStart(double t = 0);         // seconds since launch, now or at host time t
void logOpen(const char *path);          // also write log lines to this file
void logLine(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
std::vector<std::string> logTail(int n);  // the last n log lines (up to 64 are kept), oldest first, for the debug report
void logPin(const char *fmt, ...) __attribute__((format(printf, 1, 2))); // a log line also kept apart (the last 40), so start-up facts stay in the report
std::vector<std::string> logPinned();     // those, oldest first
// the debug report: event lines kept apart from the per-second ones (frame generation's state, the window's, a
// starved capture), so a minute of per-second lines does not push them out of the last 64. logKept: which those are
int logKept(const std::string &line);    // which kind of event line it is, -1 none
std::vector<std::string> logKeptLines();  // the last 8 of each kind, oldest first
void logRemember(const char *line);       // into the rings as logLine does, without printing (--self-test)
// text cut to a fixed size can end inside a character, and foundation then refuses the whole string (the debug
// report came out empty). utf8Trim: a partial character at the end goes. utf8Valid: every bad byte becomes U+FFFD
void utf8Trim(char *s);
std::string utf8Valid(const std::string &s);
void makeRealtime(double periodSec);     // time constraint policy for the calling thread
std::string fourcc(uint32_t v);
void tag709(CVPixelBufferRef pb);       // mark a buffer as bt.709, which every source here is

// the chain: which stages run before the interpolator on real frames and which after, on every frame. the order
// inside each part is fixed, so a set of flags says it all. hidden key `chain`, written PRE:POST:
//   PRE   N noise filter, the interpolator gets filtered frames | n noise filter beside it: real frames are shown
//         filtered, the interpolator works on the raw ones | D dither removal | E enhance net (back at source size)
//   POST  D E U S, or SU for sharpening before the upscaler. E takes the upscaler's place
// no key = :DUS, today's order. the stages still follow their own settings (deband, enhance, upscale, sharpen): the
// chain only says where, and leaves out what it does not name
enum { kPreN = 1, kPreNSide = 2, kPreD = 4, kPreE = 8, kPostD = 16, kPostE = 32, kPostU = 64, kPostS = 128, kSharpFirst = 256, kChainSet = 512 };
int chainParse(const char *s, const char **why); // -1 and the reason when refused
std::string chainText(int bits);

// user settings, read from any thread
struct Settings {
    std::atomic<int> levels{0};          // 0 auto, 1 video range, 2 full range
    std::atomic<bool> deband{true};      // dither removal
    std::atomic<int> upscale{1};         // 0 plain (bilinear), 1 metalfx, 2 apple super resolution (metalfx until it is up), 3 edge-aware (fsr 1 easu), 4 edge-aware (sgsr 1), 5 hashed filters (ravu-lite kind: a small filter per pixel picked by the edge under it, 2x, then brought to size)
    std::atomic<int> enhance{0};         // 0 off, n = the nth net in Resources/nets, run on every frame at any window size. takes the upscaler's place
    std::atomic<int> enhanceAt{0};       // where the net sits: 0 after dither removal, 1 before it, 2 after the upscaler (on the picture at window size)
    std::atomic<float> sharpen{0.6f};    // 0 = off
    std::atomic<int> enhanceDown{0};     // how the net's 2x picture is brought down to a smaller window: 0 area (mean), 1 lanczos (keeps more of what the net added)
    std::atomic<bool> frameGen{false};
    std::atomic<bool> early{true};       // early schedule for generated frames, else on the tick
    std::atomic<bool> passthrough{false};// everything off without touching the other settings
    std::atomic<bool> audio{true};
    std::atomic<double> audioTrim{0};    // seconds, positive = later
    std::atomic<bool> audioFollow{false}; // audio > follow the picture's delay: a new delay taken at once (audioout::follow). off: halfway each second
    std::atomic<int> audioCushion{0};    // audio > ride out sound stalls: 0 off, 1 to 3 the steps of audioout::kCushion, sound delay held on purpose, 4 automatic
    std::atomic<float> audioVol{1};      // the app's own volume for the speakers, a knob place 0..1 in 5 % steps, the gain is its cube. 1: samples untouched
    std::atomic<bool> audioMute{false};  // the app's own mute, for the speakers. never saved: every start is unmuted
    std::string audioOut;                // main thread only: the output device's uid, "" = automatic (follows the system's default)
    std::atomic<int> refresh{1};         // 0 leave the display alone, 1 auto, 2 match source rate
    std::atomic<bool> overlay{false};
    std::atomic<float> genFloor{12};     // early schedule: the least time a generated frame is waited for, ms. lower = sooner on screen with a quick generator, more late frames
    std::atomic<bool> freeze{false};     // the newest real frame stays up, everything done to it still follows the switches. not saved
    std::atomic<bool> probe{false};      // -probe 1 (hidden, tests): film our own window and count what the window server showed (probe.h). command line only, never saved
    std::atomic<int> compare{0};         // 0 off. the original against the result: 1 left | right, 2 above / below, 3 diagonal, 4 side by side, 5 one above the other. every stage: 6 strips of the picture, 7 the same strip of each
    std::atomic<bool> overlayFull{false}; // the overlay lists every switch, not only what runs
    std::atomic<int> colour{0};          // how the picture's colours are handed to macos: 0 bt.709 (gamma 2.4 on macos 27), 1 srgb (lighter shadows), 2 the screen's own (unmanaged, most saturated)
    std::atomic<bool> chromaReal{false}; // experimental: while frames are made, real frames keep the source's 4:2:2 colour instead of the interpolator's 4:2:0 copy (renderer.mm kFullKey)
    std::atomic<bool> chromaLuma{false}; // experimental, colour from brightness: chroma brought to full size guided by luma (chroma from luma prediction) instead of bilinear, every frame
    std::atomic<float> chromaCb{0}, chromaCr{0}; // experimental, colour position: where the source's cb / cr samples sit, luma pixels from the left sample of their pair (0 as the standard has it, -2 .. 2). each channel read there (renderer.mm xlib)
    std::atomic<bool> chromaExact{false}; // experimental: 2vuy's chroma blended once, linearly, instead of by the gpu's 4:2:2 read and again (no frame generation, no noise filter)
    std::atomic<bool> keepRes{false};    // full screen keeps the window's resolution and stretches it, instead of rendering at the screen's
    std::atomic<bool> vsync{true};       // presents wait for the display. off: a few ms sooner, can tear
    std::atomic<bool> srPad{true};       // apple super resolution: mirrored padding around the tiles against ringing at the picture's edges
    std::atomic<bool> netHalf{false};    // enhance nets do the sums of their narrower layers (up to 24 features) in half precision: ~1.2x quicker on 4x8 and 8x24 nets, ~1.05x on 6x16, the picture within a level or two of 255
    // 1080p: apple's interpolator gets frames shrunk to a size it is quicker at, the generated frame is enlarged again. softer the smaller.
    // 0 off, 1 1280x720 (its fast size, ~4 ms instead of ~11; what "on" was while this was a switch, so a saved yes still means it), 2 1344x768, 3 1536x864
    std::atomic<int> genSmall{0};
    std::atomic<bool> genFit{true};      // a source larger than apple's interpolator takes (1440p, 4k; 1080p where a refusal says less): it gets a copy shrunk to fit and the made frame is enlarged back. fit.h. on by default: without it such a source makes no frames at all
    std::atomic<bool> genDetail{false};  // genSmall 1: the generated frame is enlarged with the fine detail of the two real frames moved in along media engine vectors (detail.h). about 0.7 ms more than 720 alone, the slow few ~1
    std::atomic<bool> genTrust{false};   // genDetail: a second vector field the other way, a side whose vector does not come back gives no detail. measured no better
    std::atomic<int> genDeadline{0};     // early schedule, how long a generated frame is waited for: 0 by the slowest recent one (decaying peak + 2.5 ms, never under genFloor), 1 by the usual (95th percentile of the last 120 + a margin, no floor)
    std::atomic<bool> genLateNext{false};// a generated frame that is not ready when due is still shown when it comes, while a refresh of the screen lies between it and its real frame. else dropped
    std::atomic<bool> gpuAwake{false};   // a tiny job keeps the gpu from clocking down between frames while a net or the second generator is in use. costs power
    std::atomic<int> genModel{0};        // who makes the generated frames: 0 apple's interpolator, 1 the second generator (flyhigh.h) working at 480 lines, 2 at 720. 1 and 2 need the user's files. 3 block matching (blocks.h), no files. 4 apple's metalfx interpolator with media engine vectors (mfxgen.h), macos 26
    std::atomic<int> genStill{0};        // how generated frames take the real frame's pixel where nothing moved: 0 hard limit (as always), 1 soft with dither allowed for, 2 metalgoose's rule, 3 the same with dither allowed for, 4 none (tests only, not in the menu)
    std::atomic<bool> srWithGen{true};   // run apple super resolution next to frame generation too, one after the other: ~9 ms more delay
    std::atomic<bool> denoise{false};    // apple's temporal noise filter on real frames, first in the chain. ~10 ms per frame on the video encoder block
    std::atomic<float> noise{0.5f};      // its strength, 0..1 (hidden). at 1 moving edges keep ~14% of the frame before, at 0.5 ~2%, flat areas come out the same
    // experimental switches, all off = as before
    std::atomic<bool> hudLock{false};     // pixels still for over a second are taken from the real frame in generated ones
    std::atomic<bool> cutTest{false};     // grid + histogram scene cut test with flash rejection, instead of the single mean difference
    std::atomic<bool> assume30{false}; // session only; opt in for known 30 fps content
    std::atomic<bool> repeatAlt{false};   // session only: repeats found by the rhythm of the steps between frames (cadence::AltLock)
    // session only, never saved: guess ahead, no wait (guess.h). real frames up on their own tick, guesses of the frames
    // past each until the next one comes (block matching only). its sub-switches, at the best trade between even steps and
    // patches that belong nowhere in a sweep of all of them over seven recordings (2026-12-24):
    // holes 0 stretched from what is next to them, 1 the real frame's own pixel (the most old picture left behind), 2 half
    // and half (the fewest patches). the brake where the camera slows, 0 off, 1 soft, 2 strong: off, it made the steps less
    // even. the last guess kept up through a late or dropped frame, not the real frame again: on, the real frame again was
    // a step back at every one. the change of motion added: off, a little more even for more patches. the real frame
    // again where motion changed: off, less even
    // the motion a guess goes by (aheadField): 0 as found, a vector a pixel. it flips from one pixel and one pair to the
    // next, about a third of what a guess flickers more than a frame in between. 1 smoothed, the search's cells as one bent
    // surface. 2 smoothed where that is within 4 px of what was found. how much of its step a guess goes, % (aheadStep): 100, 85, 70. by eye, not decided yet
    std::atomic<bool> genAhead{false}, aheadAccel{false}, aheadTurn{false}, aheadKeep{true};
    std::atomic<int> aheadHoles{2}, aheadBrake{0}, aheadField{0}, aheadStep{100};
    std::atomic<bool> repeatTol{false};   // a repeated frame may differ by a few levels (noisy usb cards), instead of exact
    std::atomic<bool> ptsTime{false};     // presents timed from the capture timestamps with a tracked offset, instead of arrival time
    std::atomic<bool> rtCapture{false};   // source > keep capture on time under load: blackmagic's callback thread in the real-time band (rtcap.h)
    std::atomic<bool> enhanceReal{false}; // the net runs on real frames only, generated ones reuse its stored change where still
    std::atomic<bool> enhanceHold{false}; // what the net adds is held steady over time where the picture is still
    std::atomic<int> look{0};            // tone curve and colour factor before the last pass: 0 off, 1 mild, 2 middle, 3 strong
    std::atomic<int> banding{0};         // experimental, banding removal (picture.h): 0 off, 1 low, 2 medium, 3 high
    std::atomic<int> clarity{0};         // experimental, clarity (picture.h): 0 off, 1 low, 2 medium, 3 high
    std::atomic<bool> superSample{false}; // upscaler runs to twice the window, then an exact area shrink
    std::atomic<int> chain{kPostD | kPostU | kPostS}; // which stages run where (hidden, see chainParse)
    // hud areas (setting hudRects, "x,y,w,h;x,y,w,h"): up to 8 rectangles in parts of the picture that take the real
    // frame's pixels in generated frames. written by the main thread only: the numbers first, then how many
    std::atomic<int> hudN{0};
    std::atomic<float> hudRect[32] = {};
    std::atomic<bool> hudShow{false};     // outline them on the picture
    // 2026-11-25 batch, all off = as before
    std::atomic<bool> genShift{false};    // block generator (genModel 3): the whole picture's shift is searched first and offered as a start vector (big pans)
    std::atomic<bool> genShiftFade{false}; // block generator, with genShift: the shifts compared with the brightness difference taken out (a fade, a flash; read in blocks)
    std::atomic<bool> genDoubt{false};    // block generator: where the warp from the frame before and the one from the frame after disagree, the side that fits its surroundings is taken
    std::atomic<bool> genSmallFast{false}; // block generator: the search keeps small fast things its coarse levels lose (blocks::kSmall). not genSmall, that is the size made at
    std::atomic<bool> genFallback{false}; // block generator, any rate: where the two warped sides still disagree, the time blend (blocks::kFallback)
    std::atomic<bool> genOutline{false};  // block generator: the followed character over moving scenery keeps its outline (blocks::kStill | kBand | kBorder)
    std::atomic<bool> genHudErase{false}; // block generator: what stood still a second (a hud) is taken out of both frames before the search and put back after (blocks::kErase, read in blocks)
    std::atomic<bool> genSharp{false};    // block generator: made frames as sharp as real ones (blocks::kCrisp | kDetail), 0.2 to 0.5 ms more a frame
    std::atomic<bool> genCutGuard{false}; // block generator, output rate: across a cut or a camera whip a real frame, not a torn made one (blocks::kWhole | kNear)
    std::atomic<bool> genSides{false};    // block generator: which side to believe where something covers or uncovers, once a pair and smoothed (blocks::kSides)
    std::atomic<bool> genEdgeGuard{true}; // metalfx generator: blocks where a pan brings picture in at the left or right edge take the motion from further in (mfxgen). -genEdgeGuard 0 (hidden, command line only, never saved)
    std::atomic<bool> repeatRoll{false};  // a late frame is only skipped when frames have been queuing for half a second, not at the first one
    std::atomic<float> grain{0};          // fine grain added in the last pass, stronger in the dark and mid tones: 0 off .. 1
    std::atomic<bool> stabilise{false};   // the frame before, moved along the picture's motion and limited to what is around now, is mixed in: steadier edges
    std::atomic<bool> lateDrawable{false};// the screen's buffer is asked for after the gpu work is written down, not before
    std::atomic<int> drawables{3};        // buffers the layer cycles through: 3, or 2 (a frame less queued, can stall)
    // any rate (renderer.mm, slots.h): output slots of their own, any content rate to any output rate. 0 = as before
    std::atomic<int> rate{0};             // 0 off, 1 a frame every tick of the signal, 2 every refresh of the screen, 3 a fixed rate (rateNum fps),
                                          // 4 times rateNum, even phases in every gap, 5 times rateNum with the count following the gap, 6 source rate, nothing in between
    std::atomic<double> rateNum{0};       // the fps for 3, the times for 4 and 5. 0: 60 resp. 2
    std::atomic<bool> rateBlend{false};   // in-betweens are a plain cross-fade by time (block generator's blend, whatever genModel says)
    std::atomic<bool> genMulti{false};    // any rate, apple's generator at 1536x864 or smaller: it makes the quarters (1/4, 1/2, 3/4) in one call, each slot the nearest (framegen::multiActs)
    std::atomic<float> rateSnap{0.1f};    // a slot this close to a real picture (share of the gap) shows the picture. 0 off
    std::atomic<bool> rateEven{false};    // pictures timed by an even content clock, not by the tick they showed up on (24 / 25 fps in a 60 hz signal)
    std::atomic<int> rateCushion{0};      // ticks of delay held on purpose (0 to 3): a game frame that much late (a dropped frame) is still in time, no hold
    std::atomic<bool> rateEvenLate{false}; // content by count, not arrival: a game that moves a fixed step a frame (most at 30) has its late frames
                                          // shown at its pace, the delay riding in the cushion (slots.h Clock). needs a cushion
    std::atomic<bool> rateCatchUp{false};  // after a hiccup the output steps back to the earliest delay that still holds (rate 2,
                                          // rate 3 with a cushion, not with rateEvenLate): slots.h Params::catchUp
    std::atomic<bool> rateYield{false};    // a made frame that would push the next game frame a refresh on gives its place up
                                          // (rate 0 on the early schedule near 60 fps, rates 4 and 5)
    std::atomic<bool> ratePhase{false};    // experimental: a hand-over just before a refresh waits until just after it, where a slot
                                          // spans 2 or more refreshes (phase.h). simulated only
    std::atomic<bool> rateEnhanceMade{false}; // the enhance net after the generator keeps running while made frames go up, on made and real
                                          // frames alike, while the gpu keeps up (renderer.mm netMadeTick). off: the net steps aside, as before
    // side bars (sidefill.h): what the window leaves free around the picture. 0 = black, as before
    std::atomic<int> sideFill{0};         // 0 black, 1 a flat dark grey, 2 a glow in the colours of the picture's edge, 3 the glow with what the picture showed there before (canvas.h)
    std::atomic<float> sideDim{0.7f};     // how much darker than the edge the glow is past the seam, 0.3 .. 0.95
    std::atomic<float> sideBlur{1.0f};    // how fast it gets softer going out: px of blur radius per px, 0.25 .. 2
    std::atomic<float> sideSmooth{200};   // ms the glow takes to follow the picture (time constant), 30 .. 1000
    std::atomic<bool> letterboxCrop{false}; // black bands above and below a wide picture inside the source: the band fills the window
    std::atomic<int> sideStretch{0};      // the picture wider into the side bars, middle true: 0 off, 1 2 3 a third, two thirds, all of them
    std::atomic<float> stretchCentre{0.3f}; // the middle that keeps the fit's scale, in half widths, 0 .. 0.6. hidden: 0 is the plain cubic
    // diagnostics (waits.h), off = as before
    std::atomic<bool> presentStats{false}; // log where frames wait: a present and a cpu line a second, window events, frame log columns. on for a run with --log or -frameLog (waits::setRun)
};
static const int kHudMax = 8;
void hudRectsParse(const char *s);       // the setting's text into gSet, what does not read as a rectangle is left out
std::string hudRectsText();
extern Settings gSet;

void settingsLoad();
// a yes / no launch value: 1 yes true on, 0 no false off (any case); absent or anything else (a typo, a list): dflt
bool argOn(id v, bool dflt);
void settingsSave(const char *key);      // persist one setting after the user changed it
id settingsValue(const char *key);       // what settingsSave writes: NSNumber / NSString, NSNull to remove, nil unknown

// effective values, passthrough wins
inline bool effDeband() { return gSet.deband && !gSet.passthrough; }
inline int effUpscale() { return gSet.passthrough ? 0 : gSet.upscale.load(); }
inline int effEnhance() { return gSet.passthrough ? 0 : gSet.enhance.load(); }
inline int effBanding() { return gSet.passthrough ? 0 : gSet.banding.load(); }
inline int effClarity() { return gSet.passthrough ? 0 : gSet.clarity.load(); }
inline float effSharpen() { return gSet.passthrough ? 0 : gSet.sharpen.load(); }
inline bool effFrameGen() { return gSet.frameGen && !gSet.passthrough; }
// genSmall's sizes, by the setting's number
static const int kGenSmallW[] = {0, 1280, 1344, 1536}, kGenSmallH[] = {0, 720, 768, 864};
// with srWithGen off: super resolution steps aside while frame generation is on (no extra delay that way)
// noise filter: 0 off, kPreN or kPreNSide. a chain names it itself, without one the setting means beside
inline int effNoise() { int c = gSet.chain; return gSet.passthrough ? 0 : c & kChainSet ? c & (kPreN | kPreNSide) : gSet.denoise ? kPreNSide : 0; }
// any rate: apple super resolution does not run at all while it is on (renderer.mm, see rateTick)
namespace framegen { bool available(); }
namespace renderer { bool rateMaking(); bool rateSourceOk(); }
// the output rate's settings, one clamp for the command, the menu and the load (a plist, --set, a preset): rate 3 at
// 0.5 fps from a hand-edited plist ran at 0.5 fps. no number: the mode's own (fixed: 60)
inline int clampRate(long r) { return r < 0 || r > 6 ? 0 : (int)r; }
inline double clampRateNum(int rate, double n) { return !(n > 0) ? 0 : rate == 3 ? fmin(240, fmax(10, n)) : rate == 4 || rate == 5 ? fmin(8, fmax(2, round(n))) : 0; }
inline float clampRateSnap(float s) { return fminf(0.45f, fmaxf(0, s)); }
// the side bars' settings, one clamp for the load (plist, command line) and the commands. nan reads as the default
inline void clampSide() {
    auto cl = [](std::atomic<float> &v, float lo, float hi, float def) { float x = v; v = x == x ? fminf(hi, fmaxf(lo, x)) : def; };
    if (gSet.sideFill < 0 || gSet.sideFill > 3) gSet.sideFill = 0;
    cl(gSet.sideDim, 0.3f, 0.95f, 0.7f); cl(gSet.sideBlur, 0.25f, 2, 1); cl(gSet.sideSmooth, 30, 1000, 200); cl(gSet.stretchCentre, 0, 0.6f, 0.3f);
    if (gSet.sideStretch < 0 || gSet.sideStretch > 3) gSet.sideStretch = 0;
}
// the any-rate path can run: a rate, frame generation on and there, a 2vuy source (renderer::rateSourceOk: the last
// frame's format). rate 2 with another format greyed match display refresh for a path that never ran
inline bool rateRuns() { return gSet.rate && effFrameGen() && framegen::available() && renderer::rateSourceOk(); }
// on the any-rate path super resolution steps aside only while made frames are a share of what goes up
// (renderer::rateMaking, off over 10 %, on again under 4 % for 3 s): rate 6, a generator not ready, all real frames keep it
inline bool srYields() { return gSet.upscale == 2 && effFrameGen() && (!gSet.srWithGen || (rateRuns() && renderer::rateMaking())); }
