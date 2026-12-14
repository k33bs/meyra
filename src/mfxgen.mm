// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
//
// genModel 4. the method (media engine vectors enlarged to one per pixel and a flat depth, handed to apple's metalfx
// frame interpolator, which keeps a history that wants every pair in order) follows metalgoose, see
// THIRD_PARTY_NOTICES.md. written for meyra from the sdk headers and measured here: the priming, the decline test and
// the checks are meyra's own
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <VideoToolbox/VideoToolbox.h>
#include "mfxgen.h"
#include "common.h"
#include <atomic>
#include <cmath>
#include <cstring>
#include <os/lock.h>
#include <string>
#include <vector>

namespace mfxgen {

// pack: 420v to rgba16f, y cb cr as they are in r g b (no matrix, no range: measured better than rgb, which clips
// what lies outside video range). unpack: back, one thread per chroma pixel. enlarge: the media engine's 16x16 block
// vectors (where a block of the newer frame sat in the older one, older minus newer, in pixels: what the interpolator
// wants at scale 1) bilinear to one per pixel; cov is the picture over what the blocks cover. still: no motion (the
// priming calls). same: on a grid every 8 px, how many samples of the made frame differ from the newer real one, and
// how many the two real frames differ in
static NSString *const kKernels = @R"M(
#include <metal_stdlib>
using namespace metal;
constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);
kernel void pack(texture2d<float> y [[texture(0)]], texture2d<float> c [[texture(1)]], texture2d<float, access::write> o [[texture(2)]], uint2 g [[thread_position_in_grid]]) {
    if (g.x >= o.get_width() || g.y >= o.get_height()) return;
    o.write(float4(y.read(g).r, c.read(g / 2).rg, 1), g);
}
kernel void unpack(texture2d<float> s [[texture(0)]], texture2d<float, access::write> y [[texture(1)]], texture2d<float, access::write> c [[texture(2)]], uint2 g [[thread_position_in_grid]]) {
    if (g.x >= c.get_width() || g.y >= c.get_height()) return;
    float2 cs = 0;
    for (uint i = 0; i < 4; i++) { uint2 q = g * 2 + uint2(i & 1, i >> 1); float3 v = s.read(q).rgb; y.write(float4(v.r), q); cs += v.gb; }
    c.write(float4(cs * 0.25, 0, 0), g);
}
kernel void enlarge(texture2d<float> f [[texture(0)]], texture2d<float, access::write> o [[texture(1)]], constant float2 &cov [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
    if (g.x >= o.get_width() || g.y >= o.get_height()) return;
    float2 v = f.sample(lin, (float2(g) + 0.5) / float2(o.get_width(), o.get_height()) * cov).rg;
    o.write(float4(all(isfinite(v)) ? v : float2(0), 0, 0), g);
}
kernel void still(texture2d<float, access::write> o [[texture(0)]], uint2 g [[thread_position_in_grid]]) {
    if (g.x < o.get_width() && g.y < o.get_height()) o.write(float4(0), g);
}
kernel void same(texture2d<float> made [[texture(0)]], texture2d<float> cur [[texture(1)]], texture2d<float> prev [[texture(2)]], device atomic_uint *n [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
    uint2 p = g * 8 + 4;
    if (p.x >= made.get_width() || p.y >= made.get_height()) return;
    float3 m = made.read(p).rgb, c = cur.read(p).rgb, q = prev.read(p).rgb;
    if (any(abs(m - c) > 0.25 / 255)) atomic_fetch_add_explicit(&n[0], 1, memory_order_relaxed);
    if (any(abs(q - c) > 0.5 / 255)) atomic_fetch_add_explicit(&n[1], 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&n[2], 1, memory_order_relaxed);
}
)M";

static const int kBlock = 16;         // the media engine's block: 4x4 gained 0.1 db for 25 ms more at 1080p
static const int kNewPrime = 2;       // calls a new interpolator hands back the newer frame for (measured): primed away
static const int kGapPrime = 1;       // after a gap one call of (older, older) brings the history in step (measured)
static const double kVecWaitMs = 8;   // the vectors took 2.1 ms at 1080p
static const double kGpuWaitMs = 20;  // the interpolator took 5, its slowest 10 to 34
static const double kPatientMs = 500; // start's check and the self-test: a cold or busy gpu is not a wrong result
static const int kFailMax = 10;       // failures in a row before it is refused and apple's takes over
static const int kResetPrime = 3;     // after a reset of an interpolator in use it hands back three calls (measured)
// handed back in a row. a whip gave runs of 4 to 8 pairs, real cuts come in twos (the test clips). a longer run is not
// the picture: at 15 the history is reset and primed again, at 30 (about a second of pairs) it is refused and
// apple's takes over, the motion line says why. "in a row" also in time: more than half a second since the last one
// starts the run again (menu pages or slides flipped on a still screen hand back one by one, nothing made between)
static const int kBackReprime = 15;
static const int kBackMax = 30;
static const double kBackGap = 0.5;
static const uint32_t kMaxPixels = 2560 * 1440; // 10.4 ms a pair there; 4k took 14 median, 23 at worst, against
                                                // the 20 ms cut and the schedule's 15
static const double kCheckDb = 30;    // start's check: the made frame this close to the true middle (measured ~45)

static struct {
    id<MTLDevice> dev;
    id<MTLCommandQueue> q;
    CVMetalTextureCacheRef cache = NULL;
    id<MTLComputePipelineState> pack, unpack, enlarge, still, same;
    id fi;                              // id<MTLFXFrameInterpolator>, macos 26
    id<MTLTexture> rgb[2], mv, depth, out, field;
    CFTypeRef me = NULL;                // VTMotionEstimationSessionRef, macos 26
    int w = 0, h = 0, cur = 0, fails = 0;
    bool up = false, fresh = false;     // fresh: a new interpolator, nothing fed yet
    bool reprime = false;               // its history reset and primed again on the next pair (a long run handed back)
    int backRun = 0;                    // pairs handed back in a row
    double backAt = 0;                  // when the last one was
    CVPixelBufferRef last = NULL;       // the last call's newer frame, +1: the history follows it
} gS;

static std::atomic<bool> gRefused{false};
static os_unfair_lock gWhyLock = OS_UNFAIR_LOCK_INIT;
static std::string gWhy;
static bool gDeclined, gPatient;
static bool gTestReset; // tests: the next pair unprimed and with its history reset, which hands back the newer frame
static bool gTestStuck; // tests: every pair so, as an interpolator stuck in handing back
static double gTestClock = -1; // tests: the time the hand-back run sees, in place of the clock
static std::atomic<long> gPairs{0}, gPrimed{0}, gBack{0};
static std::atomic<int> gAvail{-1};

// the media engine's answer comes on its own thread. one for a pair no longer waited for (ticket) is dropped
static os_unfair_lock gVecLock = OS_UNFAIR_LOCK_INIT;
static uint64_t gTicket;
static bool gVecOk;
static float gCov[2];
static dispatch_semaphore_t gVecSem;

bool available() {
    int a = gAvail;
    if (a < 0) {
        a = 0;
        if (@available(macOS 26.0, *)) {
            id<MTLDevice> d = MTLCreateSystemDefaultDevice();
            a = d && [MTLFXFrameInterpolatorDescriptor supportsDevice:d] ? 1 : 0;
        }
        gAvail = a;
    }
    return a == 1;
}
bool refused() { return gRefused; }
void retry() { gRefused = false; }
bool declined() { return gDeclined; }
const char *note() {
    static thread_local char text[200];
    if (!available()) {
        if (@available(macOS 26.0, *)) return "metalfx generator: this gpu has no metalfx frame interpolation";
        return "metalfx generator: needs macos 26";
    }
    if (!gRefused) return "";
    os_unfair_lock_lock(&gWhyLock);
    snprintf(text, sizeof text, "metalfx generator not usable: %s", gWhy.c_str());
    os_unfair_lock_unlock(&gWhyLock);
    return text;
}

static void forget() { if (gS.last) CFRelease(gS.last); gS.last = NULL; }

void stop() {
    os_unfair_lock_lock(&gVecLock); ++gTicket; os_unfair_lock_unlock(&gVecLock); // an answer still coming is dropped
    if (@available(macOS 26.0, *)) {
        if (gS.me) { VTMotionEstimationSessionInvalidate((VTMotionEstimationSessionRef)gS.me); CFRelease(gS.me); gS.me = NULL; }
    }
    forget();
    gS.fi = nil; gS.rgb[0] = gS.rgb[1] = gS.mv = gS.depth = gS.out = gS.field = nil;
    if (gS.cache) CVMetalTextureCacheFlush(gS.cache, 0);
    gS.up = false; gS.w = gS.h = 0; gS.fails = 0; gS.backRun = 0; gS.reprime = false;
}

bool refuse(const char *why) {
    os_unfair_lock_lock(&gWhyLock);
    gWhy = why;
    os_unfair_lock_unlock(&gWhyLock);
    gRefused = true;
    logLine("metalfx generator refused: %s", why);
    stop();
    return false;
}

static const char *setup() {
    if (gS.cache) return nullptr;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) return "no metal device";
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kKernels options:nil error:&err];
    if (!lib) { logLine("metalfx generator: %s", err.localizedDescription.UTF8String ?: "?"); return "its shaders did not compile"; }
    auto ps = [&](NSString *n) -> id<MTLComputePipelineState> {
        id<MTLFunction> f = [lib newFunctionWithName:n];
        return f ? [dev newComputePipelineStateWithFunction:f error:nil] : nil;
    };
    id<MTLComputePipelineState> a = ps(@"pack"), b = ps(@"unpack"), c = ps(@"enlarge"), d = ps(@"still"), e = ps(@"same");
    if (!a || !b || !c || !d || !e) return "a kernel could not be set up";
    id<MTLCommandQueue> q = [dev newCommandQueue];
    CVMetalTextureCacheRef cache = NULL;
    if (!q || CVMetalTextureCacheCreate(NULL, NULL, dev, NULL, &cache) != kCVReturnSuccess || !cache) return "no texture cache";
    gS.dev = dev; gS.q = q; gS.pack = a; gS.unpack = b; gS.enlarge = c; gS.still = d; gS.same = e;
    gS.cache = cache;
    gVecSem = dispatch_semaphore_create(0);
    return nullptr;
}

