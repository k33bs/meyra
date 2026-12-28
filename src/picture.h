// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
#pragma once
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

// banding removal and clarity (settings banding, clarity: 0 off, 1 low, 2 medium, 3 high). experiments. on the picture
// after the upscaler, every frame that goes up, real or made. nothing is kept from one frame to the next, so the same
// picture in gives the same picture out. render thread only. nothing is built before the first call, and a fault in
// here leaves the picture as it came (src handed back, logged once), never the app unable to start
//
// order: judge -> upscaler or net -> bands -> look -> clarity -> sharpening. bands() hands on sixteen bits a channel: what is smoothed
// lies between two levels of eight. finish() is then the sharpening, and the one place it is brought to eight bits
namespace picture {
typedef void (^Mark)(MTLRenderPassDescriptor *); // called with each pass before it starts (stage times), may be nil
// finds the bands in the picture as it is before anything scales it. ahead: of a frame scaled before its turn, kept
// beside the current one until swapAhead(), called when that frame is shown
void judge(id<MTLCommandBuffer> cb, id<MTLTexture> src, int strength, bool ahead, Mark mark);
void swapAhead();
// takes them out of the picture that goes up (any size, any scaler). without a judge() before it: src
id<MTLTexture> bands(id<MTLCommandBuffer> cb, id<MTLTexture> src, int strength, Mark mark);
id<MTLTexture> clarity(id<MTLCommandBuffer> cb, id<MTLTexture> src, int strength, Mark mark);
// after bands(): src sharpened as fsOut does it (0: not) and brought to eight bits at w x h, dithered by its alpha: bands()
// writes there how much of a pixel it smoothed, clarity() hands it on, a look in between loses it (all is dithered then).
// a value that is a whole level comes out as it is
id<MTLTexture> finish(id<MTLCommandBuffer> cb, id<MTLTexture> src, size_t w, size_t h, float sharpen, Mark mark);
void dropBands(); // switched off: its textures go
void dropClarity();
bool failed(); // the shaders could not be built: both idle for the session
// sizes in pixels of a 1080 rows high picture, brightness in levels of 255. here for the self-test and the tuning
struct Band { float step, off; };     // the largest step taken for a band, the furthest a pixel is moved
struct Clear { float gain; };         // how much of the local contrast is added again
extern Band kBand[4];
extern Clear kClear[4];
extern float kClearEdge;              // the spread (0..1) in brightness around a pixel at which half the effect is left
extern float kClearFine, kClearFar;   // how far a pixel is from the small copy (0..1) to count half itself, how far from the average to gain half
int selfTest(NSString *shaderSource); // --self-test: on made-up pictures, against the last pass of shaderSource. prints, returns failures
}
