// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
#pragma once
#include <cstdint>
#include <string>
#include <vector>

// captured audio -> ring -> output device, held a set delay behind the arrival clock so it plays in step
// with the picture. the capture side never waits.
namespace audio {

bool start(unsigned ioFrames);   // output unit on the chosen device (setOutput), else on the default one
void stop();
bool running();
void reset();                    // new source: forget the ring and the arrival clock. only while no source pushes

// t: host time (seconds) at which the first sample of this packet was captured or arrived
// packetTime: the device's stream position in frames at 48 kHz, -1 if unknown (used to count lost audio)
void pushInt32(const int32_t *s, long frames, int channels, double t, int64_t packetTime); // decklink, hdmi channel order
void pushFloat(const float *s, long frames, int channels, double t);   // interleaved float
void lost();                     // no signal: packets until the next push are not continuous

// once a second: aim the delay at (video capture -> glass) + trim - output device latency, at least the floor + cushion
// (audio > ride out sound stalls, seconds; 0: off, as 0.7.0). autoCushion: automatic, the depth follows the stalls
// (audioout::autoRaise), cushion is then 0
void retarget(double videoDelay, double trim, bool mute, double cushion = 0, bool autoCushion = false);
void setMute(bool mute);
std::string statusLine();        // for the overlay
double autoDepth();              // ride out sound stalls > automatic: the seconds held over the floor now (the depth and one output
                                 // call), -1 until it runs

// audio > output, main thread. uid "" = automatic: the default output unit, which follows the system's choice
struct Output { std::string name, uid, transport; int channels = 0; double rate = 0; bool isDefault = false; };
std::vector<Output> outputs();   // every device that plays sound, as macos lists them now
void setOutput(const std::string &uid); // switches a running output at once, the source goes on
void follow();                   // once a second: onto the chosen device when it is there again, off it when it is gone
int outputState();               // 0 automatic, 1 on the chosen device, 2 chosen but not connected, 3 it would not start (the default
                                 // plays, tried again), 4 no output started after a switch (tried again), 5 neither the new
                                 // one nor the default started: the old one plays on (tried again)
std::string playing();           // the name of the device that plays now, "" when none
bool stalled();                  // case 4: nothing plays, follow() keeps trying
std::vector<std::string> outNames(); // the output devices played to this run, for the debug report's name rules
int outTest();                   // --audio-out-test: units set up on every output and taken down, never started
int selfTest();                  // --self-test: capture stalls on a made-up timeline, cushion off and on. no unit, nothing played
void setGain(float vol, bool mute);  // the app's own volume (0..1, a knob place) for the speakers, not recordings
void setInput(const std::string &input); // main thread: the input and how it was found ("usb3 digital audio, auto: same name"), "" if not known

struct Stats {
    int frames = 0, packets = 0, underruns = 0, overruns = 0, resyncs = 0, gaps = 0;
    double jitterMs = 0, delayMs = 0;
    double peakL = 0, peakR = 0; // pushed stereo, after the fold down
    double rawPeak = 0;          // any input channel before the fold down
    double outPeak = 0;          // what was sent to the output device (0 while muted)
    int late = 0;                // with a cushion: packets later than the old margin, ridden out unless an underrun says otherwise
    int picked = 0;              // automatic: pick-ups where the sound stopped, after a stall longer than the depth
    double depthMs = 0, targetMs = 0; // automatic: held now over the floor, and what it moves toward, both with the one output
                                      // call under the depth (as autoDepth). 0 when not automatic
};
Stats takeStats();

}
