// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
//
// audio comes in packets (one per video frame from decklink, ~10-20 ms chunks from avfoundation). the output callback
// reads the ring at a fractional position steered to stay `delay` behind the packet arrival clock: small errors are
// slewed (capture and output clocks drift apart slowly), big ones (delay changed, stall) fade out and re-seek.
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <Foundation/Foundation.h>
#include "audio.h"
#include "audioout.h"
#include "debugreport.h"
#include "common.h"
#include "record.h"
#include "waits.h"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <os/lock.h>
#include <vector>

namespace audio {

static const int kRate = 48000;
static const int64_t kRing = 1 << 16;      // stereo frames, 1.36 s. covers the longest delay plus a couple of packets
static_assert(audioout::kMost < (kRing - 2048) / (double)kRate - 0.1, "the ceiling must leave the read guard and a packet");
static const double kSlew = 0.005;         // most the read speed may bend while steering, 0.5% is about 9 cents
static const double kJump = kSlew * kRate; // 5 ms. further off than this: fade and re-seek
static const double kMargin = 0.004;       // spare audio kept for a late packet, seconds

static float gRing[kRing * 2];
static std::atomic<int64_t> gW{0};         // frames written since start. the writer never waits, old audio is overwritten
static std::atomic<double> gEpoch{0};      // host time at which frame 0 would have arrived, smoothed. 0 = not known yet
static std::atomic<double> gDelay{0.03};
static std::atomic<bool> gMute{false};
static AudioUnit gAU;
static bool gUp;

// writer side, capture thread only
static double wEpoch;
static int wSeen, wOdd;

static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
static Stats gS; // frames, packets, jitter under gLock
static std::atomic<int> gUnder{0}, gOver{0}, gResync{0}, gBuf{0};
static std::atomic<double> gLead{0}, gDelayNow{0};
// the reader's io figures on calls that stayed silent, and how many frames it has stayed silent with the clock known and
// sound coming in.
// retarget takes them when the figures of the last call that played are too short to ever play again (see there)
static std::atomic<double> gIdleLead{0};
static std::atomic<int> gIdleBuf{0}, gWait{0};
static std::atomic<double> gTestNow{-1}; // --self-test: the made-up timeline's clock, -1 the real one
static std::atomic<double> gInLag{0};     // how long after its timestamp a chunk arrives, decaying peak. ~0 when timestamps are arrival times
static std::atomic<double> gDevLat{0};  // output device latency after the render timestamp, seconds
static std::atomic<float> gOutPeak{0};     // what actually went to the speakers, render thread
static int64_t wNext = -1;                 // decklink packet time expected next, capture thread
static std::string gLine = "off"; // main thread
static std::string gInput;        // main thread: the input and how it was found, for the status line. empty if not known
static std::atomic<double> gLastIn{0}; // host time of the last packet pushed. "in step" only while packets come
static std::atomic<float> gGain{1};       // the app's own volume, after the copy for recordings. 1: not touched at all
static std::atomic<int> gReopens{0};      // output switches: the first render call after one starts afresh
// audio > ride out sound stalls: seconds added to the floor (retarget). 0: every line here as 0.7.0. with it, a late
// packet does not start the arrival clock over, the sound fades out before it runs dry, and starts again only with
// half the cushion buffered (audioout::restartVote, restartDepth)
static std::atomic<double> gCushion{0};
static std::atomic<int> gLatePk{0};       // with a cushion: packets later than the margin, each one a dropout without it
static audioout::LateRun wLate;           // writer: packets more than 20 ms late in a row, with a cushion only
static audioout::LateRun wLagRun;         // writer: chunks handed over more than 20 ms later than the usual lag in a row, with a reserve only
static int wLagN;                         // writer: how many in a row, level or not, and the least of them
static double wLagLeast;
// ride out sound stalls > automatic (audioout::autoRaise and the rest): the writer raises the target, the reader owns
// the depth and moves it, retarget lets the target fall once a second. off: none of it runs
static std::atomic<bool> gAuto{false};
static std::atomic<double> gTarget{audioout::kAutoLeast}, gLateSec{0}, gDepthNow{0};
static std::atomic<double> gWantA{0}, gFloorA{0.015}; // retarget: what the picture asks, the floor without any cushion
static std::atomic<double> gInLagA{0};                 // retarget: the input's lag in that floor
static std::atomic<int> gPicked{0}, gResets{0};        // pick-ups after a dry fade; reset() calls: the reader forgets where it stopped
static std::atomic<int> gGaps{0};                      // no signal (lost(), a gap): where it stopped is no place to pick up, but the ring goes on
static audioout::AutoHold gHold;                       // main thread
static void atomicMax(std::atomic<double> &a, double v) { double o = a.load(); while (v > o && !a.compare_exchange_weak(o, v)) {} }
// automatic, once a second: the reader's figures, and the target falls toward what the last 5 minutes asked for. a
// raise by the writer meanwhile wins. switched on: from the least, the history of an earlier time on forgotten. tick
// false (an output switch aims again at once): the figures only, the fall and the hold count seconds
static void autoSecond(double floor, double want, bool tick = true) {
    gFloorA = floor; gWantA = want;
    if (!gAuto.load()) { gHold = audioout::AutoHold(); gLateSec = 0; gTarget = audioout::kAutoLeast; gDepthNow = audioout::kAutoLeast; gAuto = true; return; }
    if (!tick) return;
    double t = gTarget.load(), n = audioout::autoFall(gHold, gLateSec.exchange(0), t);
    if (n != t) gTarget.compare_exchange_strong(t, n);
}
static std::atomic<void *> gSwitchTo{nullptr}; // the unit a switch is for: only its own calls take the re-seek
// main thread: the chosen output's uid ("" = automatic, the default output unit as always), whether the unit runs on
// it (else on the default: automatic, or the chosen one is not connected), the io size asked, the outputs played to
static std::string gWant;
static AudioObjectID gOn;                 // the chosen device the unit runs on, 0 = the default output unit
static audioout::Retry gRetry;            // the chosen device would not start (connecting, held by another app): tried again on a back-off
static audioout::Retry gDownRetry;        // neither unit started after a switch: both tried again on a back-off
static bool gDown;                        // that is the case now: nothing plays, follow() keeps trying
static bool gHeld;                        // no new unit started for a switch: the old one plays on, tried again on gDownRetry
static bool gFresh;                       // a switch, and the new unit has not called yet: its io figures from the device
static std::string gLineBase;             // the status line without the volume note
static unsigned gIoFrames;
static std::vector<std::string> gOutNames;
static std::string gVolNote;              // ", volume 40 %" / ", muted in meyra", "" at full volume

// a switch starts the new unit beside the one that plays. only the live unit reads the ring, the other renders silence.
// at the hand-over both may call at once for a moment: whichever comes second that time renders silence too
static std::atomic<void *> gLive{nullptr}; // the unit that plays (its render refcon)
static std::atomic<bool> gInPlay{false};
static OSStatus play(void *ref, const AudioTimeStamp *ts, UInt32 n, AudioBufferList *io);
static OSStatus render(void *ref, AudioUnitRenderActionFlags *, const AudioTimeStamp *ts, UInt32, UInt32 n, AudioBufferList *io) {
    if (ref != gLive.load(std::memory_order_acquire) || gInPlay.exchange(true, std::memory_order_acquire)) {
        memset(io->mBuffers[0].mData, 0, n * 2 * sizeof(float));
        return noErr;
    }
    OSStatus e = play(ref, ts, n, io);
    gInPlay.store(false, std::memory_order_release);
    return e;
}

static double hostNow() { double t = gTestNow.load(std::memory_order_relaxed); return t >= 0 ? t : AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) * 1e-9; }
static inline float tap(int64_t i, int c) { return gRing[((i & (kRing - 1)) << 1) + c]; }

