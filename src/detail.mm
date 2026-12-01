// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
//
// gendetail. the method follows playglide (gpl-3.0, see THIRD_PARTY_NOTICES.md): apple's midpoint made small, media
// engine vectors between the two small frames, the real frames' fine detail (full sample minus small sample at the
// same place) carried into the enlarged midpoint along them, held between the midpoint and the real samples, real
// pixels where nothing moved, and a round trip test of the vectors. written fresh for meyra, with its own steps and
// numbers: the vectors are refined on the full size frames, the detail is trusted by how well the two full size
// frames match along them, and "still" (as there: a vector about none and the real frames agreeing) is taken from
// the tile's refined vector, how much worse no motion fits it, then the pixel's own difference
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <VideoToolbox/VideoToolbox.h>
#include "detail.h"
#include "common.h"
#include <array>
#include <atomic>
#include <os/lock.h>

namespace detail {

static const int kSW = 1280, kSH = 720, kFW = 1920, kFH = 1080, kTile = 8;
static const double kGpuWaitMs = 3; // the merge, after apple's call. later: the 720 frame goes up

// match: one thread per 8x8 tile of the full size frames. how much the two real frames differ here with no motion
// (for the still test), and the block's vector nudged by whole full pixels, up to 2 each way, to where the two frames
// match best along it, each side moved half. out: vector (small px), its mean difference, the one with no motion.
// merge: one thread per chroma pixel and the 2x2 luma pixels it covers. the tile's numbers once, then for each value
// the enlarged midpoint lifted by the two sides' fine detail, kept inside what the midpoint and the samples span,
// and taken from the real frames as far as the tile and the pixel are still
static NSString *const kKernels = @R"M(
#include <metal_stdlib>
using namespace metal;
constexpr sampler bil(coord::normalized, address::clamp_to_edge, filter::linear);
constexpr sampler pt(coord::normalized, address::clamp_to_edge, filter::nearest);
struct K { float2 cov, covF, small; float confLo, confHi, moveLo, moveHi, gapLo, gapHi, pixLo, pixHi, tol0, tolK; int trust, pad; };

static float2 field(texture2d<float> f, float2 uv) { float2 v = f.sample(pt, uv).rg; return all(isfinite(v)) ? v : float2(0); }
static float fall(float lo, float hi, float x) { return 1.0 - smoothstep(lo, hi, x); } // 1 up to lo, 0 from hi

kernel void match(texture2d<float> fa [[texture(0)]], texture2d<float> fb [[texture(1)]], texture2d<float> back [[texture(2)]],
                  texture2d<float, access::write> tiles [[texture(3)]], constant K &k [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
    if (g.x >= tiles.get_width() || g.y >= tiles.get_height()) return;
    float2 size = float2(fa.get_width(), fa.get_height()), px = 1.0 / size, scale = size / k.small;
    uint2 o = g * 8;
    float none = 0;
    for (uint y = 0; y < 8; y++)
        for (uint x = 0; x < 8; x++) none += abs(fa.read(o + uint2(x, y)).r - fb.read(o + uint2(x, y)).r);
    float2 v0 = field(back, (float2(o) + 4.0) * px * k.cov) * scale, best = v0; // full px
    float bestCost = INFINITY;
    for (int n = 0; n < 25; n++) {
        float2 d = float2(n % 5 - 2, n / 5 - 2), v = v0 + d;
        float cost = 0.25 * length(d); // ties go to the vector as the media engine gave it
        for (uint y = 0; y < 8; y++)
            for (uint x = 0; x < 8; x++) {
                float2 q = float2(o + uint2(x, y)) + 0.5;
                cost += abs(fa.sample(bil, (q + 0.5 * v) * px).r - fb.sample(bil, (q - 0.5 * v) * px).r);
            }
        if (cost < bestCost) { bestCost = cost; best = v; }
    }
    tiles.write(float4(best / scale, bestCost / 64, none / 64), g);
}

// the midpoint lifted by the two sides' detail (a - la, b - lb), shared by how far each side is believed (ta, tb),
// as much as `amount`; kept inside the span of the midpoint and each sample, a sample counting as far as it is believed
template <typename T> static T lift(T mid, T a, T la, T b, T lb, float ta, float tb, float amount) {
    float sum = ta + tb, sa = sum > 0 ? ta / sum : 0.5; // amount is 0 when neither side is believed
    T up = mid + amount * (sa * (a - la) + (1 - sa) * (b - lb));
    T ea = mid + ta * (a - mid), eb = mid + tb * (b - mid);
    return clamp(up, min(mid, min(ea, eb)), max(mid, max(ea, eb)));
}

kernel void merge(texture2d<float> fa [[texture(0)]], texture2d<float> fb [[texture(1)]], texture2d<float> fac [[texture(2)]], texture2d<float> fbc [[texture(3)]],
                  texture2d<float> la [[texture(4)]], texture2d<float> lb [[texture(5)]], texture2d<float> lac [[texture(6)]], texture2d<float> lbc [[texture(7)]],
                  texture2d<float> lm [[texture(8)]], texture2d<float> lmc [[texture(9)]], texture2d<float> tiles [[texture(10)]],
                  texture2d<float> back [[texture(11)]], texture2d<float> fwd [[texture(12)]],
                  texture2d<float, access::write> oy [[texture(13)]], texture2d<float, access::write> oc [[texture(14)]],
                  constant K &k [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
    if (g.x >= oc.get_width() || g.y >= oc.get_height()) return;
    float4 t = tiles.read(min(g / 4, uint2(tiles.get_width() - 1, tiles.get_height() - 1)));
    float2 csize = float2(oc.get_width(), oc.get_height()), ysize = float2(oy.get_width(), oy.get_height());
    float2 cuv = (float2(g) + 0.5) / csize, hop = 0.5 * t.xy / k.small; // each side's offset, in uv
    // how far each side is believed: the round trip (gentrust), else both. the amount: the match along the vector
    float ta = 1, tb = 1;
    if (k.trust) {
        float tol = k.tol0 + k.tolK * length(t.xy);
        ta = fall(tol, 2 * tol, length(field(fwd, (cuv + hop) * k.covF) + t.xy));
        tb = fall(tol, 2 * tol, length(field(back, (cuv - hop) * k.cov) - t.xy));
    }
    float amount = fall(k.confLo, k.confHi, t.z) * saturate(ta + tb);
    float still = fall(k.moveLo, k.moveHi, length(t.xy)) * fall(k.gapLo, k.gapHi, t.w - t.z); // the tile's motion is about none, and none fits about as well as it
    float2 ca = fac.read(g).rg, cb = fbc.read(g).rg, cmid = lmc.sample(bil, cuv).rg;
    float dc = max(abs(ca.x - cb.x), abs(ca.y - cb.y)) * 255;
    for (uint i = 0; i < 4; i++) {
        uint2 p = g * 2 + uint2(i & 1, i >> 1);
        float2 uv = (float2(p) + 0.5) / ysize;
        float ya = fa.read(p).r, yb = fb.read(p).r, mid = lm.sample(bil, uv).r, y = mid;
        if (amount > 1.0 / 1024) {
            float2 ua = uv + hop, ub = uv - hop;
            y = lift(mid, fa.sample(bil, ua).r, la.sample(bil, ua).r, fb.sample(bil, ub).r, lb.sample(bil, ub).r, ta, tb, amount);
        }
        float dy = abs(ya - yb) * 255;
        oy.write(float4(mix(y, 0.5 * (ya + yb), still * fall(k.pixLo, k.pixHi, max(dy, dc)))), p);
    }
    float2 c = cmid;
    if (amount > 1.0 / 1024)
        c = lift(cmid, fac.sample(bil, cuv + hop).rg, lac.sample(bil, cuv + hop).rg, fbc.sample(bil, cuv - hop).rg, lbc.sample(bil, cuv - hop).rg, ta, tb, amount);
    oc.write(float4(mix(c, 0.5 * (ca + cb), still * fall(k.pixLo, k.pixHi, dc)), 0, 0), g);
}
)M";

// the numbers above, in one place, tuned on two test clips. conf: the match's mean difference (0..1 luma) from full
// trust to none. move: the tile's refined vector (small px) from still to moving. gap: how much worse no motion fits
// the tile than its vector (mean, 0..1 luma), from still to moving. pix: a pixel's difference between the two real frames (8 bit code values; luma by the larger of
// its own and its chroma's, chroma by its own) from still to moving. tol: the round trip's allowed miss in small px,
// plus a share of the vector's length
struct K { float cov[2], covF[2], small[2]; float confLo, confHi, moveLo, moveHi, gapLo, gapHi, pixLo, pixHi, tol0, tolK; int trust, pad; };
static K gK = {{1, 1}, {1, 1}, {kSW, kSH}, 0.03f, 0.10f, 1, 2, 0.002f, 0.006f, 3, 6, 2, 0.2f, 0, 0}; // move: in small px

static struct {
    id<MTLDevice> dev;
    id<MTLCommandQueue> q;
    CVMetalTextureCacheRef cache = NULL;
    id<MTLComputePipelineState> match, merge;
    id<MTLTexture> tiles, fieldB, fieldF;       // the matched tiles, the two fields as the media engine gives them
    CVPixelBufferPoolRef pool = NULL;           // the full size frames made
    CFTypeRef back = NULL, fwd = NULL;          // the vector sessions (VTMotionEstimationSessionRef, macos 26)
    bool ok = false;
} gS;

// the pair being made. answers from the media engine come on its own thread: under gLock, and one for a pair that
// is no longer the one being made (ticket) is dropped. gpu work holds its own references and lets them go when done
static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
static uint64_t gTicket;
static bool gOpen, gPre, gFwd, gFail, gTrust;  // a pair is begun / its tiles are on the gpu / the second field is in / the first failed / trust asked
static CVPixelBufferRef gPair[4];              // small prev, small cur, full prev, full cur, +1 while open
static float gCovB[2] = {1, 1}, gCovF[2] = {1, 1};
static dispatch_semaphore_t gSem;              // the tiles are on the gpu, or the first field failed
static std::atomic<int> gBusy{0};              // command buffers of ours not done yet: no new pair while any is
static std::atomic<long> gSkipped{0};
static long gMade, gBoth;                      // since up: pairs made full size, with the second field in time (the log at stop)
static std::atomic<bool> gRefused{false};
static char gNote[160];

static id<MTLTexture> tex(CVPixelBufferRef pb, int plane, CVMetalTextureRef *hold) {
    MTLPixelFormat f = plane ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm;
    CVMetalTextureRef r = NULL;
    CVMetalTextureCacheCreateTextureFromImage(NULL, gS.cache, pb, NULL, f, CVPixelBufferGetWidthOfPlane(pb, plane), CVPixelBufferGetHeightOfPlane(pb, plane), plane, &r);
    *hold = r;
    return r ? CVMetalTextureGetTexture(r) : nil;
}
static id<MTLTexture> made(MTLPixelFormat f, int w, int h) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    d.storageMode = MTLStorageModeShared;
    return [gS.dev newTextureWithDescriptor:d];
}
static void grid(id<MTLComputeCommandEncoder> e, id<MTLComputePipelineState> p, int w, int h) {
    [e setComputePipelineState:p];
    [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
}
// a command buffer counted in gBusy; done runs when the gpu is through with it (references let go there)
template <size_t N> static void track(id<MTLCommandBuffer> cb, std::array<CFTypeRef, N> refs, dispatch_semaphore_t done) {
    gBusy++;
    [cb addCompletedHandler:^(id<MTLCommandBuffer>) {
        for (CFTypeRef r : refs) if (r) CFRelease(r);
        gBusy--;
        if (done) dispatch_semaphore_signal(done);
    }];
}

// the device and kernels, once
static const char *setup() {
    if (gS.cache) return nullptr;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) return "no metal device";
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kKernels options:nil error:&err];
    if (!lib) { logLine("detail: %s", err.localizedDescription.UTF8String ?: "?"); return "its shaders did not compile"; }
    auto ps = [&](NSString *n) -> id<MTLComputePipelineState> {
        id<MTLFunction> f = [lib newFunctionWithName:n];
        return f ? [dev newComputePipelineStateWithFunction:f error:nil] : nil;
    };
    id<MTLComputePipelineState> m = ps(@"match"), g = ps(@"merge");
    if (!m || !g) return "a kernel could not be set up";
    CVMetalTextureCacheRef cache = NULL;
    id<MTLCommandQueue> q = [dev newCommandQueue];
    if (!q || CVMetalTextureCacheCreate(NULL, NULL, dev, NULL, &cache) != kCVReturnSuccess || !cache) return "no texture cache";
    gS.dev = dev;
    id<MTLTexture> tiles = made(MTLPixelFormatRGBA32Float, kFW / kTile, kFH / kTile);
    if (!tiles) { CFRelease(cache); return "no room for its tiles"; } // none would read as a perfect match everywhere
    gS.q = q; gS.match = m; gS.merge = g; gS.tiles = tiles;
    gS.cache = cache;
    gSem = dispatch_semaphore_create(0);
    return nullptr;
}

