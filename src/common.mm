// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
#import <QuartzCore/QuartzCore.h>
#include "common.h"
#include "probe.h"
#include <algorithm>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <os/lock.h>

Settings gSet;

static FILE *gLogFile;
static os_unfair_lock gLogLock = OS_UNFAIR_LOCK_INIT;
static const int kRing = 64;
static std::string *const gRing = new std::string[kRing]; // the last lines, for the debug report. never freed: threads log during exit
static int gRingN;

double nowSec() { return CACurrentMediaTime(); }
static const double gStart = CACurrentMediaTime();
double sinceStart(double t) { return (t > 0 ? t : nowSec()) - gStart; }

void logOpen(const char *path) {
    gLogFile = fopen(path, "w");
    if (!gLogFile) fprintf(stderr, "cannot write log %s\n", path);
}

// event lines, each kind its own 8 so one kind that repeats (a card at the edge, a window being dragged) does not push
// out another's. numbered, to give them back in order
static const char *const kKeptAs[] = {"frame generation", "window state:", "source: starved", "source: frames back"};
static const int kKeep = 8, kKeptKinds = 4;
struct KeptLine { std::string l; long n = 0; };
static KeptLine (*const gKeep)[kKeep] = new KeptLine[kKeptKinds][kKeep];
static int gKeepN[kKeptKinds];
static long gKeepNo;
int logKept(const std::string &l) {
    for (int k = 0; k < kKeptKinds; k++) if (!l.rfind(kKeptAs[k], 0)) return k;
    return -1;
}
static void remember(const char *l) { // under gLogLock
    gRing[gRingN++ % kRing] = l;
    int k = logKept(l);
    if (k >= 0) gKeep[k][gKeepN[k]++ % kKeep] = {l, ++gKeepNo};
}

void logLine(const char *fmt, ...) {
    char b[2048];
    va_list ap;
    va_start(ap, fmt);
    if (vsnprintf(b, sizeof b, fmt, ap) >= (int)sizeof b) utf8Trim(b);
    va_end(ap);
    os_unfair_lock_lock(&gLogLock);
    fprintf(stdout, "%s\n", b);
    fflush(stdout);
    if (gLogFile) { fprintf(gLogFile, "%s\n", b); fflush(gLogFile); }
    remember(b);
    os_unfair_lock_unlock(&gLogLock);
}
void utf8Trim(char *s) {
    size_t n = strlen(s), i = n;
    while (i > 0 && n - i < 3 && ((unsigned char)s[i - 1] & 0xC0) == 0x80) i--; // back over continuation bytes to the lead
    if (!i) return;
    unsigned char c = s[i - 1];
    size_t len = c >= 0xF0 ? 4 : c >= 0xE0 ? 3 : c >= 0xC0 ? 2 : 1;
    if (c >= 0xC0 && n - (i - 1) < len) s[i - 1] = 0;
}
std::string utf8Valid(const std::string &s) {
    std::string o;
    o.reserve(s.size());
    for (size_t i = 0, n = s.size(); i < n;) {
        unsigned char c = s[i];
        size_t len = c < 0x80 ? 1 : (c >> 5) == 6 ? 2 : (c >> 4) == 14 ? 3 : (c >> 3) == 30 ? 4 : 0;
        bool ok = len > 0 && i + len <= n;
        for (size_t k = 1; ok && k < len; k++) ok = ((unsigned char)s[i + k] & 0xC0) == 0x80;
        if (ok && len > 1) { // no overlong forms, no surrogates, nothing past U+10FFFF
            uint32_t cp = c & (0x7F >> len);
            for (size_t k = 1; k < len; k++) cp = cp << 6 | (s[i + k] & 0x3F);
            ok = len == 2 ? cp >= 0x80 : len == 3 ? cp >= 0x800 && (cp < 0xD800 || cp > 0xDFFF) : cp >= 0x10000 && cp <= 0x10FFFF;
        }
        if (ok) { o.append(s, i, len); i += len; }
        else { o += "\xEF\xBF\xBD"; i++; }
    }
    return o;
}
void logRemember(const char *l) { os_unfair_lock_lock(&gLogLock); remember(l); os_unfair_lock_unlock(&gLogLock); }
std::vector<std::string> logKeptLines() {
    std::vector<KeptLine> all;
    os_unfair_lock_lock(&gLogLock);
    for (int k = 0; k < kKeptKinds; k++) for (int i = std::max(gKeepN[k] - kKeep, 0); i < gKeepN[k]; i++) all.push_back(gKeep[k][i % kKeep]);
    os_unfair_lock_unlock(&gLogLock);
    std::sort(all.begin(), all.end(), [](const KeptLine &a, const KeptLine &b) { return a.n < b.n; });
    std::vector<std::string> v;
    for (auto &x : all) v.push_back(x.l);
    return v;
}