static OSStatus play(void *ref, const AudioTimeStamp *ts, UInt32 n, AudioBufferList *io) {
    static double pos; // read position in frames
    static bool playing;
    static int reopens;
    static float gCur = 1; // the gain the last call ended on
    static double depth = audioout::kAutoLeast, stopped = -1; // automatic: the depth over the floor; where a dry fade stopped, -1 none
    static double last = -1; // automatic: where a re-seek or an output switch left off, -1 none
    static double stopTh = 0; // automatic: when the sound would have reached `stopped` (the end of the fading call)
    static bool wasAuto;
    static int resets, gaps;
    static int64_t seenW = -1; // the write position the last call saw, and when it last moved
    static double movedAt;
    // another device: re-seek. only the new unit's own call takes it, not a last call of the old one at the hand-over.
    // automatic keeps where a stall stopped it and where it played to: ring, clock and source go on
    if (int r = gReopens.load(std::memory_order_acquire); r != reopens && ref == gSwitchTo.load(std::memory_order_relaxed)) { reopens = r; if (playing && wasAuto) last = pos; playing = false; }
    if (int r = gResets.load(std::memory_order_relaxed); r != resets) { resets = r; stopped = -1; last = -1; } // a new source: its frames are not these
    // automatic, no signal: what comes after is not where the sound stopped, but it is played to there: never again
    if (int r = gGaps.load(std::memory_order_relaxed); r != gaps) { gaps = r; if (stopped >= 0) last = std::max(last, stopped); stopped = -1; }
    float gTgt = gGain.load(std::memory_order_relaxed);
    float *out = (float *)io->mBuffers[0].mData;
    double now = hostNow();
    double th = (ts->mFlags & kAudioTimeStampHostTimeValid) ? AudioConvertHostTimeToNanos(ts->mHostTime) * 1e-9 : now; // when out[0] reaches the device
    int64_t w = gW.load();
    double epoch = gEpoch.load();
    // the cushion with the delay it goes with: retarget writes a larger one after its larger delay, a smaller one
    // before its smaller delay. read on both sides of the delay and the smaller kept: never a larger cushion with a
    // smaller delay
    double cush = gCushion.load();
    double want = (th - gDelay.load() - epoch) * kRate; // the frame that should be reaching the device at th
    cush = std::min(cush, gCushion.load());
    // automatic: the aim is the floor + the reader's own depth (or the picture's, when it asks more), the depth moving
    // slowly toward the target while sound plays. switched on or off: the depth starts at the target
    bool au = gAuto.load(std::memory_order_relaxed);
    double floorA = 0, wantA = 0;
    if (au != wasAuto) { wasAuto = au; depth = gTarget.load(std::memory_order_relaxed); stopped = -1; last = -1; }
    if (au) {
        // the floor retarget measured, and one more call: the dry check below looks two calls ahead, the floor has
        // one. this call's own figures when that floor is clearly short: the first second has none yet (4 ms), the
        // device asks further ahead than when it was measured (its io size grew)
        floorA = gFloorA.load(std::memory_order_relaxed) + n / (double)kRate;
        double own = th - now + 2.0 * n / kRate + kMargin + gInLagA.load(std::memory_order_relaxed);
        if (own > floorA + 0.002) floorA = own;
        wantA = gWantA.load(std::memory_order_relaxed);
        if (playing) depth = audioout::autoStep(depth, gTarget.load(std::memory_order_relaxed), n / (double)kRate);
        want = (th - audioout::aim(wantA, floorA + depth) - epoch) * kRate;
    }
    // readable: 4 point interpolation looks one back and two ahead, and the oldest stretch may be getting overwritten
    auto ok = [&](double p) { return epoch > 0 && p - 1 >= std::max<int64_t>(0, w - kRing + 2048) && p + n * (1 + kSlew) + 2 < w; };
    double step = 1;
    float g = 1, gStep = 0;
    bool leave = playing && fabs(pos - want) > kJump;
    // with a cushion: this call has audio, the next would not (a stall ate the cushion). faded out now, not cut
    bool dry = (cush > 0 || au) && playing && !leave && ok(pos) && !ok(pos + n * (1 + kSlew));
    if (leave || dry) gStep = -1.0f / n; // fade out on the old position, re-seek on the next call
    else if (playing) step = 1 - std::clamp((pos - want) / kRate, -kSlew, kSlew); // error corrected with a 1 s time constant
    else if (au) {
        // after a dry fade: pick up where it stopped once the backlog is in, at most the cap behind; the pause is the
        // depth it grew by, and counts as lateness. the pause lasts at least kAutoSpare and leaves at least the least
        // depth: a lateness that lasts, or stalls of one size that keep coming, then buy depth with each pause instead
        // of a rattle of fades at the same edge. a plain start: at the depth held, never further back than the
        // target, 1 ms spare as always; after a re-seek, a switch or no signal not back over what was played
        // (restartAt, restartWaits). a stop waits for its backlog; one the ring has overwritten since is forgotten
        bool back = stopped >= 0 && epoch > 0 && stopped - 1 >= std::max<int64_t>(0, w - kRing + 2048);
        double t = gTarget.load(std::memory_order_relaxed), d0 = std::min(t, depth);
        auto at = [&](double d) { return (th - audioout::aim(wantA, floorA + d) - epoch) * kRate; };
        double pd = at(d0);
        double pl = at(std::min(audioout::kAutoLeast, d0));
        double p0 = back ? audioout::resumeAt(stopped, at(audioout::kAutoCap)) : audioout::restartAt(pd, last, pl, at(std::max(t, d0)));
        bool due = back ? audioout::pickUpDue(th - stopTh, th - epoch - p0 / kRate - floorA) : !audioout::restartWaits(pd, last, pl, audioout::kAutoWait * kRate);
        if (due && ok(p0 + (back ? audioout::kAutoSpare * kRate : 48))) {
            double lag = th - epoch - p0 / kRate - floorA;
            pos = p0; playing = true; g = 0; gStep = 1.0f / n;
            depth = back ? std::clamp(lag, 0.0, audioout::kAutoCap) : p0 == pd ? d0 : std::clamp(lag, 0.0, std::max(t, d0));
            if (back) { gPicked++; atomicMax(gLateSec, depth); atomicMax(gTarget, audioout::autoRaise(gTarget.load(), depth)); }
            stopped = -1; last = -1;
        }
    }
    else if (ok(want + (cush > 0 ? audioout::restartDepth(cush) * kRate : 48))) { pos = want; playing = true; g = 0; gStep = 1.0f / n; } // (re)start with a fade in, 1 ms spare
    if (!playing || !ok(pos)) {
        memset(out, 0, n * 2 * sizeof(float));
        record::sound(out, n, th + gDevLat.load(std::memory_order_relaxed));
        if (playing) { if (pos + n * (1 + kSlew) + 2 < w) gOver++; else gUnder++; } // lapped by the writer, or ran dry
        playing = false;
        gCur = gTgt;
        gIdleLead.store(th - now, std::memory_order_relaxed); gIdleBuf.store((int)n, std::memory_order_relaxed);
        // silent while sound comes in (a packet in the last 0.1 s): no signal or a source that sends nothing is not an
        // output it cannot start on
        if (w != seenW) { seenW = w; movedAt = th; }
        if (epoch > 0 && th - movedAt < 0.1 && gWait.load(std::memory_order_relaxed) < kRate) gWait.fetch_add((int)n, std::memory_order_relaxed);
        return noErr;
    }
    gWait.store(0, std::memory_order_relaxed);
    if (w != seenW) { seenW = w; movedAt = th; }
    bool mute = gMute;
    double p = pos;
    float peak = 0;
    for (UInt32 i = 0; i < n; i++, p += step, g += gStep) {
        int64_t k = (int64_t)p;
        float f = (float)(p - k);
        for (int c = 0; c < 2; c++) { // catmull-rom. plain linear dulls the top end as the fraction wanders
            float y0 = tap(k - 1, c), y1 = tap(k, c), y2 = tap(k + 1, c), y3 = tap(k + 2, c);
            float a = 0.5f * (y3 - y0) + 1.5f * (y1 - y2), b = y0 - 2.5f * y1 + 2 * y2 - 0.5f * y3, d = 0.5f * (y2 - y0);
            float v = (((a * f + b) * f + d) * f + y1) * g;
            out[i * 2 + c] = mute ? 0 : v;
            peak = fmaxf(peak, fabsf(v));
        }
    }
    if (gCur != 1 || gTgt != 1) peak *= fmaxf(gCur, gTgt);
    if (!mute && peak > gOutPeak.load(std::memory_order_relaxed)) gOutPeak = peak;
    gDelayNow = th - epoch - pos / kRate;
    gLead = th - now;
    gBuf = n;
    pos = p;
    if (au) gDepthNow.store(depth, std::memory_order_relaxed);
    if (leave) { playing = false; gResync++; stopped = -1; last = au ? pos : -1; }
    if (dry) { playing = false; gUnder++; if (au) { stopped = pos; stopTh = th + n / (double)kRate; } } // on time again: the next call starts at the aim, the stall's audio is left out.
    // automatic: it picks up here instead
    record::sound(out, n, th + gDevLat.load(std::memory_order_relaxed)); // a copy into a ring, nothing more
    // the volume, for the speakers only: recordings keep the full level. at 1 nothing runs. a change slides over this
    // call so it does not click
    if (gCur != 1 || gTgt != 1) {
        float d = (gTgt - gCur) / n;
        for (UInt32 i = 0; i < n; i++) { float k = i + 1 < n ? gCur + d * (i + 1) : gTgt; out[i * 2] *= k; out[i * 2 + 1] *= k; }
        gCur = gTgt;
    }
    return noErr;
}

// arrival clock: when frame 0 would have arrived, averaged so one late packet does not move it.
// a few packets in a row that are way off mean the stream restarted, start over
// handed: automatic, how much later than usual a source stamped with capture time handed this packet over (0: not known)
static void clockIn(double t, int64_t w, long n, float pl, float pr, float rawPeak = 0, bool gap = false, double handed = 0) {
    double raw = t - (double)w / kRate, dev = raw - wEpoch;
    bool odd = fabs(dev) > 0.02;
    bool au = gAuto.load(std::memory_order_relaxed);
    if (au && wSeen && dev > audioout::kAutoGap) { wSeen = 0; gGaps++; } // automatic: a gap in the source, not a stall. as lost()
    double late = au ? std::max(dev, wSeen >= 32 ? handed : 0) : dev; // automatic: a late hand-over counts too
    if (au && wSeen && late > audioout::kAutoLate) { atomicMax(gLateSec, late); atomicMax(gTarget, audioout::autoRaise(gTarget.load(), late)); } // automatic: deeper at once
    if (double c = au ? audioout::kAutoCap : gCushion.load(std::memory_order_relaxed); c > 0 && wSeen) { // a late packet is a stall, not a new stream
        if (late > kMargin) gLatePk++;
        if (double m = audioout::lateMove(wLate, dev)) { wEpoch += m; dev -= m; } // later for good: the clock follows, stays known
        odd = audioout::restartVote(dev, c);
    } else wLate = audioout::LateRun();
    if (!wSeen || (odd && ++wOdd > 3)) { wEpoch = raw; wSeen = 1; wOdd = 0; dev = 0; }
    else if (fabs(dev) <= 0.02) { wOdd = 0; wSeen = std::min(wSeen + 1, 32); wEpoch += dev / wSeen; }
    gEpoch = wSeen >= 8 ? wEpoch : 0;
    gLastIn.store(hostNow(), std::memory_order_relaxed);
    os_unfair_lock_lock(&gLock);
    gS.frames += (int)n; gS.packets++;
    gS.jitterMs = fmax(gS.jitterMs, fabs(dev) * 1000);
    gS.peakL = fmax(gS.peakL, pl); gS.peakR = fmax(gS.peakR, pr);
    gS.rawPeak = fmax(gS.rawPeak, rawPeak);
    gS.gaps += gap;
    os_unfair_lock_unlock(&gLock);
}