API_AVAILABLE(macos(26.0))
static VTMotionEstimationSessionRef session() {
    VTMotionEstimationSessionRef s = NULL;
    NSDictionary *o = @{(id)kVTMotionEstimationSessionCreationOption_UseMultiPassSearch: @YES, (id)kVTMotionEstimationSessionCreationOption_MotionVectorSize: @16};
    OSStatus e = VTMotionEstimationSessionCreate(NULL, (__bridge CFDictionaryRef)o, kSW, kSH, &s);
    if (e) logLine("detail: the media engine gives no vectors at %dx%d (%d)", kSW, kSH, (int)e);
    return e ? NULL : s;
}

API_AVAILABLE(macos(26.0))
static void endSession(CFTypeRef &s) {
    if (!s) return;
    VTMotionEstimationSessionInvalidate((VTMotionEstimationSessionRef)s); // an answer still coming finds an old ticket
    CFRelease(s);
    s = NULL;
}

static bool refuse(const char *why) {
    snprintf(gNote, sizeof gNote, "%s", why);
    gRefused = true;
    logLine("detail: off on this mac, %s", why);
    return false;
}

bool up(bool trust) {
    if (gRefused) return false;
    if (@available(macOS 26.0, *)) {
        if (!gS.ok) {
            if (const char *e = setup()) return refuse(e);
            gS.back = session();
            if (!gS.back) return refuse("the media engine gives no motion vectors");
            NSDictionary *a = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), (id)kCVPixelBufferWidthKey: @(kFW),
                                (id)kCVPixelBufferHeightKey: @(kFH), (id)kCVPixelBufferIOSurfacePropertiesKey: @{}, (id)kCVPixelBufferMetalCompatibilityKey: @YES};
            if (CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)a, &gS.pool) != kCVReturnSuccess || !gS.pool) { endSession(gS.back); return refuse("no full size buffers"); }
            gS.ok = true;
            logLine("detail: ready, vectors at %dx%d", kSW, kSH);
        }
        if (trust && !gS.fwd) {
            static bool told;
            gS.fwd = session(); // without it gentrust is left out, gendetail goes on
            if (!gS.fwd && !told) { told = true; logLine("detail: no second vector session, gentrust does nothing"); }
        }
        return true;
    }
    return refuse("needs macos 26");
}

