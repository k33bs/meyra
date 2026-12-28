// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
#import "picture.h"
#include "common.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <functional>
#include <vector>

namespace picture {
Band kBand[4] = {{0, 0}, {1.5f, 1.0f}, {2.5f, 1.75f}, {5.0f, 3.0f}};
Clear kClear[4] = {{0}, {0.5f}, {1.0f}, {1.7f}};
float kClearEdge = 0.06f, kClearFine = 0.04f, kClearFar = 0.1f;

static NSString *const kSrc = @R"M(
#include <metal_stdlib>
using namespace metal;

struct V { float4 pos [[position]]; float2 uv; }; // as in Shaders.metal
vertex V vs(uint vid [[vertex_id]]) {
    float2 p = float2(vid & 1, vid >> 1);
    V o;
    o.pos = float4(p * 2 - 1, 0, 1);
    o.uv = float2(p.x, 1 - p.y);
    return o;
}
struct P { float a, b, c, d; };
struct Two { float4 mean [[color(0)]]; float4 act [[color(1)]]; };
static float most(float3 c) { return max(c.r, max(c.g, c.b)); }

// banding removal. a band's edge is a small step with nothing on either side of it for a while, texture is small steps
// everywhere. told apart by how much the picture goes up and down a pixel (tv, its total variation): along a banded
// gradient that is one step a band, so an average over a width that crosses about one step puts the gradient back,
// and wherever the average would cross many steps it is not taken. that is counted between cells, so that a little noise
// on the bands does not hide them; counted between pixels it tells fine texture, which is left alone. and a gradient goes
// one way: what goes up and comes down again within the width (tv beyond the slope there) is a line or a joint, not a band.
// all of that is judged on the picture the upscaler (or a net) was given: metalfx draws an outline on both sides of a
// step (one level becomes nearly two), after it a band is no longer one. it is put into the finished picture.
//
// cells of 4 px (at 1080 rows): their mean, whether they can be part of a gradient (no step in them over p.a levels), their
// tv between pixels in levels a pixel
fragment Two fsBandCell(V in [[stage_in]], texture2d<float> t [[texture(0)]], constant P &p [[buffer(0)]]) {
    float2 s = float2(t.get_width(), t.get_height()) / float2(p.c, p.d);
    int2 a = int2(floor(in.pos.xy) * s + 0.01), b = int2((floor(in.pos.xy) + 1) * s + 0.01), hi = int2(t.get_width(), t.get_height()) - 1;
    b = min(b, a + 32);
    float3 sum = 0, lo = 1, up = 0, row[33]; // the row above, one pixel past the cell each way: a step on its border counts
    float tv = 0;
    for (int y = a.y; y <= b.y; y++) {
        float3 was = 0;
        for (int x = a.x; x <= b.x; x++) {
            float3 c = t.read(uint2(min(int2(x, y), hi))).rgb;
            bool in = x < b.x, on = y < b.y;
            if (in && on) sum += c;
            if (in || on) { lo = min(lo, c); up = max(up, c); }
            if (x > a.x && on) tv += most(abs(c - was));
            if (y > a.y && in) tv += most(abs(c - row[x - a.x]));
            was = row[x - a.x] = c;
        }
    }
    float n = max((b.x - a.x) * (b.y - a.y), 1), jump = most(up - lo) * 255;
    tv *= 255 / n * s.y / 4; // a pixel of 1080 rows
    Two o;
    o.mean = float4(sum / n, 1 - smoothstep(p.a, p.a + 1, jump));
    o.act = float4(0, 0, tv, 0);
    return o;
}
// tv between a cell and the next ones that can be part of a gradient too (r, levels a pixel), that times its step (g), and
// what the cell has between its pixels (b)
fragment float4 fsBandTv(V in [[stage_in]], texture2d<float> m [[texture(0)]], texture2d<float> v [[texture(1)]]) {
    uint2 g = uint2(in.pos.xy), hi = uint2(m.get_width(), m.get_height()) - 1;
    float4 c = m.read(g), r = m.read(min(g + uint2(1, 0), hi)), d = m.read(min(g + uint2(0, 1), hi));
    float2 t = 255 * float2(most(abs(c.rgb - r.rgb)), most(abs(c.rgb - d.rgb))) * float2(min(c.a, r.a), min(c.a, d.a));
    return float4((t.x + t.y) / 4, dot(t, t) / 4, v.read(g).b, 0);
}
// a picture's mean over the widest cells, 4 x 4 taps each: the cells of 4 px of the judged picture, places of the finished one
fragment float4 fsBandMean(V in [[stage_in]], texture2d<float> t [[texture(0)]], constant P &p [[buffer(0)]]) { // p.a p.b: the cells the picture is across and down
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float3 sum = 0;
    for (int i = 0; i < 16; i++) sum += t.sample(s, (floor(in.pos.xy) + (float2(i % 4, i / 4) + 0.5) / 4) / float2(p.a, p.b)).rgb;
    return float4(sum / 16, 1);
}
// what a net or the scaler changed in the tone between the two, smooth over some 50 px: the outlines at the steps are not to come along
fragment float4 fsBandTone(V in [[stage_in]], texture2d<float> now [[texture(0)]], texture2d<float> was [[texture(1)]]) {
    int2 g = int2(in.pos.xy), hi = int2(now.get_width(), now.get_height()) - 1;
    float3 d = 0;
    for (int i = 0; i < 9; i++) {
        uint2 k = uint2(clamp(g + int2(i % 3, i / 3) - 1, int2(0), hi));
        d += (now.read(k).rgb - was.read(k).rgb) * ((i % 3 == 1 ? 2 : 1) * (i / 3 == 1 ? 2 : 1));
    }
    return float4(d / 16, 1);
}
// four cells to one. only those that can be part of a gradient count. m: the means, v: the tv
fragment Two fsBandHalf(V in [[stage_in]], texture2d<float> m [[texture(0)]], texture2d<float> v [[texture(1)]]) {
    int2 a = int2(in.pos.xy) * 2, hi = int2(m.get_width(), m.get_height()) - 1;
    float4 s = 0;
    float3 q = 0, all = 0;
    for (int i = 0; i < 4; i++) {
        uint2 g = uint2(min(a + int2(i & 1, i >> 1), hi));
        float4 c = m.read(g);
        s += float4(c.rgb * c.a, c.a); q += v.read(g).rgb * c.a; all += c.rgb;
    }
    Two o;
    o.mean = float4(s.a > 0 ? s.rgb / s.a : all / 4, s.a / 4);
    o.act = float4(s.a > 0 ? q / s.a : float3(0), 0);
    return o;
}
// the average around a cell over p.b cells (sigma). taps go in pairs, one on each side: a pair counts as much as its
// worse one, so where a gradient ends at something else the average stays in the middle. m: the means, v: their tv. p.a:
// the largest step, p.c: a cell in pixels of 1080 rows. alpha: how far the average can be trusted
fragment float4 fsBandWide(V in [[stage_in]], texture2d<float> m [[texture(0)]], texture2d<float> v [[texture(1)]], constant P &p [[buffer(0)]]) {
    int2 g = int2(in.pos.xy), hi = int2(m.get_width(), m.get_height()) - 1;
    float reach = 1.8 * p.b;
    int n = int(reach);
    float4 c = m.read(uint2(g));
    float w0 = c.a, wa = 1, xx = 0, yy = 0, xy = 0;
    float3 gx = 0, gy = 0; // the slope through the pairs
    float3 s = c.rgb * c.a;
    float3 q = v.read(uint2(g)).rgb * c.a;
    for (int y = 0; y <= n; y++)
        for (int x = y ? -n : 1; x <= n; x++) {
            int2 i = g + int2(x, y), j = g - int2(x, y);
            if (x * x + y * y > reach * reach) continue;
            float w = exp(-0.5 * (x * x + y * y) / (p.b * p.b));
            wa += 2 * w;
            if (any(i < 0) || any(j < 0) || any(i > hi) || any(j > hi)) continue;
            float4 a = m.read(uint2(i)), b = m.read(uint2(j));
            float d = 255 * max(most(abs(a.rgb - c.rgb)), most(abs(b.rgb - c.rgb)));
            w *= min(a.a, b.a) * (1 - smoothstep(1.4 * p.a, 2.4 * p.a, d));
            if (w <= 0) continue;
            s += (a.rgb + b.rgb) * w; q += (v.read(uint2(i)).rgb + v.read(uint2(j)).rgb) * w; w0 += 2 * w;
            gx += (a.rgb - b.rgb) * w * x; gy += (a.rgb - b.rgb) * w * y; xx += 2 * w * x * x; yy += 2 * w * y * y; xy += 2 * w * x * y;
        }
    if (w0 <= 1e-4) return float4(c.rgb, 0);
    q /= w0;
    float step1 = q.x > 0 ? max(q.y / q.x, 1.0) : 1; // the usual step here
    float det = xx * yy - xy * xy;
    float slope = det > 1e-3 ? 255 / p.c * (most(abs(gx * yy - gy * xy)) + most(abs(gy * xx - gx * xy))) / det : 0;
    float wide = p.b * p.c / step1; // sigma in pixels, over the step
    // no step it can take within reach: nothing to mend (dither removal may have softened one it cannot take, that stays)
    return float4(s / w0, smoothstep(0.02, 0.1, q.x * wide) * smoothstep(0.25, 0.5, w0 / wa) * (1 - smoothstep(1.0, 1.6, q.x * wide)) * (1 - smoothstep(0.35, 0.7, (q.x - slope) * wide)) * (1 - smoothstep(0.35, 0.6, q.z / step1)));
}
struct Three { float4 a, b, c; };
static Three wide(texture2d<float> a, texture2d<float> b, texture2d<float> c, float2 uv) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 n = float2(a.get_width(), a.get_height()); // an odd number of cells: the wider ones reach past the edge
    return {a.sample(s, uv), b.sample(s, uv * n / 2 / float2(b.get_width(), b.get_height())), c.sample(s, uv * n / 4 / float2(c.get_width(), c.get_height()))};
}
// per pixel of the picture that was judged: how much of each of the three averages it takes. one that can be trusted and is no
// further from the pixel than half a step can be (p.a levels)
fragment float4 fsBandPick(V in [[stage_in]], texture2d<float> t [[texture(0)]], texture2d<float> a [[texture(1)]], texture2d<float> b [[texture(2)]],
                           texture2d<float> c [[texture(3)]], constant P &p [[buffer(0)]]) {
    float3 o = t.read(uint2(in.pos.xy)).rgb;
    Three w = wide(a, b, c, in.uv);
    float4 d = 255 * float4(most(abs(w.a.rgb - o)), most(abs(w.b.rgb - o)), most(abs(w.c.rgb - o)), 0);
    return float4(w.a.a, w.b.a, w.c.a, 0) * (1 - smoothstep(p.a, 1.25 * p.a, d));
}
// the finished picture: the widest average picked, in the finished picture's tone (e), unless the pixel is far from it
// (p.a levels): a net put something there. alpha: how much of it is an average, for the dither
fragment float4 fsBandPut(V in [[stage_in]], texture2d<float> t [[texture(0)]], texture2d<float> k [[texture(1)]], texture2d<float> a [[texture(2)]],
                          texture2d<float> b [[texture(3)]], texture2d<float> c [[texture(4)]], texture2d<float> e [[texture(5)]], constant P &p [[buffer(0)]]) {
    constexpr sampler l(filter::linear, address::clamp_to_edge);
    constexpr sampler n(filter::nearest, address::clamp_to_edge);
    float3 o = t.read(uint2(in.pos.xy)).rgb, r = o;
    float3 w = k.sample(n, in.uv).rgb;
    if (most(w) <= 0) return float4(o, 0);
    Three q = wide(a, b, c, in.uv);
    float3 d = e.sample(l, in.uv * float2(a.get_width(), a.get_height()) / 4 / float2(e.get_width(), e.get_height())).rgb;
    r = mix(r, q.a.rgb + d, w.x); r = mix(r, q.b.rgb + d, w.y); r = mix(r, q.c.rgb + d, w.z);
    float near = 1 - smoothstep(p.a, 1.25 * p.a, 255 * most(abs(r - o)));
    return float4(mix(o, saturate(r), near), near * (1 - (1 - w.x) * (1 - w.y) * (1 - w.z)));
}

