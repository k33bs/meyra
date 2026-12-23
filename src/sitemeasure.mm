// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
#import <Foundation/Foundation.h>
#include "sitemeasure.h"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <ctime>
#include <functional>
#include <mutex>
#include <pthread/qos.h>
#include <thread>
#include <unistd.h>

namespace sitemeasure {

static const int kRun = 8;            // chroma samples in one fit
static const int kChromaRange = 10, kLumaRange = 20; // levels a run must span to say anything

static uint32_t rnd(uint32_t &s) { s = s * 1664525u + 1013904223u; return s >> 8; }

void take(const uint8_t *px, size_t stride, int w, int h, uint32_t seed, Look &l) {
    l.w = w & ~1; l.h = h;
    l.rows.resize((size_t)kRows * l.w * 2);
    for (int i = 0; i < kRows; i++) {
        int a = h * i / kRows, b = h * (i + 1) / kRows;
        memcpy(&l.rows[(size_t)i * l.w * 2], px + stride * (a + rnd(seed) % std::max(1, b - a)), (size_t)l.w * 2);
    }
    for (int j = 0; j < 18; j++) for (int i = 0; i < 32; i++) { // the mean of 4 x 4 lumas spread over the cell
        int s = 0;
        for (int q = 0; q < 16; q++) s += px[stride * ((j * 4 + q / 4) * h / 72) + 2 * (size_t)((i * 4 + q % 4) * l.w / 128) + 1];
        l.sig[j * 32 + i] = s / 16;
    }
}

// one row, both channels. luma at each chroma sample's place shifted by the offset, [1 2 1] as chroma is thinned;
// between pixels by a cubic, which keeps the detail a straight line would blur (and so favour whole pixels)
static void addRow(const uint8_t *row, int w, Sum s[2]) {
    static thread_local std::vector<float> q[4];
    for (auto &v : q) v.resize(w);
    auto Y = [&](int x) { return (float)row[2 * std::clamp(x, 0, w - 1) + 1]; };
    for (int x = 0; x < w; x++) q[0][x] = 0.25f * Y(x - 1) + 0.5f * Y(x) + 0.25f * Y(x + 1);
    for (int f = 1; f < 4; f++) {
        float t = f / 4.0f, a = -0.5f * t + t * t - 0.5f * t * t * t, b = 1 - 2.5f * t * t + 1.5f * t * t * t, c = 0.5f * t + 2 * t * t - 1.5f * t * t * t, d = 1 - a - b - c;
        for (int x = 1; x < w - 2; x++) q[f][x] = a * q[0][x - 1] + b * q[0][x] + c * q[0][x + 1] + d * q[0][x + 2];
    }
    for (int k0 = 3; k0 + kRun + 3 < w / 2; k0 += kRun / 2) {
        int lo = 255, hi = 0;
        for (int x = 2 * k0 - 2; x <= 2 * (k0 + kRun - 1) + 2; x++) { int y = row[2 * x + 1]; lo = std::min(lo, y); hi = std::max(hi, y); }
        if (hi - lo < kLumaRange) continue;
        for (int ch = 0; ch < 2; ch++) {
            float c[kRun], mc = 0, vc = 0;
            int cl = 255, chh = 0;
            for (int k = 0; k < kRun; k++) { int v = row[4 * (k0 + k) + 2 * ch]; cl = std::min(cl, v); chh = std::max(chh, v); c[k] = v; mc += v; }
            if (chh - cl < kChromaRange) continue;
            mc /= kRun;
            for (float &v : c) { v -= mc; vc += v * v; }
            double e[kOff], best = 0;
            for (int o = 0; o < kOff; o++) {
                const float *l = q[o & 3].data() + 2 * k0 + (o >> 2) - 2;
                float m = 0, vl = 0, cv = 0;
                for (int k = 0; k < kRun; k++) { float v = l[2 * k]; m += v; vl += v * v; cv += v * c[k]; }
                vl -= m * m / kRun; // c has no mean, so cv needs none taken out
                e[o] = cv * cv / (vl + kRun); // kRun: one level of noise a sample, or flat luma would fit anything
                best = std::max(best, e[o]);
            }
            if (best < 0.64 * vc) continue; // |r| 0.8 at the best offset, whichever it is: colour that goes its own way says nothing
            int q4 = std::min(3, 4 * (2 * k0 + kRun) / w);
            for (int o = 0; o < kOff; o++) s[ch].e[q4][o] += e[o] / vc; // each run counts the same: a few hard edges must not decide alone
            s[ch].runs[q4]++;
        }
    }
}

// a parabola through the five points round the highest
bool peak(const double *e, float &at, float &sharp) {
    int p = (int)(std::max_element(e, e + kOff) - e);
    at = p * 0.25f - 2; sharp = 0;
    if (p < 2 || p > kOff - 3 || e[p] <= 0) return false;
    double b = (-2 * e[p - 2] - e[p - 1] + e[p + 1] + 2 * e[p + 2]) / 10, a = (2 * e[p - 2] - e[p - 1] - 2 * e[p] - e[p + 1] + 2 * e[p + 2]) / 14;
    if (a >= 0) return false;
    at += 0.25f * (float)std::clamp(-b / (2 * a), -1.0, 1.0);
    // how much less is explained a pixel to either side (to the nearer end where one side has no pixel left)
    sharp = 1 - (float)(std::max(e[std::max(0, p - 4)], e[std::min(kOff - 1, p + 4)]) / e[p]);
    return true;
}

// when it is sure. the numbers come from the xbox recordings (seven of 10 s), four test clips, drawn cards and half size
// frames with known places: a look there mostly had 60 to 1600 fits a channel, peaks were 0.07 to 0.24 sharp (colour
// that has nothing to do with the brightness: under 0.03), the quarters of a recording within 0.10 of each other, four
// of five looks within 0.2 of the whole
static const int kPictures = 16;       // different pictures with colour in them
static const double kLeast = 10;       // seconds: as long as the recordings it was tried on
static const int kLookFits = 20, kQuarterFits = 100; // fits a look needs to count, and each quarter in all
static const float kSharp = 0.05f;     // a pixel off the peak at least 5 % less is explained, else it is flat
// the quarters' peaks this close. a game's colour fringe points outward and grows to the sides: small, the outer two
// disagree; 3 px and more there, their edges come apart and fit at 0 again, and the inner two disagree. halves miss that
static const float kAcross = 0.25f;
static const float kSpread = 0.25f;    // four of five looks this close to the whole
static const int kHold = 4;            // new pictures in a row it has to stay so, the kPictures-th the first of them
static const int kNeed = kPictures + kHold - 1; // so many it takes at the least
static const float kFar = 1.25f;       // sure up to about here either way: further out "a pixel off" has no full pixel left
static const double kNew = 8;          // grey levels, mean: a picture this far from every one before is a new one

bool Meter::add(const Look &l) {
    if (l.w < 64) return false;
    rows_ += kRows;
    for (auto &o : seen_) {
        int d = 0;
        for (size_t i = 0; i < sizeof l.sig; i++) d += abs(l.sig[i] - o[i]);
        if (d < kNew * sizeof l.sig) return false;
    }
    seen_.emplace_back();
    memcpy(seen_.back().data(), l.sig, sizeof l.sig);
    Sum s[2];
    for (int i = 0; i < kRows; i++) addRow(&l.rows[(size_t)i * l.w * 2], l.w, s);
    for (int ch = 0; ch < 2; ch++) if (s[ch].runs[0] + s[ch].runs[1] + s[ch].runs[2] + s[ch].runs[3] >= kLookFits) sums_[ch].push_back(s[ch]);
    held_ = figures().why.empty() ? held_ + 1 : 0;
    return true;
}

// everything but the time: why empty when nothing speaks against the numbers
Result Meter::figures() const {
    Result r;
    r.state = kWorking;
    r.looks = (int)seen_.size(); r.rows = rows_;
    const char *few = NULL, *flat = NULL, *far = NULL, *across = NULL, *looks = NULL;
    for (int ch = 0; ch < 2; ch++) {
        Sum t;
        for (auto &s : sums_[ch]) for (int q = 0; q < 4; q++) { t.runs[q] += s.runs[q]; for (int o = 0; o < kOff; o++) t.e[q][o] += s.e[q][o]; }
        auto all = [](const Sum &s, double *e) { for (int o = 0; o < kOff; o++) e[o] = s.e[0][o] + s.e[1][o] + s.e[2][o] + s.e[3][o]; };
        double e[kOff];
        all(t, e);
        r.used[ch] = (int)sums_[ch].size();
        r.fits[ch] = t.runs[0] + t.runs[1] + t.runs[2] + t.runs[3];
        float x;
        bool top = peak(e, r.at[ch], r.sharp[ch]), every = true;
        float *q = r.quarter[ch];
        for (int i = 0; i < 4; i++) every &= peak(t.e[i], q[i], x);
        float apart = *std::max_element(q, q + 4) - *std::min_element(q, q + 4);
        if (!r.fits[ch]) { r.at[ch] = 0; std::fill(q, q + 4, 0.0f); }
        std::vector<float> d;
        for (auto &s : sums_[ch]) { float a; all(s, e); peak(e, a, x); d.push_back(fabsf(a - r.at[ch])); }
        std::sort(d.begin(), d.end());
        r.spread[ch] = d.empty() ? 0 : d[(d.size() * 4 + 4) / 5 - 1];
        if (r.used[ch] < kPictures || *std::min_element(t.runs, t.runs + 4) < kQuarterFits) few = r.looks < kPictures ? "the picture hardly changed" : "too little coloured detail";
        else if (!top || r.sharp[ch] < kSharp) { // far out only where the whole width says so: a game's own fringe can push the best place to the end too
            if (fabsf(r.at[ch]) > kFar && apart <= kAcross) far = "best place over 1.25 pixels off, too far to tell"; else flat = "no place fits clearly best";
        }
        else if (!every || apart > kAcross) across = "not the same across the picture (the game's own shift?)";
        else if (r.spread[ch] > kSpread) looks = "the pictures disagree";
    }
    r.why = few ? few : flat ? flat : far ? far : across ? across : looks ? looks : "";
    return r;
}

Result Meter::judge(double secs, bool over) const {
    Result r = figures();
    r.secs = secs;
    if (r.why.empty() && held_ >= kHold && secs >= kLeast) {
        r.state = kSure;
        r.cb = roundf(r.at[0] * 10) / 10 + 0.0f; r.cr = roundf(r.at[1] * 10) / 10 + 0.0f; // + 0: no -0.0
    } else if (over || secs >= kGiveUp) {
        r.state = kNotSure;
        // nothing speaks against the numbers, but not for kHold new pictures yet
        if (r.why.empty()) r.why = std::min(r.used[0], r.used[1]) < kNeed ? "too few different pictures" : "it did not hold for long enough";
    }
    return r;
}

Result Run::look(const Look &l) {
    if (last_ && (l.fresh || l.w != w_ || l.h != h_)) { m_ = Meter(); first_ = 0; restarts_++; }
    w_ = l.w; h_ = l.h;
    if (!first_) first_ = l.t;
    else if (l.t - last_ > 1) first_ += l.t - last_ - kEvery; // no look for a while (a busy mac) is not time spent looking
    last_ = l.t;
    m_.add(l);
    if (!born_) born_ = l.t;
    double secs = last_ - first_;
    Result r = m_.judge(secs, l.t - born_ >= kGiveUp);
    r.restarts = restarts_;
    // over, and less than half of it was for this signal (it changed, or the first picture came late): that is the reason, whatever its pictures lacked
    if (r.state == kNotSure && secs < kGiveUp / 2) r.why = restarts_ ? "the signal changed, too little time without a break" : "too little time with a picture";
    return r;
}

std::string text(const Result &r) {
    char t[160] = "";
    if (r.state == kWorking && !r.rows) return "measuring: waiting for a picture";
    int n = std::min(r.used[0], r.used[1]);
    if (r.state == kWorking && n < kNeed) snprintf(t, sizeof t, "measuring, %d of %d pictures", n, kNeed);
    else if (r.state == kWorking) snprintf(t, sizeof t, "measuring, %d pictures, checking", n);
    if (r.state == kSure) snprintf(t, sizeof t, "measured: blue %+.1f, red %+.1f", r.cb, r.cr);
    if (r.state == kNotSure) return "not sure: " + r.why;
    if (r.state == kIdle) return "idle: " + r.why;
    return t;
}

Pos posOf(const char *arg) {
    Pos p;
    if (arg && sscanf(arg, "%f %f", &p.cb, &p.cr) == 2) return p;
    return arg && atoi(arg) == 1 ? kPreset : kStandard;
}

std::array<Entry, kEntries> entries(Pos set, bool failed, const Pos *kept, bool working) {
    auto named = [](const char *f, Pos p) { char t[96]; snprintf(t, sizeof t, f, p.cb, p.cr); return std::string(t); };
    auto cmd = [&](Pos p) { return named("chromasite:%.9g %.9g", p); }; // the numbers themselves: a click sets what the title said
    const Pos m = kept ? *kept : kStandard;
    std::array<Entry, kEntries> e;
    e[kEStandard] = {"Colour Position: Standard", "chromasite:0", true, ticked(kStandard, set, failed)};
    e[kEPreset] = {"Colour Position: Blue Left, Red Right", "chromasite:1", true, ticked(kPreset, set, failed)};
    e[kEMeasured] = {named("Colour Position: Measured (Blue %+.1f, Red %+.1f)", m), cmd(m), kept != nullptr, kept && ticked(m, set, failed)};
    // set, and none of the above: an earlier measurement while a new one is on offer, launch arguments
    bool other = !(set == kStandard) && !(set == kPreset) && !(kept && set == m);
    e[kESet] = {named("Colour Position: Blue %+.2f, Red %+.2f", set), cmd(set), other, other && ticked(set, set, failed)};
    e[kEMeasure] = {working ? "Colour Position: Stop Measuring" : "Colour Position: Measure This Source…", working ? "chromameasure:stop" : "chromameasure", true, false};
    e[kEForget] = {"Colour Position: Forget the Measured", "chromameasure:forget", kept && !(set == m), false};
    return e;
}

std::string setText(Pos p, int kind) {
    char t[64];
    snprintf(t, sizeof t, "blue %+.2f, red %+.2f", p.cb, p.cr);
    std::string s = p == kStandard ? "standard" : t;
    if (kind == 1) return s + " picked, but a replayed clip is not changed (only with -chromaReplay YES at launch), and nothing is saved";
    return kind == 2 ? s + ", for this replay only, not saved" : s;
}

std::string offerText(const Result &r, Pos set, int kind, bool pass) {
    if (r.state != kSure) return text(r);
    return text(r) + (kind == 1 ? ", a replayed clip is not changed" : set == Pos{r.cb, r.cr} ? ", as it is set" : pass ? ", to use once passthrough is off" : ", picture > colour applies it");
}

// --- the running one. the capture thread copies a look into the slot, the thread takes it out and does the sums
static std::atomic<bool> gRun{false};
static std::mutex gLock;                 // all below
static std::thread *gThread;             // main thread only
static dispatch_semaphore_t gWake;
static Look gSlot;
static bool gFull;
static int gWhy;
static uint32_t gSeed;
static double gLast;                     // the last look's time
static Result gRes;
static double gStart, gLimit = kGiveUp;  // when it was asked for, how long it may take (the self-test: less)
// not under the lock: a frame that finds it taken must still be able to say that the signal changed
static std::atomic<bool> gNew{false};    // the next look is the first of another signal
static std::atomic<double> gSeen{0};     // the last frame's time

static double mono() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9; }