bool usable() {
    if (@available(macOS 26.0, *)) return !gRefused;
    return false; // greyed from the start, not only after a first try
}
const char *note() {
    if (@available(macOS 26.0, *)) return gRefused ? gNote : "";
    return "needs macos 26";
}
long skipped() { return gSkipped; }

// the pair open, if any, ends: no answer for it is taken any more and what it held goes. gpu work has its own
static void endPair() {
    os_unfair_lock_lock(&gLock);
    ++gTicket;
    CVPixelBufferRef pair[4];
    bool open = gOpen;
    memcpy(pair, gPair, sizeof pair);
    gOpen = false;
    memset(gPair, 0, sizeof gPair);
    os_unfair_lock_unlock(&gLock);
    if (open) for (CVPixelBufferRef p : pair) if (p) CFRelease(p);
}

void drop() { endPair(); }

void stop() {
    endPair();
    if (gS.ok && (gMade || gSkipped)) logLine("detail: stopped, %ld made full size, %ld of them with the second field, %ld handed back small since launch", gMade, gBoth, (long)gSkipped);
    gMade = gBoth = 0;
    if (@available(macOS 26.0, *)) { endSession(gS.back); endSession(gS.fwd); }
    if (gS.pool) { CVPixelBufferPoolRelease(gS.pool); gS.pool = NULL; }
    if (gS.cache) CVMetalTextureCacheFlush(gS.cache, 0);
    gS.ok = false;
}