// after banding removal, instead of the sharpening in fsOut: the same sum, then to eight bits, with a dither of one level
// where something was smoothed (alpha) and the sharpening's change in whole levels there, so that it does not work on what
// lies between two. the rest comes out as fsOut has it. the pattern hangs on the pixel's place alone
constant float3 kLw = float3(0.2126, 0.7152, 0.0722);
fragment float4 fsBandOut(V in [[stage_in]], texture2d<float> t [[texture(0)]], constant P &p [[buffer(0)]]) { // p: texel, sharpening
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float4 q = t.sample(s, in.uv);
    float3 e = q.rgb;
    if (p.c > 0) {
        float3 b = t.sample(s, in.uv + float2(0, -p.b)).rgb, d = t.sample(s, in.uv + float2(-p.a, 0)).rgb;
        float3 f = t.sample(s, in.uv + float2(p.a, 0)).rgb, h = t.sample(s, in.uv + float2(0, p.b)).rgb;
        float3 mn = min(min(min(b, d), min(f, h)), e), mx = max(max(max(b, d), max(f, h)), e);
        float le = dot(e, kLw), lb = dot(b, kLw), ld = dot(d, kLw), lf = dot(f, kLw), lh = dot(h, kLw);
        float lmn = min(min(min(lb, ld), min(lf, lh)), le), lmx = max(max(max(lb, ld), max(lf, lh)), le);
        float amp = sqrt(saturate(min(lmn, 1 - lmx) / max(lmx, 1e-4)));
        float noise = saturate(abs(0.25 * (lb + ld + lf + lh) - le) / max(lmx - lmn, 1e-4));
        float w = amp * (-1.0 / mix(8.0, 5.0, p.c)) * (1 - 0.5 * noise);
        float lo = (lb * w + ld * w + lf * w + lh * w + le) / (1 + 4 * w);
        e = clamp(e + mix(lo - le, rint((lo - le) * 255) / 255, q.a), mn, mx);
    }
    float2 g = floor(in.pos.xy);
    float n = fract(g.x * 0.7548776662 + g.y * 0.5698402910); // evenly spread over any few pixels (the plastic number's lattice)
    return float4(saturate(e + (n - 0.5) * 0.98 / 255 * q.a), 1);
}