bool running() { return gRun.load(std::memory_order_relaxed); }

void offer(CVPixelBufferRef pb, int why) {
    if (!running()) return;
    double t = mono();
    if (t - gSeen.exchange(t) > 1) gNew = true; // nothing for a second: what comes back may be another signal
    // never wait on the capture thread: the others hold it for a moment only, the next frame does as well
    std::unique_lock<std::mutex> l(gLock, std::try_to_lock);
    if (!l) return;
    if (why || CVPixelBufferGetPixelFormatType(pb) != kCVPixelFormatType_422YpCbCr8) { gWhy = why ? why : 2; dispatch_semaphore_signal(gWake); return; }
    if (gFull || t - gLast < kEvery) return;
    int w = (int)CVPixelBufferGetWidth(pb), h = (int)CVPixelBufferGetHeight(pb);
    if (w < 64 || h < 64 || CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return;
    take((const uint8_t *)CVPixelBufferGetBaseAddress(pb), CVPixelBufferGetBytesPerRow(pb), w, h, ++gSeed * 7919, gSlot);
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    gSlot.t = t; gSlot.fresh = gNew.exchange(false);
    gLast = t; gFull = true;
    dispatch_semaphore_signal(gWake);
}

void signalChanged() { if (running()) gNew = true; }

static void work() {
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    Run run(gStart);
    Look l;
    while (gRun) {
        // a second over the limit: while frames come run.look ends it. only with none this does
        double left = gStart + gLimit + 1 - mono();
        if (left <= 0 || dispatch_semaphore_wait(gWake, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(left * NSEC_PER_SEC)))) {
            std::lock_guard<std::mutex> g(gLock);
            gRes.state = kNotSure;
            gRes.why = gRes.rows ? "the picture stopped" : "no picture came";
            gRun = false;
            return;
        }
        {
            std::lock_guard<std::mutex> g(gLock);
            if (gWhy) {
                gRes = Result();
                gRes.state = kIdle;
                gRes.why = gWhy == 1 ? "rgb signal, converted here" : gWhy == 4 ? "macos converts the device's own layout" : "the source sends 4:2:0";
                gRun = false;
                return;
            }
            if (!gFull) continue;
            std::swap(l, gSlot); gFull = false;
        }
        Result r = run.look(l);
        r.cpuMs = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) * 1e-6;
        std::lock_guard<std::mutex> g(gLock);
        gRes = r;
        if (r.state != kWorking) gRun = false;
    }
}

