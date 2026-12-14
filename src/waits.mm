// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
//
// presentStats, the app's side (see waits.h): one lock around the present book, the cpu and thread readers, the
// window's state and -injectStall. nothing here runs while it is off, apart from the stall places' look at gStalling
#import <Cocoa/Cocoa.h>
#import <IOKit/graphics/IOGraphicsTypes.h>
#import <Metal/Metal.h>
#include "waits.h"
#include "common.h"
#include "display.h"
#include "renderer.h"
#include <atomic>
#include <libproc.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <pthread.h>
#include <sys/resource.h>
#include <unistd.h>

namespace waits {

std::atomic<bool> gOn{false};
static std::atomic<bool> gRun{false};
static std::atomic<bool> gFresh{false}; // just switched on: the cpu line and the roles start over (cpuText)
void setRun(bool b) { gRun = b; sync(); }
void sync() {
    bool on = gSet.presentStats || gRun;
    if (on && !gOn.load()) gFresh = true;
    gOn = on;
}

static os_unfair_lock gL = OS_UNFAIR_LOCK_INIT;
static Book gBook;
unsigned committed(double acquire, double commit, double unit, double period, bool keep, bool learn) {
    os_unfair_lock_lock(&gL);
    unsigned id = gBook.commit(acquire, commit, unit, period, keep, learn);
    os_unfair_lock_unlock(&gL);
    return id;
}
void gpuDone(unsigned id, double gs, double ge) { os_unfair_lock_lock(&gL); gBook.gpu(id, gs, ge); os_unfair_lock_unlock(&gL); }
void onGlass(unsigned id, double pt) { os_unfair_lock_lock(&gL); gBook.glass(id, pt); os_unfair_lock_unlock(&gL); }
void asked(bool got) { os_unfair_lock_lock(&gL); gBook.asked(got); os_unfair_lock_unlock(&gL); }
void leftOut(bool quiet) { os_unfair_lock_lock(&gL); gBook.leftOut(quiet); os_unfair_lock_unlock(&gL); }
std::string presentText() {
    static Second s; // 4 kb, main thread only
    os_unfair_lock_lock(&gL);
    s = gBook.take(nowSec());
    os_unfair_lock_unlock(&gL);
    return text(s);
}

// cpu. proc_pid_rusage's times are in mach ticks (125/3 ns on apple silicon), the thread readers' in ns resp. s.
// runnable counts running too: runnable - cpu is the time the process's threads were ready and had no core
static double tickMs() {
    static const double k = [] { mach_timebase_info_data_t t; mach_timebase_info(&t); return (double)t.numer / t.denom / 1e6; }();
    return k;
}
struct Ru { double cpu = 0, run = 0, p = -1; bool ok = false; };
static Ru readRu() {
    Ru r;
    rusage_info_v6 v6;
    if (!proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&v6)) {
        r.ok = true; r.cpu = (v6.ri_user_time + v6.ri_system_time) * tickMs(); r.run = v6.ri_runnable_time * tickMs();
        r.p = (v6.ri_user_ptime + v6.ri_system_ptime) * tickMs();
        return r;
    }
    rusage_info_v4 v4; // an older macos: no performance core figures
    if (!proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&v4)) { r.ok = true; r.cpu = (v4.ri_user_time + v4.ri_system_time) * tickMs(); r.run = v4.ri_runnable_time * tickMs(); }
    return r;
}
// the thread's cpu so far, -1 when it is gone. nothing is suspended. tid: the thread it must be (0: any). the port name
// holds no reference, and once a pool thread exits its name can come back for another thread
static double threadMs(mach_port_t p, uint64_t tid = 0) {
    thread_basic_info_data_t bi;
    mach_msg_type_number_t n = THREAD_BASIC_INFO_COUNT;
    if (!p) return -1;
    if (tid) {
        thread_identifier_info_data_t ii;
        mach_msg_type_number_t ni = THREAD_IDENTIFIER_INFO_COUNT;
        if (thread_info(p, THREAD_IDENTIFIER_INFO, (thread_info_t)&ii, &ni) != KERN_SUCCESS || ii.thread_id != tid) return -1;
    }
    if (thread_info(p, THREAD_BASIC_INFO, (thread_info_t)&bi, &n) != KERN_SUCCESS) return -1;
    return (bi.user_time.seconds + bi.system_time.seconds) * 1000.0 + (bi.user_time.microseconds + bi.system_time.microseconds) / 1000.0;
}
// threads we name (render, frame generation) are found by name. the capture callback and the thread that feeds sound
// are the system's or the card's (a pooled dispatch thread has no name, and naming one would stick to whatever it runs
// next): they say who they are from inside the hook
static const char *const kNamed[] = {"render", "frame generation"};
struct RoleNow { std::atomic<mach_port_t> port{0}; std::atomic<double> last{0}, gapMax{0}, pauseMax{0}; double base = 0; std::atomic<uint64_t> tid{0}; };
static RoleNow gRole[kRoles];
static os_unfair_lock gRL = OS_UNFAIR_LOCK_INIT; // the roles' own: the present book's lock is never held over a thread read
void seen(int role) {
    RoleNow &r = gRole[role];
    double now = nowSec(), l = r.last.exchange(now);
    // half a second and over: a pause (no signal, the source stopped or changed), kept apart as the glass gaps are
    if (l > 0) { std::atomic<double> &m = now - l < 0.5 ? r.gapMax : r.pauseMax; if (now - l > m.load()) m = now - l; }
    mach_port_t p = pthread_mach_thread_np(pthread_self());
    uint64_t tid = 0;
    pthread_threadid_np(NULL, &tid);
    if (p != r.port.load() || tid != r.tid.load()) { // another thread now (a port name can come back for a new one): counted from here
        double c = threadMs(p);
        os_unfair_lock_lock(&gRL); r.port = p; r.base = c; r.tid = tid; os_unfair_lock_unlock(&gRL);
    }
}
std::string cpuText() {
    static Ru was;
    static double wasAt, named[2] = {-1, -1};
    if (gFresh.exchange(false)) { // back on after a stretch off: nothing measured then counts now
        was = Ru(); wasAt = 0; named[0] = named[1] = -1;
        os_unfair_lock_lock(&gRL);
        for (RoleNow &r : gRole) { r.port = 0; r.tid = 0; r.base = 0; r.last = 0; r.gapMax = 0; r.pauseMax = 0; }
        os_unfair_lock_unlock(&gRL);
    }
    Ru now = readRu();
    double t = nowSec(), dt = t - wasAt;
    bool first = !was.ok || wasAt <= 0;
    Ru a = was;
    was = now; wasAt = t;
    // the named threads' totals, by name, without suspending them
    double tot[2] = {-1, -1};
    uint64_t h[512];
    int n = proc_pidinfo(getpid(), PROC_PIDLISTTHREADS, 0, h, sizeof h);
    for (int i = 0; i < n / (int)sizeof(uint64_t); i++) {
        proc_threadinfo ti;
        if (proc_pidinfo(getpid(), PROC_PIDTHREADINFO, h[i], &ti, sizeof ti) != (int)sizeof ti) continue;
        for (int k = 0; k < 2; k++) if (!strcmp(ti.pth_name, kNamed[k])) tot[k] = (ti.pth_user_time + ti.pth_system_time) / 1e6;
    }
    double d[2];
    for (int k = 0; k < 2; k++) { d[k] = tot[k] >= 0 && named[k] >= 0 && tot[k] >= named[k] ? tot[k] - named[k] : -1; named[k] = tot[k]; }
    double rm[kRoles], gap[kRoles], pause[kRoles];
    bool live[kRoles];
    os_unfair_lock_lock(&gRL);
    for (int k = 0; k < kRoles; k++) {
        double c = threadMs(gRole[k].port, gRole[k].tid);
        rm[k] = c >= 0 && gRole[k].base >= 0 && c >= gRole[k].base ? c - gRole[k].base : -1;
        gRole[k].base = c;
    }
    bool one = gRole[0].tid.load() && gRole[0].tid.load() == gRole[1].tid.load(); // blackmagic: the card's thread does both
    os_unfair_lock_unlock(&gRL);
    for (int k = 0; k < kRoles; k++) {
        gap[k] = gRole[k].gapMax.exchange(0) * 1000; pause[k] = gRole[k].pauseMax.exchange(0);
        live[k] = gRole[k].last > 0 && t - gRole[k].last < 2;
    }
    double la[3] = {-1, -1, -1};
    getloadavg(la, 3);
    if (first || !(dt > 0.2)) return "";
    std::string o;
    char b[400];
    if (now.ok && a.ok) {
        double cpu = now.cpu - a.cpu, wait = (now.run - a.run) - cpu;
        snprintf(b, sizeof b, "%.0f ms/s", cpu / dt);
        o = b;
        if (now.p >= 0 && a.p >= 0 && cpu > 0) { snprintf(b, sizeof b, ", %.0f %% on performance cores", fmin(100, (now.p - a.p) / cpu * 100)); o += b; }
        snprintf(b, sizeof b, ", waited for a core %.1f ms/s", fmax(0, wait) / dt);
        o += b;
    } else o = "process figures unknown";
    for (int k = 0; k < 2; k++) if (d[k] >= 0) { snprintf(b, sizeof b, " | %s %.1f ms/s", kNamed[k], d[k] / dt); o += b; }
    // the thread a hook last ran on, its whole cpu since then: blackmagic's thread with whatever the card's software does
    // on it, or a pooled thread on avfoundation that also runs other work. one figure when both hooks share a thread
    static const char *const kRoleName[kRoles] = {"capture", "audio feed"};
    for (int k = 0; k < kRoles; k++) {
        if (!live[k] && !(gap[k] > 0) && !(pause[k] > 0)) continue;
        bool both = one && k == 0 && (live[1] || gap[1] > 0);
        if (one && k == 1 && (live[0] || gap[0] > 0)) { // said with capture's
            snprintf(b, sizeof b, ", audio feed calls up to %.1f ms apart", gap[k]);
            o += b;
        } else if (rm[k] >= 0) {
            if (both) snprintf(b, sizeof b, " | capture and audio feed thread %.1f ms/s, capture calls up to %.1f ms apart", rm[k] / dt, gap[k]);
            else snprintf(b, sizeof b, " | %s %.1f ms/s, calls up to %.1f ms apart", kRoleName[k], rm[k] / dt, gap[k]);
            o += b;
        } else { snprintf(b, sizeof b, " | %s calls up to %.1f ms apart", kRoleName[k], gap[k]); o += b; }
        if (pause[k] > 0) { snprintf(b, sizeof b, ", a pause of %.1f s", pause[k]); o += b; }
    }
    snprintf(b, sizeof b, " | load %.2f %.2f %.2f", la[0], la[1], la[2]);
    return o + b;
}

