// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
#pragma once
#import <CoreVideo/CoreVideo.h>

// gendetail: while apple's interpolator works on the 1280x720 copies of a 1080p source (gensmall 1), the frame it
// makes is enlarged and the fine detail of the two real full size frames is moved into it along motion vectors from
// the media engine, where the two real frames agree along them. gentrust: a second field the other way, a side whose
// vector does not come back is not used. all on the generator thread (framegen.mm) unless said otherwise. no wait
// here is unbounded: the vectors at most waitMs, the gpu merge at most 3 ms, else the 720 frame goes up
namespace detail {

bool up(bool trust);         // the vector session(s), kernels and full size buffers are there; started here when not.
                             // false: refused on this mac (note says why) or a start failed
void stop();                 // with apple's session, and when gendetail is turned off
bool usable();               // any thread: not refused (the menu greys it otherwise)
const char *note();          // any thread: why it is refused, "" when not
// one pair. begin before apple's call: the vectors are asked for, and the work that needs no midpoint goes to the gpu
// the moment they come. false: these frames are not the sizes it works at, nothing was started
bool begin(CVPixelBufferRef smallPrev, CVPixelBufferRef smallCur, CVPixelBufferRef fullPrev, CVPixelBufferRef fullCur, bool trust);
// after apple's call: the full size frame, +1. waits at most waitMs more for the vectors. null: late or failed, the
// caller hands back the small midpoint as without gendetail
CVPixelBufferRef finish(CVPixelBufferRef smallMid, double waitMs);
void drop();                 // a begun pair that will not be finished (the apple call failed, the request went stale)
long skipped();              // any thread: pairs handed back small since launch (the overlay)

}