void stop() {
    if (gThread) {
        gRun = false;
        dispatch_semaphore_signal(gWake);
        gThread->join();
        delete gThread;
        gThread = nullptr;
    }
    std::lock_guard<std::mutex> g(gLock);
    gRes = Result();
}

void start() {
    stop();
    {
        std::lock_guard<std::mutex> g(gLock);
        gWake = dispatch_semaphore_create(0);
        gFull = false; gWhy = 0; gLast = 0; gNew = false; gSeen = 0; gStart = mono();
        gRes.state = kWorking;
    }
    gRun = true;
    gThread = new std::thread(work);
}

Result now() { std::lock_guard<std::mutex> g(gLock); return gRes; }

// --- the self-test. made-up rows of coloured bars with soft edges at fractional places, whose colour can be read at any
// place, so a site is put in exactly. 640x360, the same in every 8 rows
static void bars(uint32_t seed, float cb, float cr, float aberr, float sat, std::vector<uint8_t> &px) {
    const int W = 640, H = 360;
    px.resize(W * H * 2);
    for (int y = 0; y < H; y += 8) {
        float at[64], c[65][3];
        int n = 0;
        for (float x = 4; x < W && n < 64; x += 8 + rnd(seed) % 100 / 8.0f) at[n++] = x;
        for (int i = 0; i <= n; i++) for (float &v : c[i]) v = 40 + rnd(seed) % 160; // r g b
        auto rgb = [&](int k, float x) { // colour k at x: a 2 px ramp at each edge
            int i = 0;
            while (i < n && at[i] + 1 < x) i++;
            float t = i < n ? std::clamp((x - at[i] + 1) / 2, 0.0f, 1.0f) : 0;
            return c[i][k] + (i < n ? t * (c[i + 1][k] - c[i][k]) : 0);
        };
        auto ycc = [&](int k, float x) { // 0 y, 1 cb, 2 cr, red drawn outward and blue inward by aberr at the edges
            float d = aberr * (x - W / 2) / (W / 2), r = rgb(0, x - d), g = rgb(1, x), b = rgb(2, x + d), l = 0.2126f * r + 0.7152f * g + 0.0722f * b;
            return k == 0 ? l : 128 + sat * (k == 1 ? (b - l) / 1.8556f : (r - l) / 1.5748f);
        };
        uint8_t *row = &px[y * W * 2];
        for (int k = 0; k < W / 2; k++) {
            row[4 * k + 1] = (uint8_t)lroundf(ycc(0, 2 * k)); row[4 * k + 3] = (uint8_t)lroundf(ycc(0, 2 * k + 1));
            for (int ch = 0; ch < 2; ch++) { float x = 2 * k + (ch ? cr : cb); row[4 * k + 2 * ch] = (uint8_t)lroundf(0.25f * ycc(ch + 1, x - 1) + 0.5f * ycc(ch + 1, x) + 0.25f * ycc(ch + 1, x + 1)); }
        }
        for (int i = 1; i < 8 && y + i < H; i++) memcpy(row + i * W * 2, row, W * 2);
    }
}