// --self-test: the cpu line's roles on this thread. a pause of half a second and over is said apart, two roles on one
// thread give one figure, and after the switch was off the line starts over (no figure across the off stretch)
int cpuSelfTest() {
    int bad = 0;
    auto check = [&](const char *what, bool ok) { printf("%s %s\n", ok ? "ok  " : "FAIL", what); bad += !ok; };
    bool ps = gSet.presentStats, run = gRun;
    gSet.presentStats = false; setRun(false); setRun(true);
    cpuText(); // the first after switching on: nothing yet
    seen(kRoleCapture); seen(kRoleAudio);
    usleep(5000);
    seen(kRoleCapture); seen(kRoleAudio);
    usleep(600000);
    seen(kRoleCapture);
    std::string t = cpuText();
    size_t at = t.find(" | capture and audio feed thread ");
    double ms = -1, upTo = -1, pause = -1;
    if (at != std::string::npos) sscanf(t.c_str() + at, " | capture and audio feed thread %lf ms/s, capture calls up to %lf ms apart, a pause of %lf s", &ms, &upTo, &pause);
    check(("present stats, cpu line: a call 600 ms after the last is a pause, not the calls' spacing; both roles on one thread give one figure (\"" + (at != std::string::npos ? t.substr(at) : t) + "\")").c_str(),
          upTo >= 5 && upTo < 100 && pause >= 0.6 && pause < 1.5);
    setRun(false); usleep(250000); setRun(true);
    std::string again = cpuText();
    check("present stats, cpu line: switched off and on again it starts over (no line across the off stretch)", again.empty());
    setRun(false);
    gSet.presentStats = ps; setRun(run);
    return bad;
}