static const int kPins = 40;
static std::string *const gPins = new std::string[kPins]; // a few source starts' worth: switching formats keeps the one before
static int gPinN;

void logPin(const char *fmt, ...) {
    char b[2048];
    va_list ap;
    va_start(ap, fmt);
    if (vsnprintf(b, sizeof b, fmt, ap) >= (int)sizeof b) utf8Trim(b);
    va_end(ap);
    logLine("%s", b);
    os_unfair_lock_lock(&gLogLock);
    gPins[gPinN++ % kPins] = b;
    os_unfair_lock_unlock(&gLogLock);
}

std::vector<std::string> logPinned() {
    std::vector<std::string> v;
    os_unfair_lock_lock(&gLogLock);
    for (int i = std::max(gPinN - kPins, 0); i < gPinN; i++) v.push_back(gPins[i % kPins]);
    os_unfair_lock_unlock(&gLogLock);
    return v;
}

std::vector<std::string> logTail(int n) {
    std::vector<std::string> v;
    os_unfair_lock_lock(&gLogLock);
    for (int i = std::max(gRingN - std::min(n, kRing), 0); i < gRingN; i++) v.push_back(gRing[i % kRing]);
    os_unfair_lock_unlock(&gLogLock);
    return v;
}

// ordinary threads wake up to a frame late from a sleep. a time constraint thread does not
void makeRealtime(double periodSec) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    double ticksPerSec = 1e9 * tb.denom / tb.numer;
    thread_time_constraint_policy_data_t p;
    p.period = (uint32_t)(periodSec * ticksPerSec);
    p.computation = (uint32_t)(0.002 * ticksPerSec);
    p.constraint = (uint32_t)(0.004 * ticksPerSec);
    p.preemptible = 1;
    thread_policy_set(mach_thread_self(), THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
}

void tag709(CVPixelBufferRef pb) {
    CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
}

std::string fourcc(uint32_t v) {
    char s[5] = {char(v >> 24), char(v >> 16), char(v >> 8), char(v), 0};
    for (int i = 0; i < 4; i++) if (s[i] < 32 || s[i] > 126) s[i] = '?';
    return s;
}

int chainParse(const char *s, const char **why) {
    const char *colon = strchr(s, ':');
    if (!colon || strchr(colon + 1, ':')) { *why = "want PRE:POST"; return -1; }
    int b = kChainSet, at = 0;
    for (const char *p = s; p < colon; p++) { // N or n, D, E in that order
        const char *o = strchr("NnDE", *p);
        int k = o ? (int)(o - "NnDE") : -1, rank = k < 2 ? 0 : k - 1;
        if (k < 0 || rank < at) { *why = "PRE is N or n, D, E in that order"; return -1; }
        at = rank + 1;
        b |= 1 << k;
    }
    const char *p = colon + 1;
    if (*p == 'D') { b |= kPostD; p++; }
    if (*p == 'E') { b |= kPostE; p++; }
    if (!strcmp(p, "SU")) b |= kPostU | kPostS | kSharpFirst;
    else if (!strcmp(p, "US")) b |= kPostU | kPostS;
    else if (!strcmp(p, "U")) b |= kPostU;
    else if (!strcmp(p, "S")) b |= kPostS;
    else if (*p) { *why = "POST is D E U S in that order, or SU"; return -1; }
    if ((b & kPreD) && (b & kPostD)) { *why = "D twice"; return -1; }
    if ((b & kPreE) && (b & kPostE)) { *why = "E twice"; return -1; }
    if ((b & kPostE) && (b & kPostU)) { *why = "E takes the upscaler's place"; return -1; }
    if ((b & kPreE) && (b & kPostD)) { *why = "E before D"; return -1; }
    if ((b & (kPreN | kPreNSide)) && (b & (kPreD | kPreE))) { *why = "noise filter together with D or E before the interpolator is not built"; return -1; }
    return b;
}

