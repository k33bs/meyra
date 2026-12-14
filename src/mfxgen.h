// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
#pragma once
#import <CoreVideo/CoreVideo.h>

// the fourth frame generator (genModel 4): apple's metalfx frame interpolator on the gpu, fed with motion vectors the
// media engine measures between the two real frames (16x16 blocks, enlarged to one per pixel) and a flat depth.
// macos 26. it makes the middle only. it keeps a history: every call's older frame must be the call before's newer
// one. a pair that is not (the first, one after a gap) is primed first with the older frame twice and no motion
namespace mfxgen {

bool available();     // any thread: macos 26 and a gpu the interpolator supports
bool refused();       // any thread: a start or a run of failures refused it, model() falls back to apple's until retry()
const char *note();   // any thread: why it is not usable, "" when it is
void retry();         // any thread: forget a refusal (chosen again, or gone idle)
// generator thread only from here
bool start(int w, int h); // session, interpolator and textures for this size, then a check on a known motion: the
                          // made frame must be the middle (macos 26.x is untested). false: refused, note says why
void stop();
bool refuse(const char *why); // false, and model() gives apple's until retry()
// prev, cur, dst: 420v, w x h. y cb cr go through as they are, so range and matrix do not matter here.
// true: dst holds the middle. false: no frame, either failed (counted, ten in a row refuse it) or declined()
bool generate(CVPixelBufferRef prev, CVPixelBufferRef cur, CVPixelBufferRef dst);
bool declined();      // the last generate() was false because the interpolator handed back the newer real frame
                      // unchanged (a change of scene, a whip): no frame, and not a failure
void counts(long &pairs, long &primed, long &back); // any thread: since launch, pairs asked, of them primed first, handed back
int selfTest();       // --self-test: the known motion, gaps, a new size, stop and start again. prints, returns failures

}
