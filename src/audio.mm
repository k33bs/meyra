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
#include <algorithm>
#include <atomic>
#include <cmath>
#include <os/lock.h>
#include <vector>

namespace audio {

static const int kRate = 48000;
static const int64_t kRing = 1 << 16;      // stereo frames, 1.36 s. covers the longest delay plus a couple of packets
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
static std::atomic<double> gInLag{0};     // how long after its timestamp a chunk arrives, decaying peak. ~0 when timestamps are arrival times
static std::atomic<double> gDevLat{0};  // output device latency after the render timestamp, seconds
static std::atomic<float> gOutPeak{0};     // what actually went to the speakers, render thread
static int64_t wNext = -1;                 // decklink packet time expected next, capture thread
static std::string gLine = "off"; // main thread
static std::string gInput;        // main thread: the input and how it was found, for the status line. empty if not known
static std::atomic<double> gLastIn{0}; // host time of the last packet pushed. "in step" only while packets come
static std::atomic<float> gGain{1};       // the app's own volume, after the copy for recordings. 1: not touched at all
static std::atomic<int> gReopens{0};      // output switches: the first render call after one starts afresh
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

static double hostNow() { return AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) * 1e-9; }
static inline float tap(int64_t i, int c) { return gRing[((i & (kRing - 1)) << 1) + c]; }

static OSStatus play(void *ref, const AudioTimeStamp *ts, UInt32 n, AudioBufferList *io) {
    static double pos; // read position in frames
    static bool playing;
    static int reopens;
    static float gCur = 1; // the gain the last call ended on
    // another device: re-seek. only the new unit's own call takes it, not a last call of the old one at the hand-over
    if (int r = gReopens.load(std::memory_order_acquire); r != reopens && ref == gSwitchTo.load(std::memory_order_relaxed)) { reopens = r; playing = false; }
    float gTgt = gGain.load(std::memory_order_relaxed);
    float *out = (float *)io->mBuffers[0].mData;
    double now = hostNow();
    double th = (ts->mFlags & kAudioTimeStampHostTimeValid) ? AudioConvertHostTimeToNanos(ts->mHostTime) * 1e-9 : now; // when out[0] reaches the device
    int64_t w = gW.load();
    double epoch = gEpoch.load();
    double want = (th - gDelay.load() - epoch) * kRate; // the frame that should be reaching the device at th
    // readable: 4 point interpolation looks one back and two ahead, and the oldest stretch may be getting overwritten
    auto ok = [&](double p) { return epoch > 0 && p - 1 >= std::max<int64_t>(0, w - kRing + 2048) && p + n * (1 + kSlew) + 2 < w; };
    double step = 1;
    float g = 1, gStep = 0;
    bool leave = playing && fabs(pos - want) > kJump;
    if (leave) gStep = -1.0f / n; // fade out on the old position, re-seek on the next call
    else if (playing) step = 1 - std::clamp((pos - want) / kRate, -kSlew, kSlew); // error corrected with a 1 s time constant
    else if (ok(want + 48)) { pos = want; playing = true; g = 0; gStep = 1.0f / n; } // (re)start with a fade in, 1 ms spare
    if (!playing || !ok(pos)) {
        memset(out, 0, n * 2 * sizeof(float));
        record::sound(out, n, th + gDevLat.load(std::memory_order_relaxed));
        if (playing) { if (pos + n * (1 + kSlew) + 2 < w) gOver++; else gUnder++; } // lapped by the writer, or ran dry
        playing = false;
        gCur = gTgt;
        return noErr;
    }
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
    if (leave) { playing = false; gResync++; }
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
static void clockIn(double t, int64_t w, long n, float pl, float pr, float rawPeak = 0, bool gap = false) {
    double raw = t - (double)w / kRate, dev = raw - wEpoch;
    if (!wSeen || (fabs(dev) > 0.02 && ++wOdd > 3)) { wEpoch = raw; wSeen = 1; wOdd = 0; dev = 0; }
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

void pushInt32(const int32_t *s, long n, int ch, double t, int64_t packetTime) {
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
    if (lag > 0 && lag < 0.25) gInLag = old + (lag - old) * (lag > old ? 0.2 : 0.01); // quick up, slow down; a stall is not the norm
    clockIn(t, w, n, pl, pr, fmaxf(pl, pr));
}

void lost() { wSeen = 0; wNext = -1; }

void reset() {
    gEpoch = 0;
    gLastIn = 0;
    gInLag = 0;
    wSeen = wOdd = 0;
    wEpoch = 0;
    wNext = -1;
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

static double rVideo = -1, rTrim; // the last retarget, to aim again at once after a switch
static bool rMute;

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
    if (rVideo >= 0) retarget(rVideo, rTrim, rMute); // the new device's latency and rate at once, its io size from the device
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

void retarget(double videoDelay, double trim, bool mute) {
    rVideo = videoDelay; rTrim = trim; rMute = mute;
    gMute = mute;
    if (!gUp) { if (!gDown) gLine = "off"; gLineBase.clear(); return; }
    Dev d = devInfo(outDevice());
    // the render timestamp already includes the io buffer and safety offset, only latency + stream come after it
    double dev = d.rate > 0 ? (d.latency + d.stream) / d.rate : 0;
    gDevLat = dev;
    // lowest delay that still has audio to read: how far ahead the device asks, one callback's worth, a late packet
    double floor = gLead.load() + gBuf.load() / (double)kRate + kMargin;
    if (gFresh && gBuf.load()) gFresh = false; // the new unit has called: its own figures from here on
    else if (gFresh && d.rate > 0) { // just switched: about one io buffer and the safety offset ahead, one buffer's worth
        UInt32 io = prop(outDevice(), kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal), safety = prop(outDevice(), kAudioDevicePropertySafetyOffset);
        floor = (io + safety) / d.rate + io / d.rate + kMargin;
    }
    if (floor < 0.004 || floor > 0.06) floor = 0.025; // output not running yet, or something odd
    floor += gInLag.load();
    double want = videoDelay + trim - dev;
    gDelay = fmax(floor, want);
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
    else snprintf(b, sizeof b, "in step with the picture (%s)", where.c_str());
    gLineBase = b;
    gLine = b + (mute ? "" : gVolNote); // "muted" already says it
}

void setInput(const std::string &name) { gInput = name; }

void setMute(bool m) { gMute = m; }

std::string statusLine() { return gLine; }

Stats takeStats() {
    os_unfair_lock_lock(&gLock);
    Stats s = gS;
    gS = Stats();
    os_unfair_lock_unlock(&gLock);
    s.underruns = gUnder.exchange(0);
    s.overruns = gOver.exchange(0);
    s.resyncs = gResync.exchange(0);
    s.delayMs = gDelay.load() * 1000;
    s.outPeak = gOutPeak.exchange(0);
    return s;
}

}