static id<MTLTexture> image(MTLPixelFormat f, int w, int h, MTLTextureUsage u, MTLStorageMode m = MTLStorageModePrivate) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    d.usage = u | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    d.storageMode = m;
    return [gS.dev newTextureWithDescriptor:d];
}
static id<MTLTexture> plane(CVPixelBufferRef pb, int i, std::vector<CFTypeRef> &hold) {
    CVMetalTextureRef r = NULL;
    CVMetalTextureCacheCreateTextureFromImage(NULL, gS.cache, pb, NULL, i ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm, CVPixelBufferGetWidthOfPlane(pb, i),
                                              CVPixelBufferGetHeightOfPlane(pb, i), i, &r);
    if (!r) return nil;
    hold.push_back(r);
    return CVMetalTextureGetTexture(r);
}
static void grid(id<MTLComputeCommandEncoder> e, id<MTLComputePipelineState> p, int w, int h) {
    [e setComputePipelineState:p];
    [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
}
static bool sized(CVPixelBufferRef p) {
    OSType f = p ? CVPixelBufferGetPixelFormatType(p) : 0;
    return (f == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || f == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) && (int)CVPixelBufferGetWidth(p) == gS.w
        && (int)CVPixelBufferGetHeight(p) == gS.h;
}
// what a command buffer holds (texture views, buffers) goes when the gpu is through with it; done is signalled then
static void track(id<MTLCommandBuffer> cb, std::vector<CFTypeRef> hold, dispatch_semaphore_t done) {
    [cb addCompletedHandler:^(id<MTLCommandBuffer>) {
        for (CFTypeRef r : hold) CFRelease(r);
        if (done) dispatch_semaphore_signal(done);
    }];
}

// one call of the interpolator: the newer frame in rgb[cur], the older one in the other
API_AVAILABLE(macos(26.0))
static void call(id<MTLCommandBuffer> cb, bool reset) {
    id<MTLFXFrameInterpolator> fi = gS.fi;
    fi.colorTexture = gS.rgb[gS.cur]; fi.prevColorTexture = gS.rgb[gS.cur ^ 1];
    fi.motionTexture = gS.mv; fi.depthTexture = gS.depth; fi.outputTexture = gS.out;
    fi.motionVectorScaleX = 1; fi.motionVectorScaleY = 1;
    // no effect measured with a flat depth and no matrices; set to plain values
    fi.deltaTime = 1.0f / 30; fi.nearPlane = 0.1f; fi.farPlane = 1000; fi.fieldOfView = 60; fi.aspectRatio = (float)gS.w / gS.h;
    fi.jitterOffsetX = 0; fi.jitterOffsetY = 0; fi.depthReversed = YES;
    fi.shouldResetHistory = reset;
    [fi encodeToCommandBuffer:cb];
}

// the edge guard (genEdgeGuard, on). where a pan brings new picture in at an edge, a block's match lies outside the
// older frame and the media engine answers with about 0 or the wrong way (measured: -24 to -98 px true, 0 to +184
// given), out to 1..2.3x the motion plus a block from the edge: the interpolator tears there. left and right only:
// per row of blocks, walking from kEdgeDepth blocks in out to the edge, a vector is carried along: it starts as that
// block's, and every block outside the zone hands on its own. a block in the zone takes the carried one: its near side
// within kEdgeReach x the carried motion + kEdgeMargin of the edge it comes in at, the carried motion inward at least
// kEdgeSlow and finite. so where the zone is shorter than kEdgeDepth the vector comes from the first block in front of
// it. a block still between the two real frames (kEdgeStill of a quarter of its pixels, every second one each way,
// within 2) keeps its own and the carry goes past it: a hud at the edge. top and bottom the same
// gained 0.2 db there but pulled a top corner hud down into the picture on a fast diagonal pan, so they are left be.
// still and slow scenes are left alone: only a carried vector pointing out of the picture is ever written.
// field: fw x fh, x y per block, older minus newer in px. ya, yb: older and newer luma, w x h. returns blocks taken
static const int kEdgeDepth = 12;      // 16 and a deeper median were no better
static const float kEdgeReach = 2;     // 2.5 and 3 the same within 0.05 db
static const float kEdgeMargin = 16;   // px
static const float kEdgeStill = 0.3f;  // without it the hud box lost 0.4 db, with it 0.2
static const float kEdgeSlow = 4;      // px a pair, the carried motion. 6 lost all of a 5 px pan's gain (1.8 db) and 2.6 on a slow turn
static int edgeGuard(float *f, int fw, int fh, int w, int h, const uint8_t *ya, size_t ra, const uint8_t *yb, size_t rb) {
    int n = 0;
    auto still = [&](int bx, int by) {
        int k = 0, all = 0;
        for (int y = by * kBlock; y < std::min(by * kBlock + kBlock, h); y += 2)
            for (int x = bx * kBlock; x < std::min(bx * kBlock + kBlock, w); x += 2) { k += abs((int)ya[y * ra + x] - (int)yb[y * rb + x]) <= 2; all++; }
        return all && k >= kEdgeStill * all;
    };
    int d = std::min(kEdgeDepth, fw / 2 - 1);
    if (d < 1) return 0;
    for (int y = 0; y < fh; y++) for (bool left : {true, false}) {
        float *row = f + 2 * y * fw, t[2] = {row[2 * (left ? d : fw - 1 - d)], row[2 * (left ? d : fw - 1 - d) + 1]};
        for (int s = d - 1; s >= 0; s--) {
            int j = left ? s : fw - 1 - s;
            float *v = row + 2 * j, in = left ? -t[0] : t[0]; // how fast it comes in at this edge
            int gap = left ? kBlock * j : w - std::min(kBlock * (j + 1), w);
            if (std::isfinite(in) && std::isfinite(t[1]) && in >= kEdgeSlow && gap < kEdgeReach * in + kEdgeMargin) { // inf: never carried
                if (!still(j, y)) { v[0] = t[0]; v[1] = t[1]; n++; }
            } else { t[0] = v[0]; t[1] = v[1]; }
        }
    }
    return n;
}
static CVPixelBufferRef gEdgePrev, gEdgeCur; // the pair the ticket is for, under gVecLock: run waits there before it returns

API_AVAILABLE(macos(26.0))
static void answer(uint64_t ticket, OSStatus st, CVPixelBufferRef mv) {
    os_unfair_lock_lock(&gVecLock);
    if (ticket != gTicket) { os_unfair_lock_unlock(&gVecLock); return; }
    bool ok = !st && mv && CVPixelBufferGetPixelFormatType(mv) == kCVPixelFormatType_TwoComponent16Half;
    if (ok) {
        int w = (int)CVPixelBufferGetWidth(mv), h = (int)CVPixelBufferGetHeight(mv);
        // the cpu writes the field here while a late pair's gpu work may still read it: only that dropped frame can see it
        if (!gS.field || (int)gS.field.width != w || (int)gS.field.height != h) gS.field = image(MTLPixelFormatRG16Float, w, h, MTLTextureUsageShaderRead, MTLStorageModeShared);
        ok = gS.field != nil && w > 0 && h > 0;
        if (ok) {
            CVPixelBufferLockBaseAddress(mv, kCVPixelBufferLock_ReadOnly);
            const uint8_t *src = (const uint8_t *)CVPixelBufferGetBaseAddress(mv);
            size_t row = CVPixelBufferGetBytesPerRow(mv);
            std::vector<__fp16> g;
            if (gSet.genEdgeGuard && gEdgePrev && gEdgeCur) {
                std::vector<float> f((size_t)w * h * 2);
                for (int y = 0; y < h; y++) for (int x = 0; x < 2 * w; x++) f[(size_t)y * 2 * w + x] = ((const __fp16 *)(src + y * row))[x];
                CVPixelBufferLockBaseAddress(gEdgePrev, kCVPixelBufferLock_ReadOnly); CVPixelBufferLockBaseAddress(gEdgeCur, kCVPixelBufferLock_ReadOnly);
                int n = edgeGuard(f.data(), w, h, gS.w, gS.h, (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(gEdgePrev, 0), CVPixelBufferGetBytesPerRowOfPlane(gEdgePrev, 0),
                                  (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(gEdgeCur, 0), CVPixelBufferGetBytesPerRowOfPlane(gEdgeCur, 0));
                CVPixelBufferUnlockBaseAddress(gEdgePrev, kCVPixelBufferLock_ReadOnly); CVPixelBufferUnlockBaseAddress(gEdgeCur, kCVPixelBufferLock_ReadOnly);
                if (n) { g.assign(f.begin(), f.end()); src = (const uint8_t *)g.data(); row = (size_t)w * 2 * sizeof(__fp16); } // none taken: as it came
            }
            [gS.field replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:src bytesPerRow:row];
            CVPixelBufferUnlockBaseAddress(mv, kCVPixelBufferLock_ReadOnly);
            gCov[0] = (float)gS.w / (w * kBlock); gCov[1] = (float)gS.h / (h * kBlock);
        }
    }
    gVecOk = ok;
    os_unfair_lock_unlock(&gVecLock);
    dispatch_semaphore_signal(gVecSem);
}

// a failure: counted, ten in a row refuse it (apple's takes over, the note says why). the history is no longer known
static bool fail(const char *why) {
    forget();
    if (gS.fails == 0) logLine("metalfx generator: a frame failed, %s", why);
    if (++gS.fails >= kFailMax) {
        char t[160];
        snprintf(t, sizeof t, "%d frames in a row failed (%s)", kFailMax, why);
        return refuse(t);
    }
    return false;
}

API_AVAILABLE(macos(26.0))
static bool run(CVPixelBufferRef prev, CVPixelBufferRef cur, CVPixelBufferRef dst) {
    gDeclined = false;
    if (!gS.up || !sized(prev) || !sized(cur) || !sized(dst)) return false;
    bool reset = gTestReset || gTestStuck, gap = (gS.fresh || gS.reprime || gS.last != prev) && !reset;
    gTestReset = false;
    gPairs++;
    if (gap) gPrimed++;
    // the vectors on the media engine while the gpu converts the colour
    while (dispatch_semaphore_wait(gVecSem, DISPATCH_TIME_NOW) == 0) {}
    os_unfair_lock_lock(&gVecLock);
    uint64_t t = ++gTicket;
    gVecOk = false;
    gEdgePrev = prev; gEdgeCur = cur;
    os_unfair_lock_unlock(&gVecLock);
    struct Gone { ~Gone() { os_unfair_lock_lock(&gVecLock); gEdgePrev = gEdgeCur = NULL; os_unfair_lock_unlock(&gVecLock); } } gone; // any way out: a late answer leaves them be
    OSStatus e = VTMotionEstimationSessionEstimateMotionVectors((VTMotionEstimationSessionRef)gS.me, prev, cur, 0, NULL,
                                                               ^(OSStatus st, VTMotionEstimationInfoFlags, CFDictionaryRef, CVPixelBufferRef mv) { answer(t, st, mv); });
    if (e) return fail("the media engine took no pair");
    std::vector<CFTypeRef> hold;
    id<MTLTexture> py = plane(prev, 0, hold), pc = plane(prev, 1, hold), cy = plane(cur, 0, hold), cc = plane(cur, 1, hold);
    id<MTLTexture> dy = plane(dst, 0, hold), dc = plane(dst, 1, hold);
    if (!py || !pc || !cy || !cc || !dy || !dc) { for (CFTypeRef r : hold) CFRelease(r); return fail("no texture for a frame"); }
    for (CVPixelBufferRef p : {prev, cur, dst}) hold.push_back(CFRetain(p));
    auto pack = [&](id<MTLCommandBuffer> cb, id<MTLTexture> y, id<MTLTexture> c, id<MTLTexture> o) {
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
        [en setTexture:y atIndex:0]; [en setTexture:c atIndex:1]; [en setTexture:o atIndex:2];
        grid(en, gS.pack, gS.w, gS.h);
        [en endEncoding];
    };
    id<MTLCommandBuffer> cb1 = [gS.q commandBuffer];
    if (gap) { // primed: the older frame twice and no motion, so it becomes the history. a new interpolator takes two
        int n = gS.fresh ? kNewPrime : gS.reprime ? kResetPrime : kGapPrime;
        for (int i = 0; i < n; i++) {
            gS.cur ^= 1;
            pack(cb1, py, pc, gS.rgb[gS.cur]);
            if (i == 0) pack(cb1, py, pc, gS.rgb[gS.cur ^ 1]);
            id<MTLComputeCommandEncoder> en = [cb1 computeCommandEncoder];
            [en setTexture:gS.mv atIndex:0];
            grid(en, gS.still, gS.w, gS.h);
            [en endEncoding];
            call(cb1, (gS.fresh || gS.reprime) && i == 0);
        }
        gS.fresh = gS.reprime = false;
    }
    gS.cur ^= 1;
    pack(cb1, cy, cc, gS.rgb[gS.cur]);
    for (CFTypeRef r : hold) CFRetain(r); // cb1 holds its own, the rest go with cb2 or now
    track(cb1, hold, nil);
    [cb1 commit];
    forget(); // from here the history is cur's, if this call gets to the gpu; on any failure below it is unknown
    double w0 = nowSec();
    double vecWait = gPatient ? kPatientMs : kVecWaitMs;
    dispatch_semaphore_wait(gVecSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(vecWait * 1e6)));
    os_unfair_lock_lock(&gVecLock);
    bool vec = gVecOk && t == gTicket;
    ++gTicket; // later is too late
    float cov[2] = {gCov[0], gCov[1]};
    os_unfair_lock_unlock(&gVecLock);
    auto letGo = [&] { for (CFTypeRef r : hold) CFRelease(r); };
    if (!vec) {
        letGo();
        return fail(nowSec() - w0 >= vecWait / 1000 ? "the motion vectors came late" : "no motion vectors");
    }
    id<MTLBuffer> n = [gS.dev newBufferWithLength:3 * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    if (!n) { letGo(); return fail("no buffer"); }
    memset(n.contents, 0, 3 * sizeof(uint32_t));
    id<MTLCommandBuffer> cb2 = [gS.q commandBuffer];
    id<MTLComputeCommandEncoder> en = [cb2 computeCommandEncoder];
    [en setTexture:gS.field atIndex:0]; [en setTexture:gS.mv atIndex:1]; [en setBytes:cov length:sizeof cov atIndex:0];
    grid(en, gS.enlarge, gS.w, gS.h);
    [en endEncoding];
    call(cb2, reset);
    en = [cb2 computeCommandEncoder];
    [en setTexture:gS.out atIndex:0]; [en setTexture:dy atIndex:1]; [en setTexture:dc atIndex:2];
    grid(en, gS.unpack, gS.w / 2, gS.h / 2);
    [en setTexture:gS.out atIndex:0]; [en setTexture:gS.rgb[gS.cur] atIndex:1]; [en setTexture:gS.rgb[gS.cur ^ 1] atIndex:2]; [en setBuffer:n offset:0 atIndex:0];
    grid(en, gS.same, (gS.w + 7) / 8, (gS.h + 7) / 8);
    [en endEncoding];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    track(cb2, hold, done); // dst and the frames stay held until the gpu is through, also when it is late
    [cb2 commit];
    long late = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((gPatient ? kPatientMs : kGpuWaitMs) * 1e6)));
    if (late) return fail("the gpu did not finish in time");
    if (cb2.status != MTLCommandBufferStatusCompleted || cb1.status != MTLCommandBufferStatusCompleted) return fail("the interpolator failed on the gpu");
    gS.last = (CVPixelBufferRef)CFRetain(cur);
    gS.fails = 0;
    const uint32_t *k = (const uint32_t *)n.contents;
    // handed back unchanged although the two real frames differ (a change of scene, a whip): no made frame
    if (k[0] == 0 && k[1] * 100 >= k[2]) {
        gDeclined = true;
        gBack++;
        double now = gTestClock >= 0 ? gTestClock : nowSec();
        if (now - gS.backAt > kBackGap) gS.backRun = 0;
        gS.backAt = now;
        if (++gS.backRun == kBackReprime) { gS.reprime = true; logLine("metalfx generator: %d pairs in a row handed back, history reset", kBackReprime); }
        if (gS.backRun >= kBackMax) { char t[80]; snprintf(t, sizeof t, "it handed back the real frame %d pairs in a row", kBackMax); refuse(t); }
        return false;
    }
    gS.backRun = 0;
    return true;
}

void counts(long &pairs, long &primed, long &back) { pairs = gPairs; primed = gPrimed; back = gBack; }

bool generate(CVPixelBufferRef prev, CVPixelBufferRef cur, CVPixelBufferRef dst) {
    if (@available(macOS 26.0, *)) { @autoreleasepool { return run(prev, cur, dst); } }
    return false;
}

// a test picture: smooth noise and a slow wave, moved by (dx, dy) whole pixels (chroma by half of it). evaluated,
// not shifted, so no edge repeats
static float pattern(float x, float y, uint32_t seed) {
    float gx = x / 12, gy = y / 12, fx = gx - floorf(gx), fy = gy - floorf(gy);
    int ix = (int)floorf(gx), iy = (int)floorf(gy);
    auto h = [&](int a, int b) { uint32_t v = (uint32_t)a * 374761393u + (uint32_t)b * 668265263u + seed * 2246822519u; v = (v ^ (v >> 13)) * 1274126177u; return (float)((v ^ (v >> 16)) & 255) / 255; };
    fx = fx * fx * (3 - 2 * fx); fy = fy * fy * (3 - 2 * fy);
    float n = (h(ix, iy) * (1 - fx) + h(ix + 1, iy) * fx) * (1 - fy) + (h(ix, iy + 1) * (1 - fx) + h(ix + 1, iy + 1) * fx) * fy;
    return n + 0.15f * sinf(x * 0.05f + y * 0.031f);
}
static CVPixelBufferRef picture(int w, int h, int dx, int dy, uint32_t seed) {
    NSDictionary *a = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), (id)kCVPixelBufferWidthKey: @(w),
                        (id)kCVPixelBufferHeightKey: @(h), (id)kCVPixelBufferIOSurfacePropertiesKey: @{}, (id)kCVPixelBufferMetalCompatibilityKey: @YES};
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, (__bridge CFDictionaryRef)a, &pb) != kCVReturnSuccess) return NULL;
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0), *c = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    size_t yr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), cr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    for (int r = 0; r < h; r++) for (int x = 0; x < w; x++) y[r * yr + x] = (uint8_t)fminf(fmaxf(30 + 180 * pattern(x - dx, r - dy, seed), 16), 235);
    for (int r = 0; r < h / 2; r++) for (int x = 0; x < w / 2; x++) {
        float fx = 2 * x + 0.5f - dx, fy = 2 * r + 0.5f - dy;
        c[r * cr + 2 * x] = (uint8_t)(98 + 60 * pattern(fx, fy, seed + 1));
        c[r * cr + 2 * x + 1] = (uint8_t)(98 + 60 * pattern(fx, fy, seed + 2));
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    return pb;
}
// luma psnr away from the edges (what slid in from outside is not known to either frame)
static double psnr(CVPixelBufferRef a, CVPixelBufferRef b) {
    CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly); CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    const uint8_t *pa = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(a, 0), *pb = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b, 0);
    size_t ra = CVPixelBufferGetBytesPerRowOfPlane(a, 0), rb = CVPixelBufferGetBytesPerRowOfPlane(b, 0);
    int w = (int)CVPixelBufferGetWidth(a), h = (int)CVPixelBufferGetHeight(a);
    double se = 0; long n = 0;
    for (int r = 32; r < h - 32; r++) for (int x = 32; x < w - 32; x++) { double d = (double)pa[r * ra + x] - pb[r * rb + x]; se += d * d; n++; }
    CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly); CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    return se <= 1e-9 * n ? 99 : 10 * log10(255.0 * 255 * n / se);
}
// one pair of the test motion, k to k + 1 (8, 4 px a step): made, and how close to the true middle and to the newer
// frame. the history follows buffers, not content: a pair that goes on from the last one gets its newer frame as the
// older one. older: another picture for the older frame (a change of scene)
struct Probe { bool made, declined; double mid, cur; };
static CVPixelBufferRef gProbeLast;
static int gProbeK = -9;
static Probe probe(int k, int w, int h, uint32_t older = 0) {
    const uint32_t seed = 7;
    bool on = !older && gProbeLast && gProbeK == k - 1 && gS.last == gProbeLast;
    CVPixelBufferRef a = on ? (CVPixelBufferRef)CFRetain(gProbeLast) : picture(w, h, 8 * k, 4 * k, older ?: seed);
    CVPixelBufferRef b = picture(w, h, 8 * k + 8, 4 * k + 4, seed), m = picture(w, h, 8 * k + 4, 4 * k + 2, seed), d = picture(w, h, 0, 0, seed);
    Probe p = {false, false, 0, 0};
    if (a && b && m && d) {
        p.made = generate(a, b, d);
        p.declined = declined();
        p.mid = psnr(d, m); p.cur = psnr(d, b);
        if (gProbeLast) CFRelease(gProbeLast);
        gProbeLast = (CVPixelBufferRef)CFRetain(b); gProbeK = k;
    }
    for (CVPixelBufferRef x : {a, b, m, d}) if (x) CFRelease(x);
    return p;
}
bool start(int w, int h) {
    stop();
    if (!available()) return refuse("not on this mac: needs macos 26 and metalfx frame interpolation");
    if (w < 64 || h < 64 || w % 2 || h % 2 || (uint32_t)w * h > kMaxPixels) {
        char why[96];
        snprintf(why, sizeof why, (uint32_t)w * h > kMaxPixels ? "too slow above 2560x1440 (%dx%d)" : "picture size %dx%d", w, h);
        return refuse(why);
    }
    if (@available(macOS 26.0, *)) {
        @autoreleasepool {
            if (const char *why = setup()) return refuse(why);
            VTMotionEstimationSessionRef s = NULL;
            NSDictionary *o = @{(id)kVTMotionEstimationSessionCreationOption_UseMultiPassSearch: @YES, (id)kVTMotionEstimationSessionCreationOption_MotionVectorSize: @(kBlock)};
            OSStatus e = VTMotionEstimationSessionCreate(NULL, (__bridge CFDictionaryRef)o, w, h, &s);
            if (e || !s) { char t[96]; snprintf(t, sizeof t, "the media engine gives no motion vectors at %dx%d (%d)", w, h, (int)e); return refuse(t); }
            gS.me = s;
            id<MTLFXFrameInterpolator> fi = nil;
            @try {
                MTLFXFrameInterpolatorDescriptor *d = [MTLFXFrameInterpolatorDescriptor new];
                d.colorTextureFormat = MTLPixelFormatRGBA16Float; d.outputTextureFormat = MTLPixelFormatRGBA16Float;
                d.motionTextureFormat = MTLPixelFormatRG16Float; d.depthTextureFormat = MTLPixelFormatR32Float;
                d.inputWidth = w; d.inputHeight = h; d.outputWidth = w; d.outputHeight = h;
                fi = [d newFrameInterpolatorWithDevice:gS.dev];
            } @catch (NSException *x) { logLine("metalfx generator: %s", x.reason.UTF8String ?: "?"); }
            if (!fi) { char t[96]; snprintf(t, sizeof t, "the interpolator refused %dx%d", w, h); return refuse(t); }
            gS.fi = fi; gS.w = w; gS.h = h;
            gS.rgb[0] = image(MTLPixelFormatRGBA16Float, w, h, fi.colorTextureUsage);
            gS.rgb[1] = image(MTLPixelFormatRGBA16Float, w, h, fi.colorTextureUsage);
            gS.mv = image(MTLPixelFormatRG16Float, w, h, fi.motionTextureUsage);
            gS.depth = image(MTLPixelFormatR32Float, w, h, fi.depthTextureUsage);
            gS.out = image(MTLPixelFormatRGBA16Float, w, h, fi.outputTextureUsage);
            if (!gS.rgb[0] || !gS.rgb[1] || !gS.mv || !gS.depth || !gS.out) return refuse("out of gpu memory");
            id<MTLCommandBuffer> cb = [gS.q commandBuffer]; // the flat depth, once
            id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
            [en setTexture:gS.depth atIndex:0];
            grid(en, gS.still, w, h);
            [en endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            gS.up = true; gS.fresh = true; gS.cur = 0; gS.fails = 0;
            // the check: a known motion must come out as its middle. what this mac does is measured, other macos
            // versions are not: a different warm-up, refusal or a frame that is not the middle refuses it here
            bool was = gPatient;
            gPatient = true;
            Probe p = probe(0, w, h);
            gPatient = was;
            if (gProbeLast) CFRelease(gProbeLast); // the test frame is not kept
            gProbeLast = NULL;
            gS.fails = 0;
            if (!gS.up) return false; // refused inside
            if (!p.made || p.mid < kCheckDb || p.mid < p.cur + 6) {
                char t[120]; snprintf(t, sizeof t, "its first frame was not the middle (%s, %.1f db to the middle, %.1f to the newer frame)", p.declined ? "handed back" : p.made ? "made" : "failed", p.mid, p.cur);
                return refuse(t);
            }
            logLine("metalfx generator: ready for %dx%d, check %.1f db", w, h, p.mid);
        }
        return true;
    }
    return false;
}

int selfTest() {
    int bad = 0;
    auto check = [&](const char *what, bool ok) { printf("%s %s\n", ok ? "ok  " : "FAIL", what); bad += !ok; };
    { // the edge guard on made-up fields, 640x368 (40x23 blocks): a pan of 40 px a pair to the right, the picture
      // coming in at the left, where the media engine's answer is wrong in the first three columns
        const int W = 640, H = 368, fw = W / kBlock, fh = H / kBlock;
        std::vector<uint8_t> ya(W * H, 0), yb(W * H, 100);
        auto pan = [&] { std::vector<float> f(fw * fh * 2, 0); for (int i = 0; i < fw * fh; i++) f[2 * i] = (i % fw) < 3 ? (i % 2 ? 0 : 120) : -40; return f; };
        auto vx = [&](const std::vector<float> &f, int x, int y) { return f[2 * (y * fw + x)]; };
        std::vector<float> f = pan(), was = f;
        int n = edgeGuard(f.data(), fw, fh, W, H, ya.data(), W, yb.data(), W);
        bool edge = true, rest = true;
        for (int y = 0; y < fh; y++) for (int x = 0; x < fw; x++) {
            if (x < 3) edge &= vx(f, x, y) == -40 && f[2 * (y * fw + x) + 1] == 0;
            else rest &= vx(f, x, y) == vx(was, x, y); // the inside and the right, where the picture leaves, as they were
        }
        check("metalfx generator: edge guard, the wrong vectors where a pan comes in take the motion from further in", n > 0 && edge && rest);
        for (int y = 0; y < fh; y++) for (int x = 0; x < fw; x++) f[2 * (y * fw + x)] = -vx(was, fw - 1 - x, y); // mirrored: coming in at the right
        edgeGuard(f.data(), fw, fh, W, H, ya.data(), W, yb.data(), W);
        edge = rest = true;
        for (int y = 0; y < fh; y++) for (int x = 0; x < fw; x++) {
            if (x >= fw - 3) edge &= vx(f, x, y) == 40;
            else rest &= vx(f, x, y) == -vx(was, fw - 1 - x, y);
        }
        check("metalfx generator: edge guard, the same at the right edge", edge && rest);
        std::vector<float> z(fw * fh * 2, 0);
        n = edgeGuard(z.data(), fw, fh, W, H, ya.data(), W, yb.data(), W);
        check("metalfx generator: edge guard, no motion: nothing taken", n == 0 && std::all_of(z.begin(), z.end(), [](float v) { return v == 0; }));
        for (int i = 0; i < fw * fh; i++) z[2 * i + 1] = i / fw < 3 ? 120 : -40; // the same pan downwards, wrong in the top rows
        n = edgeGuard(z.data(), fw, fh, W, H, ya.data(), W, yb.data(), W);
        check("metalfx generator: edge guard, top and bottom are left as they are", n == 0 && z[1] == 120);
        for (int y = 0; y < 64; y++) for (int x = 0; x < 64; x++) yb[y * W + x] = 0; // a hud in the top left corner, still
        f = pan();
        edgeGuard(f.data(), fw, fh, W, H, ya.data(), W, yb.data(), W);
        check("metalfx generator: edge guard, a still hud at the edge keeps its own, the rows below are taken",
              vx(f, 0, 0) == 120 && vx(f, 1, 3) == 0 && vx(f, 0, 4) == -40 && vx(f, 1, 10) == -40);
        f = pan(); f[2 * (5 * fw + 12)] = -INFINITY; f[2 * (6 * fw + 12) + 1] = NAN; // the reference block not finite
        edgeGuard(f.data(), fw, fh, W, H, ya.data(), W, yb.data(), W);
        bool fin = true;
        for (int y = 5; y < 7; y++) for (int x = 0; x < 12; x++) fin &= std::isfinite(f[2 * (y * fw + x)]) && std::isfinite(f[2 * (y * fw + x) + 1]);
        check("metalfx generator: edge guard, a vector that is not finite is never carried", fin && vx(f, 0, 5) == -40 && vx(f, 0, 6) == -40);
    }
    if (!available()) { printf("skip metalfx generator: %s\n", note()); return bad; }
    auto middle = [&](const Probe &p) { return p.made && !p.declined && p.mid >= kCheckDb && p.mid >= p.cur + 6; };
    char t[200];
    retry();
    gPatient = true; // the waits of a real pair are for the screen's sake, here only the result counts
    bool up = start(1280, 720);
    snprintf(t, sizeof t, "metalfx generator: starts at 1280x720 and its check passes (%s)", up ? "up" : note());
    check(t, up);
    if (!up) { gPatient = false; return bad; }
    Probe p[4];
    for (int k = 1; k <= 3; k++) p[k] = probe(k, 1280, 720);
    snprintf(t, sizeof t, "metalfx generator: a chain of a known motion, every frame its middle (%.1f %.1f %.1f db; to the newer frame %.1f)", p[1].mid, p[2].mid, p[3].mid, p[3].cur);
    check(t, middle(p[1]) && middle(p[2]) && middle(p[3]));
    Probe g = probe(5, 1280, 720); // 4 -> 5 not asked
    snprintf(t, sizeof t, "metalfx generator: after a skipped pair, one priming call and the middle (%.1f db)", g.mid);
    check(t, middle(g));
    stop(); // switched away (another generator, frame generation off, idle): a new interpolator when it comes back
    up = start(1280, 720);
    Probe s = up ? probe(6, 1280, 720) : Probe{};
    snprintf(t, sizeof t, "metalfx generator: stopped and started again, the middle at once (%.1f db)", s.mid);
    check(t, up && middle(s));
    up = start(1920, 1080); // the source changed size
    Probe z = up ? probe(7, 1920, 1080) : Probe{};
    Probe z2 = up ? probe(8, 1920, 1080) : Probe{};
    snprintf(t, sizeof t, "metalfx generator: a new size, the middle at once and after (%.1f, %.1f db)", z.mid, z2.mid);
    check(t, up && middle(z) && middle(z2));
    // a change of scene: made or handed back, never a failure, and the pair after it the middle again
    Probe c = probe(9, 1920, 1080, 99);
    snprintf(t, sizeof t, "metalfx generator: a change of scene is made or handed back, not a failure (%s)", c.made ? "made" : c.declined ? "handed back" : "failed");
    check(t, c.made || c.declined);
    Probe a = probe(10, 1920, 1080);
    snprintf(t, sizeof t, "metalfx generator: after the change of scene, the middle again (%.1f db)", a.mid);
    check(t, middle(a));
    // the decline test: a pair with its history reset hands back the newer frame. that is no made frame
    gTestReset = true;
    Probe n = probe(11, 1920, 1080);
    snprintf(t, sizeof t, "metalfx generator: the newer frame handed back is seen and is no made frame (%s, %.1f db to the newer frame)", n.made ? "made" : n.declined ? "handed back" : "failed", n.cur);
    check(t, !n.made && n.declined && n.cur >= 60);
    // after a reset in use it is primed again with a reset and three calls: the middle at once (the re-prime of a
    // long run handed back)
    gS.reprime = true;
    Probe r = probe(12, 1920, 1080);
    snprintf(t, sizeof t, "metalfx generator: primed again after a reset, the middle at once (%.1f db)", r.mid);
    check(t, middle(r));
    // handed back one by one a second apart (pages flipped on a still screen): never primed again, never refused
    gTestStuck = true;
    int spaced = 0;
    bool any = false;
    for (int i = 0; i < 40 && !refused(); i++) {
        gTestClock = 1000 + i;
        Probe q = probe(13 + i, 1920, 1080);
        spaced += q.declined;
        any |= gS.reprime || refused();
    }
    snprintf(t, sizeof t, "metalfx generator: handed back %d times a second apart, never primed again or refused", spaced);
    check(t, spaced == 40 && !any);
    // stuck in handing back: no failure counted, primed again at 15, refused at 30 with a reason, apple's then
    int back = 0;
    bool reprimed = false, early = false;
    for (int i = 0; i < kBackMax && !refused(); i++) {
        gTestClock = 2000 + i * 0.033;
        Probe q = probe(53 + i, 1920, 1080);
        back += q.declined;
        reprimed |= gS.reprime;
        early |= refused() && i + 1 < kBackMax;
    }
    gTestStuck = false;
    gTestClock = -1;
    snprintf(t, sizeof t, "metalfx generator: handed back %d in a row, primed again on the way, refused at %d (%s)", back, kBackMax, note());
    check(t, back == kBackMax && reprimed && !early && refused() && strstr(note(), "handed back"));
    retry();
    snprintf(t, sizeof t, "metalfx generator: above 2560x1440 refused with a reason (%s)", start(3840, 2160) ? "started" : note());
    check(t, refused() && strstr(note(), "2560x1440"));
    retry();
    stop();
    if (gProbeLast) CFRelease(gProbeLast);
    gProbeLast = NULL;
    gPatient = false;
    return bad;
}

}