std::string chainText(int b) {
    std::string t;
    if (b & kPreN) t += 'N';
    if (b & kPreNSide) t += 'n';
    if (b & kPreD) t += 'D';
    if (b & kPreE) t += 'E';
    t += ':';
    if (b & kPostD) t += 'D';
    if (b & kPostE) t += 'E';
    if (b & kSharpFirst) return t + "SU";
    if (b & kPostU) t += 'U';
    if (b & kPostS) t += 'S';
    return t;
}

void hudRectsParse(const char *s) {
    int n = 0; // the count last, never 0 in between: the render thread reads it while a preset loads the same areas again
    for (NSString *one in [@(s ?: "") componentsSeparatedByString:@";"]) {
        NSArray<NSString *> *v = [one componentsSeparatedByString:@","];
        if (v.count != 4 || n >= kHudMax) continue;
        float x = fminf(1, fmaxf(0, v[0].floatValue)), y = fminf(1, fmaxf(0, v[1].floatValue));
        float w = fminf(1 - x, v[2].floatValue), h = fminf(1 - y, v[3].floatValue);
        if (!(w > 0 && h > 0)) continue;
        gSet.hudRect[4 * n] = x; gSet.hudRect[4 * n + 1] = y; gSet.hudRect[4 * n + 2] = w; gSet.hudRect[4 * n + 3] = h;
        n++;
    }
    gSet.hudN = n;
}

std::string hudRectsText() {
    std::string t;
    for (int i = 0, n = gSet.hudN; i < n; i++) {
        char b[80];
        snprintf(b, sizeof b, "%s%.4f,%.4f,%.4f,%.4f", i ? ";" : "", gSet.hudRect[4 * i].load(), gSet.hudRect[4 * i + 1].load(), gSet.hudRect[4 * i + 2].load(), gSet.hudRect[4 * i + 3].load());
        t += b;
    }
    return t;
}