// presentStats: the thread that feeds sound, and how far apart its packets come. -injectStall audio: it comes late
static inline void fedBy() {
    if (waits::on()) waits::seen(waits::kRoleAudio);
    if (waits::gStalling[waits::kAudio]) waits::stall(waits::kAudio);
}

void pushInt32(const int32_t *s, long n, int ch, double t, int64_t packetTime) {
    fedBy();
    if (n <= 0 || ch < 2) return;
    const float k = 1.0f / 2147483648.0f;
    int64_t w = gW.load();
    float pl = 0, pr = 0;
    int32_t raw = 0; // loudest sample on any channel before the fold down: tells "silent source" from "lost in the mix"
    bool gap = packetTime >= 0 && wNext >= 0 && packetTime != wNext; // the device lost audio between packets
    if (packetTime >= 0) wNext = packetTime + n;
    for (long i = 0; i < n; i++, s += ch) {
        for (int c = 0; c < ch; c++) raw = std::max(raw, s[c] == INT32_MIN ? INT32_MAX : std::abs(s[c]));
        float l = s[0] * k, r = s[1] * k;
        if (ch >= 8) { // hdmi order fl fr lfe fc ls rs bl br. plain fold down, lfe left out. does nothing to a stereo source
            float c = 0.707f * s[3] * k;
            l += c + 0.707f * (s[4] * k + s[6] * k);
            r += c + 0.707f * (s[5] * k + s[7] * k);
            // the sum of a loud surround mix goes past full scale. turned down just far enough while it does, back up
            // over ~0.3 s: clipping it instead crackled. a stereo source never gets here, its gain stays 1
            static float gain = 1;
            float pk = fmaxf(fabsf(l), fabsf(r));
            gain = pk * gain > 1 ? 1 / pk : fminf(1, gain + (1 - gain) * 7e-5f);
            l *= gain; r *= gain;
        }
        float *d = gRing + (((w + i) & (kRing - 1)) << 1);
        d[0] = l; d[1] = r;
        pl = fmaxf(pl, fabsf(l)); pr = fmaxf(pr, fabsf(r));
    }
    gW = w + n;
    clockIn(t, w, n, pl, pr, raw * k, gap);
}

void pushFloat(const float *s, long n, int ch, double t) {
    fedBy();
    if (n <= 0 || ch < 1) return;
    int64_t w = gW.load();
    float pl = 0, pr = 0;
    for (long i = 0; i < n; i++, s += ch) {
        float l = s[0], r = ch > 1 ? s[1] : s[0];
        float *d = gRing + (((w + i) & (kRing - 1)) << 1);
        d[0] = l; d[1] = r;
        pl = fmaxf(pl, fabsf(l)); pr = fmaxf(pr, fabsf(r));
    }
    gW = w + n;
    // sources that stamp chunks with capture time (avfoundation) deliver them late, sometimes by more than the whole
    // picture delay. the reader then asks for samples that are not here yet and stays silent, so this feeds the floor
    double lag = hostNow() - t, old = gInLag.load();
    // with a reserve held (a cushion step or automatic) and the clock settled, a chunk handed over more than 20 ms later
    // than the usual lag is a stall's backlog: it does not lift the floor (that lift was one re-seek a second as it fell
    // back, after a stall the reserve had ridden out). only a level run of them, by the clock's own rule
    // (audioout::lateMove), moves it, once. off: as 0.7.0
    bool reserve = (gCushion.load(std::memory_order_relaxed) > 0 || gAuto.load(std::memory_order_relaxed)) && wSeen >= 32;
    double over = reserve && lag > 0 && lag < 0.25 ? lag - old : 0;
    // a lasting rise whose chunks jitter past kSteady never forms a level run: after twice kLateRun of them in a row it
    // moves anyway, by their least. a stall's backlog is shorter than that up to a stall of about 400 ms
    if (over > 0.02) {
        wLagLeast = wLagN++ ? fmin(wLagLeast, over) : over;
        if (double m = audioout::lateMove(wLagRun, over)) { gInLag = old + m; wLagN = 0; }
        else if (wLagN > 2 * audioout::kLateRun) { gInLag = old + wLagLeast; wLagN = 0; wLagRun = audioout::LateRun(); }
    } else {
        wLagRun = audioout::LateRun();
        wLagN = 0;
        if (lag > 0 && lag < 0.25) gInLag = old + (lag - old) * (lag > old ? 0.2 : 0.01); // quick up, slow down; a stall is not the norm
    }
    // automatic: a stall shows here, not on the clock: the chunk is handed over later than the usual lag
    clockIn(t, w, n, pl, pr, fmaxf(pl, pr), false, lag > 0 && lag < audioout::kAutoGap ? lag - old : 0);
}

void lost() { wSeen = 0; wNext = -1; gGaps++; } // automatic: what comes after no signal is not where the sound stopped

void reset() {
    gEpoch = 0;
    gLastIn = 0;
    gInLag = 0;
    wSeen = wOdd = 0;
    wLate = audioout::LateRun();
    wLagRun = audioout::LateRun();
    wLagN = 0;
    wEpoch = 0;
    wNext = -1;
    gResets++;
    gWait = 0;
    // the reader treats epoch 0 as "not known" and stays silent, so the write position can restart safely
    gW = 0;
}

static UInt32 prop(AudioObjectID id, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope = kAudioObjectPropertyScopeOutput) {
    AudioObjectPropertyAddress a = {sel, scope, kAudioObjectPropertyElementMain};
    UInt32 v = 0, sz = sizeof v;
    AudioObjectGetPropertyData(id, &a, 0, NULL, &sz, &v);
    return v;
}

static AudioObjectID deviceOf(AudioUnit u) {
    AudioObjectID id = 0;
    UInt32 sz = sizeof id;
    if (u) AudioUnitGetProperty(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, &sz);
    return id;
}
static AudioObjectID outDevice() { return deviceOf(gAU); }

// output channels of a device, 0 for one that only takes sound in
static int channelsOf(AudioObjectID id) {
    AudioObjectPropertyAddress a = {kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(id, &a, 0, NULL, &sz) != noErr || sz < sizeof(AudioBufferList)) return 0;
    std::vector<char> b(sz);
    if (AudioObjectGetPropertyData(id, &a, 0, NULL, &sz, b.data()) != noErr) return 0;
    const AudioBufferList *l = (const AudioBufferList *)b.data();
    int n = 0;
    for (UInt32 i = 0; i < l->mNumberBuffers; i++) n += (int)l->mBuffers[i].mNumberChannels;
    return n;
}