// -injectStall
bool gStalling[kKinds];
static Stall gSt[8];
static int gStN;
static std::atomic<long> gCnt[kKinds];
static double gLastS[8];
void stallsInit(const char *arg) {
    if (!arg) return;
    std::string why;
    if (!parseStalls(arg, gSt, 8, gStN, why)) { gStN = 0; logLine("inject stall (test): refused, %s. none this run", why.c_str()); return; }
    for (int i = 0; i < gStN; i++) { gStalling[gSt[i].kind] = true; gLastS[i] = nowSec(); } // Ns: the first one n s after launch, not at once
    logLine("inject stall (test): %s", arg);
}
double stall(int kind) {
    long c = ++gCnt[kind];
    double now = nowSec(), ms = 0;
    for (int i = 0; i < gStN; i++) if (gSt[i].kind == kind && due(gSt[i], c, now, gLastS[i])) ms = fmax(ms, gSt[i].ms);
    if (ms <= 0) return 0;
    if (kind == kGlass) { logLine("inject: glass, presented no sooner than %.0f ms after the call, at %.3f", ms, sinceStart(now)); return ms; }
    if (kind == kGpu) { logLine("inject: gpu, the queue held %.0f ms before the frame's command buffer, at %.3f", ms, sinceStart(now)); return ms; }
    usleep((useconds_t)(ms * 1000));
    double got = (nowSec() - now) * 1000;
    logLine("inject: %s slept %.1f ms (asked %.0f) at %.3f", kKindName[kind], got, ms, sinceStart(now));
    return got;
}