// keys in the user defaults. the argument domain (-key value on the command line) overrides them for one run
// without being saved, which is what the automated tests use
bool argOn(id v, bool dflt) { // description: a list or a dictionary from the command line has no boolValue
    NSString *s = [[v description] lowercaseString];
    if (!v || !s) return dflt;
    if ([@[@"1", @"yes", @"true", @"on"] containsObject:s]) return true;
    if ([@[@"0", @"no", @"false", @"off"] containsObject:s]) return false;
    return dflt;
}
void settingsLoad() {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d registerDefaults:@{@"levels": @0, @"deband": @YES, @"upscale": @1, @"sharpen": @0.6, @"frameGen": @YES, @"early": @NO,
                          @"passthrough": @NO, @"audio": @YES, @"audioTrimMs": @0, @"audioFollow": @NO, @"audioVol": @1, @"audioOut": @"", @"refresh": @1, @"overlay": @YES,
                          @"checkUpdatesAtLaunch": @YES, @"srWithGen": @YES, @"srPad": @YES, @"vsync": @YES, @"gameMode": @YES,
                          @"genSmall": @NO, @"genFit": @YES, @"genStill": @0, @"denoise": @NO, @"noise": @0.5}];
    gSet.levels = (int)((([d integerForKey:@"levels"] % 3) + 3) % 3); // a negative number stays a place in the list
    gSet.deband = [d boolForKey:@"deband"];
    { int u = (int)[d integerForKey:@"upscale"]; gSet.upscale = u == 5 ? 5 : ((u % 5) + 5) % 5; } // anything else out of range wraps as it always did
    gSet.enhance = (int)MAX(0, [d integerForKey:@"enhance"]); // a number with no net behind it counts as off
    gSet.enhanceAt = (int)((([d integerForKey:@"enhanceAt"] % 3) + 3) % 3);
    gSet.enhanceDown = (int)((([d integerForKey:@"enhanceDown"] % 2) + 2) % 2);
    gSet.sharpen = fminf(1, fmaxf(0, [d floatForKey:@"sharpen"]));
    gSet.frameGen = [d boolForKey:@"frameGen"];
    gSet.early = [d boolForKey:@"early"];
    gSet.passthrough = [d boolForKey:@"passthrough"];
    gSet.audio = [d boolForKey:@"audio"];
    gSet.audioTrim = [d doubleForKey:@"audioTrimMs"] / 1000;
    gSet.audioFollow = [d boolForKey:@"audioFollow"];
    gSet.audioCushion = MIN(4, MAX(0, (int)[d integerForKey:@"audioCushion"]));
    gSet.audioVol = std::isfinite([d floatForKey:@"audioVol"]) ? fminf(1, fmaxf(0, [d floatForKey:@"audioVol"])) : 1;
    gSet.audioOut = [[d objectForKey:@"audioOut"] isKindOfClass:NSString.class] ? [d stringForKey:@"audioOut"].UTF8String ?: "" : "";
    gSet.refresh = (int)((([d integerForKey:@"refresh"] % 3) + 3) % 3);
    gSet.overlay = [d boolForKey:@"overlay"];
    gSet.overlayFull = [d boolForKey:@"overlayFull"];
    gSet.look = (int)((([d integerForKey:@"look"] % 4) + 4) % 4);
    gSet.banding = (int)std::clamp<NSInteger>([d integerForKey:@"banding"], 0, 3);
    gSet.clarity = (int)std::clamp<NSInteger>([d integerForKey:@"clarity"], 0, 3);
    gSet.compare = (int)((([d integerForKey:@"compare"] % 8) + 8) % 8);
    gSet.genFloor = [d objectForKey:@"genFloor"] ? fminf(15, fmaxf(4, [d floatForKey:@"genFloor"])) : 12;
    { // was a switch: a saved or typed yes is 1, 1280x720
        id v = [d objectForKey:@"genSmall"];
        int n = [v isKindOfClass:NSNumber.class] ? [v intValue] : [v isKindOfClass:NSString.class] ? ([v intValue] ?: [v boolValue]) : 0;
        gSet.genSmall = n < 0 || n > 3 ? 0 : n;
    }
    gSet.netHalf = [d boolForKey:@"netHalf"];
    gSet.genDeadline = [d integerForKey:@"genDeadline"] == 1 ? 1 : 0;
    gSet.genLateNext = [d boolForKey:@"genLateNext"];
    gSet.gpuAwake = [d boolForKey:@"gpuAwake"];
    gSet.genStill = (int)((([d integerForKey:@"genStill"] % 5) + 5) % 5);
    { int g = (int)[d integerForKey:@"genModel"]; gSet.genModel = g == 3 || g == 4 ? g : (g % 3 + 3) % 3; }
    gSet.srWithGen = [d boolForKey:@"srWithGen"];
    gSet.srPad = [d boolForKey:@"srPad"];
    gSet.vsync = [d boolForKey:@"vsync"];
    gSet.colour = (int)((([d integerForKey:@"colour"] % 3) + 3) % 3);
    gSet.chromaReal = [d boolForKey:@"chromaReal"];
    gSet.chromaLuma = [d boolForKey:@"chromaLuma"];
    // colour position is the source's (app.mm applySite): only launch arguments set it here, so a preset keeps the
    // source's and an old global key is never read
    if (NSDictionary *ad = [d volatileDomainForName:NSArgumentDomain]; ad[@"chromaCb"] || ad[@"chromaCr"]) {
        gSet.chromaCb = (float)fmin(2, fmax(-2, [[ad[@"chromaCb"] description] doubleValue]));
        gSet.chromaCr = (float)fmin(2, fmax(-2, [[ad[@"chromaCr"] description] doubleValue]));
    }
    gSet.chromaExact = [d boolForKey:@"chromaExact"];
    gSet.keepRes = [d boolForKey:@"keepRes"];
    gSet.denoise = [d boolForKey:@"denoise"];
    gSet.hudLock = [d boolForKey:@"hudLock"];
    gSet.cutTest = [d boolForKey:@"cutTest"];
    gSet.repeatTol = [d boolForKey:@"repeatTol"];
    gSet.ptsTime = [d boolForKey:@"ptsTime"];
    gSet.rtCapture = [d boolForKey:@"rtCapture"];
    gSet.enhanceReal = [d boolForKey:@"enhanceReal"];
    gSet.enhanceHold = [d boolForKey:@"enhanceHold"];
    gSet.superSample = [d boolForKey:@"superSample"];
    gSet.genShift = [d boolForKey:@"genShift"];
    gSet.genShiftFade = [d boolForKey:@"genShiftFade"];
    gSet.genDoubt = [d boolForKey:@"genDoubt"];
    gSet.genSmallFast = [d boolForKey:@"genSmallFast"];
    gSet.genDetail = [d boolForKey:@"genDetail"];
    gSet.genTrust = [d boolForKey:@"genTrust"];
    gSet.genFit = [d boolForKey:@"genFit"];
    gSet.genFallback = [d boolForKey:@"genFallback"];
    gSet.genSides = [d boolForKey:@"genSides"];
    gSet.genOutline = [d boolForKey:@"genOutline"];
    gSet.genHudErase = [d boolForKey:@"genHudErase"];
    gSet.genCutGuard = [d boolForKey:@"genCutGuard"];
    gSet.genSharp = [d boolForKey:@"genSharp"];
    gSet.repeatRoll = [d boolForKey:@"repeatRoll"];
    gSet.grain = (float)fmin(1, fmax(0, [d doubleForKey:@"grain"]));
    gSet.stabilise = [d boolForKey:@"stabilise"];
    gSet.lateDrawable = [d boolForKey:@"lateDrawable"];
    gSet.drawables = [d integerForKey:@"drawables"] == 2 ? 2 : 3;
    gSet.noise = fminf(1, fmaxf(0, [d floatForKey:@"noise"]));
    gSet.rate = clampRate([d integerForKey:@"rate"]);
    gSet.rateNum = clampRateNum(gSet.rate, [d doubleForKey:@"rateNum"]);
    gSet.rateBlend = [d boolForKey:@"rateBlend"];
    gSet.genMulti = [d boolForKey:@"genMulti"];
    gSet.rateSnap = [d objectForKey:@"rateSnap"] ? clampRateSnap([d floatForKey:@"rateSnap"]) : 0.1f;
    gSet.rateEven = [d boolForKey:@"rateEven"];
    gSet.rateCushion = MIN(3, MAX(0, (int)[d integerForKey:@"rateCushion"]));
    gSet.rateEvenLate = [d boolForKey:@"rateEvenLate"];
    gSet.rateCatchUp = [d boolForKey:@"rateCatchUp"];
    gSet.rateYield = [d boolForKey:@"rateYield"];
    gSet.ratePhase = [d boolForKey:@"ratePhase"];
    gSet.rateEnhanceMade = [d boolForKey:@"rateEnhanceMade"];
    gSet.sideFill = (int)[d integerForKey:@"sideFill"];
    if ([d objectForKey:@"sideDim"]) gSet.sideDim = [d floatForKey:@"sideDim"];
    if ([d objectForKey:@"sideBlur"]) gSet.sideBlur = [d floatForKey:@"sideBlur"];
    if ([d objectForKey:@"sideSmooth"]) gSet.sideSmooth = [d floatForKey:@"sideSmooth"];
    gSet.letterboxCrop = [d boolForKey:@"letterboxCrop"];
    gSet.sideStretch = (int)[d integerForKey:@"sideStretch"];
    if ([d objectForKey:@"stretchCentre"]) gSet.stretchCentre = [d floatForKey:@"stretchCentre"];
    clampSide();
    hudRectsParse([[d objectForKey:@"hudRects"] description].UTF8String);
    gSet.hudShow = [d boolForKey:@"hudShow"];
    gSet.presentStats = [d boolForKey:@"presentStats"];
    // the probe counts on the command line only, like -frameLog: a saved value would film the window at every start
    gSet.probe = probe::flagOn([[[d volatileDomainForName:NSArgumentDomain][@"probe"] description] UTF8String]);
    gSet.genEdgeGuard = argOn([d volatileDomainForName:NSArgumentDomain][@"genEdgeGuard"], true); // command line only, like the probe
    if (id c = [d objectForKey:@"chain"]) { // hidden, for tests. anything but a string was never a chain
        const char *s = [c isKindOfClass:NSString.class] ? [c UTF8String] : "?", *why = "";
        int b = chainParse(s, &why);
        if (b < 0) logLine("chain: \"%s\" refused (%s), using :DUS", s, why);
        else {
            gSet.chain = b;
            std::string t = chainText(b);
            size_t k = t.find(':');
            auto spaced = [](std::string x) { std::string o; for (char ch : x) { if (!o.empty()) o += ' '; o += ch; } return o; };
            logLine("chain: %s -> pre [%s] post [%s]", s, spaced(t.substr(0, k)).c_str(), spaced(t.substr(k + 1)).c_str());
        }
    }
}