static std::string strProp(AudioObjectID id, AudioObjectPropertySelector sel) {
    AudioObjectPropertyAddress a = {sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFStringRef s = NULL;
    UInt32 sz = sizeof s;
    if (AudioObjectGetPropertyData(id, &a, 0, NULL, &sz, &s) != noErr || !s) return "";
    return ((__bridge_transfer NSString *)s).UTF8String ?: "";
}

struct Dev { std::string name; UInt32 latency = 0, stream = 0; double rate = 0; };
static Dev devInfo(AudioObjectID id) {
    Dev d;
    if (!id) return d;
    AudioObjectPropertyAddress a = {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
    AudioStreamID streams[32];
    UInt32 sz = sizeof streams;
    if (AudioObjectGetPropertyData(id, &a, 0, NULL, &sz, streams) != noErr || sz < sizeof(AudioStreamID)) return d;
    CFStringRef name = NULL;
    a = {kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    sz = sizeof name;
    if (AudioObjectGetPropertyData(id, &a, 0, NULL, &sz, &name) == noErr && name) d.name = ((__bridge_transfer NSString *)name).UTF8String ?: "";
    a.mSelector = kAudioDevicePropertyNominalSampleRate;
    sz = sizeof d.rate;
    AudioObjectGetPropertyData(id, &a, 0, NULL, &sz, &d.rate);
    d.latency = prop(id, kAudioDevicePropertyLatency);
    d.stream = prop(streams[0], kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal);
    return d;
}

// a device by its uid, 0 when it is not there (unplugged, or alive no more)
static AudioObjectID byUid(const std::string &uid) {
    if (uid.empty()) return 0;
    CFStringRef u = CFStringCreateWithCString(NULL, uid.c_str(), kCFStringEncodingUTF8);
    if (!u) return 0;
    AudioObjectID id = 0;
    UInt32 sz = sizeof id;
    AudioObjectPropertyAddress a = {kAudioHardwarePropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    OSStatus e = AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof u, &u, &sz, &id);
    CFRelease(u);
    if (e != noErr || id == kAudioObjectUnknown) return 0;
    UInt32 alive = 1;
    a = {kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    sz = sizeof alive;
    if (AudioObjectGetPropertyData(id, &a, 0, NULL, &sz, &alive) == noErr && !alive) return 0;
    return id;
}

// dev 0: the default output unit, which follows the user's device choice in system settings, exactly as it always
// was. else a hal output unit on that device, which stays on it. both convert from our format to the device's
static AudioUnit setup(unsigned bufFrames, AudioObjectID dev) {
    AudioUnit u = NULL;
    AudioComponentDescription cd = {kAudioUnitType_Output, dev ? kAudioUnitSubType_HALOutput : kAudioUnitSubType_DefaultOutput, kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent comp = AudioComponentFindNext(NULL, &cd);
    if (!comp || AudioComponentInstanceNew(comp, &u) != noErr) return NULL;
    if (dev && AudioUnitSetProperty(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, sizeof dev) != noErr) {
        AudioComponentInstanceDispose(u);
        return NULL;
    }
    AudioStreamBasicDescription f = {(Float64)kRate, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked, 8, 1, 8, 2, 32, 0}; // interleaved stereo float
    AURenderCallbackStruct cb = {render, u}; // the unit itself tells its calls apart
    if (AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f) != noErr ||
        AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb) != noErr) {
        AudioComponentInstanceDispose(u);
        return NULL;
    }
    if (dev) { // more than two channels: to the pair macos has as the stereo speakers, when that is not 1 and 2
        int ch = channelsOf(dev);
        UInt32 pair[2] = {1, 2}, sz = sizeof pair;
        AudioObjectPropertyAddress a = {kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
        if (ch > 2 && AudioObjectGetPropertyData(dev, &a, 0, NULL, &sz, pair) == noErr && (pair[0] != 1 || pair[1] != 2)) {
            std::vector<int> m = audioout::stereoMap(ch, (int)pair[0], (int)pair[1]);
            std::vector<SInt32> map(m.begin(), m.end());
            if (AudioUnitSetProperty(u, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 0, map.data(), (UInt32)(map.size() * sizeof(SInt32))) != noErr)
                logLine("audio: the output kept channels 1 and 2, the speaker pair %u %u was not taken", (unsigned)pair[0], (unsigned)pair[1]);
        }
    }
    if (bufFrames) { // smaller io buffer = less delay. this is our process's io size on the device, other apps keep theirs
        AudioObjectPropertyAddress a = {kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        UInt32 v = bufFrames;
        if (AudioObjectSetPropertyData(deviceOf(u), &a, 0, NULL, sizeof v, &v) != noErr) logLine("audio: the device kept its own buffer size");
    }
    if (AudioUnitInitialize(u) != noErr) {
        AudioComponentInstanceDispose(u);
        return NULL;
    }
    return u;
}

static bool build(unsigned bufFrames, AudioObjectID dev) {
    gAU = setup(bufFrames, dev);
    if (!gAU) return false;
    gLive = gAU;
    if (AudioOutputUnitStart(gAU) != noErr) {
        AudioComponentInstanceDispose(gAU); gAU = NULL;
        return false;
    }
    gOn = dev;
    gUp = true;
    return true;
}

// the chosen output when it is there, else the default output unit
bool start(unsigned bufFrames) {
    if (gUp) return true;
    gIoFrames = bufFrames;
    gDown = false;
    gHeld = false;
    gDownRetry = {};
    AudioObjectID dev = byUid(gWant);
    if (dev && audioout::due(gRetry, dev, hostNow())) {
        if (build(bufFrames, dev)) { gRetry = {}; return true; }
        audioout::failed(gRetry, dev, hostNow());
        logLine("audio: the chosen output did not start, the default plays, tried again in %.0f s", audioout::backoff(gRetry.fails));
    }
    return build(bufFrames, 0);
}

void stop() {
    gDown = false; // also when nothing plays after a failed switch: follow() stops trying
    gHeld = false;
    gDownRetry = {};
    if (!gUp) return;
    AudioOutputUnitStop(gAU);
    AudioUnitUninitialize(gAU);
    AudioComponentInstanceDispose(gAU);
    gAU = NULL;
    gUp = false;
    gLine = "off";
}

bool running() { return gUp; }

static double rVideo = -1, rTrim, rCushion; // the last retarget, to aim again at once after a switch
static bool rMute, rAuto, rAgain;

// a unit set up and started beside the one that plays, silent until it is made live. NULL: it did not start
static AudioUnit launch(AudioObjectID dev) {
    AudioUnit u = setup(gIoFrames, dev);
    if (u && AudioOutputUnitStart(u) != noErr) { AudioUnitUninitialize(u); AudioComponentInstanceDispose(u); u = NULL; }
    return u;
}

// the new unit takes over, then the old one is taken down. ring, arrival clock and source go on
static void live(AudioUnit u, AudioObjectID dev) {
    gSwitchTo.store(u, std::memory_order_relaxed);
    gReopens.fetch_add(1, std::memory_order_release); // its first call re-seeks with a fade-in
    gLive = u;  // from here the old unit renders silence
    if (gAU) { AudioOutputUnitStop(gAU); AudioUnitUninitialize(gAU); AudioComponentInstanceDispose(gAU); }
    gAU = u; gOn = dev; gUp = true;
    gDown = false; gHeld = false; gDownRetry = {};
    gLead = 0; gBuf = 0; gFresh = true; // the old device's io figures are not this one's
    gIdleLead = 0; gIdleBuf = 0; gWait = 0; // nor its silent calls': a new device that stays silent earns its own
    if (rVideo >= 0) { rAgain = true; retarget(rVideo, rTrim, rMute, rCushion, rAuto); rAgain = false; } // the new device's latency and rate at once, its io size from the device
}

// onto dev (0: the default output unit). the new unit starts beside the one that plays and takes over only once it has
// started, so a device that refuses costs no gap: the default plays on untouched and the device waits out its back-off
static void reopen(AudioObjectID dev) {
    if (!gUp && !gDown) return;
    double now = hostNow();
    AudioUnit u = dev ? launch(dev) : NULL;
    if (dev && u) gRetry = {};
    if (dev && !u) {
        audioout::failed(gRetry, dev, now);
        logLine("audio: the chosen output did not start, the default plays, tried again in %.0f s", audioout::backoff(gRetry.fails));
        if (gUp && !gOn) return; // the default already plays: nothing changes
    }
    AudioObjectID on = u ? dev : 0;
    if (!u) u = launch(0);
    if (u) { live(u, on); return; }
    // neither started. a unit that plays keeps playing until a replacement starts; with none, nothing plays. both tried
    // again on the back-off
    if (!gDown && !gHeld) gDownRetry = {};
    audioout::failed(gDownRetry, 1, now);
    if (gUp) {
        gHeld = true;
        logLine("audio: the new output did not start, the old one plays on, tried again in %.0f s", audioout::backoff(gDownRetry.fails));
        return;
    }
    gDown = true;
    gLine = "the output did not start, tried again";
    logLine("audio output could not start, tried again in %.0f s", audioout::backoff(gDownRetry.fails));
}

std::vector<Output> outputs() {
    std::vector<Output> v;
    AudioObjectPropertyAddress a = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, NULL, &sz) != noErr) return v;
    std::vector<AudioObjectID> ids(sz / sizeof(AudioObjectID));
    if (ids.empty() || AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &sz, ids.data()) != noErr) return v;
    ids.resize(sz / sizeof(AudioObjectID));
    AudioObjectID def = 0;
    a.mSelector = kAudioHardwarePropertyDefaultOutputDevice;
    sz = sizeof def;
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &sz, &def);
    for (AudioObjectID id : ids) {
        int ch = channelsOf(id);
        if (!ch || prop(id, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal) == 1) continue;
        Output o;
        o.name = strProp(id, kAudioObjectPropertyName);
        o.uid = strProp(id, kAudioDevicePropertyDeviceUID);
        if (o.uid.empty()) continue;
        o.channels = ch;
        Float64 r = 0;
        AudioObjectPropertyAddress ra = {kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        sz = sizeof r;
        AudioObjectGetPropertyData(id, &ra, 0, NULL, &sz, &r);
        o.rate = r;
        UInt32 t = prop(id, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal);
        o.transport = t == kAudioDeviceTransportTypeBuiltIn ? "built-in" : t == kAudioDeviceTransportTypeUSB ? "usb" : t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE ? "bluetooth"
                    : t == kAudioDeviceTransportTypeHDMI ? "hdmi" : t == kAudioDeviceTransportTypeDisplayPort ? "displayport" : t == kAudioDeviceTransportTypeAirPlay ? "airplay"
                    : t == kAudioDeviceTransportTypeAggregate ? "aggregate" : t == kAudioDeviceTransportTypeVirtual ? "virtual" : t == kAudioDeviceTransportTypeThunderbolt ? "thunderbolt"
                    : t == kAudioDeviceTransportTypePCI ? "pci" : t == kAudioDeviceTransportTypeFireWire ? "firewire" : "other";
        o.isDefault = id == def;
        v.push_back(o);
    }
    return v;
}

void setOutput(const std::string &uid) {
    gRetry = {}; // a choice, or a source start: tried at once
    gDownRetry = {};
    gWant = uid;
    follow();
}

// once a second, and on a choice: onto the chosen device when it is there, onto the default when not. a device that
// would not start waits out its back-off on the default. nothing playing after a failed switch: tried again
void follow() {
    if (!gUp && !gDown) return;
    double now = hostNow();
    AudioObjectID dev = byUid(gWant);
    if (!dev) gRetry = {}; // gone: tried at once when it is back
    else if (dev != gOn && !audioout::due(gRetry, dev, now)) dev = 0;
    if (gDown) { if (audioout::due(gDownRetry, 1, now)) reopen(dev); return; }
    if (dev == gOn) gHeld = false; // what plays is what is wanted again
    else if (!gHeld || audioout::due(gDownRetry, 1, now)) reopen(dev);
}

bool stalled() { return gDown; }

// --self-test: a stall of the capture side on a made-up timeline, through the real ring, clock and reader. no unit, no
// device asked, nothing played. packets as decklink sends them (one per 59.94 hz frame, stamped with their arrival),
// held from 1.5 s on for `stall` s, then let in at once or `gap` s apart; or from 1.5 s on all `shift` s later for good
struct StallRun { int under = 0, over = 0, resync = 0, dropouts = 0, cuts = 0; double silentMs = 0; };
static StallRun stallRun(double cushion, double stall, double gap = 0, double shift = 0, unsigned n = 128) {
    StallRun r;
    reset();
    (void)takeStats();
    void *ref = gLive.load();
    gSwitchTo = ref; gReopens++; // the reader starts afresh
    // the output asks n + 5.7 ms ahead (the 15 ms floor measured on recorded sessions at 128), the delay as retarget sets it
    const double T = 1001.0 / 60000, lead = 0.015 - kMargin - 2 * 128.0 / kRate + n / (double)kRate, t0 = 1000, at = t0 + 1.5;
    gCushion = cushion; gDelay = audioout::reserveFloor(lead + n / (double)kRate + kMargin, cushion, false, n / (double)kRate, 0);
    std::vector<int32_t> pk(801 * 2);
    std::vector<float> o(n * 2);
    double ph = 0, last = 0;
    float prev = 0;
    int64_t k = 0;
    long zero = 0;
    for (double th = t0 + 0.2; th < t0 + 3.5; th += n / (double)kRate) {
        for (;; k++) {
            double g = t0 + k * T, d = g;
            if (g >= at - 1e-9 && g < at + stall) d = at + stall + floor((g - at) / T + 1e-6) * gap;
            if (shift > 0 && g >= at - 1e-9) d += shift;
            d = std::max(d, last + 1e-4);
            if (d > th - lead) break;
            int64_t pt = (int64_t)floor(k * 800.8), m = (int64_t)floor((k + 1) * 800.8) - pt;
            for (int64_t i = 0; i < m; i++, ph += 2 * M_PI * 440 / kRate) pk[i * 2] = pk[i * 2 + 1] = (int32_t)(0.5 * sin(ph) * 2147483647.0);
            pushInt32(pk.data(), (long)m, 2, d, pt);
            last = d;
        }
        AudioBufferList abl = {1, {{2, (UInt32)(o.size() * sizeof(float)), o.data()}}};
        AudioTimeStamp ts = {};
        ts.mFlags = kAudioTimeStampHostTimeValid;
        ts.mHostTime = AudioConvertNanosToHostTime((UInt64)llround(th * 1e9));
        AudioUnitRenderActionFlags fl = 0;
        render(ref, &fl, &ts, 0, n, &abl);
        if (th < t0 + 0.6) continue; // playing by then
        for (unsigned i = 0; i < n; i++) {
            float v = o[i * 2];
            if (v == 0 && o[i * 2 + 1] == 0) { if (!zero && fabsf(prev) > 0.05f) r.cuts++; zero++; r.silentMs += 1000.0 / kRate; }
            else { r.dropouts += zero >= 8; zero = 0; }
            prev = v;
        }
    }
    Stats s = takeStats();
    r.under = s.underruns; r.over = s.overruns; r.resync = s.resyncs;
    return r;
}

// automatic on a made-up timeline, the floor 15 ms and the picture asking less (bluetooth). each packet carries its own
// frame numbers: left = frame x 2^-26, right = the same + 0.25, so right / left tells the frame played whatever the
// fade (catmull-rom keeps a ramp exact). stalls held, then let in at once. the once-a-second fall as retarget runs it;
// `force` sets the target at second `forceAt`. figures read at the seconds in `probe`
struct AutoStall { double at, len; };
struct AutoLate { double at, len, by, jit = 0; }; // every packet from at for len s handed over `by` s late, plus 0..jit (in order)
struct AutoOpt {
    double secs = 3;
    std::vector<AutoStall> st;        // delivery held, then let in at once
    int forceAt = -1;
    double force = 0;
    std::vector<int> probe;
    unsigned n = 128;                 // io size: frames a call. the output asks n + 5.7 ms ahead (the 15 ms floor measured on recorded sessions at 128)
    bool avf = false;                 // 480 frame float chunks stamped with when they were captured (avfoundation), not when they came
    std::vector<AutoStall> quiet;     // avf: nothing at all sent meanwhile, no lost() (a card gone quiet)
    double switchAt = -1;             // an output switch then (only the reader's side: it starts afresh)
    double floorAt = -1, floorBy = 0; // from then on the output asks floorBy further ahead, and the floor is that much more
    bool first4 = false;              // the first second's floor is the 4 ms of a retarget before any call played
    std::vector<AutoLate> late;       // a lateness that lasts
    int step = audioout::kCushionAuto; // 1-3: a fixed step instead, aimed once a second by the real retarget (testAim)
};
// --self-test: retarget's once-a-second aim for a fixed step, the real one. with no unit it asks no device (devInfo of 0:
// no latency); what it sets for the status line and a later switch is put back. a unit up: nothing done
static void testAim(double cushion) {
    if (gAU) return;
    bool up = gUp, mute = gMute.load();
    std::string line = gLine, base = gLineBase;
    double rv = rVideo, rt = rTrim, rc = rCushion;
    bool rm = rMute, ra = rAuto;
    gUp = true;
    retarget(-0.1, 0, false, cushion, false); // the picture asks less: the sound on its floor
    gUp = up; gMute = mute; gLine = line; gLineBase = base; rVideo = rv; rTrim = rt; rCushion = rc; rMute = rm; rAuto = ra;
}
struct AutoRun {
    int under = 0, resync = 0, picked = 0, cuts = 0, jumps = 0, back = 0; // jumps: frames left out between two sounding samples; back: played twice
    double silentMs = 0, maxFall = 0, maxMove = 0, backMs = 0, depth[6] = {}, target[6] = {}, delay[6] = {};
    int dips = 0;          // fades, each once: the gain (right - left = gain / 4) going under 0.99, silence included
    double leastDepth = 1; // the least depth held at any second
};
static AutoRun autoRun(const AutoOpt &o) {
    AutoRun r;
    reset();
    (void)takeStats();
    void *ref = gLive.load();
    gSwitchTo = ref; gReopens++;
    gCushion = 0; gDelay = 0.015;
    gAuto = false;
    const double T = o.avf ? 0.010 : 1001.0 / 60000, s26 = 1.0 / (1 << 26), n = o.n;
    const double t0 = 1000;
    const double lead0 = 0.015 - kMargin - 2 * 128.0 / kRate + n / kRate;
    auto floorOf = [&](double lead) { return lead + n / kRate + kMargin; };
    bool fixed = o.step != audioout::kCushionAuto;
    if (!fixed) autoSecond(floorOf(lead0), -0.1); // switched on
    uint32_t rnd = 12345; // the jitter of AutoLate, the same every run
    std::vector<int32_t> pk(801 * 2);
    std::vector<float> pf(480 * 2), out(o.n * 2);
    double last = 0, prevP = -1, lastT = -1, lastD = -1;
    float prev = 0;
    int64_t k = 0, wf = 0; // the next packet; frames pushed
    int sec = -1;
    long adv = 0; // sounding samples since the last frame read
    size_t pi = 0;
    bool zero = false, switched = false, low = false;
    for (double th = t0 + 0.2; th < t0 + o.secs; th += n / kRate) {
        double lead = lead0 + (o.floorAt >= 0 && th >= t0 + o.floorAt ? o.floorBy : 0);
        for (;; k++) {
            double g = t0 + k * T, d = g;
            if (o.avf) d = g + 0.020; // handed over 20 ms after it was captured
            for (auto &s : o.st) if (g >= t0 + s.at - 1e-9 && g < t0 + s.at + s.len) d = t0 + s.at + s.len + (o.avf ? 0.020 : 0);
            for (auto &s : o.late) if (g >= t0 + s.at - 1e-9 && g < t0 + s.at + s.len) { rnd = rnd * 1664525u + 1013904223u; d += s.by + s.jit * (rnd >> 8) / 16777216.0; }
            d = std::max(d, last + 1e-4);
            if (d > th - lead) break;
            gTestNow = d;
            bool quiet = false;
            for (auto &s : o.quiet) quiet = quiet || (g >= t0 + s.at - 1e-9 && g < t0 + s.at + s.len);
            last = d;
            if (quiet) continue;
            if (o.avf) {
                for (int i = 0; i < 480; i++) { pf[i * 2] = (float)((wf + i) * s26); pf[i * 2 + 1] = pf[i * 2] + 0.25f; }
                pushFloat(pf.data(), 480, 2, g);
                wf += 480;
                continue;
            }
            int64_t pt = (int64_t)floor(k * 800.8), m = (int64_t)floor((k + 1) * 800.8) - pt;
            for (int64_t i = 0; i < m; i++) { pk[i * 2] = (int32_t)((pt + i) * 32); pk[i * 2 + 1] = pk[i * 2] + (1 << 29); }
            pushInt32(pk.data(), (long)m, 2, d, pt);
        }
        if (int s = (int)floor(th - t0); s != sec) { // once a second, as retarget
            sec = s;
            if (s == o.forceAt) { gTarget = o.force; gLateSec = o.force - audioout::kAutoMargin; } // and held, as a stall that late would
            if (fixed) testAim(audioout::cushion(o.step));
            else {
                double il = gInLag.load(); // as retarget: the input's lag on the floor
                gInLagA = il;
                autoSecond(o.first4 && s == 0 ? kMargin : floorOf(lead) + il, -0.1);
            }
            double t = gTarget.load(), dn = gDepthNow.load();
            if (lastT >= 0 && t < lastT) r.maxFall = std::max(r.maxFall, lastT - t);
            if (lastD >= 0) r.maxMove = std::max(r.maxMove, fabs(dn - lastD));
            lastT = t; lastD = dn;
            if (s >= 1) r.leastDepth = std::min(r.leastDepth, dn);
            while (pi < o.probe.size() && pi < 6 && s >= o.probe[pi]) { r.depth[pi] = dn; r.target[pi] = t; r.delay[pi] = gDelayNow.load(); pi++; }
        }
        if (o.switchAt >= 0 && !switched && th >= t0 + o.switchAt) { switched = true; gReopens++; }
        AudioBufferList abl = {1, {{2, (UInt32)(out.size() * sizeof(float)), out.data()}}};
        AudioTimeStamp ts = {};
        ts.mFlags = kAudioTimeStampHostTimeValid;
        ts.mHostTime = AudioConvertNanosToHostTime((UInt64)llround(th * 1e9));
        AudioUnitRenderActionFlags fl = 0;
        gTestNow = th - lead;
        render(ref, &fl, &ts, 0, o.n, &abl);
        if (th < t0 + 0.6) continue;
        for (unsigned i = 0; i < o.n; i++) {
            float L = out[i * 2], R = out[i * 2 + 1];
            bool under = 4 * (R - L) < 0.99f;
            r.dips += under && !low;
            low = under;
            if (L == 0 && R == 0) { if (!zero && fabsf(prev) > 0.05f) r.cuts++; zero = true; r.silentMs += 1000.0 / kRate; prev = 0; continue; }
            zero = false;
            prev = R;
            adv++;
            if (fabsf(R) < 0.01f || th > t0 + 30) continue; // a fade's faint ends: too faint to read. past 30 s the float's
            // precision (about 1e-7 of the frame number) is no longer under a frame: there resyncs 0 says no re-seek
            double p = 0.25 / (s26 * ((double)R / L - 1));
            // one frame a sample, bent at most 0.5 %. a fade-in's first sample (gain 0) reads as silence but is a frame on
            if (prevP >= 0) {
                double dp = p - prevP;
                r.jumps += dp > adv * 1.01 + 1.5;
                if (dp < adv * 0.99 - 0.5) { r.back++; r.backMs += (adv - dp) * 1000 / kRate; }
            }
            prevP = p; adv = 0;
        }
    }
    gTestNow = -1;
    Stats s = takeStats();
    r.under = s.underruns; r.resync = s.resyncs; r.picked = s.picked;
    return r;
}
static AutoRun autoRun(double secs, const std::vector<AutoStall> &st, int forceAt = -1, double force = 0, const std::vector<int> &probe = {}) {
    AutoOpt o;
    o.secs = secs; o.st = st; o.forceAt = forceAt; o.force = force; o.probe = probe;
    return autoRun(o);
}

int selfTest() {
    int bad = 0;
    auto check = [&](const char *what, bool ok) { printf("%s audio stall: %s\n", ok ? "ok  " : "FAIL", what); bad += !ok; };
    if (gUp) { printf("ok   audio stall: left out, a unit runs\n"); return 0; }
    double delay = gDelay.load();
    void *to = gSwitchTo.load();
    StallRun a = stallRun(0, 0.100);
    check("off: a 100 ms stall is one underrun, cut hard, and the clock starts over (0.7.0: about a quarter second silent)", a.under == 1 && a.cuts == 1 && a.silentMs > 150);
    a = stallRun(0, 0.002);
    check("off: a packet 2 ms late is no dropout", a.under == 0 && a.dropouts == 0 && a.resync == 0);
    a = stallRun(audioout::cushion(1), 0.055);
    check("small: a 55 ms stall is ridden out, nothing silent", a.under == 0 && a.silentMs == 0 && a.resync == 0);
    a = stallRun(audioout::cushion(1), 0.100);
    check("small: a 100 ms stall is one dropout, faded out not cut, only as long as the stall is past the cushion, no re-seek after",
          a.under == 1 && a.dropouts == 1 && a.cuts == 0 && a.silentMs < 45 && a.resync == 0);
    a = stallRun(audioout::cushion(1), 0.100, 0.008);
    check("small: a 100 ms stall let in one packet per 8 ms is still one dropout, not one for each packet", a.dropouts == 1 && a.cuts == 0 && a.resync == 0);
    bool slow = true;
    for (double gap : {0.010, 0.012}) for (int c = 1; c <= 3; c++) {
        a = stallRun(audioout::cushion(c), 0.280, gap);
        slow = slow && a.dropouts <= 1 && a.resync == 0 && a.over == 0 && a.cuts == 0;
    }
    check("every step: a 280 ms stall let in 10 or 12 ms apart is at most one faded dropout, the clock stays where it is", slow);
    a = stallRun(audioout::cushion(2), 0.100, 0.008);
    check("medium: the same 100 ms stall is ridden out", a.under == 0 && a.silentMs == 0 && a.resync == 0);
    a = stallRun(audioout::cushion(3), 0.140);
    check("large: a 140 ms stall is ridden out", a.under == 0 && a.silentMs == 0 && a.resync == 0);
    a = stallRun(audioout::cushion(1), 0, 0, 0.040);
    check("small: packets 40 ms later for good: the clock follows with one fade (out, and in from 0), no dropout", a.under == 0 && a.resync == 1 && a.dropouts == 0 && a.silentMs < 0.1);
    {
        // every step at any call size: one call more than the floor (retarget, reserveFloor), so the dry check two calls
        // ahead stands on it: no fade with no stall, and the step's full figure ridden out
        bool calm = true, full = true;
        for (unsigned n : {128u, 1024u, 1536u, 3072u, 4096u}) for (int c = 1; c <= 3; c++) {
            a = stallRun(audioout::cushion(c), 0, 0, 0, n);
            calm = calm && a.under == 0 && a.resync == 0 && a.silentMs == 0;
            a = stallRun(audioout::cushion(c), audioout::cushion(c) - 0.002, 0, 0, n);
            full = full && a.under == 0 && a.resync == 0 && a.silentMs == 0;
        }
        check("every step, 128 to 4096 frame calls: no fade without a stall", calm);
        check("every step, 128 to 4096 frame calls: a stall 2 ms under the step is ridden out", full);
    }
    // automatic
    using namespace audioout;
    AutoRun u = autoRun(3, {}, -1, 0, {1, 2});
    check("automatic: starts at 10 ms over the floor and its one call more (27.7 ms at 128 frames), nothing silent", fabs(u.depth[0] - kAutoLeast) < 1e-9 && fabs(u.depth[1] - kAutoLeast) < 1e-9 &&
          fabs(u.delay[1] - (0.025 + 128.0 / kRate)) < 0.002 && u.under == 0 && u.silentMs == 0 && u.resync == 0);
    u = autoRun(8, {{1.5, 0.012}}, -1, 0, {1, 3, 7});
    check("automatic: a 12 ms stall is ridden out at 10 ms and raises the target to about 32 ms; the depth grows toward it 1 ms a second",
          u.under == 0 && u.silentMs == 0 && u.resync == 0 && u.target[0] == kAutoLeast && u.target[1] > 0.028 && u.target[1] < 0.034 &&
          u.depth[2] > u.depth[1] + 0.003 && u.depth[2] < u.depth[1] + 0.0055 && u.depth[2] < u.target[2] && u.jumps == 0 && u.back == 0);
    u = autoRun(6, {{1.5, 0.100}, {4.0, 0.100}}, -1, 0, {3});
    check("automatic: a 100 ms stall is one faded pause; the sound picks up where it stopped, nothing left out or played twice; the same stall 2.5 s later is ridden out",
          u.under == 1 && u.picked == 1 && u.cuts == 0 && u.jumps == 0 && u.back == 0 && u.resync == 0 && u.silentMs > 50 && u.silentMs < 100 &&
          u.depth[0] > 0.080 && u.depth[0] < 0.130 && u.target[0] >= u.depth[0]);
    u = autoRun(6, {{1.5, 0.012}, {2.5, 0.100}}, -1, 0, {5});
    check("automatic: a 100 ms stall while the depth still grows toward the target: one pause, picked up, nothing played twice (no step back to the target)",
          u.under == 1 && u.picked == 1 && u.back == 0 && u.jumps == 0 && u.cuts == 0 && u.resync == 0);
    u = autoRun(300 + 125, {{1.5, 0.100}}, -1, 0, {250, 300 + 124});
    check("automatic: held for 5 minutes, then back to 10 ms, falling no faster than 1 ms a second, no re-seek",
          u.depth[0] > 0.110 && u.target[0] > 0.110 && fabs(u.depth[1] - kAutoLeast) < 1e-9 && u.target[1] == kAutoLeast &&
          u.maxFall <= kAutoDown + 1e-9 && u.resync == 0 && u.under == 1 && u.jumps == 0 && u.back == 0);
    u = autoRun(4, {{1.5, 0.300}}, -1, 0, {3});
    check("automatic: a 300 ms stall picks up at the cap, 150 ms, the part past it left out once, not played twice",
          u.under == 1 && u.picked == 1 && fabs(u.depth[0] - kAutoCap) < 0.002 && u.target[0] == kAutoCap && u.jumps == 1 && u.back == 0 && u.cuts == 0);
    u = autoRun(150, {}, 2, kAutoCap, {2, 149});
    check("automatic: growing 140 ms while sound plays never re-seeks: 1 ms a second, nothing silent, no frame left out (read over the first 30 s)",
          u.resync == 0 && u.under == 0 && u.silentMs == 0 && u.jumps == 0 && u.back == 0 && u.maxMove <= kAutoGrow * 1.02 && u.depth[1] > 0.145);
    {
        AutoOpt o;
        o.secs = 8; o.st = {{1.5, 0.100}}; o.switchAt = 4; o.probe = {3, 5};
        u = autoRun(o);
        check("automatic: an output switch while the depth grows after a stall starts again where it played to: nothing played twice or left out, the depth kept",
              u.under == 1 && u.picked == 1 && u.back == 0 && u.jumps == 0 && u.depth[1] > u.depth[0]);
        o.switchAt = 1.55; o.probe = {};
        u = autoRun(o);
        check("automatic: an output switch inside the pause keeps where it stopped: picked up there, nothing played twice or left out",
              u.under == 1 && u.picked == 1 && u.back == 0 && u.jumps == 0);
        o.switchAt = -1; o.floorAt = 4; o.floorBy = 0.0075; o.probe = {3, 6};
        u = autoRun(o);
        check("automatic: the floor steps up 7.5 ms while the depth is about 90 ms: one fade, nothing played twice or left out, the step taken from the depth",
              u.under == 1 && u.picked == 1 && u.resync == 1 && u.back == 0 && u.jumps == 0 && u.depth[1] < u.depth[0]);
        AutoOpt q;
        q.secs = 12; q.n = 256; q.first4 = true;
        u = autoRun(q);
        check("automatic, 256 frame calls from the start (the first second's floor 4 ms): no fade without a stall, nothing silent", u.under == 0 && u.picked == 0 && u.silentMs == 0);
        q.n = 768; q.first4 = false;
        u = autoRun(q);
        check("automatic, 768 frame calls: no fade without a stall, nothing silent", u.under == 0 && u.picked == 0 && u.silentMs == 0);
        q.n = 1024; q.first4 = true;
        u = autoRun(q);
        check("automatic, 1024 frame calls from the start: it starts, no fade without a stall", u.under == 0 && u.picked == 0 && u.silentMs == 0);
        AutoOpt v;
        v.avf = true; v.secs = 28; v.st = {{1.5, 0.100}, {25, 0.100}}; v.probe = {3, 24};
        u = autoRun(v);
        check("automatic, a source stamped with capture time (avfoundation): a 100 ms stall is heard once, the target goes over it and holds; the same stall 22 s later is ridden out",
              u.under == 1 && u.picked == 1 && u.target[0] > 0.100 && u.target[1] >= u.target[0] && u.back == 0 && u.jumps == 0 && u.resync == 0);
        v.st = {{0.25, 0.100}}; v.secs = 4; v.probe = {3};
        u = autoRun(v);
        check("automatic, avfoundation: a stall right after the source starts (its usual lag not known yet): the pause it picks up after counts as lateness, the target goes to it + 20 ms",
              u.under == 1 && u.picked == 1 && u.target[0] > u.depth[0] + 0.015 && u.target[0] < kAutoCap); // its usual lag still
        // settling, the backlog still lifts the floor (3 re-seeks, as 0.8.0); from 32 chunks on it does not (below)
        v.st = {{1.5, 0.006}}; v.secs = 4; v.probe = {1, 3};
        u = autoRun(v);
        check("automatic, avfoundation: a chunk handed over 6 ms later than usual is ridden out and raises the target to about 26 ms, as a late packet does",
              u.under == 0 && u.silentMs == 0 && u.target[0] == kAutoLeast && u.target[1] > 0.024 && u.target[1] < 0.030 && u.back == 0 && u.jumps == 0);
        v.st = {}; v.quiet = {{2, 3.0}}; v.secs = 8; v.probe = {7};
        u = autoRun(v);
        check("automatic, avfoundation: 3 s with nothing sent is a gap, not a stall: the target stays low, the sound comes back, nothing played twice",
              u.target[0] < 0.050 && u.back == 0 && u.silentMs > 2900 && u.silentMs < 3300 && u.resync == 0);
        v.st = {{1.5, 0.100}}; v.quiet = {}; v.secs = 6; v.probe = {};
        u = autoRun(v);
        check("automatic, avfoundation: no re-seek in the seconds after a 100 ms stall (its backlog's late hand-over does not lift the floor)",
              u.resync == 0 && u.under == 1 && u.picked == 1 && u.dips == 1);
        // lateness that lasts, and stalls of one size that keep coming: each pause buys depth (dips counted, not only
        // silence: a fade out and in has a single silent sample)
        AutoOpt tr;
        tr.secs = 8;
        for (int i = 0; i < 17; i++) tr.st.push_back({1.5 + 0.3 * i, 0.030});
        u = autoRun(tr);
        check("automatic: 30 ms holds every 0.3 s for 5 s: a pause or two, then ridden out, not a fade at each; never under the least depth",
              u.dips <= 3 && u.back == 0 && u.jumps == 0 && u.leastDepth >= kAutoLeast - 1e-9);
        AutoOpt lt;
        lt.secs = 8; lt.late = {{1.5, 2.0, 0.016}};
        u = autoRun(lt);
        check("automatic: every packet 16 ms late for 2 s: a few fades, not one every few calls; never under the least depth",
              u.dips <= 6 && u.back == 0 && u.leastDepth >= kAutoLeast - 1e-9);
        lt.late = {{1.5, 1e9, 0.040}};
        u = autoRun(lt);
        check("automatic: packets 40 ms later for good: a few fades until the clock follows, the depth never under the least",
              u.dips <= 4 && u.back == 0 && u.leastDepth >= kAutoLeast - 1e-9);
        // fixed steps on standard capture, aimed by the real retarget once a second
        AutoOpt fx;
        fx.avf = true; fx.step = 2; fx.st = {{4.5, 0.100}}; fx.secs = 9;
        u = autoRun(fx);
        check("medium, standard capture: a 100 ms stall is ridden out, and no re-seek follows it (its backlog does not lift the floor)",
              u.under == 0 && u.resync == 0 && u.dips == 0 && u.silentMs == 0);
        fx.step = 1; fx.st = {}; fx.late = {{3.0, 1e9, 0.070, 0.024}};
        u = autoRun(fx);
        check("small, standard capture: handed over 70 ms later for good, 0-24 ms apart: one dropout under a second, then it plays (the floor follows)",
              u.under == 1 && u.silentMs < 1000 && u.back == 0);
    }
    gAuto = false; // off again: the fixed steps as before
    a = stallRun(audioout::cushion(2), 0.100, 0.008);
    check("automatic off again: medium rides out the 100 ms stall as before", a.under == 0 && a.silentMs == 0 && a.resync == 0);
    {
        // an output switch forgets the old output's silent calls: 1024 frame calls asking 30 ms ahead, silent long enough
        // to count, are not the new device's (whose own floor here is 9.67 ms). only with no unit: live() takes one down
        if (!gAU) {
            AudioUnit au0 = gAU;
            AudioObjectID on0 = gOn;
            bool up0 = gUp, fresh0 = gFresh, down0 = gDown, held0 = gHeld;
            audioout::Retry retry0 = gDownRetry;
            void *live0 = gLive.load(), *sw0 = gSwitchTo.load();
            double rv0 = rVideo;
            rVideo = -1; // no retarget inside: the figures alone
            gIdleLead = 0.030; gIdleBuf = 1024; gWait = kRate;
            static int unit; // never used as a unit: gAU is put back before anything could
            live((AudioUnit)&unit, 0);
            bool forgot = gIdleLead.load() == 0 && gIdleBuf.load() == 0 && gWait.load() == 0;
            double f = audioout::ioFloor(0.00967, gIdleLead.load() + gIdleBuf.load() / (double)kRate + kMargin, 128, gBuf.load(), gIdleBuf.load(), gWait.load() > kRate / 2);
            gAU = au0; gOn = on0; gUp = up0; gFresh = fresh0; gDown = down0; gHeld = held0; gDownRetry = retry0; gLive = live0; gSwitchTo = sw0; rVideo = rv0;
            check("output switch: the old output's silent calls are forgotten, the new one aims at its own floor (9.67 ms, not the old 55 ms)", forgot && fabs(f - 0.00967) < 1e-9);
        }
    }
    // put back: as before the test, nothing running
    reset();
    (void)takeStats();
    gCushion = 0; gDelay = delay; gSwitchTo = to; gLead = 0; gBuf = 0; gDelayNow = 0;
    gAuto = false; gTarget = kAutoLeast; gLateSec = 0; gDepthNow = 0; gHold = AutoHold();
    gTestNow = -1; gWait = 0; gIdleLead = 0; gIdleBuf = 0; gInLag = 0; gInLagA = 0;
    return bad;
}

// --audio-out-test: on every output device, the unit a choice makes (setup(), the same code), initialized, then
// taken down again. never started, no buffer size asked: nothing is played, no device setting changes. names as hashes
int outTest() {
    int bad = 0;
    auto check = [&](const std::string &what, bool ok) { printf("%s %s\n", ok ? "ok  " : "FAIL", what.c_str()); bad += !ok; };
    auto outs = outputs();
    check("output devices listed: " + std::to_string(outs.size()), !outs.empty());
    for (auto &o : outs) {
        std::string tag = debugreport::idHash(o.uid) + " (" + o.transport + ", " + std::to_string(o.channels) + " ch, " + std::to_string((int)o.rate) + " Hz" + (o.isDefault ? ", the default" : "") + ")";
        AudioObjectID dev = byUid(o.uid);
        check(tag + ": uid finds the device", dev != 0);
        if (!dev) continue;
        AudioUnit u = setup(0, dev); // what a choice builds, the same code, without the buffer size and never started
        if (!u) { check(tag + ": set up on it", false); continue; }
        AudioObjectID cur = 0;
        AudioStreamBasicDescription df = {};
        UInt32 sz = sizeof cur;
        AudioUnitGetProperty(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &cur, &sz);
        sz = sizeof df;
        AudioUnitGetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &df, &sz);
        std::string map;
        UInt32 msz = 0;
        Boolean w;
        if (AudioUnitGetPropertyInfo(u, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 0, &msz, &w) == noErr && msz) {
            std::vector<SInt32> m(msz / sizeof(SInt32));
            if (AudioUnitGetProperty(u, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 0, m.data(), &msz) == noErr)
                for (SInt32 c : m) map += (map.empty() ? "" : " ") + std::to_string(c);
        }
        AudioUnitUninitialize(u);
        AudioComponentInstanceDispose(u);
        char b[200];
        snprintf(b, sizeof b, ": set up on it, device side %.0f Hz %u ch, channel map %s", df.mSampleRate, (unsigned)df.mChannelsPerFrame, map.empty() ? "-" : map.c_str());
        check(tag + b, cur == dev && df.mSampleRate > 0);
    }
    check("a uid that is not there finds nothing: the default plays", byUid("TestNotConnected:0") == 0);
    return bad;
}

int outputState() {
    if (gDown) return 4;
    if (gHeld) return 5; // whatever was wanted: the old one plays
    if (gWant.empty()) return 0;
    if (!gUp) return byUid(gWant) ? 1 : 2; // nothing plays: whether it is there
    return gOn ? 1 : gRetry.fails ? 3 : 2;
}

std::string playing() { return gUp ? devInfo(outDevice()).name : ""; }
std::vector<std::string> outNames() { return gOutNames; }

void setGain(float vol, bool mute) {
    gGain = audioout::gain(vol, mute);
    char b[64] = "";
    if (mute) snprintf(b, sizeof b, ", muted in meyra");
    else if (audioout::percent(vol) < 100) snprintf(b, sizeof b, ", volume %d %%", audioout::percent(vol));
    gVolNote = b;
    if (gUp && !gLineBase.empty()) gLine = gLineBase + (rMute ? "" : gVolNote); // at once, not at the next second
}

void retarget(double videoDelay, double trim, bool mute, double cushion, bool autoCushion) {
    rVideo = videoDelay; rTrim = trim; rMute = mute; rCushion = cushion; rAuto = autoCushion;
    gMute = mute;
    if (!gUp) { if (!gDown) gLine = "off"; gLineBase.clear(); return; }
    Dev d = devInfo(outDevice());
    // the render timestamp already includes the io buffer and safety offset, only latency + stream come after it
    double dev = d.rate > 0 ? (d.latency + d.stream) / d.rate : 0;
    gDevLat = dev;
    // lowest delay that still has audio to read: how far ahead the device asks, one callback's worth, a late packet
    double floor = gLead.load() + gBuf.load() / (double)kRate + kMargin;
    double call = gBuf.load() / (double)kRate; // one output call: a reserve holds one more (the dry check looks two ahead)
    if (gFresh && gBuf.load()) gFresh = false; // the new unit has called: its own figures from here on
    else if (gFresh && d.rate > 0) { // just switched: about one io buffer and the safety offset ahead, one buffer's worth
        UInt32 io = prop(outDevice(), kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal), safety = prop(outDevice(), kAudioDevicePropertySafetyOffset);
        floor = (io + safety) / d.rate + io / d.rate + kMargin;
        call = io / d.rate;
    }
    // output not running yet or something odd: 25 ms. sound that never starts on calls well over the size asked: the
    // silent calls' own figures (audioout::ioFloor). call sizes in the device's frames
    double toDev = (d.rate > 0 ? d.rate : kRate) / kRate;
    floor = audioout::ioFloor(floor, gIdleLead.load() + gIdleBuf.load() / (double)kRate + kMargin, gIoFrames, gBuf.load() * toDev,
                              gIdleBuf.load() * toDev, gWait.load() > kRate / 2);
    double inLag = gInLag.load();
    floor += inLag;
    // ride out sound stalls: the least delay rises by the cushion. a delay the picture asks for above that is not added
    // to: the sound waits for the picture as before, and that wait is the cushion
    double want = videoDelay + trim - dev;
    if (autoCushion) { gInLagA = inLag; autoSecond(floor, want, !rAgain); }
    // a reserve (a step or automatic) holds one call more than the floor: play()'s dry check looks two calls ahead, the
    // floor has one, so without it a step rode out a call less than its figure and on very large calls (3000+ frames)
    // faded with no stall at all. automatic: also the depth the reader holds now, so the figures below stay true
    floor = audioout::reserveFloor(floor, cushion, autoCushion, call, autoCushion ? gDepthNow.load() : 0);
    // the reader takes the cushion's rules only with the delay that goes with it: a larger delay first, a smaller one after
    if (cushion > gCushion.load()) { gDelay = audioout::aim(want, floor); gCushion = cushion; }
    else { gCushion = cushion; gDelay = audioout::aim(want, floor); } // at most what the ring keeps
    if (!autoCushion && gAuto.load()) gAuto = false; // the fixed delay is in place first
    // the input it comes from and how it was found, then where it plays. nothing pushed for a second: no sound coming
    // in, whatever the clock still knows
    char b[400];
    bool coming = gEpoch.load() != 0 && hostNow() - gLastIn.load(std::memory_order_relaxed) < 1.0;
    if (!d.name.empty() && std::find(gOutNames.begin(), gOutNames.end(), d.name) == gOutNames.end()) gOutNames.push_back(d.name);
    std::string where = (gInput.empty() ? "" : "input: " + gInput + "; ") + "output: " + d.name +
                        (gHeld ? ", the new output did not start, this one plays on, tried again" : gWant.empty() ? "" : gOn ? ", chosen" : gRetry.fails ? ", the chosen one did not start, tried again" : ", the chosen one is not connected");
    if (mute) snprintf(b, sizeof b, "muted");
    else if (!coming) snprintf(b, sizeof b, "no sound coming in (%s)", where.c_str());
    else if (want < floor - 0.004) snprintf(b, sizeof b, "%.0f ms behind the picture (%s)", (floor - want) * 1000, where.c_str());
    else if (want > audioout::kMost + 0.004) snprintf(b, sizeof b, "%.0f ms ahead of the picture, more delay than the sound is kept for (%s)", (want - audioout::kMost) * 1000, where.c_str());
    else snprintf(b, sizeof b, "in step with the picture (%s)", where.c_str());
    utf8Trim(b); // long device names: a cut one ends on a whole character
    gLineBase = b;
    gLine = b + (mute ? "" : gVolNote); // "muted" already says it
}

void setInput(const std::string &name) { gInput = name; }

void setMute(bool m) { gMute = m; }

std::string statusLine() { return gLine; }

double autoDepth() { return gAuto.load() ? gDepthNow.load() + gBuf.load() / (double)kRate : -1; } // the depth and the call more under it

Stats takeStats() {
    os_unfair_lock_lock(&gLock);
    Stats s = gS;
    gS = Stats();
    os_unfair_lock_unlock(&gLock);
    s.underruns = gUnder.exchange(0);
    s.overruns = gOver.exchange(0);
    s.resyncs = gResync.exchange(0);
    s.late = gLatePk.exchange(0);
    s.picked = gPicked.exchange(0);
    double call = gBuf.load() / (double)kRate; // automatic: what it holds over the floor, the call under the depth too (as autoDepth)
    s.depthMs = gAuto.load() ? (gDepthNow.load() + call) * 1000 : 0;
    s.targetMs = gAuto.load() ? (gTarget.load() + call) * 1000 : 0;
    s.delayMs = gDelay.load() * 1000;
    s.outPeak = gOutPeak.exchange(0);
    return s;
}

}
