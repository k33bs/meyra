// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
//
// colour position, measured: where a source's cb and cr samples really sit against its luma, from its raw 4:2:2
// (2vuy) frames. cpu only, nothing here knows the settings or the renderer, so a command line harness links it alone.
// nothing exists (no thread, no memory) until start()
#pragma once
#include <CoreVideo/CoreVideo.h>
#include <array>
#include <cstdint>
#include <map>
#include <string>
#include <vector>

namespace sitemeasure {

// offsets tried: -2 .. 2 luma pixels in quarter steps
constexpr int kOff = 17;
constexpr int kRows = 16;        // rows of one look, one at a random place in each sixteenth of the picture
constexpr double kEvery = 0.25;  // seconds between looks: 64 rows a second
constexpr double kGiveUp = 60;   // seconds without an answer: not sure. from the start, whatever comes in or does not

// one look at a frame: a few rows as sent, and a small grey picture to tell whether it is a new one
struct Look {
    int w = 0, h = 0;
    std::vector<uint8_t> rows;
    uint8_t sig[32 * 18] = {};
    double t = 0;                            // when, in seconds
    bool fresh = false;                      // the first of another signal (offer)
};
// copies them out of a 2vuy frame (62 kB at 1080p, 123 at 4k, on the caller's thread). seed: which rows
void take(const uint8_t *px, size_t stride, int w, int h, uint32_t seed, Look &l);

// what the fits of one channel explain at each offset, in each quarter of the picture's width
struct Sum { double e[4][kOff] = {}; int runs[4] = {}; };

enum State { kNone, kWorking, kSure, kNotSure, kIdle };
struct Result {
    State state = kNone;
    float cb = 0, cr = 0;                    // luma pixels, to a tenth: what is offered and applied. only when sure
    float at[2] = {}, quarter[2][4] = {};    // the peaks as measured: cb cr, and of each quarter, left to right
    float sharp[2] = {}, spread[2] = {};     // see sitemeasure.mm's limits
    int looks = 0, used[2] = {}, fits[2] = {}, rows = 0; // different pictures, those with enough colour (cb, cr), their fits, rows read
    int restarts = 0;                        // times the signal changed and it began again
    double secs = 0, cpuMs = 0;
    std::string why;                         // not sure, idle: the reason in plain words. working: what is missing
};

class Meter {
    std::vector<std::array<uint8_t, 32 * 18>> seen_; // the pictures so far
    std::vector<Sum> sums_[2];               // of each with enough colour, cb cr
    int rows_ = 0, held_ = 0;
    Result figures() const;
public:
    bool add(const Look &l);                 // false: a picture like one already taken in, not counted
    Result judge(double secs, bool over = false) const; // working, sure or not sure. secs: of frames so far. over: no more time
};
// the meter with its clock: looks in, verdict out. another size or a look marked fresh is another signal: both start
// over, or two signals would go into one result
class Run {
    Meter m_;
    int w_ = 0, h_ = 0, restarts_ = 0;
    double born_, first_ = 0, last_ = 0;
public:
    explicit Run(double born = 0) : born_(born) {} // when it was asked for: a signal that keeps changing does not put off the end. 0: with the first look
    Result look(const Look &l);
};
bool peak(const double *e, float &at, float &sharp); // false: at the end of the range, or nothing explained

// the running measurement. main thread, but offer()
void start();                                // begins (again)
void stop();                                 // ends it and forgets the result (Kept has it). waits for the thread
bool running();                              // one atomic read: does it want frames
void offer(CVPixelBufferRef pb, int why);    // capture thread, every frame while running. why: 0 the source's own 4:2:2,
                                             // else why not, as renderer::siteSrcOf (1 rgb converted here, 2 4:2:0, 4 macos converted)
void signalChanged();                        // any thread, at any time: what comes next is another signal
Result now();
std::string text(const Result &r);           // the overlay's words. empty: no row

// --- what the menu, the hints and the overlay say. pure, so the self-test sees every state
struct Pos { float cb = 0, cr = 0; bool operator==(const Pos &o) const { return cb == o.cb && cr == o.cr; } };
constexpr Pos kStandard{0, 0}, kPreset{-1, 1};
Pos posOf(const char *arg);                  // a menu command's value: 0 the standard, 1 the preset, else "cb cr"

// the measured numbers of each source, until the app quits: picking another position, a restart of the source, a new
// measurement or one that is not sure leaves them. a new sure one takes their place
class Kept {
    std::map<std::string, Pos> m_;
public:
    void ended(const std::string &id, const Result &r) { if (r.state == kSure) m_[id] = {r.cb, r.cr}; }
    void loaded(const std::string &id, Pos saved) { if (!(saved == kStandard) && !(saved == kPreset)) m_.insert({id, saved}); } // saved by an earlier run: only a measurement gives other numbers
    // an earlier measurement that is set comes in the place of the one forgotten. args: what is set is from launch arguments, not measured
    void forget(const std::string &id, Pos set, bool args) { m_.erase(id); if (!args) loaded(id, set); }
    const Pos *of(const std::string &id) const { auto i = m_.find(id); return i == m_.end() ? nullptr : &i->second; }
};

struct Entry { std::string title, cmd; bool show = true, on = false; };
enum { kEStandard, kEPreset, kEMeasured, kESet, kEMeasure, kEForget, kEntries };
// a tick on numbers: they are the ones set. failed: the shaders for a position could not be built, only the standard's holds
inline bool ticked(Pos p, Pos set, bool failed) { return p == set && (!failed || p == kStandard); }
// the colour menu's entries
std::array<Entry, kEntries> entries(Pos set, bool failed, const Pos *kept, bool working);

// does picking p change or save anything. launch numbers that are set do not: they are nobody's measurement, and saved they
// would come back as one (Kept::loaded)
inline bool saves(Pos p, Pos set, const Pos *kept) { return !(p == set) || p == kStandard || p == kPreset || (kept && p == *kept); }

// kind: as renderer::setSiteSource (0 a capture device, 1 a replay, which no position changes, 2 a replay told to)
std::string setText(Pos p, int kind);                              // after a position was picked
std::string offerText(const Result &r, Pos set, int kind, bool pass); // text() and what can be done with a sure result
int selfTest();                              // --self-test. prints, returns failures

}