// clarity: the brightness against a wide average of it, the difference added again. the average is a guided filter's
// (the picture as its own guide, on a small copy): where the brightness around spreads far, at an outline, it goes along with the
// outline and no difference is left, so there is nothing to make a halo of
fragment float4 fsClearSmall(V in [[stage_in]], texture2d<float> t [[texture(0)]], constant P &p [[buffer(0)]]) { // p.c p.d: its size
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 o = 0.25 / float2(p.c, p.d);
    float l = 0;
    for (int i = 0; i < 4; i++) l += dot(t.sample(s, in.uv + o * float2(i & 1 ? 1 : -1, i & 2 ? 1 : -1)).rgb, kLw);
    return float4(l / 4, 0, 0, 1);
}
// one way of a blur, p.a p.b: the way, p.c: sigma in its pixels. p.d 1: of the brightness and its square. 2: of the line
// base = x * brightness + y fitted around each pixel (from its mean and mean square, kept in t). 0: of what is there
constant float kEdge2 [[function_constant(0)]];
fragment float4 fsClearBlur(V in [[stage_in]], texture2d<float> t [[texture(0)]], constant P &p [[buffer(0)]]) {
    int2 g = int2(in.pos.xy), hi = int2(t.get_width(), t.get_height()) - 1, way = int2(p.a, p.b);
    int n = int(ceil(2.5 * p.c));
    float2 s = 0;
    float ws = 0;
    for (int i = -n; i <= n; i++) {
        float2 v = t.read(uint2(clamp(g + way * i, int2(0), hi))).rg;
        if (p.d > 1.5) { float k = max(v.y - v.x * v.x, 0.0); k = k / (k + kEdge2); v = float2(k, v.x * (1 - k)); }
        else if (p.d > 0.5) v = float2(v.x, v.x * v.x);
        float w = exp(-0.5 * i * i / (p.c * p.c));
        s += v * w; ws += w;
    }
    return float4(s / ws, 0, 1);
}
// the difference is taken on the small copy: grain does not gain with the rest (fine detail is the sharpening's work). beside a wire, a letter or an outline the small copy has spread their
// brightness over the pixels around, there the pixel counts itself; and what is far from its surroundings is a thing of its
// own, not their texture: it gains less the further it is.
// brightness only, the same amount on all three channels, less the nearer a channel comes to its end: none is pushed
// onto it. strongest in the middle, nothing at black and white (by the average, so that texture keeps its shape)
fragment float4 fsClearPut(V in [[stage_in]], texture2d<float> t [[texture(0)]], texture2d<float> k [[texture(1)]], texture2d<float> m [[texture(2)]], constant P &p [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float4 o = t.read(uint2(in.pos.xy)); // its alpha is handed on
    float3 c = o.rgb;
    float2 q = k.sample(s, in.uv).rg;
    float l = m.sample(s, in.uv).r, y = dot(c, kLw), far = (y - l) / p.b;
    l = mix(l, y, far * far / (1 + far * far));
    float base = saturate(q.x * l + q.y), d = l - base;
    d *= p.a * 4 * base * (1 - base) / (1 + d * d / (p.c * p.c));
    float room = max((d > 0 ? 1 - most(c) : min(c.r, min(c.g, c.b))) - 1.0 / 255, 0.0); // a level short of it
    return float4(c + d * room / max(room + abs(d), 1e-5), o.a);
}
)M";

