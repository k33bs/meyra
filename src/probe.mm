// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
//
// the probe's capture (probe.h): meyra's own window through screencapturekit, 160x90, at the screen's refresh.
// macos 14.4 lists a process's own windows for capture without asking the user (SCShareableContent.h), so the probe
// never asks for screen recording and never calls anything that would. whether macos still shows a prompt for a
// stream on that list the headers do not say: declining it is one log line, the probe stays off for the run
#import <Cocoa/Cocoa.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include "probe.h"
#include "common.h"
#include <mach/mach_time.h>
#include <os/lock.h>

@interface MeyraProbe : NSObject <SCStreamOutput, SCStreamDelegate>
@end

namespace probe {

static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
static std::vector<Sample> gNow;          // since the last line, under gLock
static std::vector<Sample> gAll;          // with -frameLog: every update, under gLock
static const size_t kAllMax = 400000;     // 55 minutes at 120 hz
static bool gKeepAll;
static bool gAllFull;                     // the cap was hit and said once, under gLock
static int gNoInfo;                       // samples without status or display time, under gLock
static double gLate;                      // the longest wait from display time to the handler since the last line, s, under gLock
static std::vector<Rule> gRules;          // the renderer's gap rule as it changed, under gLock
static std::atomic<bool> gRunning{false};
static Carry gCarry;                      // main thread
static mach_timebase_info_data_t gTb;
static std::vector<uint8_t> gPrev;        // handler queue: the last update's luma
static int gPrevW, gPrevH;
static MeyraProbe *gOut;
static SCStream *gStream;
static const int kW = 160, kH = 90;

bool flagOn(const char *v) { return v && argOn(@(v), false); } // as the other switches' launch values: on too

void rule(double from, double unit, double tolMs) {
    os_unfair_lock_lock(&gLock);
    if (gRules.size() >= 256) gRules.erase(gRules.begin()); // a probe that never started is never trimmed: bounded here
    gRules.push_back({from, unit, tolMs});
    os_unfair_lock_unlock(&gLock);
}

std::vector<Sample> updates() {
    os_unfair_lock_lock(&gLock);
    std::vector<Sample> v = gAll;
    os_unfair_lock_unlock(&gLock);
    std::sort(v.begin(), v.end(), [](const Sample &a, const Sample &b) { return a.t < b.t; });
    return v;
}

// handler queue
static void took(CMSampleBufferRef sb) {
    CFArrayRef a = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    NSDictionary *d = a && CFArrayGetCount(a) > 0 ? (__bridge NSDictionary *)CFArrayGetValueAtIndex(a, 0) : nil;
    NSNumber *st = [d[SCStreamFrameInfoStatus] isKindOfClass:NSNumber.class] ? d[SCStreamFrameInfoStatus] : nil;
    NSNumber *dt = [d[SCStreamFrameInfoDisplayTime] isKindOfClass:NSNumber.class] ? d[SCStreamFrameInfoDisplayTime] : nil;
    Sample s;
    s.status = st ? st.intValue : -1;
    bool pic = s.status == kComplete || s.status == kStarted;
    if (!st || (pic && !dt)) { os_unfair_lock_lock(&gLock); gNoInfo++; os_unfair_lock_unlock(&gLock); return; }
    s.t = dt ? ticksToSec(dt.unsignedLongLongValue, gTb.numer, gTb.denom) : nowSec(); // idle and the like carry no picture and are not timed
    CVImageBufferRef pb = pic ? CMSampleBufferGetImageBuffer(sb) : NULL;
    if (pb && CVPixelBufferIsPlanar(pb) && CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
        int w = (int)CVPixelBufferGetWidthOfPlane(pb, 0), h = (int)CVPixelBufferGetHeightOfPlane(pb, 0);
        size_t stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        const uint8_t *y = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
        if (y && w > 0 && h > 0) {
            s.same = s.status == kComplete && w == gPrevW && h == gPrevH && samePicture(gPrev.data(), y, w, h, w, stride);
            gPrev.resize((size_t)w * h);
            for (int r = 0; r < h; r++) memcpy(&gPrev[(size_t)r * w], y + r * stride, w);
            gPrevW = w; gPrevH = h;
        }
        CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    } else if (pic) gPrevW = 0; // no picture to test: the next one counts as new
    double late = pic ? nowSec() - s.t : 0;
    bool full = false;
    os_unfair_lock_lock(&gLock);
    gNow.push_back(s);
    if (late > gLate) gLate = late;
    if (gKeepAll && pic) { if (gAll.size() < kAllMax) gAll.push_back(s); else if (!gAllFull) full = gAllFull = true; }
    os_unfair_lock_unlock(&gLock);
    if (full) logLine("probe: %zu updates kept for the frame log, the most it keeps: later rows get no probe columns", kAllMax);
}

static void off(long code, bool stopped) {
    gRunning = false;
    logLine("%s", why(code, stopped).c_str());
}

// one attempt, once more 2 s later if the window is not offered yet
API_AVAILABLE(macos(14.4)) static void attempt(NSWindow *win, int left) {
    CGWindowID wid = (CGWindowID)win.windowNumber;
    [SCShareableContent getCurrentProcessShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *e) {
        if (e) { off(e.code, false); return; } // an error is not tried again
        SCWindow *mine = nil;
        for (SCWindow *w in c.windows) if (w.windowID == wid) mine = w;
        if (!mine) { // not listed yet (not on screen): once more
            if (left > 0) { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ attempt(win, left - 1); }); return; }
            logLine("probe: meyra's window is not in the list macos offers. off for this run, it never asks for permission");
            return;
        }
        SCContentFilter *f = [[SCContentFilter alloc] initWithDesktopIndependentWindow:mine];
        SCStreamConfiguration *cfg = [SCStreamConfiguration new];
        cfg.width = kW;
        cfg.height = kH;
        cfg.minimumFrameInterval = kCMTimeZero;    // the screen's own refresh. a fixed interval is a minimum spacing and could drop a sample that comes early
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange; // the luma plane is all the picture test reads
        cfg.queueDepth = 8;                        // the default and the most: a starved handler queue makes sck drop samples, which would read as skipped refreshes
        cfg.showsCursor = NO;                      // a moving pointer would be a new picture
        cfg.captureResolution = SCCaptureResolutionNominal;
        dispatch_async(dispatch_get_main_queue(), ^{
            gOut = [MeyraProbe new];
            gStream = [[SCStream alloc] initWithFilter:f configuration:cfg delegate:gOut];
            NSError *ae = nil;
            dispatch_queue_t q = dispatch_queue_create("probe", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
            if (![gStream addStreamOutput:gOut type:SCStreamOutputTypeScreen sampleHandlerQueue:q error:&ae]) { off(ae ? ae.code : -3802, false); gStream = nil; return; } // no error object: as "failed to start"
            [gStream startCaptureWithCompletionHandler:^(NSError *se) {
                if (se) { off(se.code, false); return; }
                gRunning = true;
                logLine("probe: started, meyra's window at %dx%d, every refresh, times from the window server", kW, kH);
            }];
        });
    }];
}

