// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
#include "rtcap.h"
#include "common.h"
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <atomic>
#include <cstdio>
#include <cstring>

namespace rtcap {

// the callback's thread only (and release(), once the callbacks are over)
static Book gB;
static mach_port_t gPort = MACH_PORT_NULL; // the held thread
// tcDef: it had none of its own. pri, qos: as it was, for the log at the give-back. a time constraint takes a thread out
// of the qos classes for good (pthread/qos.h: "permanently opted-out"), so its qos class cannot be given back: the
// standard policy leaves it a plain timeshare thread, the log says at what priority
struct Saved { thread_time_constraint_policy_data_t tc{}; boolean_t tcDef = true; int pri = -1; unsigned qos = 0; };
static Saved gSaved;
// read on the main thread
static std::atomic<bool> aArmed{false}, aHeld{false}, aGaveUp{false};
static std::atomic<const char *> aWhy{""};
static std::atomic<int> aCalls{0}, aSet{0}, aLost{0}, aThreads{0}, aOver{0}, aMinPri{999};
static std::atomic<double> aRunMax{0};
static char gName[64];
static std::atomic<bool> aNameNew{false};
static char gBack[200];                    // the last give-back, for the log
static std::atomic<bool> aBackNew{false};
static double gPer;                        // the period last set (a signal's rate can change with the same computation)
// the held thread's own cpu time, read by itself once a second: the sdk's work between callbacks runs in the
// real-time band too, and the callback's own time does not show it
static std::atomic<double> aCpuMs{-1}, aCpuAt{0};
static std::atomic<uint64_t> aCpuTid{0};

static uint32_t ticks(double s) {
    static double k = [] { mach_timebase_info_data_t tb; mach_timebase_info(&tb); return 1e9 * tb.denom / tb.numer; }();
    return (uint32_t)(s * k);
}
// get_default in: false asks for what is set; out: true if that is the default
static int priority(mach_port_t t) {
    thread_extended_info_data_t x; mach_msg_type_number_t m = THREAD_EXTENDED_INFO_COUNT;
    return thread_info(t, THREAD_EXTENDED_INFO, (thread_info_t)&x, &m) == KERN_SUCCESS ? x.pth_priority : -1;
}
// the threads meyra put in the real-time band (thread ids, the last 8): one met again still has meyra's policy on it
static uint64_t gMine[8];
static int gMineN;
static bool mine(uint64_t tid) { for (uint64_t m : gMine) if (m && m == tid) return true; return false; }
static void save(mach_port_t t, uint64_t tid, Saved &s) { // on the thread itself
    mach_msg_type_number_t n = THREAD_TIME_CONSTRAINT_POLICY_COUNT; s.tcDef = false;
    if (thread_policy_get(t, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&s.tc, &n, &s.tcDef) != KERN_SUCCESS) s.tcDef = true;
    // meyra's own policy still on it (a callback that ran on past a release, a thread the sdk keeps for the next start):
    // not the thread's own, it goes back to the standard policy. by the thread, not by the numbers: an sdk thread may
    // well have a time constraint of its own that looks like meyra's
    if (!s.tcDef && mine(tid)) s.tcDef = true;
    s.pri = priority(t);
    s.qos = qos_class_self();
}
static void restore(mach_port_t t, const Saved &s) {
    if (s.tcDef) { thread_standard_policy_data_t z{}; thread_policy_set(t, THREAD_STANDARD_POLICY, (thread_policy_t)&z, THREAD_STANDARD_POLICY_COUNT); }
    else { thread_time_constraint_policy_data_t c = s.tc; thread_policy_set(t, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&c, THREAD_TIME_CONSTRAINT_POLICY_COUNT); }
}
// the time constraint only. protium sets timeshare off and a raised importance first, so a demoted thread lands on a
// fixed priority: on macos 27.2 the time constraint undoes the first (it reads timeshare again) and a long run falls to
// priority 0 either way; set after it, timeshare off takes the thread out of the real-time band (measured). left out
static bool apply(mach_port_t t, const Numbers &n) {
    thread_time_constraint_policy_data_t c{ticks(n.period), ticks(n.computation), ticks(n.constraint), 1};
    gPer = n.period;
    return thread_policy_set(t, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&c, THREAD_TIME_CONSTRAINT_POLICY_COUNT) == KERN_SUCCESS;
}
static double cpuMs(mach_port_t t) {
    thread_basic_info_data_t bi; mach_msg_type_number_t n = THREAD_BASIC_INFO_COUNT;
    if (thread_info(t, THREAD_BASIC_INFO, (thread_info_t)&bi, &n) != KERN_SUCCESS) return -1;
    return (bi.user_time.seconds + bi.system_time.seconds) * 1000.0 + (bi.user_time.microseconds + bi.system_time.microseconds) / 1000.0;
}
static void drop() { // the held thread gets its own policies back
    if (!gB.held) return;
    restore(gPort, gSaved);
    if (!aBackNew.load()) {
        int p = priority(gPort);
        if (p < 0) snprintf(gBack, sizeof gBack, "capture thread: given back, the thread is gone already (was priority %d, qos class %#x)", gSaved.pri, gSaved.qos);
        else snprintf(gBack, sizeof gBack, "capture thread: given back, priority %d (was %d), qos class gone (was %#x)", p, gSaved.pri, gSaved.qos);
        aBackNew = true;
    }
    mach_port_deallocate(mach_task_self(), gPort);
    gPort = MACH_PORT_NULL;
    gB.held = false; gB.tid = 0;
    aHeld = false;
}

bool Scope::armed() { return aArmed.load(std::memory_order_relaxed); }

double enter(bool on, double frameDur, bool rgb) {
    double t0 = nowSec();
    uint64_t tid = 0;
    pthread_threadid_np(NULL, &tid);
    bool tcThere = false; int pri = 999;
    if (gB.held && tid == gB.tid) {
        thread_time_constraint_policy_data_t c; mach_msg_type_number_t n = THREAD_TIME_CONSTRAINT_POLICY_COUNT; boolean_t def = false; // in: false asks for what is set, out: true if that is the default
        tcThere = thread_policy_get(gPort, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&c, &n, &def) == KERN_SUCCESS && !def;
        thread_extended_info_data_t x; mach_msg_type_number_t m = THREAD_EXTENDED_INFO_COUNT;
        if (thread_info(gPort, THREAD_EXTENDED_INFO, (thread_info_t)&x, &m) == KERN_SUCCESS) pri = x.pth_curpri;
    }
    Numbers nb = numbers(frameDur, rgb);
    Act a = decide(gB, on, tid, tcThere, pri, t0, nb.computation);
    if (on) aCalls++;
    if (gB.held && tid == gB.tid && tcThere && pri != 999) { int m = aMinPri.load(); while (pri < m && !aMinPri.compare_exchange_weak(m, pri)) {} }
    switch (a) {
        case kNone: if (gB.held && tid == gB.tid && tcThere && nb.period != gPer) apply(gPort, nb); break; // the same computation, another rate
        case kRestore: drop(); break;
        case kGiveUp: drop(); aWhy = gB.why; aGaveUp = true; break;
        case kReset: aLost++; [[fallthrough]];
        case kSet: {
            if (gB.held && tid != gB.tid) drop(); // the sdk moved the callback: the old thread gets its own back
            if (!gB.held) {
                gPort = mach_thread_self();
                save(gPort, tid, gSaved);
                if (!mine(tid)) gMine[gMineN++ % 8] = tid;
                gB.held = true; gB.tid = tid;
                aThreads++;
                char nm[64] = "";
                pthread_getname_np(pthread_self(), nm, sizeof nm);
                if (!aNameNew.load()) { memcpy(gName, nm, sizeof gName); aNameNew = true; }
            }
            gB.comp = nb.computation;
            if (apply(gPort, nb)) { if (a == kSet) aSet++; aHeld = true; }
            else { giveUp(gB, "the system refused it"); drop(); aWhy = gB.why; aGaveUp = true; }
            break;
        }
    }
    aArmed = gB.held || gB.gaveUp;
    if (!on) { aGaveUp = false; aWhy = ""; }
    static long cpuSec = -1;
    if (gB.held && (long)t0 != cpuSec) { cpuSec = (long)t0; aCpuMs = cpuMs(gPort); aCpuAt = t0; aCpuTid = gB.tid; } // once a second
    return gB.held ? t0 : 0;
}

void leave(double t0) {
    double r = nowSec() - t0;
    ran(gB, r);
    if (gB.held && r > gB.comp) aOver++;
    double m = aRunMax.load();
    while (r > m && !aRunMax.compare_exchange_weak(m, r)) {}
}

void release() {
    drop();
    gB = Book();
    aArmed = false; aGaveUp = false; aWhy = "";
}

bool holding() { return aHeld; }
const char *why() { return aGaveUp ? aWhy.load() : ""; }

std::vector<std::string> lines() {
    std::vector<std::string> v;
    static bool told;
    int calls = aCalls.exchange(0), set = aSet.exchange(0), lost = aLost.exchange(0), th = aThreads.exchange(0), over = aOver.exchange(0), mp = aMinPri.exchange(999);
    double rm = aRunMax.exchange(0);
    if (aNameNew) { v.push_back(std::string("capture thread: the device calls on \"") + gName + "\""); aNameNew = false; }
    if (aBackNew) { v.push_back(gBack); aBackNew = false; }
    if (aGaveUp && !told) {
        v.push_back(std::string("capture thread: real time given up, ") + aWhy.load() + ". keep capture on time is not holding until it is switched off and on or the source restarts");
        told = true;
    }
    if (!aGaveUp) told = false;
    // the thread's own cpu a second between two reads by itself (the callbacks and whatever the sdk does on it between)
    static double wasMs = -1, wasAt = 0;
    static uint64_t wasTid = 0;
    double ms = aCpuMs, at = aCpuAt, rate = -1;
    uint64_t tid = aCpuTid;
    if (ms >= 0 && wasMs >= 0 && tid == wasTid && at - wasAt > 0.5 && ms >= wasMs) rate = (ms - wasMs) / (at - wasAt);
    if (at != wasAt) { wasMs = ms; wasAt = at; wasTid = tid; }
    if (!calls) { wasMs = -1; return v; } // not running: the next figure starts afresh, not averaged over the pause
    char b[300], cpu[24] = "-";
    if (rate >= 0) snprintf(cpu, sizeof cpu, "%.1f", rate);
    snprintf(b, sizeof b, "   capture thread: %s, set %d lost %d on %d new threads, callback max %.2f ms, %d past the slot, priority at start min %s, thread cpu %s ms/s",
             aGaveUp ? "given up" : aHeld ? "real time" : "not held", set, lost, th, rm * 1000, over, mp == 999 ? "-" : std::to_string(mp).c_str(), cpu);
    v.push_back(b);
    return v;
}

int selfTest() {
    int bad = 0;
    auto check = [&](const char *what, bool ok) { printf("%s rtcapture: %s\n", ok ? "ok  " : "FAIL", what); bad += !ok; };
    Numbers a = numbers(1001.0 / 60000, false), r = numbers(1.0 / 50, true), z = numbers(0, false);
    check("numbers: 1 in 2 ms at the frame's period, 4 in 8 with an rgb signal, a bad duration falls back to 59.94",
          a.computation == 0.001 && a.constraint == 0.002 && fabs(a.period - 1001.0 / 60000) < 1e-12 && r.computation == 0.004 && r.constraint == 0.008 &&
          fabs(r.period - 0.02) < 1e-12 && fabs(z.period - 1001.0 / 60000) < 1e-12);
    double c = 0.001, t = 100.0;
    { Book b; check("off and never held: nothing", decide(b, false, 7, false, 0, t, c) == kNone && !b.held); }
    { // the first call sets, the next with the policy there does nothing, a lost one is set again
        Book b; bool ok = decide(b, true, 7, false, 0, t, c) == kSet; b.held = true; b.tid = 7; b.comp = c;
        ok &= decide(b, true, 7, true, 97, t + 0.017, c) == kNone;
        ok &= decide(b, true, 7, false, 31, t + 0.034, c) == kReset && b.lostSec == 1;
        ok &= decide(b, true, 7, true, 97, t + 0.05, 0.002) == kSet; // an rgb signal: sized again
        check("bookkeeping: set once, nothing while it holds, set again when lost, sized again for rgb", ok);
    }
    { Book b; b.held = true; b.tid = 7; b.comp = c; b.sec = (long)t;
      Act x = decide(b, true, 7, false, 31, t + 0.1, c), y = decide(b, true, 7, false, 31, t + 0.2, c), w = decide(b, true, 7, false, 31, t + 0.3, c);
      Act after = decide(b, true, 7, false, 31, t + 0.4, c);
      check("lost three times in a second: given up once, then left alone (no loop)", x == kReset && y == kReset && w == kGiveUp && b.gaveUp && after == kNone); }
    { Book b; b.held = true; b.tid = 7; b.comp = c; b.sec = (long)t;
      bool ok = decide(b, true, 7, false, 31, t + 0.1, c) == kReset && decide(b, true, 7, false, 31, t + 0.2, c) == kReset;
      ok &= decide(b, true, 7, false, 31, t + 1.1, c) == kReset; // a new second: the count starts again
      check("lost twice a second: set again, not given up", ok && !b.gaveUp); }
    { Book b; b.held = true; b.tid = 7; b.comp = c;
      check("thrown out by the system (priority 0 with the policy there): given up", decide(b, true, 7, true, 0, t, c) == kGiveUp && b.gaveUp); }
    { Book b; b.held = true; b.tid = 7; b.comp = c; b.sec = (long)t;
      bool ok = decide(b, true, 8, false, 0, t + 0.1, c) == kSet; b.tid = 8;
      ok &= decide(b, true, 9, false, 0, t + 0.2, c) == kSet; b.tid = 9;
      ok &= decide(b, true, 10, false, 0, t + 0.3, c) == kGiveUp;
      check("moved to another thread: set there; three moves in a second: given up", ok); }
    { // past the slot: 3 or more in each of three seconds in a row, or 10 in one
        Book b; b.held = true; b.tid = 7; b.comp = c; b.sec = (long)t;
        bool ok = true;
        for (int s = 0; s < 3; s++) {
            for (int i = 0; i < 3; i++) { ok &= decide(b, true, 7, true, 97, t + s + 0.1 * i, c) == kNone; ran(b, 0.0015); }
        }
        Act x = decide(b, true, 7, true, 97, t + 3.05, c);
        Book d; d.held = true; d.tid = 7; d.comp = c; d.sec = (long)t;
        for (int i = 0; i < 10; i++) { decide(d, true, 7, true, 97, t + 0.05 * i, c); ran(d, 0.0015); }
        Act y = decide(d, true, 7, true, 97, t + 0.6, c);
        Book e; e.held = true; e.tid = 7; e.comp = c; e.sec = (long)t;
        for (int s = 0; s < 5; s++) for (int i = 0; i < 2; i++) { decide(e, true, 7, true, 97, t + s + 0.1 * i, c); ran(e, 0.0015); }
        Act q = decide(e, true, 7, true, 97, t + 5.05, c);
        check("past its slot 3 times a second for 3 seconds, or 10 in one: given up; twice a second: not", ok && x == kGiveUp && y == kGiveUp && q == kNone);
    }
    { // off: the held thread is given back; after a give-up, off and on starts afresh
        Book b; b.held = true; b.tid = 7; b.comp = c;
        bool ok = decide(b, false, 7, true, 97, t, c) == kRestore;
        Book g; g.held = false; g.gaveUp = true; g.why = "x";
        ok &= decide(g, true, 7, false, 0, t, c) == kNone && decide(g, false, 7, false, 0, t, c) == kNone && !g.gaveUp && decide(g, true, 7, false, 0, t, c) == kSet;
        Book o; o.held = true; o.tid = 7; o.comp = c; o.sec = (long)t; // given up for running past the slot, off and on within the same second
        for (int i = 0; i < 10; i++) { decide(o, true, 7, true, 97, t + 0.01 * i, c); ran(o, 0.0015); }
        ok &= decide(o, true, 7, true, 97, t + 0.2, c) == kGiveUp; o.held = false;
        ok &= decide(o, false, 7, false, 0, t + 0.3, c) == kNone && decide(o, true, 7, false, 0, t + 0.4, c) == kSet;
        check("off gives the thread back; off and on after a give-up tries again", ok);
    }
    return bad;
}

}