static id<MTLDevice> gDev;
static id<MTLRenderPipelineState> gCell, gTv, gMean, gHalf, gWide, gToned, gPick, gPut, gOut, gCSmall, gCBlur, gCPut;
static int gOk; // 0 not tried, 1 ready, -1 failed
bool failed() { return gOk < 0; }
static bool setup(id<MTLDevice> dev) {
    if (gOk) return gOk > 0;
    gOk = -1;
    gDev = dev;
    NSError *e = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kSrc options:nil error:&e];
    if (!lib) { logLine("banding removal, clarity: shaders did not compile, off for this session: %s", e.localizedDescription.UTF8String ?: "?"); return false; }
    MTLFunctionConstantValues *fc = [MTLFunctionConstantValues new];
    float e2 = kClearEdge * kClearEdge;
    [fc setConstantValue:&e2 type:MTLDataTypeFloat atIndex:0];
    struct { NSString *n; id<MTLRenderPipelineState> __strong *p; MTLPixelFormat a, b; } all[] = {
        {@"fsBandCell", &gCell, MTLPixelFormatRGBA16Unorm, MTLPixelFormatRGBA16Float}, {@"fsBandHalf", &gHalf, MTLPixelFormatRGBA16Unorm, MTLPixelFormatRGBA16Float},
        {@"fsBandTv", &gTv, MTLPixelFormatRGBA16Float, MTLPixelFormatInvalid}, {@"fsBandMean", &gMean, MTLPixelFormatRGBA16Unorm, MTLPixelFormatInvalid}, {@"fsBandWide", &gWide, MTLPixelFormatRGBA16Unorm, MTLPixelFormatInvalid},
        {@"fsBandTone", &gToned, MTLPixelFormatRGBA16Float, MTLPixelFormatInvalid}, {@"fsBandPick", &gPick, MTLPixelFormatRGBA8Unorm, MTLPixelFormatInvalid}, {@"fsBandPut", &gPut, MTLPixelFormatRGBA16Unorm, MTLPixelFormatInvalid},
        {@"fsBandOut", &gOut, MTLPixelFormatBGRA8Unorm, MTLPixelFormatInvalid}, {@"fsClearSmall", &gCSmall, MTLPixelFormatRG16Unorm, MTLPixelFormatInvalid},
        {@"fsClearBlur", &gCBlur, MTLPixelFormatRG16Unorm, MTLPixelFormatInvalid}, {@"fsClearPut", &gCPut, MTLPixelFormatRGBA16Unorm, MTLPixelFormatInvalid}};
    for (auto &x : all) {
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"vs"];
        pd.fragmentFunction = [lib newFunctionWithName:x.n constantValues:fc error:&e];
        pd.colorAttachments[0].pixelFormat = x.a;
        pd.colorAttachments[1].pixelFormat = x.b;
        if (pd.fragmentFunction) *x.p = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
        if (!*x.p) { logLine("banding removal, clarity: no pipeline %s, off for this session: %s", x.n.UTF8String, e.localizedDescription.UTF8String ?: "?"); return false; }
    }
    gOk = 1;
    return true;
}
static bool tex(id<MTLTexture> __strong &t, size_t w, size_t h, MTLPixelFormat f) { // t at this size, made when it is not
    if (t && t.width == w && t.height == h && t.pixelFormat == f) return true;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    return (t = [gDev newTextureWithDescriptor:d]) != nil;
}
static void draw(id<MTLCommandBuffer> cb, id<MTLRenderPipelineState> p, NSArray<id<MTLTexture>> *in, id<MTLTexture> out, id<MTLTexture> out2, const float *u, Mark mark) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = out;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    if (out2) { rp.colorAttachments[1].texture = out2; rp.colorAttachments[1].loadAction = MTLLoadActionDontCare; rp.colorAttachments[1].storeAction = MTLStoreActionStore; }
    if (mark) mark(rp);
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:p];
    if (u) [e setFragmentBytes:u length:16 atIndex:0];
    for (NSUInteger i = 0; i < in.count; i++) [e setFragmentTexture:in[i] atIndex:i];
    [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [e endEncoding];
}

// what was found on a picture before the upscaler: the averages per width, its tone, and what each pixel takes. two: a frame
// that super resolution scales ahead of its turn keeps its own until it is shown
struct Judged { id<MTLTexture> a[3], tone, pick; };
static Judged gJ[2];
static bool gHave[2];
static id<MTLTexture> gM[3], gV[3], gT, gNow, gTone, gFlat, gFin; // the judged picture's cells and their tv (gT: on its way there). the finished picture's tone and what it is off the judged one's, it without bands, and in eight bits
static id<MTLTexture> gSmall, gC[2], gClear; // clarity: the small copy, its averages in turns, the picture
void dropBands() {
    gHave[0] = gHave[1] = false;
    if (!gJ[0].pick && !gJ[1].pick && !gFlat) return;
    gJ[0] = gJ[1] = {};
    for (int i = 0; i < 3; i++) gM[i] = gV[i] = nil;
    gT = gNow = gTone = gFlat = gFin = nil;
}
void dropClarity() { if (gClear) gSmall = gC[0] = gC[1] = gClear = nil; }

// rows of the small copy: a quarter of 1080. under twice that (sd) nothing is done: a cell would be a pixel
static const size_t kRows = 270;
static size_t colsFor(id<MTLTexture> t) { return std::max<size_t>(1, (t.width * kRows + t.height / 2) / t.height); }