void start(void *window) {
    if (@available(macOS 14.4, *)) {
        NSWindow *win = (__bridge NSWindow *)window;
        mach_timebase_info(&gTb);
        gKeepAll = [NSUserDefaults.standardUserDefaults volatileDomainForName:NSArgumentDomain][@"frameLog"] != nil;
        if (gKeepAll) gAll.reserve(kAllMax); // 9.6 mb up front: no copy under the lock while it grows
        logLine("probe: on. it films meyra's own window through screencapturekit and counts what the window server showed. the probe itself may change pacing: compare with a run at -probe 0");
        // information only: meyra's own window does not need it, and it is never asked for
        logLine("probe: screen recording permission %s (not needed for meyra's own window)", CGPreflightScreenCaptureAccess() ? "granted" : "not granted");
        attempt(win, 1);
    } else logLine("probe: needs macos 14.4, off");
}

void stop() {
    SCStream *s = gStream;
    gStream = nil;
    gRunning = false;
    if (s) [s stopCaptureWithCompletionHandler:nil];
}

void second(double refresh) {
    os_unfair_lock_lock(&gLock);
    std::vector<Sample> v;
    v.swap(gNow);
    int ni = gNoInfo;
    double late = gLate;
    gNoInfo = 0; gLate = 0;
    std::vector<Rule> rules = gRules;
    os_unfair_lock_unlock(&gLock);
    if (!gRunning && v.empty() && !ni) return;
    std::sort(v.begin(), v.end(), [](const Sample &a, const Sample &b) { return a.t < b.t; });
    logLine("%s", line(count(v, gCarry, rules, refresh), ni, late * 1000).c_str());
    // the rules older than the last update counted, but the one in force then, are done with (idle samples carry the
    // time they came, not the window server's: not them)
    double last = 0;
    for (const Sample &x : v) if (x.status == kComplete || x.status == kStarted) last = x.t;
    if (last > 0) {
        os_unfair_lock_lock(&gLock);
        size_t keep = 0;
        while (keep + 1 < gRules.size() && gRules[keep + 1].from <= last) keep++;
        gRules.erase(gRules.begin(), gRules.begin() + keep);
        os_unfair_lock_unlock(&gLock);
    }
}

} // namespace probe

@implementation MeyraProbe
- (void)stream:(SCStream *)s didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type {
    if (type == SCStreamOutputTypeScreen) probe::took(sb);
}
- (void)stream:(SCStream *)s didStopWithError:(NSError *)e { if (probe::gRunning) probe::off(e.code, true); }
@end