void gpuStall(id<MTLCommandQueue> q, double ms) {
    static id<MTLSharedEvent> ev;
    static uint64_t v;
    static dispatch_queue_t tq;
    if (!ev) { ev = [q.device newSharedEvent]; tq = dispatch_queue_create("inject", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0)); }
    if (!ev) return;
    uint64_t want = ++v;
    id<MTLCommandBuffer> w = [q commandBuffer];
    [w encodeWaitForEvent:ev value:want];
    [w commit];
    id<MTLSharedEvent> e = ev;
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, tq);
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ms * NSEC_PER_MSEC)), DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(t, ^{ e.signaledValue = want; dispatch_source_cancel(t); });
    dispatch_resume(t);
}

// the panel's own pixels: the mode macos marks native, else the widest
static void panelPx(CGDirectDisplayID did, int &w, int &h) {
    static CGDirectDisplayID was;
    static int cw, ch;
    if (did != was) {
        was = did; cw = ch = 0;
        NSDictionary *o = @{(id)kCGDisplayShowDuplicateLowResolutionModes: @YES};
        if (CFArrayRef a = CGDisplayCopyAllDisplayModes(did, (__bridge CFDictionaryRef)o)) {
            for (CFIndex i = 0; i < CFArrayGetCount(a); i++) {
                CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(a, i);
                int mw = (int)CGDisplayModeGetPixelWidth(m), mh = (int)CGDisplayModeGetPixelHeight(m);
                bool nat = CGDisplayModeGetIOFlags(m) & kDisplayModeNativeFlag;
                if (nat) { cw = mw; ch = mh; break; }
                if (mw > cw) { cw = mw; ch = mh; }
            }
            CFRelease(a);
        }
    }
    w = cw; h = ch;
}