// the averages' sigma: 8, 20 and 48 px, on cells of 4, 8 and 16
static const float kSigma[3] = {2, 2.5f, 3};
void judge(id<MTLCommandBuffer> cb, id<MTLTexture> src, int k, bool ahead, Mark mark) {
    gHave[ahead] = false;
    if (k < 1 || k > 3 || src.height < 2 * kRows || !setup(cb.device)) return;
    Judged &j = gJ[ahead];
    size_t w = colsFor(src), h = kRows;
    bool ok = tex(j.pick, src.width, src.height, MTLPixelFormatRGBA8Unorm);
    for (int i = 0; i < 3; i++, w = (w + 1) / 2, h = (h + 1) / 2)
        ok = ok && tex(gM[i], w, h, MTLPixelFormatRGBA16Unorm) && tex(gV[i], w, h, MTLPixelFormatRGBA16Float) && tex(j.a[i], w, h, MTLPixelFormatRGBA16Unorm);
    ok = ok && tex(gT, gM[0].width, gM[0].height, MTLPixelFormatRGBA16Float) && tex(j.tone, gM[2].width, gM[2].height, MTLPixelFormatRGBA16Unorm);
    if (!ok) return;
    const Band &b = kBand[k];
    float u[4] = {b.step, 0, (float)gM[0].width, (float)gM[0].height}, o[4] = {b.off, 0, 0, 0}, c[4] = {gM[0].width / 4.0f, gM[0].height / 4.0f, 0, 0};
    draw(cb, gCell, @[src], gM[0], gT, u, mark);
    draw(cb, gTv, @[gM[0], gT], gV[0], nil, NULL, mark);
    for (int i = 1; i < 3; i++) draw(cb, gHalf, @[gM[i - 1], gV[i - 1]], gM[i], gV[i], NULL, mark);
    for (int i = 0; i < 3; i++) {
        float q[4] = {b.step, kSigma[i], (float)(4 << i), 0};
        draw(cb, gWide, @[gM[i], gV[i]], j.a[i], nil, q, mark);
    }
    draw(cb, gPick, @[src, j.a[0], j.a[1], j.a[2]], j.pick, nil, o, mark);
    draw(cb, gMean, @[gM[0]], j.tone, nil, c, mark); // from its cells: the picture is not read again
    gHave[ahead] = true;
}
void swapAhead() { std::swap(gJ[0], gJ[1]); std::swap(gHave[0], gHave[1]); }

id<MTLTexture> bands(id<MTLCommandBuffer> cb, id<MTLTexture> src, int k, Mark mark) {
    Judged &j = gJ[0];
    if (!gHave[0] || k < 1 || k > 3 || src.height < 2 * kRows) return src;
    size_t w = j.tone.width, h = j.tone.height;
    if (!tex(gFlat, src.width, src.height, MTLPixelFormatRGBA16Unorm) || !tex(gNow, w, h, MTLPixelFormatRGBA16Unorm) || !tex(gTone, w, h, MTLPixelFormatRGBA16Float)) return src;
    float o[4] = {2 * kBand[k].off + 1, 0, 0, 0}, c[4] = {j.a[0].width / 4.0f, j.a[0].height / 4.0f, 0, 0}; // o: with metalfx's outlines of a step
    draw(cb, gMean, @[src], gNow, nil, c, mark);
    draw(cb, gToned, @[gNow, j.tone], gTone, nil, NULL, mark);
    draw(cb, gPut, @[src, j.pick, j.a[0], j.a[1], j.a[2], gTone], gFlat, nil, o, mark);
    return gFlat;
}

id<MTLTexture> finish(id<MTLCommandBuffer> cb, id<MTLTexture> src, size_t w, size_t h, float sharpen, Mark mark) {
    if (!setup(cb.device) || !tex(gFin, w, h, MTLPixelFormatBGRA8Unorm)) return src;
    float u[4] = {1.0f / src.width, 1.0f / src.height, sharpen, 0};
    draw(cb, gOut, @[src], gFin, nil, u, mark);
    return gFin;
}

id<MTLTexture> clarity(id<MTLCommandBuffer> cb, id<MTLTexture> src, int k, Mark mark) {
    if (k < 1 || k > 3 || src.height < 2 * kRows || !setup(cb.device)) return src;
    size_t w = colsFor(src), h = kRows;
    if (!tex(gSmall, w, h, MTLPixelFormatRG16Unorm) || !tex(gC[0], w, h, MTLPixelFormatRG16Unorm) || !tex(gC[1], w, h, MTLPixelFormatRG16Unorm) || !tex(gClear, src.width, src.height, MTLPixelFormatRGBA16Unorm)) return src;
    const float s = 4; // sigma 16 px
    float u[4] = {0, 0, (float)w, (float)h}, b[4][4] = {{1, 0, s, 1}, {0, 1, s, 0}, {1, 0, s / 2, 2}, {0, 1, s / 2, 0}}, g[4] = {kClear[k].gain, kClearFine, kClearFar, 0};
    draw(cb, gCSmall, @[src], gSmall, nil, u, mark);
    for (int i = 0; i < 4; i++) draw(cb, gCBlur, @[i ? gC[i & 1] : gSmall], gC[~i & 1], nil, b[i], mark);
    draw(cb, gCPut, @[src, gC[0], gSmall], gClear, nil, g, mark);
    return gClear;
}