// a field into its texture (rg16 float, as it comes), and how much of the picture its blocks cover. under gLock
static bool upload(id<MTLTexture> __strong &t, CVPixelBufferRef mv, float cov[2]) {
    if (CVPixelBufferGetPixelFormatType(mv) != kCVPixelFormatType_TwoComponent16Half) return false;
    int w = (int)CVPixelBufferGetWidth(mv), h = (int)CVPixelBufferGetHeight(mv);
    if (w < 1 || h < 1) return false;
    if (!t || (int)t.width != w || (int)t.height != h) t = made(MTLPixelFormatRG16Float, w, h);
    if (!t) return false;
    CVPixelBufferLockBaseAddress(mv, kCVPixelBufferLock_ReadOnly);
    [t replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:CVPixelBufferGetBaseAddress(mv) bytesPerRow:CVPixelBufferGetBytesPerRow(mv)];
    CVPixelBufferUnlockBaseAddress(mv, kCVPixelBufferLock_ReadOnly);
    cov[0] = (float)kSW / (w * 16); cov[1] = (float)kSH / (h * 16);
    return true;
}

// an answer from the media engine. the first field: the tiles are matched on the gpu at once, while apple's
// interpolator is still at work on the neural engine
static void answer(uint64_t ticket, bool second, OSStatus st, CVPixelBufferRef mv) {
    os_unfair_lock_lock(&gLock);
    if (ticket != gTicket) { os_unfair_lock_unlock(&gLock); return; }
    bool ok = !st && mv && upload(second ? gS.fieldF : gS.fieldB, mv, second ? gCovF : gCovB);
    if (second) { gFwd = ok; os_unfair_lock_unlock(&gLock); return; }
    if (ok) {
        K k = gK;
        memcpy(k.cov, gCovB, sizeof k.cov);
        CVMetalTextureRef ha = NULL, hb = NULL;
        id<MTLTexture> fa = tex(gPair[2], 0, &ha), fb = tex(gPair[3], 0, &hb);
        ok = fa && fb;
        if (ok) {
            id<MTLCommandBuffer> cb = [gS.q commandBuffer];
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setTexture:fa atIndex:0]; [e setTexture:fb atIndex:1]; [e setTexture:gS.fieldB atIndex:2]; [e setTexture:gS.tiles atIndex:3];
            [e setBytes:&k length:sizeof k atIndex:0];
            grid(e, gS.match, kFW / kTile, kFH / kTile);
            [e endEncoding];
            track(cb, std::array<CFTypeRef, 4>{ha, hb, CFRetain(gPair[2]), CFRetain(gPair[3])}, nil);
            [cb commit];
            gPre = true;
        } else {
            if (ha) CFRelease(ha);
            if (hb) CFRelease(hb);
        }
    }
    if (!ok) gFail = true;
    os_unfair_lock_unlock(&gLock);
    dispatch_semaphore_signal(gSem);
}