// what settingsSave writes for a key: an NSNumber or NSString, NSNull to remove it, nil for a key it does not know.
// apart from the write, so --self-test can take it round through the load without touching the saved settings
id settingsValue(const char *key) {
    NSString *k = @(key);
    if ([k isEqual:@"levels"]) return @((NSInteger)(gSet.levels));
    if ([k isEqual:@"deband"]) return @((BOOL)(gSet.deband));
    if ([k isEqual:@"srPad"]) return @((BOOL)(gSet.srPad));
    if ([k isEqual:@"vsync"]) return @((BOOL)(gSet.vsync));
    if ([k isEqual:@"colour"]) return @((NSInteger)(gSet.colour));
    if ([k isEqual:@"chromaReal"]) return @((BOOL)(gSet.chromaReal));
    if ([k isEqual:@"chromaLuma"]) return @((BOOL)(gSet.chromaLuma));
    if ([k isEqual:@"chromaCb"]) return @((double)(gSet.chromaCb));
    if ([k isEqual:@"chromaCr"]) return @((double)(gSet.chromaCr));
    if ([k isEqual:@"chromaExact"]) return @((BOOL)(gSet.chromaExact));
    if ([k isEqual:@"keepRes"]) return @((BOOL)(gSet.keepRes));
    if ([k isEqual:@"srWithGen"]) return @((BOOL)(gSet.srWithGen));
    if ([k isEqual:@"upscale"]) return @((NSInteger)(gSet.upscale));
    if ([k isEqual:@"enhance"]) return @((NSInteger)(gSet.enhance));
    if ([k isEqual:@"enhanceAt"]) return @((NSInteger)(gSet.enhanceAt));
    if ([k isEqual:@"enhanceDown"]) return @((NSInteger)(gSet.enhanceDown));
    if ([k isEqual:@"sharpen"]) return @((float)(gSet.sharpen));
    if ([k isEqual:@"frameGen"]) return @((BOOL)(gSet.frameGen));
    if ([k isEqual:@"early"]) return @((BOOL)(gSet.early));
    if ([k isEqual:@"genSmall"]) return @((NSInteger)(gSet.genSmall));
    if ([k isEqual:@"netHalf"]) return @((BOOL)(gSet.netHalf));
    if ([k isEqual:@"genDeadline"]) return @((NSInteger)(gSet.genDeadline));
    if ([k isEqual:@"genLateNext"]) return @((BOOL)(gSet.genLateNext));
    if ([k isEqual:@"gpuAwake"]) return @((BOOL)(gSet.gpuAwake));
    if ([k isEqual:@"genStill"]) return @((NSInteger)(gSet.genStill));
    if ([k isEqual:@"genModel"]) return @((NSInteger)(gSet.genModel));
    if ([k isEqual:@"denoise"]) return @((BOOL)(gSet.denoise));
    if ([k isEqual:@"hudLock"]) return @((BOOL)(gSet.hudLock));
    if ([k isEqual:@"cutTest"]) return @((BOOL)(gSet.cutTest));
    if ([k isEqual:@"repeatTol"]) return @((BOOL)(gSet.repeatTol));
    if ([k isEqual:@"ptsTime"]) return @((BOOL)(gSet.ptsTime));
    if ([k isEqual:@"enhanceReal"]) return @((BOOL)(gSet.enhanceReal));
    if ([k isEqual:@"enhanceHold"]) return @((BOOL)(gSet.enhanceHold));
    if ([k isEqual:@"superSample"]) return @((BOOL)(gSet.superSample));
    if ([k isEqual:@"genShift"]) return @((BOOL)(gSet.genShift));
    if ([k isEqual:@"genShiftFade"]) return @((BOOL)(gSet.genShiftFade));
    if ([k isEqual:@"genDoubt"]) return @((BOOL)(gSet.genDoubt));
    if ([k isEqual:@"genSmallFast"]) return @((BOOL)(gSet.genSmallFast));
    if ([k isEqual:@"genDetail"]) return @((BOOL)(gSet.genDetail));
    if ([k isEqual:@"genTrust"]) return @((BOOL)(gSet.genTrust));
    if ([k isEqual:@"genFit"]) return @((BOOL)(gSet.genFit));
    if ([k isEqual:@"genFallback"]) return @((BOOL)(gSet.genFallback));
    if ([k isEqual:@"genSides"]) return @((BOOL)(gSet.genSides));
    if ([k isEqual:@"genOutline"]) return @((BOOL)(gSet.genOutline));
    if ([k isEqual:@"genHudErase"]) return @((BOOL)(gSet.genHudErase));
    if ([k isEqual:@"genCutGuard"]) return @((BOOL)(gSet.genCutGuard));
    if ([k isEqual:@"genSharp"]) return @((BOOL)(gSet.genSharp));
    if ([k isEqual:@"repeatRoll"]) return @((BOOL)(gSet.repeatRoll));
    if ([k isEqual:@"grain"]) return @((double)(gSet.grain));
    if ([k isEqual:@"stabilise"]) return @((BOOL)(gSet.stabilise));
    if ([k isEqual:@"lateDrawable"]) return @((BOOL)(gSet.lateDrawable));
    if ([k isEqual:@"drawables"]) return @((NSInteger)(gSet.drawables));
    if ([k isEqual:@"rate"]) return @((NSInteger)(gSet.rate));
    if ([k isEqual:@"rateNum"]) return @((double)(gSet.rateNum));
    if ([k isEqual:@"rateBlend"]) return @((BOOL)(gSet.rateBlend));
    if ([k isEqual:@"genMulti"]) return @((BOOL)(gSet.genMulti));
    if ([k isEqual:@"rateSnap"]) return @((float)(gSet.rateSnap));
    if ([k isEqual:@"rateEven"]) return @((BOOL)(gSet.rateEven));
    if ([k isEqual:@"rateCushion"]) return @((NSInteger)(gSet.rateCushion));
    if ([k isEqual:@"rateEvenLate"]) return @((BOOL)(gSet.rateEvenLate));
    if ([k isEqual:@"rateCatchUp"]) return @((BOOL)(gSet.rateCatchUp));
    if ([k isEqual:@"rateYield"]) return @((BOOL)(gSet.rateYield));
    if ([k isEqual:@"ratePhase"]) return @((BOOL)(gSet.ratePhase));
    if ([k isEqual:@"rateEnhanceMade"]) return @((BOOL)(gSet.rateEnhanceMade));
    if ([k isEqual:@"sideFill"]) return @((NSInteger)(gSet.sideFill));
    if ([k isEqual:@"sideDim"]) return @((float)(gSet.sideDim));
    if ([k isEqual:@"sideBlur"]) return @((float)(gSet.sideBlur));
    if ([k isEqual:@"sideSmooth"]) return @((float)(gSet.sideSmooth));
    if ([k isEqual:@"letterboxCrop"]) return @((BOOL)(gSet.letterboxCrop));
    if ([k isEqual:@"sideStretch"]) return @((NSInteger)(gSet.sideStretch));
    if ([k isEqual:@"stretchCentre"]) return @((float)(gSet.stretchCentre));
    if ([k isEqual:@"passthrough"]) return @((BOOL)(gSet.passthrough));
    if ([k isEqual:@"audio"]) return @((BOOL)(gSet.audio));
    if ([k isEqual:@"audioTrimMs"]) return @((double)(round(gSet.audioTrim * 1000)));
    if ([k isEqual:@"audioFollow"]) return @((BOOL)(gSet.audioFollow));
    if ([k isEqual:@"audioCushion"]) return @((NSInteger)(gSet.audioCushion));
    if ([k isEqual:@"rtCapture"]) return @((BOOL)(gSet.rtCapture));
    if ([k isEqual:@"audioVol"]) return @((float)(gSet.audioVol));
    if ([k isEqual:@"audioOut"]) return gSet.audioOut.empty() ? (id)NSNull.null : @(gSet.audioOut.c_str());
    if ([k isEqual:@"refresh"]) return @((NSInteger)(gSet.refresh));
    if ([k isEqual:@"overlay"]) return @((BOOL)(gSet.overlay));
    if ([k isEqual:@"overlayFull"]) return @((BOOL)(gSet.overlayFull));
    if ([k isEqual:@"look"]) return @((NSInteger)(gSet.look));
    if ([k isEqual:@"banding"]) return @((NSInteger)(gSet.banding));
    if ([k isEqual:@"clarity"]) return @((NSInteger)(gSet.clarity));
    if ([k isEqual:@"compare"]) return @((NSInteger)(gSet.compare));
    if ([k isEqual:@"hudRects"]) return gSet.hudN ? (id)@(hudRectsText().c_str()) : NSNull.null;
    if ([k isEqual:@"hudShow"]) return @((BOOL)(gSet.hudShow));
    if ([k isEqual:@"presentStats"]) return @((BOOL)(gSet.presentStats));
    return nil;
}

void settingsSave(const char *key) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *k = @(key);
    id v = settingsValue(key);
    if (v == NSNull.null) [d removeObjectForKey:k];
    else if (v) [d setObject:v forKey:k];
}