// other apps' windows above ours that cut into it (layer, bounds and owner only: macos hands those out without the
// screen recording permission, the names it leaves out). normal windows (layer 0) apart from the system's (menu
// bar, dock, panels), and the share of ours the normal ones cover (their parts added, at most all of it)
std::string overlapText(NSWindow *w, int &normal) {
    normal = -1;
    CGWindowID wid = (CGWindowID)w.windowNumber;
    CFArrayRef a = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenAboveWindow | kCGWindowListOptionIncludingWindow | kCGWindowListExcludeDesktopElements, wid);
    if (!a) return "other windows unknown";
    NSArray *l = (__bridge_transfer NSArray *)a;
    CGRect mine = CGRectNull;
    for (NSDictionary *d in l) if ([d[(id)kCGWindowNumber] unsignedIntValue] == wid) CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)d[(id)kCGWindowBounds], &mine);
    if (CGRectIsNull(mine) || mine.size.width <= 0) return "other windows unknown";
    int sys = 0;
    normal = 0;
    double area = 0;
    pid_t me = getpid();
    for (NSDictionary *d in l) {
        id al = d[(id)kCGWindowAlpha];
        if ([d[(id)kCGWindowOwnerPID] intValue] == me || (al && [al doubleValue] <= 0)) continue;
        CGRect r;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)d[(id)kCGWindowBounds], &r)) continue;
        CGRect x = CGRectIntersection(r, mine);
        if (CGRectIsNull(x) || x.size.width <= 0 || x.size.height <= 0) continue;
        if ([d[(id)kCGWindowLayer] intValue] == 0) { normal++; area += x.size.width * x.size.height; } else sys++;
    }
    char b[120];
    snprintf(b, sizeof b, "other windows over it %d (%.0f %% covered), system ones %d", normal, fmin(100, area / (mine.size.width * mine.size.height) * 100), sys);
    return b;
}

std::string windowText(NSWindow *w, bool measured) {
    if (!w) return "no window";
    NSScreen *sc = w.screen;
    bool vis = w.occlusionState & NSWindowOcclusionStateVisible, full = w.styleMask & NSWindowStyleMaskFullScreen;
    CGSize ds = renderer::layer().drawableSize;
    double per = display::period();
    int pw = 0, ph = 0;
    CGDirectDisplayID did = sc ? [sc.deviceDescription[@"NSScreenNumber"] unsignedIntValue] : 0;
    if (did) panelPx(did, pw, ph);
    double sw = sc ? sc.frame.size.width * sc.backingScaleFactor : 0, sh = sc ? sc.frame.size.height * sc.backingScaleFactor : 0;
    char b[400];
    char dz[40] = "";
    if (measured) snprintf(dz, sizeof dz, ", drawable %.0fx%.0f", ds.width, ds.height); // not in the event lines: a window being dragged bigger would log one a second
    snprintf(b, sizeof b, "window %s, meyra %s, %s, %s, screen %ld hz%s, scale %.0f%s, screen %.0fx%.0f px on a %dx%d panel (%s)",
             w.miniaturized ? "minimised" : vis ? "visible" : "covered all over", NSApp.active ? "in front" : "behind", w.keyWindow ? "key" : "not key",
             full ? "full screen" : "windowed", sc ? (long)sc.maximumFramesPerSecond : 0L, measured && per > 0 ? [NSString stringWithFormat:@" (runs %.2f)", 1 / per].UTF8String : "",
             w.backingScaleFactor, dz, sw, sh, pw, ph, !pw ? "panel unknown" : (int)lround(sw) == pw && (int)lround(sh) == ph ? "native" : "scaled");
    return b;
}

}