static bool sized(CVPixelBufferRef p, int w, int h) {
    return p && (int)CVPixelBufferGetWidth(p) == w && (int)CVPixelBufferGetHeight(p) == h && CVPixelBufferGetPlaneCount(p) == 2;
}

bool begin(CVPixelBufferRef smallPrev, CVPixelBufferRef smallCur, CVPixelBufferRef fullPrev, CVPixelBufferRef fullCur, bool trust) {
    endPair();
    if (!gS.ok || !sized(smallPrev, kSW, kSH) || !sized(smallCur, kSW, kSH) || !sized(fullPrev, kFW, kFH) || !sized(fullCur, kFW, kFH)) return false;
    if (gBusy > 0) { ++gSkipped; return false; } // a late merge still reads the tiles and fields: this pair at 720
    if (@available(macOS 26.0, *)) {
        while (dispatch_semaphore_wait(gSem, DISPATCH_TIME_NOW) == 0) {} // old signals
        os_unfair_lock_lock(&gLock);
        uint64_t t = ++gTicket;
        gOpen = true; gPre = gFwd = gFail = false; gTrust = trust && gS.fwd;
        CVPixelBufferRef p[4] = {smallPrev, smallCur, fullPrev, fullCur};
        for (int i = 0; i < 4; i++) gPair[i] = (CVPixelBufferRef)CFRetain(p[i]);
        bool second = gTrust;
        os_unfair_lock_unlock(&gLock);
        // per block of the newer frame: where it sits in the older one, older minus newer, in small pixels
        OSStatus e = VTMotionEstimationSessionEstimateMotionVectors((VTMotionEstimationSessionRef)gS.back, smallPrev, smallCur, 0, NULL,
                                                                    ^(OSStatus st, VTMotionEstimationInfoFlags, CFDictionaryRef, CVPixelBufferRef mv) { answer(t, false, st, mv); });
        if (e) { os_unfair_lock_lock(&gLock); if (t == gTicket) gFail = true; os_unfair_lock_unlock(&gLock); dispatch_semaphore_signal(gSem); }
        else if (second) // per block of the older frame: newer minus older
            VTMotionEstimationSessionEstimateMotionVectors((VTMotionEstimationSessionRef)gS.fwd, smallCur, smallPrev, 0, NULL,
                                                           ^(OSStatus st, VTMotionEstimationInfoFlags, CFDictionaryRef, CVPixelBufferRef mv) { answer(t, true, st, mv); });
        return true;
    }
    return false;
}

