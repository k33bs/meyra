// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
#pragma once
// source > keep capture on time under load (rtCapture): the thread blackmagic's sdk calls us on with each frame and its
// sound is a plain timeshare thread. under a busy mac (big builds) it waits for a core, the frame and the sound come in
// late and the sound runs dry. with the switch it is put in the real-time band, the way meyra's own drawing thread is,
// from inside the callback (the sdk makes the thread, we cannot make it so), with a short budget sized to the burst
// (the idea after protium; rtcap.mm says what of its recipe was left out). the callback's work is 0.05 ms typical,
// 0.3 at the 99th percentile, 0.9 worst, so 1 ms of computation in a 2 ms constraint; 4 in 8 when an rgb signal adds the
// conversion. every call reads the policy back; a thread that loses it again and again, is thrown out by the system
// (it ran too long) or a callback that keeps running past its slot makes the switch give up, logged once and shown in
// the overlay, rather than fight the kernel in a loop. off: nothing here runs.
#include <cmath>
#include <cstdint>
#include <string>
#include <vector>

namespace rtcap {

struct Numbers { double period, computation, constraint; }; // seconds
inline Numbers numbers(double frameDur, bool rgb) {
    double p = frameDur > 1.0 / 250 && frameDur < 0.1 ? frameDur : 1001.0 / 60000;
    double c = rgb ? 0.004 : 0.001; // rgb: the conversion takes 1.2 ms at 720p, 2.7 at 1080p (measured); larger gives up
    return {p, c, 2 * c}; // computation half the constraint: less is raised to half by the kernel anyway (mach/thread_policy.h)
}

// what this call does, from what it sees. pure, the self-test drives it
enum Act { kNone, kSet, kReset, kRestore, kGiveUp };
const int kLowest = 64;    // priority at the callback's start below this while the policy reads as set: thrown out
struct Book {
    uint64_t tid = 0;      // the thread holding the policy (with held)
    bool held = false, gaveUp = false;
    const char *why = "";
    double comp = 0;       // the computation it was given
    long sec = -1;         // the second the counts below are for
    int lostSec = 0, movedSec = 0, overSec = 0, overRun = 0; // this second: lost, moved, past the slot; seconds in a row with 3+ past it
};
inline Act giveUp(Book &b, const char *why) { b.gaveUp = true; b.why = why; return kGiveUp; }
// on: the switch. tcThere / pri: read on the held thread only (else ignored). now: seconds. comp: what this call wants
inline Act decide(Book &b, bool on, uint64_t tid, bool tcThere, int pri, double now, double comp) {
    long s = (long)floor(now);
    if (s != b.sec) {
        if (b.sec >= 0) b.overRun = b.overSec >= 3 ? b.overRun + 1 : 0;
        b.sec = s; b.lostSec = b.movedSec = b.overSec = 0;
    }
    if (!on) { b.gaveUp = false; b.why = ""; b.overRun = b.overSec = b.lostSec = b.movedSec = 0; return b.held ? kRestore : kNone; } // off and on: afresh
    if (b.gaveUp) return kNone;
    if (b.overRun >= 3 || b.overSec >= 10) return giveUp(b, "the callback keeps running past its slot");
    if (b.held && tid == b.tid) {
        if (!tcThere) return ++b.lostSec >= 3 ? giveUp(b, "the system keeps taking it away") : kReset;
        if (pri < kLowest) return giveUp(b, "the system took it back, the thread ran too long");
        return comp != b.comp ? kSet : kNone;
    }
    if (b.held && ++b.movedSec >= 3) return giveUp(b, "the device moves its callback between threads");
    return kSet;
}
inline void ran(Book &b, double runSec) { if (b.held && runSec > b.comp) b.overSec++; }

// the live part (rtcap.mm). Scope at the top of the callback, its end when the callback returns
double enter(bool on, double frameDur, bool rgb); // start time, 0 when nothing was done
void leave(double t0);
struct Scope {
    double t0;
    Scope(bool on, double frameDur, bool rgb) : t0(on || armed() ? enter(on, frameDur, rgb) : 0) {}
    ~Scope() { if (t0 > 0) leave(t0); }
    static bool armed();   // a thread still holds the policy, or a give-up waits for the switch to go off
};
void release();            // the source stops (its callbacks are over): the held thread gets its own policies back
std::vector<std::string> lines(); // per second, main thread, while the switch is on: the capture thread line, events once
bool holding();            // the policy is held now
const char *why();         // why it gave up, "" if it did not
int selfTest();

}