int selfTest() {
    int bad = 0;
    auto check = [&](const char *what, bool ok) { printf("%s %s\n", ok ? "ok  " : "FAIL", what); bad += !ok; };
    check("colour position, measured: nothing runs before it is asked for", !running() && !gThread && now().state == kNone && text(now()).empty());
    // pictures: how many different ones there are, then they come round again. four looks a second for a minute
    auto run = [&](float cb, float cr, float aberr, float sat, int pictures, bool turns = false) {
        Run m;
        Result r;
        std::vector<std::vector<uint8_t>> px(pictures);
        for (int i = 0; i < pictures; i++) bars(100 + i, turns && i & 1 ? -cb : cb, turns && i & 1 ? -cr : cr, aberr, sat, px[i]);
        for (int i = 0; r.state != kSure && r.state != kNotSure; i++) {
            Look l;
            take(px[i % pictures].data(), 640 * 2, 640, 360, i + 1, l);
            l.t = 1 + i * kEvery;
            r = m.look(l);
        }
        return r;
    };
    bool right = true;
    std::string got;
    for (auto &w : {std::pair<float, float>{0, 0}, {-1, 1}, {1, -1}, {0.5f, 0.5f}, {-0.3f, 0.6f}}) {
        Result r = run(w.first, w.second, 0, 1, 24);
        right &= r.state == kSure && fabsf(r.cb - w.first) < 0.11f && fabsf(r.cr - w.second) < 0.11f && r.secs >= kLeast && r.secs < 20;
        char t[64]; snprintf(t, sizeof t, " %+.2f %+.2f", r.at[0], r.at[1]); got += t;
    }
    printf("note colour position, measured: 0 0, -1 +1, +1 -1, +0.5 +0.5, -0.3 +0.6 come out as%s\n", got.c_str());
    check("colour position, measured: five known places found to a tenth of a pixel, in 10 to 20 s", right);
    auto unsure = [&](const char *what, const Result &r, const char *why) {
        printf("note colour position, measured: %s: %s (peaks %+.2f %+.2f)\n", what, text(r).c_str(), r.at[0], r.at[1]);
        return r.state == kNotSure && r.why.rfind(why, 0) == 0 && r.cb == 0 && r.cr == 0;
    };
    bool out = true;
    for (float px : {1.0f, 2.0f, 4.0f}) for (float off : {0.0f, 1.0f}) out &= unsure("aberration", run(-off, off, px, 1, 24), "not the same across");
    check("colour position, measured: colour shifted outward by the game (1, 2, 4 px at the sides) is not sure", out);
    check("colour position, measured: an almost grey picture is not sure", unsure("grey", run(-1, 1, 0, 0.03f, 24), "too little"));
    check("colour position, measured: a picture that hardly changes is not sure", unsure("still", run(-1, 1, 0, 1, 2), "the picture hardly"));
    check("colour position, measured: pictures that say different things are not sure", unsure("by turns", run(-0.8f, 0.8f, 0, 1, 24, true), "the pictures disagree"));
    bool few = true;
    for (int n : {16, 18, 19}) { // all at -1 +1 and all agreeing
        Result r = run(-1, 1, 0, 1, n);
        few &= n < kNeed ? unsure(n == 16 ? "16 pictures" : "18 pictures", r, "too few different pictures") && fabsf(r.at[0] + 1) < 0.06f && fabsf(r.at[1] - 1) < 0.06f
                         : r.state == kSure && r.cb == -1 && r.cr == 1 && r.secs < 11;
    }
    Result part;
    part.state = kWorking; part.rows = 1; part.used[0] = part.used[1] = 18;
    check("colour position, measured: 19 different pictures are enough, 16 and 18 are too few and that is the reason given, the count says of 19", few && kNeed == 19 && text(part) == "measuring, 18 of 19 pictures");
    Result edge = run(-1.25f, 1.25f, 0, 1, 24);
    check("colour position, measured: sure at 1.25 pixels off, not at 1.5, and told it is too far", edge.state == kSure && fabsf(edge.at[0] + 1.25f) < 0.06f && fabsf(edge.at[1] - 1.25f) < 0.06f
          && unsure("1.5 off", run(-1.5f, 1.5f, 0, 1, 24), "best place over"));
    { // another signal half way: 12 pictures at 0 0, then others at -1 +1. as one lot they pass for sure at -0.8 +0.8
        std::vector<std::vector<uint8_t>> px(72);
        for (int i = 0; i < 72; i++) bars(300 + i, i < 12 ? 0 : -1, i < 12 ? 0 : 1, 0, 1, px[i]);
        bool again = true;
        for (int how = 0; how < 2; how++) {
            Run m;
            Result r;
            for (int i = 0; i < 72 && r.state != kSure && r.state != kNotSure; i++) {
                Look l;
                take(px[i].data(), 640 * 2, 640, how && i >= 12 ? 352 : 360, i + 1, l);
                l.t = 1 + i * kEvery; l.fresh = !how && i == 12;
                r = m.look(l);
            }
            printf("note colour position, measured: another signal after 3 s, %s: %s (peaks %+.2f %+.2f, %.1f s, %d pictures, begun again %d)\n", how ? "told by its size" : "told by the source", text(r).c_str(), r.at[0], r.at[1], r.secs, r.looks, r.restarts);
            again &= r.state == kSure && r.cb == -1 && r.cr == 1 && r.secs >= kLeast && r.looks == 41 && r.restarts == 1;
        }
        check("colour position, measured: another signal (its size, or the source says so) starts it again, pictures and clock: 12 of the old one leave no trace", again);
    }
    { // a signal that drops out every few seconds: the minute is counted from the start all the same
        std::vector<std::vector<uint8_t>> px(40);
        for (int i = 0; i < 40; i++) bars(300 + i, -1, 1, 0, 1, px[i]);
        auto drops = [&](double every) {
            Run m(1);
            Result r;
            double t = 1, next = 1 + every;
            for (int i = 0; r.state != kSure && r.state != kNotSure && t < 200; i++, t += kEvery) {
                Look l;
                take(px[i % 40].data(), 640 * 2, 640, 360, i + 1, l);
                if (t >= next) { l.fresh = true; t += 1.2; next = t + every; }
                l.t = t;
                r = m.look(l);
            }
            printf("note colour position, measured: a drop every %.0f s: %s after %.1f s, begun again %d times\n", every, text(r).c_str(), t - 1, r.restarts);
            return std::make_pair(r, t - 1);
        };
        auto a = drops(5), b = drops(9), c = drops(12);
        bool ok = c.first.state == kSure && c.first.cb == -1;
        for (auto &x : {a, b}) ok &= x.first.state == kNotSure && x.first.why == "the signal changed, too little time without a break" && x.second >= kGiveUp && x.second < kGiveUp + 2 && x.first.cb == 0 && x.first.restarts > 4;
        // one change early on, then a dull picture: the picture is the reason
        Run m(1);
        Result r;
        std::vector<uint8_t> dull;
        bars(300, -1, 1, 0, 0.03f, dull);
        for (int i = 0; r.state != kNotSure && i < 400; i++) { Look l; take(dull.data(), 640 * 2, 640, 360, i + 1, l); l.t = 1 + i * kEvery; l.fresh = i == 20; r = m.look(l); }
        ok &= r.restarts == 1 && r.why == "the picture hardly changed";
        check("colour position, measured: a signal that drops out every 5 or 9 s ends as not sure a minute after the start, with the reason; every 12 s is sure", ok);
    }
    { // asked for at 1, the first picture so many seconds later: the minute runs on, and the time is the reason, not the picture
        std::vector<std::vector<uint8_t>> px(40);
        for (int i = 0; i < 40; i++) bars(300 + i, -1, 1, 0, 1, px[i]);
        auto late = [&](double by, int pictures) {
            Run m(1);
            Result r;
            for (int i = 0; r.state != kSure && r.state != kNotSure && i < 400; i++) { Look l; take(px[i % pictures].data(), 640 * 2, 640, 360, i + 1, l); l.t = 1 + by + i * kEvery; r = m.look(l); }
            printf("note colour position, measured: first picture after %.1f s, %d different: %s\n", by, pictures, text(r).c_str());
            return r;
        };
        bool ok = late(49, 40).state == kSure && late(20, 1).why == "the picture hardly changed";
        for (double by : {50.5, 59.0}) { Result r = late(by, 40); ok &= r.state == kNotSure && r.why == "too little time with a picture" && !r.restarts; }
        check("colour position, measured: a picture that comes 49 s late is still sure, later the reason is the time and not the picture", ok);
    }
    { // the numbers and the menu: measured -1.0 +0.9 while the standard is set, then to and fro
        const std::string id = "decklink:one";
        Kept k;
        Pos set = kStandard;
        Result sure, other;
        sure.state = other.state = kSure; sure.cb = -1; sure.cr = 0.9f; other.cb = -0.3f; other.cr = 0.6f;
        auto menu = [&](bool working = false, bool failed = false) { return entries(set, failed, k.of(id), working); };
        auto pick = [&](int e) { std::string c = menu()[e].cmd; set = posOf(c.c_str() + c.find(':') + 1); };
        auto ticks = [&](const std::array<Entry, kEntries> &m) { std::string t; for (auto &e : m) t += !e.show ? '-' : e.on ? 'x' : '.'; return t; }; // in the entries' order
        auto print = [&](const char *when, const std::array<Entry, kEntries> &m) { for (auto &e : m) if (e.show) printf("note menu, %s: %s%s\n", when, e.on ? "[x] " : "", e.title.c_str()); };
        bool ok = ticks(menu()) == "x.--.-";
        print("nothing measured", menu());
        print("measuring", menu(true));
        ok &= menu(true)[kEMeasure].cmd == "chromameasure:stop" && ticks(menu(true)) == "x.--.-";
        k.ended(id, sure);
        print("a result on offer", menu());
        ok &= ticks(menu()) == "x..-.." && menu()[kEMeasure].cmd == "chromameasure" && menu()[kEMeasured].title == "Colour Position: Measured (Blue -1.0, Red +0.9)";
        check("colour position's menu: a result is offered unticked beside the standard, with measure again and forget", ok);
        pick(kEMeasured);
        print("the result in use", menu());
        ok = set == Pos{-1, 0.9f} && ticks(menu()) == "..x-.-";
        pick(kEStandard);
        ok &= set == kStandard && ticks(menu()) == "x..-..";
        pick(kEPreset);
        ok &= set == kPreset && ticks(menu()) == ".x.-..";
        pick(kEMeasured);
        k.loaded(id, kStandard); // the source started again with something else saved
        Result none;
        none.state = kNotSure;
        k.ended(id, none); // measured again, not sure
        ok &= set == Pos{-1, 0.9f} && ticks(menu()) == "..x-.-" && ticks(menu(true)) == "..x-.-";
        check("colour position's menu: standard, preset and the measured numbers can be flipped, none of it needs a new measurement", ok);
        k.ended(id, other);
        print("another result on offer", menu());
        ok = ticks(menu()) == "...x.." && menu()[kESet].title == "Colour Position: Blue -1.00, Red +0.90" && menu()[kEMeasured].title == "Colour Position: Measured (Blue -0.3, Red +0.6)";
        Kept k2 = k;
        k.forget(id, set, false);
        ok &= set == Pos{-1, 0.9f} && ticks(menu()) == "..x-.-";
        k2.forget(id, set, true); // the set ones from launch arguments: not a measurement, so not on offer
        ok &= !k2.of(id) && ticks(entries(set, false, k2.of(id), false)) == "..-x.-";
        check("colour position's menu: a new result other than what is set is not ticked, what is set is; forgetting it leaves what is set and on offer", ok);
        set = kStandard;
        k.forget(id, set, false);
        ok = ticks(menu()) == "x.--.-";
        sure.cr = 1;
        k.ended(id, sure);
        pick(kEMeasured);
        print("measured as the preset, in use", menu());
        ok &= ticks(menu()) == ".xx-.-" && ticks(menu(false, true)) == "...-.-" && !k.of("decklink:two");
        set = {-0.25f, 0.75f};
        ok &= ticks(entries(set, false, nullptr, false)) == "..-x.-" && posOf("0") == kStandard && posOf("1") == kPreset && posOf(NULL) == kStandard;
        k.loaded("avf:two", {-0.9f, 1}); k.loaded("avf:three", kPreset);
        ok &= k.of("avf:two") && !k.of("avf:three");
        check("colour position's menu: a tick means these numbers are set (both, where measured and preset are the same), a failed build ticks neither, launch numbers have an entry, saved ones stay on offer", ok);
        const Pos launch{-0.25f, 0.75f}, mine{-1, 0.9f};
        check("colour position: a click on launch numbers that are set saves nothing, one on measured numbers, the standard or the preset does",
              !saves(launch, launch, nullptr) && !saves(launch, launch, &mine) && saves(mine, mine, &mine) && saves(mine, launch, &mine) && saves(kStandard, kStandard, nullptr) && saves(kPreset, kPreset, nullptr) && saves(kStandard, launch, nullptr));
        bool words = offerText(sure, kStandard, 0, false) == "measured: blue -1.0, red +1.0, picture > colour applies it" && offerText(sure, kPreset, 0, false) == "measured: blue -1.0, red +1.0, as it is set"
                     && offerText(sure, kStandard, 0, true).find("once passthrough is off") != std::string::npos;
        check("colour position's words: a result says whether it can be picked, waits for passthrough or is what is set", words);
        words = true;
        for (Pos p : {kStandard, kPreset}) {
            std::string dev = setText(p, 0), replay = setText(p, 1), told = setText(p, 2);
            words &= dev.find("replay") == std::string::npos && replay.find("not changed") != std::string::npos && replay.find("nothing is saved") != std::string::npos && told.find("not changed") == std::string::npos && told.find("not saved") != std::string::npos;
        }
        words &= offerText(sure, kStandard, 1, false) == "measured: blue -1.0, red +1.0, a replayed clip is not changed" && offerText(sure, kPreset, 1, false) == offerText(sure, kStandard, 1, false) && offerText(sure, kStandard, 2, false) == offerText(sure, kStandard, 0, false);
        printf("note picked on a replay: %s\n", setText({-1, 0.9f}, 1).c_str());
        check("colour position's words: on a replay a picked position says that the clip is not changed and nothing is saved, unless told to apply", words);
        size_t longest = 0;
        for (const char *w : {"the picture hardly changed", "too little coloured detail", "no place fits clearly best", "best place over 1.25 pixels off, too far to tell", "the pictures disagree", "too few different pictures", "it did not hold for long enough", "the signal changed, too little time without a break", "too little time with a picture", "the picture stopped", "no picture came"}) longest = std::max(longest, strlen("not sure: ") + strlen(w));
        for (int kind : {0, 1}) for (bool pass : {false, true}) longest = std::max(longest, offerText(sure, kStandard, kind, pass).size());
        check("colour position's words: no overlay text is longer than the one the overlay test lays out", longest <= strlen("not sure: not the same across the picture (the game's own shift?)"));
    }
    // the thread, on real buffers
    CVPixelBufferRef yv = NULL, nv = NULL, yv2 = NULL;
    CVPixelBufferCreate(NULL, 640, 360, kCVPixelFormatType_422YpCbCr8, NULL, &yv);
    CVPixelBufferCreate(NULL, 640, 360, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, NULL, &nv);
    CVPixelBufferCreate(NULL, 640, 480, kCVPixelFormatType_422YpCbCr8, NULL, &yv2);
    if (!yv || !nv || !yv2) { check("colour position, measured: test buffers", false); for (auto b : {yv, nv, yv2}) if (b) CFRelease(b); return bad; }
    // a frame that finds the lock taken is dropped (offer), so each is handed over again, as a source does
    auto until = [&](CVPixelBufferRef b, int why, const std::function<bool(const Result &)> &f) { bool ok = false; for (int i = 0; i < 800 && !(ok = f(now())); i++) { if (b) offer(b, why); usleep(5000); } return ok; };
    auto isIdle = [](const Result &r) { return r.state == kIdle; };
    start();
    bool idle = until(nv, 0, isIdle) && !running() && now().cb == 0 && now().why == "the source sends 4:2:0";
    for (int why : {1, 2, 4}) { start(); idle &= running() && now().state == kWorking; idle &= until(yv, why, isIdle) && !now().why.empty(); }
    check("colour position, measured: idle with the reason on 4:2:0, rgb and frames macos converted", idle);
    start();
    for (auto b : {yv, yv2}) { // grey ones: only that they get there
        CVPixelBufferLockBaseAddress(b, 0);
        memset(CVPixelBufferGetBaseAddress(b), 128, CVPixelBufferGetDataSize(b));
        CVPixelBufferUnlockBaseAddress(b, 0);
    }
    bool got1 = until(yv, 0, [](const Result &r) { return r.rows == kRows; });
    // a new size, the source's word and a second without frames: each begins again, with the rows of one look
    auto two = [](const Result &r) { return r.rows >= 2 * kRows; };
    auto begun = [](int n) { return [n](const Result &r) { return r.restarts == n && r.rows == kRows; }; };
    bool anew = until(yv, 0, two) && until(yv2, 0, begun(1)) && until(yv2, 0, two);
    signalChanged();
    anew &= until(yv2, 0, begun(2)) && until(yv2, 0, two);
    usleep(1200000);
    anew &= until(yv2, 0, begun(3)) && running();
    check("colour position, measured: on the capture path a new size, a changed signal and a second without frames each start it again", anew);
    { // the lock taken: the frame goes on at once
        std::atomic<bool> through{false};
        std::unique_lock<std::mutex> l(gLock);
        std::thread cap([&] { offer(yv2, 0); through = true; });
        for (int i = 0; i < 400 && !through; i++) usleep(5000);
        bool free = through;
        l.unlock();
        cap.join();
        check("colour position, measured: the capture thread never waits for the lock", free);
    }
    stop();
    gLimit = 0; // and the second on top
    start();
    bool none = until(NULL, 0, [](const Result &r) { return r.state == kNotSure && r.why == "no picture came"; }) && !running();
    start();
    none &= until(yv, 0, [](const Result &r) { return r.rows >= kRows; }) && until(NULL, 0, [](const Result &r) { return r.state == kNotSure && r.why == "the picture stopped"; }) && !running();
    gLimit = kGiveUp;
    stop();
    check("colour position, measured: with no picture, or none any more, it ends by itself and says so", none);
    check("colour position, measured: a 4:2:2 frame is read, stop ends the thread and forgets", got1 && !running() && !gThread && now().state == kNone);
    CFRelease(yv); CFRelease(nv); CFRelease(yv2);
    return bad;
}

}