CVPixelBufferRef finish(CVPixelBufferRef smallMid, double waitMs) {
    os_unfair_lock_lock(&gLock);
    bool open = gOpen, wait = open && !gPre && !gFail;
    os_unfair_lock_unlock(&gLock);
    if (!open) return NULL;
    if (wait) dispatch_semaphore_wait(gSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waitMs * 1e6)));
    os_unfair_lock_lock(&gLock);
    ++gTicket; // what comes after this is too late: the second field too, gentrust is then left out for this pair
    bool pre = gPre && !gFail;
    K k = gK;
    memcpy(k.cov, gCovB, sizeof k.cov); memcpy(k.covF, gCovF, sizeof k.covF);
    k.trust = gTrust && gFwd;
    CVPixelBufferRef pair[4];
    memcpy(pair, gPair, sizeof pair);
    os_unfair_lock_unlock(&gLock);
    CVPixelBufferRef dst = NULL;
    if (!pre || !sized(smallMid, kSW, kSH) || CVPixelBufferPoolCreatePixelBuffer(NULL, gS.pool, &dst) != kCVReturnSuccess) {
        endPair();
        ++gSkipped;
        return NULL;
    }
    CVMetalTextureRef h[12] = {};
    id<MTLTexture> fa = tex(pair[2], 0, &h[0]), fb = tex(pair[3], 0, &h[1]), fac = tex(pair[2], 1, &h[2]), fbc = tex(pair[3], 1, &h[3]),
                   la = tex(pair[0], 0, &h[4]), lb = tex(pair[1], 0, &h[5]), lac = tex(pair[0], 1, &h[6]), lbc = tex(pair[1], 1, &h[7]),
                   lm = tex(smallMid, 0, &h[8]), lmc = tex(smallMid, 1, &h[9]), oy = tex(dst, 0, &h[10]), oc = tex(dst, 1, &h[11]);
    bool ok = fa && fb && fac && fbc && la && lb && lac && lbc && lm && lmc && oy && oc;
    long late = 0;
    if (ok) {
        id<MTLTexture> fwd = k.trust ? gS.fieldF : gS.fieldB; // bound either way, read only with trust
        id<MTLCommandBuffer> cb = [gS.q commandBuffer];       // after the tiles: one queue, in order
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        id<MTLTexture> ts[] = {fa, fb, fac, fbc, la, lb, lac, lbc, lm, lmc, gS.tiles, gS.fieldB, fwd, oy, oc};
        for (int i = 0; i < 15; i++) [e setTexture:ts[i] atIndex:i];
        [e setBytes:&k length:sizeof k atIndex:0];
        grid(e, gS.merge, kFW / 2, kFH / 2);
        [e endEncoding];
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        std::array<CFTypeRef, 19> refs = {};
        for (int i = 0; i < 12; i++) { refs[i] = h[i]; h[i] = NULL; } // the gpu's now, let go when it is done
        for (int i = 0; i < 4; i++) refs[12 + i] = CFRetain(pair[i]);
        refs[16] = CFRetain(smallMid); refs[17] = CFRetain(dst);
        track(cb, refs, done);
        [cb commit];
        late = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kGpuWaitMs * 1e6)));
        ok = !late && cb.status == MTLCommandBufferStatusCompleted;
    }
    for (CVMetalTextureRef r : h) if (r) CFRelease(r);
    endPair();
    if (!ok) { CFRelease(dst); ++gSkipped; return NULL; } // late: the gpu finishes into it unseen and lets it go
    gMade++; gBoth += k.trust;
    return dst;
}

}