int selfTest(NSString *shaderSource) {
    int bad = 0;
    auto check = [&](const char *what, bool ok) { printf("%s %s\n", ok ? "ok  " : "FAIL", what); bad += !ok; };
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev || !shaderSource.length) { printf("note banding removal, clarity: no metal device or no shaders, their test skipped\n"); return 0; }
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLLibrary> lib = [dev newLibraryWithSource:shaderSource options:nil error:nil];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"vs"]; pd.fragmentFunction = [lib newFunctionWithName:@"fsOut"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    id<MTLRenderPipelineState> last = lib ? [dev newRenderPipelineStateWithDescriptor:pd error:nil] : nil;
    check("banding removal, clarity: the shaders compile", setup(dev) && last);
    if (!setup(dev) || !last) return bad;
    typedef std::vector<uint8_t> Px; // bgra
    typedef std::array<double, 3> C;
    int W = 1920, H = 1080;
    auto make = [&](std::function<C(int, int)> f) { Px p((size_t)W * H * 4, 255); for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) { C c = f(x, y); for (int i = 0; i < 3; i++) p[((size_t)y * W + x) * 4 + i] = (uint8_t)lround(fmin(255, fmax(0, c[i]))); } return p; };
    auto grey = [&](std::function<double(int, int)> f) { return make([&](int x, int y) { double v = f(x, y); return C{v, v, v}; }); };
    auto up = [&](const Px &p) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
        id<MTLTexture> t = [dev newTextureWithDescriptor:d];
        [t replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:p.data() bytesPerRow:W * 4];
        return t;
    };
    auto out = [&](id<MTLCommandBuffer> cb, id<MTLTexture> t, float sharp) { // the last pass, read back
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> o = [dev newTextureWithDescriptor:d];
        float u[4] = {1.0f / W, 1.0f / H, sharp, 0};
        draw(cb, last, @[t], o, nil, u, nil);
        [cb commit]; [cb waitUntilCompleted];
        Px p((size_t)W * H * 4);
        [o getBytes:p.data() bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        return p;
    };
    // the finished picture. seen: what is judged, the picture itself when empty. sharp as in the last pass
    auto noBands = [&](const Px &p, int k, float sharp, const Px &seen = {}) {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLTexture> t = up(p);
        judge(cb, seen.empty() ? t : up(seen), k, false, nil);
        t = finish(cb, bands(cb, t, k, nil), W, H, sharp, nil);
        return out(cb, t, 0);
    };
    auto clearer = [&](const Px &p, int k) { id<MTLCommandBuffer> cb = [q commandBuffer]; return out(cb, clarity(cb, up(p), k, nil), 0); };
    auto plain = [&](const Px &p, float sharp) { id<MTLCommandBuffer> cb = [q commandBuffer]; return out(cb, up(p), sharp); };
    auto at = [&](const Px &p, int x, int y) { return p[((size_t)y * W + x) * 4 + 1]; };
    // what is left of the steps of a gradient along x, L pixels a band: the largest change over 4 px in the mean of its rows, as a share of the step
    auto left = [&](const Px &p, int L, double step) {
        double worst = 0;
        std::vector<double> m(W);
        for (int x = 0; x < W; x++) { for (int y = H / 4; y < H * 3 / 4; y++) m[x] += at(p, x, y); m[x] /= H / 2; }
        for (int x = W / 3; x < W * 2 / 3; x++) worst = fmax(worst, fabs(m[x + 2] - m[x - 2]) - 4 * step / L);
        return worst / step;
    };
    auto ramp = [&](int L, int step) { return grey([=](int x, int) { return 50 + step * (x / L); }); };
    Px r1 = ramp(40, 1), r2 = ramp(60, 2), r4 = ramp(100, 4);
    double a1 = left(noBands(r1, 1, 0.6f), 40, 1), a2 = left(noBands(r2, 2, 0.6f), 60, 2), a4 = left(noBands(r4, 3, 0.6f), 100, 4), b4 = left(noBands(r4, 1, 0.6f), 100, 4);
    printf("note banding removal: left of a step of 1 at low %.0f %%, of 2 at medium %.0f %%, of 4 at high %.0f %%, of 4 at low %.0f %%\n", 100 * a1, 100 * a2, 100 * a4, 100 * b4);
    check("banding removal: steps of 1 (low), 2 (medium) and 4 levels (high) are gone to under a sixth", a1 < 1 / 6.0 && a2 < 1 / 6.0 && a4 < 1 / 6.0);
    check("banding removal: low leaves a step of 4 levels alone", b4 > 0.8);
    Px once = noBands(r1, 1, 0.6f);
    noBands(r4, 3, 0.6f); // another picture in between
    check("banding removal: the same picture gives the same bytes, whatever went up before it", once == noBands(r1, 1, 0.6f));
    { // the scaler's outlines: a level past the step on both sides. judged by the picture before it they go as well
        Px o = grey([](int x, int) { int k = x / 40, r = x % 40; return 50 + k + (r < 2 && k ? 1 : r > 37 ? -1 : 0); });
        double e = left(noBands(o, 1, 0, r1), 40, 1), alone = left(noBands(o, 1, 0), 40, 1);
        printf("note banding removal: with the scaler's outlines %.0f %% left, judged after the scaler %.0f %%\n", 100 * e, 100 * alone);
        check("banding removal: judged before the scaler, so its outlines on a step go with the step", e < 0.34 && alone > 2 * e);
    }
    unsigned seed = 7;
    std::vector<int> rnd((size_t)W * H);
    for (int &v : rnd) v = (seed = seed * 1664525u + 1013904223u) >> 16 & 1023;
    auto noise = [&](int x, int y, int n) { return rnd[(size_t)y * W + x] % (2 * n + 1) - n; };
    Px tex2 = grey([&](int x, int y) { return 90 + noise(x, y, 2); }), rough = make([&](int x, int y) { return C{40.0 + noise(x, y, 40), 128.0 + noise(y, x % H, 90), 200.0 + noise(x, y, 60)}; });
    // sharpened, a value that falls just between two levels can go the other way: a level, a handful in a picture
    auto tie = [](const Px &a, const Px &b) { size_t n = 0; for (size_t i = 0; i < a.size(); i++) { if (abs(a[i] - b[i]) > 1) return false; n += a[i] != b[i]; } return n < a.size() / 200000; };
    bool same = true;
    for (int k = 1; k <= 3; k++) for (const Px *p : {&tex2, &rough}) same &= noBands(*p, k, 0) == plain(*p, 0) && tie(noBands(*p, k, 0.6f), plain(*p, 0.6f));
    check("banding removal: fine texture of two levels and rough one come out as without it, to the byte (sharpened: but for ties in rounding)", same);
    { // a wall of brick, faint lines on flat ground, wide apart: texture though most of it is flat
        Px wall = grey([](int x, int y) { return 100 + (y % 24 < 2 || (x + (y / 24 % 2) * 30) % 60 < 2 ? -3 : 0); }), w = noBands(wall, 3, 0), w0 = plain(wall, 0);
        long moved = 0;
        for (size_t i = 0; i < w.size(); i++) moved += abs(w[i] - w0[i]) > 1;
        printf("note banding removal: faint lines, %.3f %% of the values moved\n", 100.0 * moved / w.size());
        check("banding removal: thin faint lines on flat ground stay at every strength", moved < (long)w.size() / 1000);
    }
    { // a gradient that ends at something else: the edge stays, nothing is dragged over it
        Px e = grey([](int x, int y) { return y < 540 ? 50 + x / 40 : 160 + x / 40 % 2 * 30; }), o = noBands(e, 1, 0);
        int worst = 0;
        for (int y = 530; y < 550; y++) for (int x = 200; x < W - 200; x++) worst = std::max(worst, abs(at(o, x, y) - at(e, x, y)));
        check("banding removal: at an edge no pixel moves by more than half a step and the dither", worst <= 1);
    }
    { // a net that makes it all brighter: its tone stays, the steps go
        Px t = grey([](int x, int) { return 60 + x / 40; }), o = noBands(t, 1, 0, r1);
        double d = 0;
        for (int x = 400; x < 1500; x++) d += at(o, x, 540) - at(t, x, 540);
        check("banding removal: a change of tone between the judged picture and the finished one stays, the steps go", left(o, 40, 1) < 1 / 6.0 && fabs(d / 1100) < 0.2);
    }
    { // a faint wire over a banded sky: the sky beside it is neither pulled towards it nor left in steps
        Px w = grey([](int x, int y) { return 50 + x / 40 - (y % 60 < 2 ? 9 : 0); }), o = noBands(w, 1, 0);
        double off = 0, most1 = 0;
        for (int x = 400; x < 1500; x++) { double m = 0; int n = 0; for (int y = 300; y < 780; y++) if (y % 60 > 5 && y % 60 < 57) { m += at(o, x, y); n++; } double e = m / n - (50 + (x - 19.5) / 40); off += e; most1 = fmax(most1, fabs(e)); }
        printf("note banding removal: sky between wires off the true gradient by %.2f levels, at most %.2f\n", off / 1100, most1);
        check("banding removal: a sky with faint wires over it comes out on the true gradient (within 0.15 of a level)", most1 < 0.15);
    }
    { // a gradient that runs into something else keeps its slope up to there, an average of one side only would bend it
        Px e = grey([](int, int y) { return y < 540 ? 50 + y / 12 : 200; }), o = noBands(e, 2, 0);
        double worst = 0;
        for (int y = 480; y < 534; y++) { double m = 0; for (int x = 400; x < 1500; x++) m += at(o, x, y); worst = fmax(worst, fabs(m / 1100 - (50 + (y - 5.5) / 12))); }
        printf("note banding removal: beside an edge off the true gradient by at most %.2f levels\n", worst);
        check("banding removal: a gradient keeps its slope up to an edge (within 0.6 of a level)", worst < 0.6);
    }
    { // a glow round a lamp: smooth, steep and bent. it keeps its shape
        auto glow = [](int x, int y) { return 40 + 90 * exp(-hypot(x - 960, y - 540) / 45.0); };
        Px e = grey(glow), o = noBands(e, 3, 0);
        double worst = 0;
        for (int d = 6; d < 300; d += 3) { double m = 0, t = 0; int n = 0; for (int a = 0; a < 360; a++) { int x = 960 + (int)lround(d * cos(a * M_PI / 180)), y = 540 + (int)lround(d * sin(a * M_PI / 180)); m += at(o, x, y); t += glow(x, y); n++; } worst = fmax(worst, fabs(m - t) / n); }
        printf("note banding removal: a glow off its shape by at most %.2f levels\n", worst);
        check("banding removal: a glow keeps its shape at every strength (within half a level)", worst < 0.5);
    }
    { // dither removal has softened a step of four, and low does not take it: it stays as soft as it is
        Px t = grey([](int x, int) { int k = x / 100, r = x % 100; return 50 + 4 * k + (r < 9 && k ? -2 + r * 2 / 9 : r > 90 ? (r - 90) * 2 / 9 : 0); });
        check("banding removal: a step it does not take is not made hard again where dither removal softened it", noBands(t, 1, 0, r4) == plain(t, 0));
    }
    { // light noise on the bands does not hide them
        Px n = grey([&](int x, int y) { return 50 + 4 * (x / 100) + (rnd[(size_t)y * W + x] % 20 ? 0 : 1); });
        check("banding removal: a level of noise on every twentieth pixel does not keep the steps", left(noBands(n, 3, 0), 100, 4) < 0.25);
    }
    { // finish(): between two levels
        Px f = grey([](int, int) { return 80; });
        check("banding removal: the last step is fsOut's sharpening where nothing was smoothed, but for ties in rounding", tie(noBands(rough, 0, 0.6f), plain(rough, 0.6f)) && noBands(rough, 0, 0) == plain(rough, 0) && noBands(f, 0, 0.6f) == f);
        long hi = 0, n = 0;
        int run = 0, longest = 0;
        for (int y = 300; y < 800; y++) for (int x = 819; x <= 821; x++) { bool on = at(once, x, y) > 50 + 20; hi += on; n++; if (x == 820) { run = on ? run + 1 : 0; longest = std::max(longest, run); } } // x 820 is a middle of a band: on its level, no dither
        long mid = 0, m = 0;
        for (int y = 300; y < 800; y++) for (int x = 799; x <= 800; x++) { mid += at(once, x, y) >= 70; m++; } // and 800 a step: half and half
        printf("note banding removal: dither at a step %.2f of the pixels up, in the middle of a band %.2f\n", (double)mid / m, (double)hi / n);
        check("banding removal: at the place of a step half the pixels are up, spread evenly", fabs((double)mid / m - 0.5) < 0.1);
    }
    { // a frame scaled ahead of its turn keeps what was found on it
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLTexture> t1 = up(r1), t4 = up(rough);
        judge(cb, t1, 1, true, nil);
        judge(cb, t4, 1, false, nil);
        finish(cb, bands(cb, t4, 1, nil), W, H, 0.6f, nil);
        swapAhead();
        check("banding removal: a frame scaled ahead of its turn gets what was found on it, not on the frame between", out(cb, finish(cb, bands(cb, t1, 1, nil), W, H, 0.6f, nil), 0) == once);
        dropBands();
        cb = [q commandBuffer];
        check("banding removal: nothing found (switched on in between), the picture as it is", bands(cb, t1, 1, nil) == t1);
        judge(cb, t1, 0, false, nil);
        check("banding removal, clarity: off is no pass at all", bands(cb, t1, 0, nil) == t1 && clarity(cb, t1, 0, nil) == t1);
    }
    // clarity. a patchy ground (blobs of 20 levels, 24 px) and hard edges
    auto spread = [&](const Px &p) { double s = 0, s2 = 0; long n = 0; for (int y = 200; y < H - 200; y += 3) for (int x = 200; x < W - 200; x += 3) { double v = at(p, x, y); s += v; s2 += v * v; n++; } return std::make_pair(s / n, sqrt(s2 / n - s / n * s / n)); };
    Px blobs = make([](int x, int y) { double v = 120 + 10 * sin(x * 0.13) * sin(y * 0.13); return C{v + 30, v, v - 25}; });
    double was = spread(blobs).second, g[4] = {};
    Px cl[4];
    for (int k = 1; k <= 3; k++) { cl[k] = clearer(blobs, k); g[k] = spread(cl[k]).second / was; }
    printf("note clarity: contrast of a patchy ground times %.2f, %.2f, %.2f\n", g[1], g[2], g[3]);
    check("clarity: more contrast in a patchy ground, more with each strength", g[1] > 1.1 && g[2] > g[1] + 0.1 && g[3] > g[2] + 0.1);
    check("clarity: its brightness as a whole stays", fabs(spread(cl[3]).first - spread(blobs).first) < 0.7);
    { bool ok = true; for (size_t i = 0; i < blobs.size(); i += 4 * 97) ok &= abs((cl[3][i] - cl[3][i + 1]) - (blobs[i] - blobs[i + 1])) <= 1 && abs((cl[3][i + 2] - cl[3][i + 1]) - (blobs[i + 2] - blobs[i + 1])) <= 1; check("clarity: brightness only, the channels keep their distance", ok); }
    check("clarity: the same picture gives the same bytes", clearer(blobs, 2) == cl[2]);
    { Px f = make([](int, int) { return C{90, 60, 30}; }); check("clarity: flat ground stays as it is", clearer(f, 3) == f); }
    { // a hard edge, 60 to 180: what stands past the flat level beside it
        Px e = grey([](int x, int) { return x < 960 ? 60 : 180; }), o = clearer(e, 2);
        int halo = 0;
        for (int x = 500; x < 1420; x++) halo = std::max(halo, x < 960 ? 60 - at(o, x, 540) : at(o, x, 540) - 180);
        printf("note clarity: halo at an edge of 120 levels, medium: %d\n", halo);
        check("clarity: medium leaves at most 4 levels of halo at an edge of 120", halo <= 4);
        Px wire = grey([](int, int y) { return y >= 540 && y < 542 ? 30 : 150; }), w = clearer(wire, 2);
        int by = 0;
        for (int y = 500; y < 580; y++) if (y < 539 || y > 542) by = std::max(by, abs(at(w, 960, y) - 150));
        check("clarity: a thin dark line leaves no shadow beside it (medium, under 5 levels)", by < 5);
        check("clarity: a thing far from its surroundings gains little itself (the line: under 8 levels)", abs(at(w, 960, 541) - 30) < 8);
    }
    { // both at once: where nothing was smoothed it is clarity alone, no dither on what clarity made
        Px n = grey([&](int x, int y) { return 120 + 10 * sin(x * 0.13) * sin(y * 0.13) + noise(x, y, 3); });
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLTexture> t = up(n);
        judge(cb, t, 2, false, nil);
        t = finish(cb, clarity(cb, bands(cb, t, 2, nil), 2, nil), W, H, 0, nil);
        Px o = out(cb, t, 0), c = clearer(n, 2); // its small copy is made from 16 bits instead of 8: some 0.14 % round the other way. dithered it is 18 %
        size_t d = 0; int far = 0;
        for (size_t i = 0; i < o.size(); i++) { d += o[i] != c[i]; far = std::max(far, abs(o[i] - c[i])); }
        check("banding removal and clarity together: a rough patchy ground comes out as with clarity alone, but for rounding", far <= 1 && d < o.size() / 100);
    }
    { // near the ends: nothing pushed onto black or white
        Px e = make([](int x, int y) { double v = 14 * sin(x * 0.13) * sin(y * 0.13); return C{238 + v, 128 + v, 16 + v}; }), o = clearer(e, 3);
        long n = 0;
        for (size_t i = 0; i < o.size(); i++) n += i % 4 != 3 && ((o[i] == 0 && e[i] > 0) || (o[i] == 255 && e[i] < 255));
        check("clarity: no channel is pushed onto black or white", n == 0);
    }
    { // sizes go by the picture's height: the same picture at 1440 rows
        auto wide = [](double x, double y) { double v = 120 + 12 * sin(x * 0.05) * sin(y * 0.05); return C{v + 30, v, v - 25}; }; // blobs as wide as the average, their gain hangs on its width
        Px small = make(wide);
        double was1 = left(noBands(r1, 1, 0), 40, 1), b1 = spread(clearer(small, 2)).second / spread(small).second;
        W = 2560; H = 1440;
        Px big = make([&](int x, int y) { return wide(x * 0.75, y * 0.75); }), rb = grey([](int x, int) { return 50 + (x * 3 / 4) / 40; });
        double b2 = spread(clearer(big, 2)).second / spread(big).second, now1 = left(noBands(rb, 1, 0), 53, 1);
        printf("note at 1440 rows: contrast times %.2f, step left %.0f %% (1080: %.2f, %.0f %%)\n", b2, 100 * now1, b1, 100 * was1);
        check("banding removal, clarity: the same at 1440 rows as at 1080", fabs(b2 - b1) < 0.02 && now1 < 1 / 6.0);
        W = 640; H = 480;
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLTexture> s = up(grey([](int x, int) { return 50 + x / 40; }));
        judge(cb, s, 2, false, nil);
        check("banding removal, clarity: under 540 rows both leave the picture alone", bands(cb, s, 2, nil) == s && clarity(cb, s, 2, nil) == s);
    }
    dropBands(); dropClarity();
    return bad;
}
}
