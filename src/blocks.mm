// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
//
// the method (block matching on the frame in between, coarse to fine, a per-pixel choice among a few vectors, a 3x3
// vector medoid) follows macframegen; the whole picture's shift as a start for fast pans, and taking the side that
// fits where the two frames disagree, follow zerofg. taking still pixels out of both frames before the search and
// putting them back after (genHudErase) follows the method described for veyra nrvideo and pushfps; its still rule is
// hud lock's (from pushfps). see THIRD_PARTY_NOTICES.md. the still rule (stillUp and lockMap) is ported from PushFPS
// (github.com/DosukaSOL/PushFPS, shaders/PushHudLockUpdate.hlsl and PushHudLockCompose.hlsl at commit 3be641ca,
// GPL-3.0-or-later, Copyright (C) 2026 DosukaSOL and the PushFPS contributors; see THIRD_PARTY_NOTICES.md), restated
// from hud lock's port in resources/Shaders.metal. the rest written for meyra, its own numbers
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "blocks.h"
#include "common.h"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <os/lock.h>
#include <string>
#include <unistd.h>
#include <vector>

namespace blocks {

// all matching is on luma, chroma goes along. a pyramid per frame: level 1 is half the picture, every next one half
// again, the last one the first at most kTopMax wide. a field is one vector per 8x8 cell of a level, kept in full
// picture pixels, prev to cur, and read as "this piece of the frame in between sits at p - v/2 in prev, p + v/2 in
// cur". every level's search starts from the field above it; the top one from a 1x1 field that holds zero, or with
// genShift the shift of the whole picture. after the search a medoid, at the end a choice per level 1 pixel
static NSString *const kKernels = @R"M(
#include <metal_stdlib>
using namespace metal;
constexpr sampler tween(address::clamp_to_edge, coord::pixel, filter::linear); // bilinear, in pixels, edges repeated
constant int kCell = 8;      // a cell, in pixels of its level
constant int kWin = 12;      // a cell is judged over this: itself and 2 px of the cells around
constant float kOut = 0.01f; // search: a tap that reads outside the picture costs this (an edge that slid in or out)
#ifndef PLAIN
#define PLAIN 0 // 1: nothing known is skipped (pick, sharp). the self-test only, which wants the same bytes from both
#endif
// slots, every kernel: what it writes first, then what it reads (prev before cur, frames before fields), its
// constants in buffer 7

// each pixel of the next level is the mean of the 2x2 under it: one filtered read where the four meet
kernel void halve(texture2d<float, access::write> dst [[texture(0)]], texture2d<float> src [[texture(1)]],
                  uint2 gid [[thread_position_in_grid]]) {
    dst.write(src.sample(tween, float2(gid * 2 + 1)), gid);
}

// prev read at p - h against cur at p + h over the n x n pixels from o, only taps with both samples inside the
// picture. drift: their summed difference and how many, for the mean; every second tap each way, read where four
// pixels meet, so all of them in a quarter of the reads. mismatch: the summed absolute difference less a given mean,
// and how many taps. selects, not branches: a branch in here doubled the search's time
static float2 drift(texture2d<float> prev, texture2d<float> cur, float2 o, int n, float2 h) {
    float2 lo = fabs(h), hi = float2(prev.get_width(), prev.get_height()) - lo, s = 0;
    for (int y = 0; y < n; y += 2) // every second tap each way: the mean needs no more
        for (int x = 0; x < n; x += 2) {
            float2 p = o + float2(x, y) + 1.0f;
            s += select(float2(0), float2(prev.sample(tween, p - h).r - cur.sample(tween, p + h).r, 1), all(p >= lo) && all(p <= hi));
        }
    return s;
}
static float2 mismatch(texture2d<float> prev, texture2d<float> cur, float2 o, int n, float2 h, float mean) {
    float2 lo = fabs(h), hi = float2(prev.get_width(), prev.get_height()) - lo, s = 0;
    for (int y = 0; y < n; y++)
        for (int x = 0; x < n; x++) {
            float2 p = o + float2(x, y) + 0.5f;
            s += select(float2(0), float2(fabs(prev.sample(tween, p - h).r - cur.sample(tween, p + h).r - mean), 1), all(p >= lo) && all(p <= hi));
        }
    return s;
}

// the vectors a field offers at a point given in its cells (cell k spans k..k+1): the cell the point is in, the one
// beside it and the one above or below it on the sides the point leans to, and a blend of the three, linear over the
// triangle of their centres. no reads of the far corner
struct Near { float2 own, side, updown, blend; };
static Near nearby(texture2d<float, access::read> f, float2 at) {
    int2 last = int2(f.get_width(), f.get_height()) - 1;
    int2 k = clamp(int2(floor(at)), int2(0), last);
    float2 d = clamp(at - float2(k) - 0.5f, -0.5f, 0.5f);
    int2 lean = select(int2(-1), int2(1), d >= 0.0f);
    Near r;
    r.own = f.read(uint2(k)).xy;
    r.side = f.read(uint2(clamp(k + int2(lean.x, 0), int2(0), last))).xy;
    r.updown = f.read(uint2(clamp(k + int2(0, lean.y), int2(0), last))).xy;
    d = fabs(d);
    r.blend = r.own + d.x * (r.side - r.own) + d.y * (r.updown - r.own);
    return r;
}

// one simdgroup per cell. starts: what the field above offers here (the blend, then the three cells) and zero, each
// searched over its own square of +-r steps; a start whose square lies inside another one's is skipped. the blend is
// also what the cost penalty measures from. at the top the field above is 1x1: all of it is zero or the picture's shift
// small (kSmall): the medoid above takes out a thing narrower than two of its cells (a character, a ball) with the
// wrong vectors, so the cell above's own vector from before its medoid is one more start (rRaw, -1 none). and where
// even the best fits badly (over wideOver), a second look +-rWide steps of twice the size around it: a thing moving
// some 30-60 px a frame against its ground is otherwise out of reach below the top
struct Lv { int rBlend, rNear, rZero; float step, toFull, lam, zeroBonus; int rRaw, rWide; float wideOver, edge; };
static float cellCost(texture2d<float> prev, texture2d<float> cur, float2 o, float2 v, float2 want, float lam) {
    float2 d = drift(prev, cur, o, kWin, v * 0.5f); // its mean out: a fade or a flash changes brightness, not where things are
    float2 m = mismatch(prev, cur, o, kWin, v * 0.5f, d.x / max(d.y, 1.0f)), off = fabs(v - want);
    return (m.x + kOut * (float(kWin * kWin) - m.y)) / float(kWin * kWin) + lam * (off.x + off.y);
}
kernel void search(texture2d<float, access::write> out [[texture(0)]], texture2d<float> prev [[texture(1)]],
                   texture2d<float> cur [[texture(2)]], texture2d<float, access::read> above [[texture(3)]],
                   texture2d<float, access::read> rawAbove [[texture(4)]],
                   constant Lv &p [[buffer(7)]], uint2 cell [[threadgroup_position_in_grid]],
                   uint lane [[thread_index_in_simdgroup]]) {
    Near n = nearby(above, (float2(cell) + 0.5f) * 0.5f);
    // kBorder: within p.edge (this level's px) of the picture's edge kSmall's start from above and its wide look stay
    // out: there they found the edge's own mess (what slid in, the hud in the corners) more than anything small
    float2 o = float2(cell) * float(kCell) - float(kWin - kCell) * 0.5f, size = float2(prev.get_width(), prev.get_height());
    bool atEdge = p.edge > 0 && (any(o < p.edge) || any(o + float(kWin) > size - p.edge));
    int ns = p.rRaw >= 0 && !atEdge ? 6 : 5;
    float2 st[6] = {n.blend, n.own, n.side, n.updown, 0, 0};
    if (ns == 6) st[5] = rawAbove.read(min(cell / 2, uint2(rawAbove.get_width(), rawAbove.get_height()) - 1)).xy;
    int r[6] = {p.rBlend, p.rNear, p.rNear, p.rNear, p.rZero, p.rRaw}, end[6], total = 0;
    for (int i = 0; i < ns; i++) st[i] = round(st[i] / (p.toFull * p.step)) * p.step; // in this level's pixels, on the grid
    float2 want = st[0];
    for (int i = 0; i < ns; i++) {
        bool inside = false;
        for (int j = 0; j < ns; j++)
            if (j != i && (r[j] > r[i] || (r[j] == r[i] && j < i)) && all(fabs(st[j] - st[i]) <= float(r[j] - r[i]) * p.step)) inside = true;
        total += inside ? 0 : (2 * r[i] + 1) * (2 * r[i] + 1);
        end[i] = total;
    }
    float best = INFINITY;
    float2 got = 0;
    for (int t = int(lane); t < total; t += 32) {
        int i = 0;
        while (t >= end[i]) i++;
        int j = t - (i ? end[i - 1] : 0), w = 2 * r[i] + 1;
        float2 v = st[i] + float2(j % w - r[i], j / w - r[i]) * p.step;
        float c = cellCost(prev, cur, o, v, want, p.lam);
        if (all(v == 0.0f)) c -= p.zeroBonus;
        if (c < best) { best = c; got = v; }
    }
    float low = simd_min(best);
    if (p.rWide > 0 && low > p.wideOver && !atEdge) { // the same for the whole simdgroup
        float2 mid = simd_shuffle(got, simd_min(best == low ? lane : 32u));
        int w = 2 * p.rWide + 1;
        for (int t = int(lane); t < w * w; t += 32) {
            float2 v = mid + float2(t % w - p.rWide, t / w - p.rWide) * 2.0f * p.step;
            float c = cellCost(prev, cur, o, v, want, p.lam);
            if (c < best) { best = c; got = v; }
        }
        low = simd_min(best);
    }
    if (lane == simd_min(best == low ? lane : 32u)) out.write(float4(got * p.toFull, 0, 0), cell);
}

// a medoid over 3x3 vectors: each of the nine adds its l1 distance to every other one (36 pairs, each counted for
// both), the lowest total wins, the middle one on a tie. single wrong vectors go, edges between motions keep their place
kernel void medoid(texture2d<float, access::write> dst [[texture(0)]], texture2d<float, access::read> src [[texture(1)]],
                   uint2 gid [[thread_position_in_grid]]) {
    int2 last = int2(src.get_width(), src.get_height()) - 1;
    float2 v[9];
    float sum[9];
    for (int i = 0; i < 9; i++) {
        v[i] = src.read(uint2(clamp(int2(gid) + int2(i % 3, i / 3) - 1, int2(0), last))).xy;
        sum[i] = 0;
    }
    for (int i = 0; i < 9; i++)
        for (int j = i + 1; j < 9; j++) {
            float2 d = fabs(v[i] - v[j]);
            sum[i] += d.x + d.y;
            sum[j] += d.x + d.y;
        }
    int at = 4;
    for (int i = 0; i < 9; i++) if (sum[i] < sum[at] - 1e-4f) at = i;
    dst.write(float4(v[at], 0, 0), gid);
}

// where only one of the two frames has a cell's content (slid in or out at an edge) its cost is flat and its vector is
// what the coarser level guessed: it takes the vector of the nearest cell further in that could be measured. measured:
// at least half of the cell's window has both samples inside. level 1, run on the finest field
static float seen(float2 o, float2 h, float2 size) {
    float2 lo = max(o, fabs(h)), hi = min(o + float(kWin), size - fabs(h));
    float2 f = saturate((hi - lo) / float(kWin));
    return f.x * f.y;
}
kernel void fill(texture2d<float, access::write> dst [[texture(0)]], texture2d<float, access::read> src [[texture(1)]],
                 constant float2 &size [[buffer(7)]], uint2 gid [[thread_position_in_grid]]) {
    int2 n = int2(src.get_width(), src.get_height());
    float2 v = src.read(gid).xy;
    float2 o = float2(gid) * float(kCell) - float(kWin - kCell) * 0.5f;
    if (seen(o, v * 0.25f, size) < 0.5f) {
        // inwards along the axis the vector leaves the picture by
        float2 h = fabs(v * 0.25f);
        bool across = min(o.x + float(kWin), size.x - h.x) - max(o.x, h.x) < min(o.y + float(kWin), size.y - h.y) - max(o.y, h.y);
        int2 step = across ? int2(int(gid.x) * 2 < n.x ? 1 : -1, 0) : int2(0, int(gid.y) * 2 < n.y ? 1 : -1);
        for (int2 c = int2(gid) + step; all(c >= 0) && all(c < n); c += step) {
            float2 w = src.read(uint2(c)).xy;
            if (seen(float2(c) * float(kCell) - float(kWin - kCell) * 0.5f, w * 0.25f, size) >= 0.5f) { v = w; break; }
        }
    }
    dst.write(float4(v, 0, 0), gid);
}

// genShift: the whole picture moved by one shift, on the top level. one threadgroup per shift, the mean difference
// where the two overlap (every second pixel each way), at least half the picture overlapping
struct GP { int range; float scale; };
kernel void shiftCost(device float *cost [[buffer(0)]], texture2d<float, access::read> prev [[texture(0)]],
                      texture2d<float, access::read> cur [[texture(1)]], constant GP &p [[buffer(7)]],
                      uint2 tg [[threadgroup_position_in_grid]], uint t [[thread_index_in_threadgroup]],
                      uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
    threadgroup float2 part[2];
    int2 d = int2(tg) - p.range;
    int w = int(prev.get_width()), h = int(prev.get_height());
    int x0 = max(0, -d.x), x1 = min(w, w - d.x), y0 = max(0, -d.y), y1 = min(h, h - d.y);
    float2 s = 0;
    for (int y = y0 + int(t / 32) * 2; y < y1; y += 4)
        for (int x = x0 + int(t % 32) * 2; x < x1; x += 64)
            s += float2(fabs(prev.read(uint2(x, y)).r - cur.read(uint2(x + d.x, y + d.y)).r), 1.0f);
    s = simd_sum(s);
    if (lane == 0) part[sg] = s;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (t != 0) return;
    s = part[0] + part[1];
    bool enough = (x1 - x0) * (y1 - y0) * 2 >= w * h;
    cost[tg.y * (2 * p.range + 1) + tg.x] = enough && s.y > 0 ? s.x / s.y : INFINITY;
}
// the cheapest shift into the 1x1 field the top level starts from. equal costs go to the shift nearer zero, so a
// black or flat picture says zero
static bool cheaper(float c, int i, float bc, int bi, int side, int range) {
    int di = abs(i % side - range) + abs(i / side - range), db = abs(bi % side - range) + abs(bi / side - range);
    return c < bc || (c == bc && di < db);
}
kernel void shiftBest(texture2d<float, access::write> g [[texture(0)]], device const float *cost [[buffer(0)]],
                      constant GP &p [[buffer(7)]], uint t [[thread_index_in_threadgroup]]) {
    threadgroup float tc[256];
    threadgroup int ti[256];
    int side = 2 * p.range + 1, n = side * side;
    float c = INFINITY;
    int at = n / 2;
    for (int i = int(t); i < n; i += 256) if (cheaper(cost[i], i, c, at, side, p.range)) { c = cost[i]; at = i; }
    tc[t] = c; ti[t] = at;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (t != 0) return;
    for (int i = 1; i < 256; i++) if (cheaper(tc[i], ti[i], c, at, side, p.range)) { c = tc[i]; at = ti[i]; }
    float2 v = isfinite(c) ? float2(at % side - p.range, at / side - p.range) * p.scale : float2(0);
    g.write(float4(v, 0, 0), uint2(0));
}

// per pixel of level 1 (the chroma grid): which vector to use. the field's blend holds the place: it comes from the
// 12x12 search and agrees with the cells around. a challenger takes it over only when its 3x3 cost is under a share
// of the holder's, the cells first (own, side, up or down), zero last: zero has to beat whatever holds by then.
// equal never takes over, and nothing takes over a holder that matches exactly. only taps with both samples inside
// count, averaged; with fewer than 5 of 9 inside a vector is not measured: a challenger is passed over, an unmeasured
// blend stays (an edge slid in, the edge fill chose it). the plain difference here: the field already took the mean
// out, and a 3x3 is too small to lose its own (0.1 db worse)
struct PK { float cellShare, zeroShare, zTie, zGap, zTex; };
static float patchCost(texture2d<float> prev, texture2d<float> cur, float2 q, float2 v) {
    float2 m = mismatch(prev, cur, q - 1.5f, 3, v * 0.25f, 0); // level 1: half of v is v / 4 of its pixels
    return m.y >= 5 ? m.x / m.y : INFINITY;
}
kernel void pick(texture2d<float, access::write> vec [[texture(0)]], texture2d<float, access::write> cost [[texture(1)]],
                 texture2d<float> prev [[texture(2)]], texture2d<float> cur [[texture(3)]],
                 texture2d<float, access::read> field [[texture(4)]],
                 constant PK &p [[buffer(7)]], uint2 gid [[thread_position_in_grid]]) {
    float2 q = float2(gid) + 0.5f;
    Near n = nearby(field, q / float(kCell));
    float2 holder = n.blend;
    float held = patchCost(prev, cur, q, holder);
    if (isfinite(held)) {
        // inside one motion most of the five are the same vector: a repeat takes the cost found before, and the choice
        // goes on as ever (not left out: with kStill zero can win where the same vector as a cell did not)
        float2 v[5] = {n.blend, n.own, n.side, n.updown, 0};
        float found[5] = {held};
        for (int i = 0; i < 4; i++) {
            int j = 0;
            while (j <= i && (PLAIN || any(v[j] != v[i + 1]))) j++;
            float c = found[i + 1] = j <= i ? found[j] : patchCost(prev, cur, q, v[i + 1]);
            // still (kStill): a narrow still thing over a fast pan fits the pan too, both sides of it land on ground.
            // where zero fits about as well and the place has texture, zero takes it
            if (i == 3 && p.zTie > 0 && c < p.zTie && c <= held + p.zGap) {
                int2 hi = int2(prev.get_width(), prev.get_height()) - 1;
                float m = 0, d = 0;
                for (int k = 0; k < 16; k++) m += prev.read(uint2(clamp(int2(q) + int2(k % 4 - 2, k / 4 - 2), int2(0), hi))).r / 16;
                for (int k = 0; k < 16; k++) d += fabs(prev.read(uint2(clamp(int2(q) + int2(k % 4 - 2, k / 4 - 2), int2(0), hi))).r - m) / 16;
                if (d > p.zTex) { holder = 0; held = c; continue; }
            }
            if (c < held * (i < 3 ? p.cellShare : p.zeroShare)) { holder = v[i + 1]; held = c; }
        }
    }
    vec.write(float4(holder, 0, 0), gid);
    cost.write(float4(isfinite(held) ? held : 0.0f), gid); // for kSides
}

// band (kBand): where no vector fits both sides (pick cost over p.lo), the place is seen in one frame only: ground a
// still or slow thing covers or uncovers. its vector comes from around, rings 4, 8, 16, 32 px out (chroma pixels),
// the first one the field agrees with where it lands on at least one side. a few passes reach into wider bands
struct BF { float lo, tol; int steps; };
kernel void band(texture2d<float, access::write> dst [[texture(0)]], texture2d<float, access::read> vec [[texture(1)]],
                 texture2d<float, access::read> cost [[texture(2)]], constant BF &p [[buffer(7)]],
                 uint2 gid [[thread_position_in_grid]]) {
    int2 last = int2(vec.get_width(), vec.get_height()) - 1;
    float2 v = vec.read(gid).xy, q = float2(gid) + 0.5f;
    if (cost.read(gid).r <= p.lo) { dst.write(float4(v, 0, 0), gid); return; }
    auto at = [&](float2 c) { return vec.read(uint2(clamp(int2(floor(c)), int2(0), last))).xy; };
    float best = INFINITY;
    for (int r = 0; r < p.steps; r++)
        for (int k = 0; k < 8; k++) {
            float2 u = at(q + float2(cos(k * 0.785398f), sin(k * 0.785398f)) * float(4 << r));
            float s = min(length(at(q - u * 0.25f) - u), length(at(q + u * 0.25f) - u)); // half of u, in chroma pixels
            if (s >= p.tol) continue;
            s += 0.05f * float(r); // nearer rings first
            if (s < best) { best = s; v = u; }
        }
    dst.write(float4(v, 0, 0), gid);
}

// whole (kWhole): how much of the picture no vector fits, counted once a simdgroup
kernel void unfit(device atomic_uint *n [[buffer(0)]], texture2d<float, access::read> cost [[texture(0)]],
                  constant float &over [[buffer(7)]], uint2 gid [[thread_position_in_grid]]) {
    uint bad = simd_sum(cost.read(gid).r > over ? 1u : 0u);
    if (simd_is_first()) atomic_fetch_add_explicit(n, bad, memory_order_relaxed);
}

// sides (kSides), once a pair in solve(): which side to believe where something covers or uncovers. every pixel of the
// frame in between writes its match cost where it lands in prev and in cur, the lowest stays (a z-buffer by cost). a
// side whose spot is held by something that matches clearly better shows that thing there, not this one: the other
// side is taken. +1 prev only, -1 cur only, 0 both. then smoothed over 5x5 points 2 apart, counting the ones that move
// like here, so whole parts of an edge take the same side
struct SD { float lo, hi, sig; int step; };
kernel void ownClear(device uint *held [[buffer(0)]], uint2 gid [[thread_position_in_grid]], uint2 n [[threads_per_grid]]) {
    held[gid.y * n.x + gid.x] = 0xffffffffu;
}
kernel void ownHit(device atomic_uint *held [[buffer(0)]], texture2d<float, access::read> vec [[texture(0)]],
                   texture2d<float, access::read> cost [[texture(1)]], uint2 gid [[thread_position_in_grid]]) {
    int2 n = int2(vec.get_width(), vec.get_height());
    float2 q = float2(gid) + 0.5f, v = vec.read(gid).xy;
    uint key = uint(saturate(cost.read(gid).r) * 65535.0f);
    int2 a = int2(floor(q - v * 0.25f)), b = int2(floor(q + v * 0.25f)); // half of v, in chroma pixels
    if (all(a >= 0) && all(a < n)) atomic_fetch_min_explicit(&held[a.y * n.x + a.x], key, memory_order_relaxed);
    if (all(b >= 0) && all(b < n)) atomic_fetch_min_explicit(&held[n.x * n.y + b.y * n.x + b.x], key, memory_order_relaxed);
}
kernel void sideOwn(texture2d<float, access::write> dst [[texture(0)]], texture2d<float, access::read> vec [[texture(1)]],
                    texture2d<float, access::read> cost [[texture(2)]], device const uint *held [[buffer(0)]],
                    constant SD &p [[buffer(7)]], uint2 gid [[thread_position_in_grid]]) {
    int2 n = int2(vec.get_width(), vec.get_height());
    float2 q = float2(gid) + 0.5f, v = vec.read(gid).xy;
    float e = cost.read(gid).r, ea = 2, eb = 2;
    int2 a = int2(floor(q - v * 0.25f)), b = int2(floor(q + v * 0.25f));
    for (int y = -1; y <= 1; y++)
        for (int x = -1; x <= 1; x++) {
            int2 pa = a + int2(x, y), pb = b + int2(x, y);
            if (all(pa >= 0) && all(pa < n)) ea = min(ea, float(held[pa.y * n.x + pa.x]) / 65535.0f);
            if (all(pb >= 0) && all(pb < n)) eb = min(eb, float(held[n.x * n.y + pb.y * n.x + pb.x]) / 65535.0f);
        }
    dst.write(float4(smoothstep(p.lo, p.hi, e - eb) - smoothstep(p.lo, p.hi, e - ea)), gid);
}
kernel void sideSmooth(texture2d<float, access::write> dst [[texture(0)]], texture2d<float, access::read> src [[texture(1)]],
                       texture2d<float, access::read> vec [[texture(2)]], constant SD &p [[buffer(7)]],
                       uint2 gid [[thread_position_in_grid]]) {
    int2 last = int2(vec.get_width(), vec.get_height()) - 1;
    float2 v = vec.read(gid).xy;
    float s = 0, n = 0;
    for (int y = -2; y <= 2; y++)
        for (int x = -2; x <= 2; x++) {
            uint2 at = uint2(clamp(int2(gid) + int2(x, y) * p.step, int2(0), last));
            float2 d = vec.read(at).xy - v;
            float w = exp(-dot(d, d) / (p.sig * p.sig));
            s += w * src.read(at).r; n += w;
        }
    dst.write(float4(s / n), gid);
}

// a frame at time t (0 prev, 1 cur), one thread per chroma pixel and its 2x2 luma: prev read at p - t v, cur at
// p + (1 - t) v, prev counting 1 - t and cur t, so the nearer frame counts more. a side whose sample lies outside the
// picture gives way to the other. relook: the field is solved for t = 0.5, at t the vector here belongs to what sat
// at p + (0.5 - t) v then, so it is read again from there (once, the nearest cell). still: no vectors at all, a plain
// cross-fade by t (the time blend)
// fallback (kFallback): where the two warped samples still disagree over the 2x2 (by more than kApartLo of the luma
// range, fully at kApartHi) the vector is wrong or one side shows something else: it goes over to the time blend, a
// soft or doubled edge instead of a torn one. not at the picture's edge, where one side is outside by design
// doubt (genDoubt): each side counts as far as the field where its sample lands moves the same way as here, else
// something else is there (covering, uncovered) and the other side is taken; never less than a floor, so where both
// sides slip they still mix by how much. (softening both where neither counts was tried: it touched 0.1% of pixels for
// +0.01 db)
// sides (kSides): the pair's side map, read where this place sat at t = 0.5, pulls the weight toward the side it
// names; fixed for the pair, so the same place keeps its side over all the frames made from it
// near (kNear, with kFallback): the fallback takes the nearer real frame as it is instead of the time blend, the two
// meeting in a short cross-fade around t 0.5
struct MP { float sw, sh, sig, floor, t; int doubt, relook, still, fall; float lo, hi; int sides, near, crisp, detail, mean; };
// catmull-rom, 4x4 reads, edges held: the warped luma keeps its fine detail where bilinear would soften it. one: a
// whole pixel off both ways 15 of the 16 weights are zero, so one read. the shape of this (the flag, the test in here,
// not around it) was picked by the bytes: written otherwise the compiler rounded single pixels the other way
static float sharp(texture2d<float> t, float2 s, bool one) {
    float2 q = s - 0.5f, i = floor(q), f = q - i;
    if (!PLAIN && one && all(f == 0.0f)) return t.read(uint2(clamp(int2(i), int2(0), int2(t.get_width() - 1, t.get_height() - 1)))).r;
    float4 wx = float4(((-0.5f * f.x + 1.0f) * f.x - 0.5f) * f.x, (1.5f * f.x - 2.5f) * f.x * f.x + 1.0f,
                       ((-1.5f * f.x + 2.0f) * f.x + 0.5f) * f.x, (0.5f * f.x - 0.5f) * f.x * f.x);
    float4 wy = float4(((-0.5f * f.y + 1.0f) * f.y - 0.5f) * f.y, (1.5f * f.y - 2.5f) * f.y * f.y + 1.0f,
                       ((-1.5f * f.y + 2.0f) * f.y + 0.5f) * f.y, (0.5f * f.y - 0.5f) * f.y * f.y);
    int2 mx = int2(t.get_width() - 1, t.get_height() - 1), b = int2(i) - 1;
    float r = 0;
    for (int y = 0; y < 4; y++) {
        uint ry = uint(clamp(b.y + y, 0, mx.y));
        float4 row = float4(t.read(uint2(uint(clamp(b.x, 0, mx.x)), ry)).r, t.read(uint2(uint(clamp(b.x + 1, 0, mx.x)), ry)).r,
                            t.read(uint2(uint(clamp(b.x + 2, 0, mx.x)), ry)).r, t.read(uint2(uint(clamp(b.x + 3, 0, mx.x)), ry)).r);
        r += dot(row, wx) * wy[y];
    }
    return r;
}
static float inside(float2 s, float2 size) {
    float2 e = min(s, size - s);
    return saturate(min(e.x, e.y) + 1.0f);
}
kernel void mixer(texture2d<float, access::write> outY [[texture(0)]], texture2d<float, access::write> outC [[texture(1)]],
                  texture2d<float> prevY [[texture(2)]], texture2d<float> curY [[texture(3)]],
                  texture2d<float> prevC [[texture(4)]], texture2d<float> curC [[texture(5)]],
                  texture2d<float, access::read> vec [[texture(6)]], texture2d<float> side [[texture(7)]],
                  constant MP &p [[buffer(7)]], uint2 gid [[thread_position_in_grid]]) {
    int2 last = int2(vec.get_width(), vec.get_height()) - 1;
    float2 cq = float2(gid) + 0.5f, lq = cq * 2.0f, size = float2(p.sw, p.sh);
    float2 v = p.still ? float2(0) : vec.read(gid).xy;
    if (p.relook && !p.still) v = vec.read(uint2(clamp(int2(floor(cq + (0.5f - p.t) * 0.5f * v)), int2(0), last))).xy;
    float2 back = v * p.t, ahead = v * (1.0f - p.t); // to prev and to cur, luma pixels
    float2 backC = back * 0.5f, aheadC = ahead * 0.5f;
    float wPrev = (1.0f - p.t) * inside(lq - back, size), wCur = p.t * inside(lq + ahead, size);
    if (p.doubt && !p.still) {
        float2 slipPrev = vec.read(uint2(clamp(int2(floor(cq - backC)), int2(0), last))).xy - v;
        float2 slipCur = vec.read(uint2(clamp(int2(floor(cq + aheadC)), int2(0), last))).xy - v;
        wPrev *= max(exp(-dot(slipPrev, slipPrev) / (p.sig * p.sig)), p.floor);
        wCur *= max(exp(-dot(slipCur, slipCur) / (p.sig * p.sig)), p.floor);
    }
    float toCur = wPrev + wCur > 0.0f ? wCur / (wPrev + wCur) : p.t; // both outside: by time
    if (p.sides && !p.still) {
        float s = clamp(side.sample(tween, cq + (0.5f - p.t) * 0.5f * v).r, -1.0f, 1.0f) * inside(lq - back, size) * inside(lq + ahead, size);
        toCur = s > 0.0f ? mix(toCur, 0.0f, s) : mix(toCur, 1.0f, -s);
    }
    if (!p.fall || p.still) {
        for (int i = 0; i < 4; i++) {
            float2 s = lq + float2(float(i % 2) - 0.5f, float(i / 2) - 0.5f);
            outY.write(float4(saturate(mix(sharp(prevY, s - back, true), sharp(curY, s + ahead, true), toCur))), gid * 2 + uint2(i % 2, i / 2));
        }
        outC.write(float4(mix(prevC.sample(tween, cq - backC).rg, curC.sample(tween, cq + aheadC).rg, toCur), 0, 0), gid);
        return;
    }
    float a[4], b[4], apart = 0;
    for (int i = 0; i < 4; i++) {
        float2 s = lq + float2(float(i % 2) - 0.5f, float(i / 2) - 0.5f);
        a[i] = sharp(prevY, s - back, false); b[i] = sharp(curY, s + ahead, false); // one read here was a level off in places
        apart += fabs(a[i] - b[i]) * 0.25f;
    }
    // near t 0 or 1 the far side hardly counts and the near one is almost right: less of the blend there
    float w = smoothstep(p.lo, p.hi, apart) * inside(lq - back, size) * inside(lq + ahead, size) * 4.0f * p.t * (1.0f - p.t);
    float bt = p.near ? smoothstep(0.4f, 0.6f, p.t) : p.t;
    for (int i = 0; i < 4; i++) {
        uint2 at = gid * 2 + uint2(i % 2, i / 2);
        outY.write(float4(saturate(mix(mix(a[i], b[i], toCur), mix(prevY.read(at).r, curY.read(at).r, bt), w))), at);
    }
    float2 c = mix(prevC.sample(tween, cq - backC).rg, curC.sample(tween, cq + aheadC).rg, toCur);
    outC.write(float4(mix(c, mix(prevC.read(gid).rg, curC.read(gid).rg, bt), w), 0, 0), gid);
}
)M" R"M(
// the mixer with kCrisp, kDetail or kMean, a copy so that the plain one stays as it was to the byte:
// crisp (kCrisp): the cubic at a = -0.75 in place of catmull-rom's -0.5, less lost between pixels, a little more ring
// detail (kDetail): the luma goes to a scratch plane with what the kernel lost here (from each side's fraction and
// weight, none where the fallback blends), and the detail pass gives that much back, see there
// mean (kMean, with kFallback): apart is the 2x2's mean difference, not its mean |difference|: two warps of the same
// thing at different fractions differ in fine detail only, which cancels over the 2x2
static float k1(float x, float a) { return ((a + 2) * x - (a + 3)) * x * x + 1; }
static float k2(float x, float a) { return ((a * x - 5 * a) * x + 8 * a) * x - 4 * a; }
static float look(texture2d<float> t, float2 s, int crisp) {
    if (!crisp) return sharp(t, s, true);
    const float a = -0.75f;
    float2 q = s - 0.5f, i = floor(q), f = q - i;
    float4 wx = float4(k2(1 + f.x, a), k1(f.x, a), k1(1 - f.x, a), k2(2 - f.x, a));
    float4 wy = float4(k2(1 + f.y, a), k1(f.y, a), k1(1 - f.y, a), k2(2 - f.y, a));
    int2 mx = int2(t.get_width() - 1, t.get_height() - 1), b = int2(i) - 1;
    float r = 0;
    for (int y = 0; y < 4; y++) {
        uint ry = uint(clamp(b.y + y, 0, mx.y));
        float4 row = float4(t.read(uint2(uint(clamp(b.x, 0, mx.x)), ry)).r, t.read(uint2(uint(clamp(b.x + 1, 0, mx.x)), ry)).r,
                            t.read(uint2(uint(clamp(b.x + 2, 0, mx.x)), ry)).r, t.read(uint2(uint(clamp(b.x + 3, 0, mx.x)), ry)).r);
        r += dot(row, wx) * wy[y];
    }
    return r;
}
kernel void mixerX(texture2d<float, access::write> outY [[texture(0)]], texture2d<float, access::write> outC [[texture(1)]],
                   texture2d<float> prevY [[texture(2)]], texture2d<float> curY [[texture(3)]],
                   texture2d<float> prevC [[texture(4)]], texture2d<float> curC [[texture(5)]],
                   texture2d<float, access::read> vec [[texture(6)]], texture2d<float> side [[texture(7)]],
                   texture2d<float, access::write> made [[texture(8)]], texture2d<float, access::write> lost [[texture(9)]],
                   constant MP &p [[buffer(7)]], uint2 gid [[thread_position_in_grid]]) {
    int2 last = int2(vec.get_width(), vec.get_height()) - 1;
    float2 cq = float2(gid) + 0.5f, lq = cq * 2.0f, size = float2(p.sw, p.sh);
    float2 v = p.still ? float2(0) : vec.read(gid).xy;
    if (p.relook && !p.still) v = vec.read(uint2(clamp(int2(floor(cq + (0.5f - p.t) * 0.5f * v)), int2(0), last))).xy;
    float2 back = v * p.t, ahead = v * (1.0f - p.t); // to prev and to cur, luma pixels
    float2 backC = back * 0.5f, aheadC = ahead * 0.5f;
    float wPrev = (1.0f - p.t) * inside(lq - back, size), wCur = p.t * inside(lq + ahead, size);
    if (p.doubt && !p.still) {
        float2 slipPrev = vec.read(uint2(clamp(int2(floor(cq - backC)), int2(0), last))).xy - v;
        float2 slipCur = vec.read(uint2(clamp(int2(floor(cq + aheadC)), int2(0), last))).xy - v;
        wPrev *= max(exp(-dot(slipPrev, slipPrev) / (p.sig * p.sig)), p.floor);
        wCur *= max(exp(-dot(slipCur, slipCur) / (p.sig * p.sig)), p.floor);
    }
    float toCur = wPrev + wCur > 0.0f ? wCur / (wPrev + wCur) : p.t; // both outside: by time
    if (p.sides && !p.still) {
        float s = clamp(side.sample(tween, cq + (0.5f - p.t) * 0.5f * v).r, -1.0f, 1.0f) * inside(lq - back, size) * inside(lq + ahead, size);
        toCur = s > 0.0f ? mix(toCur, 0.0f, s) : mix(toCur, 1.0f, -s);
    }
    // kDetail: per axis, what the kernel lost here, (4 f (1 - f))^2 of each side's fraction by its weight (the 2x2
    // shares them; the square fits flatter over t than 4 f (1 - f) alone)
    float2 fb = fract(-back), fa = fract(ahead), lb = 4.0f * fb * (1.0f - fb), la = 4.0f * fa * (1.0f - fa);
    float2 loss = p.still ? float2(0) : mix(lb * lb, la * la, toCur);
    if (!p.fall || p.still) {
        for (int i = 0; i < 4; i++) {
            float2 s = lq + float2(float(i % 2) - 0.5f, float(i / 2) - 0.5f);
            float y = saturate(mix(look(prevY, s - back, p.crisp), look(curY, s + ahead, p.crisp), toCur));
            if (p.detail) made.write(float4(y), gid * 2 + uint2(i % 2, i / 2));
            else outY.write(float4(y), gid * 2 + uint2(i % 2, i / 2));
        }
        if (p.detail) lost.write(float4(loss, 0, 0), gid);
        outC.write(float4(mix(prevC.sample(tween, cq - backC).rg, curC.sample(tween, cq + aheadC).rg, toCur), 0, 0), gid);
        return;
    }
    float a[4], b[4], apart = 0;
    for (int i = 0; i < 4; i++) {
        float2 s = lq + float2(float(i % 2) - 0.5f, float(i / 2) - 0.5f);
        a[i] = look(prevY, s - back, p.crisp); b[i] = look(curY, s + ahead, p.crisp);
        apart += (p.mean ? a[i] - b[i] : fabs(a[i] - b[i])) * 0.25f;
    }
    apart = fabs(apart);
    // near t 0 or 1 the far side hardly counts and the near one is almost right: less of the blend there
    float w = smoothstep(p.lo, p.hi, apart) * inside(lq - back, size) * inside(lq + ahead, size) * 4.0f * p.t * (1.0f - p.t);
    float bt = p.near ? smoothstep(0.4f, 0.6f, p.t) : p.t;
    for (int i = 0; i < 4; i++) {
        uint2 at = gid * 2 + uint2(i % 2, i / 2);
        float y = saturate(mix(mix(a[i], b[i], toCur), mix(prevY.read(at).r, curY.read(at).r, bt), w));
        if (p.detail) made.write(float4(y), at);
        else outY.write(float4(y), at);
    }
    if (p.detail) lost.write(float4(loss * (1.0f - w), 0, 0), gid);
    float2 c = mix(prevC.sample(tween, cq - backC).rg, curC.sample(tween, cq + aheadC).rg, toCur);
    outC.write(float4(mix(c, mix(prevC.read(gid).rg, curC.read(gid).rg, bt), w), 0, 0), gid);
}
// kDetail: an unsharp step per axis, (2 y - left - right) / 4 times what the mixer says the kernel lost here times
// the gain, held inside the 3x3's own range so an edge gets no ring and flat noise nothing it did not have
kernel void detail(texture2d<float, access::write> outY [[texture(0)]], texture2d<float, access::read> made [[texture(1)]],
                   texture2d<float, access::read> lost [[texture(2)]], constant float &gain [[buffer(7)]],
                   uint2 gid [[thread_position_in_grid]]) {
    int2 mx = int2(made.get_width(), made.get_height()) - 1, c = int2(gid);
    float v[9], lo = 1, hi = 0;
    for (int k = 0; k < 9; k++) {
        v[k] = made.read(uint2(clamp(c + int2(k % 3 - 1, k / 3 - 1), int2(0), mx))).r;
        lo = min(lo, v[k]); hi = max(hi, v[k]);
    }
    float2 g = lost.read(gid / 2).rg * gain;
    float y = v[4] + g.x * (2 * v[4] - v[3] - v[5]) * 0.25f + g.y * (2 * v[4] - v[1] - v[7]) * 0.25f;
    outY.write(float4(clamp(y, lo, hi)), gid);
}
)M";

// measure (the frame log): appended to the above for a library of their own, compiled only when it is on, so the
// kernels above stay as they are. probe: per 8x8 cell of the final field its mean vector, mean pick cost and the
// share over `over`. fallCount: every 4th chroma pixel each way, the fallback's weight as mixer and mixerX work it out
// at p.t (the p.fall flag aside), counted where it is over a half
static NSString *const kMeasure = @R"M(
kernel void probe(device float4 *out [[buffer(0)]], texture2d<float, access::read> vec [[texture(0)]],
                  texture2d<float, access::read> cost [[texture(1)]], constant float &over [[buffer(7)]],
                  uint2 gid [[thread_position_in_grid]], uint2 n [[threads_per_grid]]) {
    uint2 lo = gid * 8, hi = min(lo + 8, uint2(vec.get_width(), vec.get_height()));
    float2 v = 0;
    float e = 0, bad = 0, k = 0;
    for (uint y = lo.y; y < hi.y; y++)
        for (uint x = lo.x; x < hi.x; x++) {
            float c = cost.read(uint2(x, y)).r;
            v += vec.read(uint2(x, y)).xy; e += c; bad += c > over ? 1.0f : 0.0f; k += 1;
        }
    out[gid.y * n.x + gid.x] = float4(v / k, e / k, bad / k);
}
kernel void fallCount(device atomic_uint *n [[buffer(0)]], texture2d<float> prevY [[texture(0)]], texture2d<float> curY [[texture(1)]],
                      texture2d<float, access::read> vec [[texture(2)]], constant MP &p [[buffer(7)]],
                      uint2 gid [[thread_position_in_grid]]) {
    int2 last = int2(vec.get_width(), vec.get_height()) - 1;
    uint2 at = uint2(min(int2(gid * 4 + 1), last));
    float2 cq = float2(at) + 0.5f, lq = cq * 2.0f, size = float2(p.sw, p.sh);
    float2 v = vec.read(at).xy;
    if (p.relook) v = vec.read(uint2(clamp(int2(floor(cq + (0.5f - p.t) * 0.5f * v)), int2(0), last))).xy;
    float2 back = v * p.t, ahead = v * (1.0f - p.t);
    float apart = 0;
    for (int i = 0; i < 4; i++) {
        float2 s = lq + float2(float(i % 2) - 0.5f, float(i / 2) - 0.5f);
        float a = look(prevY, s - back, p.crisp), b = look(curY, s + ahead, p.crisp);
        apart += (p.mean ? a - b : fabs(a - b)) * 0.25f;
    }
    apart = fabs(apart);
    float w = smoothstep(p.lo, p.hi, apart) * inside(lq - back, size) * inside(lq + ahead, size) * 4.0f * p.t * (1.0f - p.t);
    uint fell = simd_sum(w > 0.5f ? 1u : 0u);
    if (simd_is_first()) atomic_fetch_add_explicit(n, fell, memory_order_relaxed);
}
)M";

// genShiftFade: shiftCost with the mean difference over the overlap taken out first, as cellCost does. a fade or a
// flash changes brightness, not where things are, but in a plain sum the darker half of the picture under a far shift
// beat the right one (a 30 % fade a pair: +512 px, 34.4 -> 17.8 db). the mean-free cost still failed from 60-65 %
// of a fade or an offset in one pair, so no shift is trusted (zero wins, as with shift first off) where one whole
// picture keeps less than kFlat of the other's contrast (mean |difference from its mean|: a deep fade) or their means
// are more than kFlash of the range apart (a flash, a deep offset). bars (rows and columns from the edges, flat and at
// the same level in both frames, black or not: a grey or coloured frame round a 4:3 picture too) are left out of all of
// it: they do not fade, and they diluted the mean (pillarbox, a 50 % fade: 26.6 db against 35.6 with shift first off).
// a library of its own, made on first use in the background (about
// 0.1 s off this thread; with the whole source it took 0.3 s on it)
static NSString *const kFadeSrc = @R"M(
#include <metal_stdlib>
using namespace metal;
struct GP { int range; float scale; }; // as above
constant float kFlat = 0.45f, kFlash = 0.3f;
constant float kBarFlat = 0.01f; // a bar: within this from end to end in each frame, and the two frames' within this of each other (any level)
// the picture inside the bars, x0 x1 y0 y1: one simdgroup, a line at a time from each edge, at most 2/5 of the way in
static bool flat(texture2d<float, access::read> a, texture2d<float, access::read> b, int at, bool row, uint lane) {
    int n = row ? int(a.get_width()) : int(a.get_height());
    float4 m = float4(-1, -1, 2, 2); // max a, max b, min a, min b
    for (int i = int(lane); i < n; i += 32) {
        uint2 q = row ? uint2(i, at) : uint2(at, i);
        float u = a.read(q).r, v = b.read(q).r;
        m = float4(max(m.xy, float2(u, v)), min(m.zw, float2(u, v)));
    }
    m = float4(simd_max(m.x), simd_max(m.y), simd_min(m.z), simd_min(m.w));
    return m.x - m.z < kBarFlat && m.y - m.w < kBarFlat && abs(m.x - m.y) < kBarFlat && abs(m.z - m.w) < kBarFlat;
}
kernel void fadeBars(device int4 *bars [[buffer(0)]], texture2d<float, access::read> prev [[texture(0)]],
                     texture2d<float, access::read> cur [[texture(1)]], uint lane [[thread_index_in_simdgroup]]) {
    int w = int(prev.get_width()), h = int(prev.get_height());
    int4 b = int4(0, w, 0, h);
    while (b.z < h * 2 / 5 && flat(prev, cur, b.z, true, lane)) b.z++;
    while (b.w > h * 3 / 5 && flat(prev, cur, b.w - 1, true, lane)) b.w--;
    while (b.x < w * 2 / 5 && flat(prev, cur, b.x, false, lane)) b.x++;
    while (b.y > w * 3 / 5 && flat(prev, cur, b.y - 1, false, lane)) b.y--;
    if (lane == 0) bars[0] = b;
}
kernel void shiftFade(device float *cost [[buffer(0)]], device const int4 *bars [[buffer(1)]],
                      texture2d<float, access::read> prev [[texture(0)]], texture2d<float, access::read> cur [[texture(1)]],
                      constant GP &p [[buffer(7)]], uint2 tg [[threadgroup_position_in_grid]], uint t [[thread_index_in_threadgroup]],
                      uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
    threadgroup float3 part[2];
    int2 d = int2(tg) - p.range;
    int4 b = bars[0];
    int x0 = max(b.x, b.x - d.x), x1 = min(b.y, b.y - d.x), y0 = max(b.z, b.z - d.y), y1 = min(b.w, b.w - d.y);
    float3 s = 0; // prev, cur, taps
    for (int y = y0 + int(t / 32) * 2; y < y1; y += 4)
        for (int x = x0 + int(t % 32) * 2; x < x1; x += 64)
            s += float3(prev.read(uint2(x, y)).r, cur.read(uint2(x + d.x, y + d.y)).r, 1.0f);
    s = simd_sum(s);
    if (lane == 0) part[sg] = s;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    s = part[0] + part[1];
    float2 mean = s.xy / max(s.z, 1.0f);
    float3 a = 0; // the mismatch less the mean difference; each one's contrast
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (int y = y0 + int(t / 32) * 2; y < y1; y += 4)
        for (int x = x0 + int(t % 32) * 2; x < x1; x += 64) {
            float u = prev.read(uint2(x, y)).r - mean.x, v = cur.read(uint2(x + d.x, y + d.y)).r - mean.y;
            a += float3(fabs(u - v), fabs(u), fabs(v));
        }
    a = simd_sum(a);
    if (lane == 0) part[sg] = a;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (t != 0) return;
    a = part[0] + part[1];
    bool enough = x1 > x0 && y1 > y0 && (x1 - x0) * (y1 - y0) * 2 >= (b.y - b.x) * (b.w - b.z);
    cost[tg.y * (2 * p.range + 1) + tg.x] = all(d == 0) && (min(a.y, a.z) < kFlat * max(a.y, a.z) || fabs(mean.x - mean.y) > kFlash) ? 0 : enough && s.z > 0 ? a.x / s.z : INFINITY;
}
)M";

static NSString *const kEraseSrc = @R"M(
// genHudErase: still pixels out of both frames before the search and the warp, filled from around, put back after
constant float kStillRise = 0.06f, kStillFade = 0.97f;
struct SU { float tol; int fresh, haveLast; };
// the still state per level 1 pixel: r how long it stayed the same (0..1), g its contrast, held and fading. last: cur's
// level 1 luma for the next pair (a pair that was skipped still counts as change)
kernel void stillUp(texture2d<float, access::write> dst [[texture(0)]], texture2d<float, access::write> lastOut [[texture(1)]],
                    texture2d<float, access::read> st [[texture(2)]], texture2d<float, access::read> pY [[texture(3)]],
                    texture2d<float, access::read> cY [[texture(4)]], texture2d<float, access::read> pC [[texture(5)]],
                    texture2d<float, access::read> cC [[texture(6)]], texture2d<float, access::read> last [[texture(7)]],
                    constant SU &p [[buffer(7)]], uint2 gid [[thread_position_in_grid]]) {
    int2 hi = int2(cY.get_width(), cY.get_height()) - 1;
    float y = cY.read(gid).r;
    float2 dc = fabs(cC.read(gid).rg - pC.read(gid).rg);
    float ch = max(fabs(y - pY.read(gid).r) * (255.0f / 219.0f), max(dc.x * 2.11f, dc.y * 1.79f)); // about the largest rgb change
    if (p.haveLast) ch = max(ch, fabs(pY.read(gid).r - last.read(gid).r) * (255.0f / 219.0f));
    float con = 0;
    for (int k = 0; k < 4; k++) {
        int2 o = int2(gid) + int2(k == 0 ? 1 : k == 1 ? -1 : 0, k == 2 ? 1 : k == 3 ? -1 : 0);
        con = max(con, fabs(y - cY.read(uint2(clamp(o, int2(0), hi))).r) * (255.0f / 219.0f));
    }
    float2 v = p.fresh ? float2(0) : st.read(gid).rg;
    bool same = ch < p.tol;
    v.x = same ? v.x + (1 - v.x) * kStillRise : 0;
    v.y = same ? max(con, v.y * kStillFade) : con;
    dst.write(float4(v, 0, 0), gid);
    lastOut.write(float4(y), gid);
}
static float stillOf(float2 v) { return smoothstep(0.80f, 0.95f, v.x); }
static float edgeOf(float2 v) { return smoothstep(0.04f, 0.10f, v.y); }
// locked as hud lock has it: still, and it or a still neighbour has an edge
kernel void lockMap(texture2d<float, access::write> dst [[texture(0)]], texture2d<float, access::read> st [[texture(1)]],
                    uint2 gid [[thread_position_in_grid]]) {
    int2 hi = int2(st.get_width(), st.get_height()) - 1;
    float s = stillOf(st.read(gid).rg), e = 0;
    if (s > 0)
        for (int k = 0; k < 9; k++) {
            float2 v = st.read(uint2(clamp(int2(gid) + int2(k % 3 - 1, k / 3 - 1), int2(0), hi))).rg;
            e = max(e, edgeOf(v) * stillOf(v));
        }
    dst.write(float4(s * e), gid);
}
// the largest lock in each 8x8 block
kernel void lockPool(texture2d<float, access::write> dst [[texture(0)]], texture2d<float, access::read> l [[texture(1)]],
                     uint2 gid [[thread_position_in_grid]]) {
    uint2 lo = gid * 8, hi = min(lo + 8, uint2(l.get_width(), l.get_height()));
    float m = 0;
    for (uint y = lo.y; y < hi.y; y++) for (uint x = lo.x; x < hi.x; x++) m = max(m, l.read(uint2(x, y)).r);
    dst.write(float4(m), gid);
}
// what to take out before the grow: locked, still pixels near a lock (closes hollow pieces: the flat inside of a box),
// the marked areas
struct MK { float4 rect[8]; int n; float aLo, aHi; int grow; };
kernel void maskPre(texture2d<float, access::write> dst [[texture(0)]], texture2d<float, access::read> l [[texture(1)]],
                    texture2d<float, access::read> st [[texture(2)]], texture2d<float, access::read> pool [[texture(3)]],
                    constant MK &p [[buffer(7)]], uint2 gid [[thread_position_in_grid]]) {
    int2 ph = int2(pool.get_width(), pool.get_height()) - 1, c = int2(gid / 8);
    float near = 0;
    for (int k = 0; k < 9; k++) near = max(near, pool.read(uint2(clamp(c + int2(k % 3 - 1, k / 3 - 1), int2(0), ph))).r);
    float m = max(l.read(gid).r, near > 0.5f ? stillOf(st.read(gid).rg) : 0.0f);
    float2 q = float2(gid) + 0.5f;
    for (int i = 0; i < p.n; i++) if (all(q >= p.rect[i].xy) && all(q < p.rect[i].zw)) m = 1;
    dst.write(float4(m), gid);
}
// grown by p.grow px each way (dst), and that only where the two frames agree (gated): a thing that moves is never
// taken out. full size pixels gate themselves (fillY, putBack), level 1 and the fill's chroma take gated
// n: how many level 1 pixels are taken out (gated over a half), counted once a simdgroup, for the overlay
kernel void maskOut(texture2d<float, access::write> dst [[texture(0)]], texture2d<float, access::write> gated [[texture(1)]],
                    texture2d<float, access::read> pre [[texture(2)]],
                    texture2d<float, access::read> pY [[texture(3)]], texture2d<float, access::read> cY [[texture(4)]],
                    device atomic_uint *n [[buffer(0)]], constant MK &p [[buffer(7)]], uint2 gid [[thread_position_in_grid]]) {
    int2 hi = int2(pre.get_width(), pre.get_height()) - 1;
    float m = 0;
    for (int y = -p.grow; y <= p.grow; y++)
        for (int x = -p.grow; x <= p.grow; x++) m = max(m, pre.read(uint2(clamp(int2(gid) + int2(x, y), int2(0), hi))).r);
    float g = m * (1 - smoothstep(p.aLo, p.aHi, fabs(pY.read(gid).r - cY.read(gid).r)));
    dst.write(float4(m), gid);
    gated.write(float4(g), gid);
    uint out = simd_sum(g > 0.5f ? 1u : 0u);
    if (simd_is_first()) atomic_fetch_add_explicit(n, out, memory_order_relaxed);
}
constant float kAgreeLo = 2.0f / 255, kAgreeHi = 6.0f / 255;
// the paste-back's gate starts where the fill's ends: every pixel the fill touched (under 6 levels apart) goes back
// whole. sharing the fill's gate left (1 - k) of a made frame warped from k of the fill in a hud that flickers by 3 to
// 4 levels (up to 72 levels off). past 10 apart a pixel moves and the made frame keeps it
constant float kPutLo = 6.0f / 255, kPutHi = 10.0f / 255;
// the fill, push-pull: weighted means up a pyramid (weight 1 - m), then down again, a level taking the coarser one
// where it has no weight of its own
kernel void pull0(texture2d<float, access::write> dA [[texture(0)]], texture2d<float, access::write> dB [[texture(1)]],
                  texture2d<float, access::read> yA [[texture(2)]], texture2d<float, access::read> yB [[texture(3)]],
                  texture2d<float, access::read> cA [[texture(4)]], texture2d<float, access::read> cB [[texture(5)]],
                  texture2d<float, access::read> m [[texture(6)]], uint2 gid [[thread_position_in_grid]]) {
    float k = 1 - m.read(gid).r;
    dA.write(float4(yA.read(gid).r, cA.read(gid).rg, 1) * k, gid);
    dB.write(float4(yB.read(gid).r, cB.read(gid).rg, 1) * k, gid);
}
kernel void pullUp(texture2d<float, access::write> dA [[texture(0)]], texture2d<float, access::write> dB [[texture(1)]],
                   texture2d<float> sA [[texture(2)]], texture2d<float> sB [[texture(3)]], uint2 gid [[thread_position_in_grid]]) {
    dA.write(sA.sample(tween, float2(gid * 2 + 1)), gid);
    dB.write(sB.sample(tween, float2(gid * 2 + 1)), gid);
}
static float4 pushOne(float4 a, texture2d<float> up, uint2 gid, int top) {
    float3 own = a.w > 0 ? a.xyz / a.w : float3(0.5f);
    float3 u = top ? float3(0.5f) : up.sample(tween, (float2(gid) + 0.5f) * 0.5f).xyz;
    float c = top ? (a.w > 0 ? 1.0f : 0.0f) : saturate(2 * a.w);
    return float4(mix(u, own, c), 1);
}
kernel void pushDown(texture2d<float, access::write> dA [[texture(0)]], texture2d<float, access::write> dB [[texture(1)]],
                     texture2d<float, access::read> pA [[texture(2)]], texture2d<float, access::read> pB [[texture(3)]],
                     texture2d<float> uA [[texture(4)]], texture2d<float> uB [[texture(5)]],
                     constant int &top [[buffer(7)]], uint2 gid [[thread_position_in_grid]]) {
    dA.write(pushOne(pA.read(gid), uA, gid, top), gid);
    dB.write(pushOne(pB.read(gid), uB, gid, top), gid);
}
// level 1: the frame's own values where nothing is taken out, the coarser fill by m. into the search's level 1 and the
// erased chroma
kernel void push0(texture2d<float, access::write> oyA [[texture(0)]], texture2d<float, access::write> ocA [[texture(1)]],
                  texture2d<float, access::write> oyB [[texture(2)]], texture2d<float, access::write> ocB [[texture(3)]],
                  texture2d<float, access::read> yA [[texture(4)]], texture2d<float, access::read> cA [[texture(5)]],
                  texture2d<float, access::read> yB [[texture(6)]], texture2d<float, access::read> cB [[texture(7)]],
                  texture2d<float, access::read> m [[texture(8)]], texture2d<float> uA [[texture(9)]], texture2d<float> uB [[texture(10)]],
                  uint2 gid [[thread_position_in_grid]]) {
    float k = m.read(gid).r;
    float2 q = (float2(gid) + 0.5f) * 0.5f;
    float3 a = float3(yA.read(gid).r, cA.read(gid).rg), b = float3(yB.read(gid).r, cB.read(gid).rg);
    if (k > 0) { a = mix(a, uA.sample(tween, q).xyz, k); b = mix(b, uB.sample(tween, q).xyz, k); }
    oyA.write(float4(a.x), gid); ocA.write(float4(a.yz, 0, 0), gid);
    oyB.write(float4(b.x), gid); ocB.write(float4(b.yz, 0, 0), gid);
}
// full size luma for the warp: the level 1 fill by the mask, read between pixels, where the two frames agree here
kernel void fillY(texture2d<float, access::write> dA [[texture(0)]], texture2d<float, access::write> dB [[texture(1)]],
                  texture2d<float, access::read> yA [[texture(2)]], texture2d<float, access::read> yB [[texture(3)]],
                  texture2d<float> fA [[texture(4)]], texture2d<float> fB [[texture(5)]], texture2d<float> m [[texture(6)]],
                  uint2 gid [[thread_position_in_grid]]) {
    float2 q = (float2(gid) + 0.5f) * 0.5f;
    float k = m.sample(tween, q).r, a = yA.read(gid).r, b = yB.read(gid).r;
    if (k > 0) k *= 1 - smoothstep(kAgreeLo, kAgreeHi, fabs(a - b));
    dA.write(float4(k > 0 ? mix(a, fA.sample(tween, q).r, k) : a), gid);
    dB.write(float4(k > 0 ? mix(b, fB.sample(tween, q).r, k) : b), gid);
}
// after the made frame: what was taken out goes back, the two real frames mixed by t. the made frame comes from scratch
// planes (made / madeC) and every pixel is written out: dst is never read, so no read-write texture is needed (rg8 has
// no read-write form on any tier)
kernel void putBack(texture2d<float, access::write> outY [[texture(0)]], texture2d<float, access::write> outC [[texture(1)]],
                    texture2d<float, access::read> pY [[texture(2)]], texture2d<float, access::read> cY [[texture(3)]],
                    texture2d<float, access::read> pC [[texture(4)]], texture2d<float, access::read> cC [[texture(5)]],
                    texture2d<float> m [[texture(6)]],
                    texture2d<float, access::read> made [[texture(8)]], texture2d<float, access::read> madeC [[texture(9)]],
                    constant float &t [[buffer(7)]], uint2 gid [[thread_position_in_grid]]) {
    float2 cq = float2(gid) + 0.5f;
    float sp = 0, sc = 0; // the 2x2 means: level 1's luma, which the fill's chroma was gated by
    for (int i = 0; i < 4; i++) {
        uint2 at = gid * 2 + uint2(i % 2, i / 2);
        float y = made.read(at).r, a = pY.read(at).r, b = cY.read(at).r;
        sp += a; sc += b;
        float w = m.sample(tween, cq + float2(float(i % 2) - 0.5f, float(i / 2) - 0.5f) * 0.5f).r;
        if (w > 0) w *= 1 - smoothstep(kPutLo, kPutHi, fabs(a - b));
        outY.write(float4(w > 0 ? mix(y, mix(a, b, t), w) : y), at);
    }
    float k = m.read(gid).r;
    if (k > 0) k *= 1 - smoothstep(kPutLo, kPutHi, fabs(sp - sc) * 0.25f);
    float2 c = madeC.read(gid).rg;
    outC.write(float4(k > 0 ? mix(c, mix(pC.read(gid).rg, cC.read(gid).rg, t), k) : c, 0, 0), gid);
}
)M";

// ahead(): a library of its own (the main source with this after it), made on first use, so nothing above changes.
// the field holds each piece of the frame in between (t 0.5) and its motion over the pair. at t = 1 + f that piece sits
// at its place there + (0.5 + f) v, so for an output pixel p the v that brought something to p is a fixed point,
// v = field(p - (0.5 + f) v), found by repeating the look from a start (warping by fixed point iteration: bowles et
// al. 2012). starts: the field at p and kAheadReach chroma px to each side, so a piece that came from further than the
// own cell's vector reaches still finds its way. of the starts that settle (the field where they land agrees within
// tol), the one whose piece matched best in the pair wins: where two pieces land on p, the one that was hidden in cur
// matched worse (that is what covers what, the pair saw it); equal ones go to the first start. none settles: newly
// uncovered ground or the edge of a fast thing, a hole. cur is then read at the warped place: only cur, the newest
// real frame, so what is shown is never older than what is up already. accel: the field of the pair before, looked up
// where this piece was then, gives the change of motion a pair; displacement from cur f v + f (1 + f) / 2 a. a place
// whose source lies off the picture takes cur's own pixel.
// bend: the field above has a vector a pixel and flips from one to the next, and between pairs: a guess crumbles at edges
// and in fine texture. 1 (kBend) goes by the search's own cells instead, between them a cubic b-spline: a guess bends
// where it broke, no place is without a vector (no holes), thin and small things go along with what is around them.
// 2 (kBendSure) takes that vector only where one was found and the two are within kBendNear px; holes as without.
// both read cur with the crisper kernel (look)
static NSString *const kAheadSrc = @R"M(
constant int kAheadStarts = 5;
struct AP { float sw, sh, f, tol, margin, aMax, aShare, reach; int iters, accel, hold, still, blend, turn; float turnShare, turnMove; uint turnMin; int bend; float near; };
static float2 vAt(texture2d<float, access::read> t, float2 c) {
    int2 hi = int2(t.get_width(), t.get_height()) - 1;
    return t.read(uint2(clamp(int2(floor(c)), int2(0), hi))).xy;
}
// the cells (8 chroma px each) as a surface: b-spline weights over the 4x4 around, the outer ones repeated
static float2 bent(texture2d<float, access::read> t, float2 c) {
    int2 hi = int2(t.get_width(), t.get_height()) - 1;
    float2 q = c / 8.0f - 0.5f, i = floor(q), f = q - i, g = 1.0f - f, v = 0;
    float2 w[4] = {g * g * g / 6.0f, ((3.0f * f - 6.0f) * f * f + 4.0f) / 6.0f, ((3.0f * g - 6.0f) * g * g + 4.0f) / 6.0f, f * f * f / 6.0f};
    for (int y = 0; y < 4; y++)
        for (int x = 0; x < 4; x++) v += w[x].x * w[y].y * t.read(uint2(clamp(int2(i) + int2(x - 1, y - 1), int2(0), hi))).xy;
    return v;
}
kernel void ahead(texture2d<float, access::write> outY [[texture(0)]], texture2d<float, access::write> outC [[texture(1)]],
                  texture2d<float> curY [[texture(2)]], texture2d<float> curC [[texture(3)]],
                  texture2d<float, access::read> vec [[texture(4)]], texture2d<float, access::read> cost [[texture(5)]],
                  texture2d<float, access::read> last [[texture(6)]], texture2d<float, access::read> cells [[texture(7)]],
                  device atomic_uint *n [[buffer(0)]], constant AP &p [[buffer(7)]], uint2 gid [[thread_position_in_grid]]) {
    float2 cq = float2(gid) + 0.5f, lq = cq * 2.0f, size = float2(p.sw, p.sh);
    float k = (0.5f + p.f) * 0.5f; // the piece's place at t 0.5, back from p: v (luma px) times this, in chroma px
    float2 d = 0, dh = 0; // dh: kHoleBlend's second place, cur at p
    bool hole = false;
    // kTurnHold: aheadTurn counted, just before, how much of what moves moved otherwise in the pair before
    uint moved = atomic_load_explicit(&n[3], memory_order_relaxed), turned = atomic_load_explicit(&n[2], memory_order_relaxed);
    bool hold = p.turn && moved >= p.turnMin && float(turned) > p.turnShare * float(moved);
    if (!p.still && !hold) {
        float r = p.reach;
        float2 st[kAheadStarts] = {vAt(vec, cq), vAt(vec, cq + float2(r, 0)), vAt(vec, cq - float2(r, 0)), vAt(vec, cq + float2(0, r)), vAt(vec, cq - float2(0, r))};
        float best = INFINITY, nearest = INFINITY;
        float2 got = 0, closest = st[0];
        bool found = false;
        float2 b = 0;
        if (p.bend) {
            b = bent(cells, cq);
            for (int j = 0; j < p.iters; j++) b = bent(cells, cq - b * k);
        }
        for (int i = 0; i < kAheadStarts && p.bend != 1; i++) {
            float2 v = st[i];
            for (int j = 0; j < p.iters; j++) v = vAt(vec, cq - v * k);
            float2 m = cq - v * k;
            float miss = length(vAt(vec, m) - v);
            if (miss < nearest) { nearest = miss; closest = v; }
            if (miss > p.tol) continue;
            float c = cost.read(uint2(clamp(int2(floor(m)), int2(0), int2(vec.get_width(), vec.get_height()) - 1))).r;
            if (!found || c < best - p.margin) { best = c; got = v; found = true; }
        }
        if (p.bend == 1) { got = b; found = true; }
        else if (p.bend && found && length(b - got) < p.near) got = b;
        hole = !found;
        float2 v = found ? got : p.hold && !p.blend ? float2(0) : closest;
        d = dh = v * p.f;
        if (hole && p.blend) dh = 0;
        if (p.accel && found) {
            // where this piece sat at t 0.5 of the pair before: back half of v to prev, half of that pair's own v
            float2 m = cq - v * k, w = vAt(last, m - v * 0.5f);
            for (int j = 0; j < 2; j++) w = vAt(last, m - (v + w) * 0.25f);
            if (length(vAt(last, m - (v + w) * 0.25f) - w) <= p.tol) {
                float2 a = v - w;
                float most = max(p.aMax, p.aShare * length(v)), la = length(a);
                if (la > most) a *= most / la;
                d += a * (p.f * (1.0f + p.f) * 0.5f);
            }
        }
    }
    // slid in at an edge: nothing in cur shows it. the edge's own row repeated was a barcode there, cur's own pixel is not seen
    bool off = any(lq - d < 0.0f) || any(lq - d > size);
    if (off) d = dh = 0;
    for (int i = 0; i < 4; i++) {
        float2 s = lq + float2(float(i % 2) - 0.5f, float(i / 2) - 0.5f);
        float y = p.bend ? look(curY, s - d, 1) : sharp(curY, s - d, true);
        if (hole && p.blend) y = 0.5f * (y + sharp(curY, s - dh, true));
        outY.write(float4(saturate(y)), gid * 2 + uint2(i % 2, i / 2));
    }
    float2 c = curC.sample(tween, cq - d * 0.5f).rg;
    if (hole && p.blend) c = 0.5f * (c + curC.sample(tween, cq - dh * 0.5f).rg);
    outC.write(float4(c, 0, 0), gid);
    uint h = simd_sum(hole ? 1u : 0u), o = simd_sum(off ? 1u : 0u);
    if (simd_is_first()) { atomic_fetch_add_explicit(&n[0], h, memory_order_relaxed); atomic_fetch_add_explicit(&n[1], o, memory_order_relaxed); }
}
// kTurnHold, before ahead: over the field, the pieces that move (this pair or the one before, turnMove px or more)
// and of those the ones whose motion changed by more than 0.6 of the larger (a stop, a start, a turn). no future
// frame: what changed in the last pair is taken to go on changing, and the frame ahead is cur as it is
kernel void aheadTurn(device atomic_uint *n [[buffer(0)]], texture2d<float, access::read> vec [[texture(0)]],
                      texture2d<float, access::read> last [[texture(1)]], constant AP &p [[buffer(7)]], uint2 gid [[thread_position_in_grid]]) {
    float2 m = float2(gid) + 0.5f, v = vec.read(gid).xy, w = vAt(last, m - v * 0.5f);
    for (int j = 0; j < 2; j++) w = vAt(last, m - (v + w) * 0.25f);
    float big = max(length(v), length(w));
    bool moves = big >= p.turnMove, turned = moves && length(v - w) > 0.6f * big;
    uint a = simd_sum(turned ? 1u : 0u), b = simd_sum(moves ? 1u : 0u);
    if (simd_is_first()) { atomic_fetch_add_explicit(&n[2], a, memory_order_relaxed); atomic_fetch_add_explicit(&n[3], b, memory_order_relaxed); }
}
)M";

// the numbers were picked on 60 fps game footage, the middle of n and n+2 against the real n+1 (2026-11-25)
static const int kTopMax = 160;          // the top level is the first one at most this wide (1080p: 120, a pixel there is 16)
static const int kRangeTop = 10;         // top level: zero +-10 px there, so +-160 px a frame at 1080p without genShift
static const int kShiftRange = 32;       // genShift: the picture's shift +-32 px of the top level (+-512 at 1080p)
static const float kLam = 0.0015f;       // cost per level pixel off the expected vector (luma 0..1, mean per tap)
static const float kZeroSearch = 0.0015f; // search: zero's cost less this (a still picture stays still)
// pick: a cell vector takes over below kCellShare x the holder's cost, zero below kZeroShare x: zero needs a clear
// win, smooth blurred ground otherwise takes it in fast pans and shows holes. from a grid on the clips (luma psnr, 472
// pairs): cell share 0.7-1.0 with gaps 0-0.015 all 38.08-38.10; zero share 1.0 37.96, 0.9 38.00, 0.7 38.05, 0.6
// 38.08, 0.5 38.09, 0.4 38.10, 0.3 to 0.1 38.11, 0 (zero never) 38.05; gaps on zero 0-0.005 at most +0.02, so none.
// below 0.5 the hud over the airstrip pays (th60 hud mask: 0.6 54.95, 0.5 54.57, 0.4 54.07, 0.3 53.36), so 0.5
static const float kCellShare = 0.85f, kZeroShare = 0.5f;
// kStill: zero takes the place when its cost is under 0.02 and at most 0.002 over the holder's, and the 4x4 around has
// a mean deviation over 0.01 (texture). kBand: from a pick cost of 0.03, at most 2 px off where it lands, 3 passes.
// both from the made-up followed characters (blocktest -follow)
static const float kStillTie = 0.02f, kStillGap = 0.002f, kStillTex = 0.01f;
static const float kBandOver = 0.03f, kBandTol = 2;
static const int kBandSteps = 4, kBandPasses = 3;
// kWhole: a place is unfit from a pick cost of kWholeOver; the whole picture gives up its vectors once more than
// kWholeIn of it is unfit and takes them back below kWholeOut (so it does not flip pair by pair). see round 2
static const float kWholeOver = 0.05f, kWholeIn = 0.3f, kWholeOut = 0.15f;
// kBorder: the outer 64 px (full size). corners on the clips 24.54 -> 25.28 db with kSmall, the outer band 27.49 -> 27.68
static const float kBorderPx = 64;
// genDoubt: how far (px) the field where a side's sample lands may move otherwise before that side stops counting,
// and the least it then counts. the floor: 1e-3 to 0.5 all 38.11 db on the clips; 0.05, so a slipping side counts
// 1/20 and two slipping sides still mix by how much
static const float kSideSig = 10, kSideFloor = 0.05f;
// kSmall: the start from the cell above before its medoid, +-1 step; the second look +-8 steps of 2 on level 2 (+-64
// px at 1080p) where the best cost is over 0.03. found on made-up characters over the clips (blocktest -sprite,
// -sweep, t 0.5): a character moving 30 px a pair over still ground, psnr within 6 px of its outline 21.7 -> 24.8 db,
// 46 px 19.9 -> 22.8, 60 px 19.4 -> 21.4, 90 px 18.9 -> 20.3. the clips: n,n+2 the same but u60 (camera whips, -0.2
// db), n,n+3 .. n,n+10 +0.01 to +0.2. solve paced 2.36 -> 2.65 ms (median, 2026-11-25). a ball (44 px) is still lost,
// and over +-160 px a pair everything is. the second look from 0.05 or 0.1: the sweep loses, the clips hardly gain
static const int kRawReach = 1, kWideReach = 8, kWideLevel = 1;
static const float kWideOver = 0.03f;
// kFallback: from 0.1 of the luma range apart over a 2x2 the time blend starts to take over, fully at 0.25, times
// 4 t (1 - t). without that last part it cost a followed character 1 db at t 0.1 and 0.9; with it the made-up
// characters gain a little at every t, the clips lose up to 0.1 db at t 1/4 .. 3/4 (0.1 at 0.5) and the worst torn
// blocks (a hud over a moving ground) get a few db back. 0.08 ms a frame paced. 0.05/0.15 cost 0.2-0.5 db, 0.15/0.35
// does almost nothing; a gate on the pick's cost fired on nothing useful; the nearer frame instead of the blend: worse
static const float kApartLo = 0.1f, kApartHi = 0.25f;
// kDetail: the unsharp step's gain where the kernel lost most (half a pixel), catmull-rom and with kCrisp. picked on
// pans of a real frame at sub-pixel speeds, where they bring hf (made over truth) from 0.92-0.97 to 0.97-1.02 over t;
// 1 and more went past the real frames (1.06+) and lost psnr. the clips: hf 0.87-0.91 -> 0.98-1.03, psnr -0.15 db
static const float kDetailGain = 0.75f, kDetailCrisp = 0.45f;
// kSides: a side gives way from 0.005 of match cost worse than what holds its spot, fully at 0.02; smoothed once over
// 5x5 points 2 chroma px apart, vectors within about 4 px counting
static const float kOwnLo = 0.005f, kOwnHi = 0.02f, kOwnSig = 4;
static const int kOwnStep = 2;

// genHudErase: the still rule is hud lock's (a change under 0.02 of the rgb range counts as the same; the shader has its
// rise 0.06, fade 0.97 and the smoothsteps), its mask grown by kEraseGrow level 1 px (4 full px: the edge of a hud
// never counts as still, the scenery bleeds into its chroma) and gated where the frames differ by 2 to 6 levels. picked
// on test clips with a fixed hud panned up to 48 px a pair: scenery within 32 px of the hud +1.2 to
// +1.4 db, the hud exact, also one that flickers by up to the still rule's 0.02 (about 4 levels) a frame; a closing of 3x3 blocks of 8 (in maskPre) puts back the flat inside of a box the lock misses
static const float kEraseTol = 0.02f, kEraseAgreeLo = 2.0f / 255, kEraseAgreeHi = 6.0f / 255;
static const int kEraseGrow = 2;

// ahead(): the starts kAheadReach chroma px (12 full px) to each side, 4 looks each; a start settles when the field
// where it lands is within 1.5 px of it; a later start takes over only with a pick cost lower by 0.002. accel: the
// change a pair at most 2 px or half the motion, whichever is more. first values, not swept yet. on 60 fps clips
// with every other frame held back (2026-12-14): against the frame after the newest, a still picture under a steady
// pan 65 db (interpolation 68), smooth swings -3 db from interpolation (-0 with accel), a camera that stops or starts
// a full miss. holes fill from the nearest start: cur at its own place (kHoleHold) scored up to 0.6 db lower on
// game clips
static const float kAheadReach = 6, kAheadTol = 1.5f, kAheadMargin = 0.002f, kAccelMax = 2, kAccelShare = 0.5f;
static const int kAheadIters = 4;
// kBendSure: the bent vector takes the found one's place from this close, full px. a first value, not swept
static const float kBendNear = 4;
// kTurnHold: the frame ahead is cur as it is when over kTurnShare of what moves (kTurnMove px a pair or more) changed
// its motion against the pair before, and at least kTurnMin of the picture moves (a still picture with one small
// thing moving is no turn)
static const float kTurnShare = 0.3f, kTurnMove = 4, kTurnMin = 0.02f;

struct Lv { int32_t rBlend, rNear, rZero; float step, toFull, lam, zeroBonus; int32_t rRaw, rWide; float wideOver, edge; };
struct GP { int32_t range; float scale; };
struct PK { float cellShare, zeroShare, zTie, zGap, zTex; };
struct MP { float size[2], sig, floor, t; int32_t doubt, relook, still, fall; float lo, hi; int32_t sides, near, crisp, detail, mean; };
struct SD { float lo, hi, sig; int32_t step; };
struct BF { float lo, tol; int32_t steps; };
struct AP { float sw, sh, f, tol, margin, aMax, aShare, reach; int32_t iters, accel, hold, still, blend, turn; float turnShare, turnMove; uint32_t turnMin; int32_t bend; float near; };

static struct {
    id<MTLDevice> dev; // these once, kept over stop()
    id<MTLCommandQueue> queue;
    id<MTLLibrary> lib;
    id<MTLComputePipelineState> halve, search, medoid, fill, shiftCost, shiftBest, pick, mixer;
    // the newer switches' kernels, set up on first use (ready()): with them all off, the cost is 0.5.0's
    id<MTLComputePipelineState> ownClear, ownHit, sideOwn, sideSmooth, band, unfit, mixerX, detail;
    CVMetalTextureCacheRef cache = NULL;
    std::vector<id<MTLTexture>> pa, pb, raw, field; // per level, [0] is level 1
    id<MTLTexture> vec, none, pan;                  // none, pan: the 1x1 fields the top starts from
    id<MTLTexture> pickCost, side, side2;           // the pick's cost (always written); kSides: the side map and its spare
    id<MTLTexture> vecB;                            // kBand: gS.vec's spare
    id<MTLBuffer> unfitN;                           // kWhole: the count, shared
    id<MTLTexture> made, lost;                      // kDetail: the mixer's luma and what its kernel lost, per axis
    // side, side2, vecB, made, lost and owner are made on first use (ready()), unfitN and pickCost with the rest
    float unfitShare = 0;                           // kWhole: of the last solve
    bool whole = false;                             // kWhole: the picture gave up its vectors (kept over pairs)
    id<MTLBuffer> cost, owner;                      // owner: kSides' z-buffers, prev's then cur's
    int w = 0, h = 0;
    double gpuMs = 0;
    bool up = false;
    // what solve() keeps for frame(): the pair's planes, until the next solve() or stop()
    CVPixelBufferRef held[2] = {NULL, NULL};
    std::vector<CVMetalTextureRef> heldKeep;
    id<MTLTexture> heldY[2], heldC[2];
    bool solved = false;
    bool vecOwn = false;                   // gS.vec is the held pair's (solve with motion), not another's
    bool sides = false;                    // gS.side is this pair's (solved with kSides)
    // measure: its two kernels (kept over stop(), as the others), the buffers read back, what was read
    id<MTLComputePipelineState> probe, fallCount;
    id<MTLComputePipelineState> shiftFade, fadeBars; // genShiftFade: its kernels, first use, kept over stop() as these
    id<MTLBuffer> bars;                                // and where the picture's black bars end, 4 ints
    // genHudErase: its library and kernels (first use), the still state (two in turns) and cur's level 1 luma (the same),
    // the lock, its 8x8 blocks, the mask before and after the grow, the fill's two pyramids, the erased planes
    id<MTLLibrary> eLib;
    id<MTLComputePipelineState> stillUp, lockMap, lockPool, maskPre, maskOut, pull0, pullUp, pushDown, push0, fillY, putBack;
    id<MTLTexture> est[2], elast[2], elock, epool, epre, emask, eY[2], eC[2];
    std::vector<id<MTLTexture>> epp, eff, eppB, effB;
    id<MTLTexture> espare; // level 1 scratch for the second frame
    id<MTLTexture> eOutY, eOutC; // the made frame before putBack (full size luma, chroma)
    int eAt = 0;           // which of est / elast is the newer
    bool eFresh = true;    // start the state over (first use, after the switch was off)
    bool eHaveLast = false;
    bool erased = false;   // the held pair (or the last generate) was erased: frames take eY / eC and put back
    id<MTLBuffer> eN;      // the count maskOut makes, shared
    CVPixelBufferRef ePrev = NULL, eCur = NULL; // the last pair stepped, compared only (not held), with their surfaces'
    uint64_t eSeed[2] = {0, 0};                 // ids and write counts: the same pair again does not step (a new or rewritten buffer does)
    // guess ahead: its library and kernels (first use), the field of the pair before (accel, turnHold: swapped with vec
    // at the next solve), the cur gS.vec's pair ended with (compared only, with its surface's id and write count; null:
    // vec is no guess's pair), whether aLast is the pair just before the held one, the hole and off-edge counts
    id<MTLLibrary> aLib;
    id<MTLComputePipelineState> ahead, aheadTurn;
    id<MTLTexture> aLast;
    id<MTLBuffer> aN;
    CVPixelBufferRef aCur = NULL;
    uint64_t aSeed = 0;
    bool aChain = false;
    float aHoles = -1, aOff = -1;
    int aTurned = -1;                      // the last ahead() held cur for a change of motion: 1, 0, -1 not asked or not known
    id<MTLBuffer> probeOut, fallN;         // a float4 per cell; a count per frame
    Figures fig = {};
    bool figOk = false;
    float fall[16];                        // per frame of the last frames()
    int fallFrames = 0;                    // how many of those were measured
} gS;
static const int kFallMax = 16;
static std::atomic<bool> gMeasure{false};

static std::atomic<float> gErased{-1}; // erasedShare()
static std::atomic<bool> gEraseFailed{false}; // genHudErase could not be set up: off until the next start (stop() clears it). read on main
static std::atomic<bool> gRefused{false};
static os_unfair_lock gWhyLock = OS_UNFAIR_LOCK_INIT;
static std::string gWhy;

double lastGpuMs() { return gS.gpuMs; }
float lastUnfit() { return gS.whole ? -gS.unfitShare : gS.unfitShare; }
float erasedShare() { return gErased; }
bool eraseFailed() { return gEraseFailed; }
void measure(bool on) { gMeasure = on; }
bool measuring() { return gMeasure; }
bool lastFigures(Figures &f) { bool ok = gMeasure && gS.figOk; if (ok) f = gS.fig; return ok; }
bool camera(float &x, float &y) { if (gS.figOk) { x = gS.fig.vx; y = gS.fig.vy; } return gS.figOk; }
float lastFall(int i) { return gMeasure && i >= 0 && i < gS.fallFrames ? gS.fall[i] : -1; }
bool refused() { return gRefused; }
void retry() { gRefused = false; }
const char *note() {
    static thread_local char text[200];
    if (!gRefused) return "";
    os_unfair_lock_lock(&gWhyLock);
    snprintf(text, sizeof text, "block generator not usable: %s", gWhy.c_str());
    os_unfair_lock_unlock(&gWhyLock);
    return text;
}

static void letGo() {
    for (CVMetalTextureRef t : gS.heldKeep) CFRelease(t);
    gS.heldKeep.clear();
    for (CVPixelBufferRef &pb : gS.held) { if (pb) CFRelease(pb); pb = NULL; }
    gS.heldY[0] = gS.heldY[1] = gS.heldC[0] = gS.heldC[1] = nil;
    gS.solved = gS.vecOwn = gS.sides = gS.erased = false;
}

void release() { letGo(); gS.whole = false; }

void stop() {
    letGo();
    gS.pa.clear(); gS.pb.clear(); gS.raw.clear(); gS.field.clear();
    gS.vec = gS.none = gS.pan = gS.pickCost = gS.side = gS.side2 = gS.vecB = gS.made = gS.lost = nil;
    gS.cost = gS.owner = gS.unfitN = nil;
    gS.probeOut = gS.fallN = nil; gS.figOk = false; gS.fallFrames = 0;
    gS.whole = false;
    gS.est[0] = gS.est[1] = gS.elast[0] = gS.elast[1] = gS.elock = gS.epool = gS.epre = gS.emask = nil;
    gS.eY[0] = gS.eY[1] = gS.eC[0] = gS.eC[1] = nil; gS.epp.clear(); gS.eff.clear(); gS.eppB.clear(); gS.effB.clear(); gS.espare = gS.eOutY = gS.eOutC = nil;
    gS.eFresh = true; gS.eHaveLast = false; gS.eN = nil; gS.ePrev = gS.eCur = NULL; gErased = -1;
    gEraseFailed = false; // the next start sets it up again (its vectors are cleared above, so nothing piles up)
    gS.aLast = nil; gS.aN = nil; gS.aCur = NULL; gS.aSeed = 0; gS.aChain = false; gS.aHoles = gS.aOff = -1; gS.aTurned = -1;
    if (gS.cache) CVMetalTextureCacheFlush(gS.cache, 0);
    gS.up = false;
}

bool refuse(const char *why) {
    os_unfair_lock_lock(&gWhyLock);
    gWhy = why;
    os_unfair_lock_unlock(&gWhyLock);
    gRefused = true;
    logLine("block generator refused: %s", why);
    stop();
    return false;
}

static id<MTLTexture> plane(CVPixelBufferRef pb, int i, bool write, std::vector<CVMetalTextureRef> &keep) {
    NSDictionary *a = write ? @{(id)kCVMetalTextureUsage: @(MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead)} : nil;
    CVMetalTextureRef t = NULL;
    CVMetalTextureCacheCreateTextureFromImage(NULL, gS.cache, pb, (__bridge CFDictionaryRef)a, i ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm,
                                              CVPixelBufferGetWidthOfPlane(pb, i), CVPixelBufferGetHeightOfPlane(pb, i), i, &t);
    if (!t) return nil;
    keep.push_back(t);
    return CVMetalTextureGetTexture(t);
}

static void run(id<MTLComputeCommandEncoder> e, id<MTLComputePipelineState> ps, NSUInteger w, NSUInteger h) {
    [e setComputePipelineState:ps];
    [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)]; // exact grid: no thread past the edge
}

static bool fits(CVPixelBufferRef pb) {
    return pb && (int)CVPixelBufferGetWidth(pb) == gS.w && (int)CVPixelBufferGetHeight(pb) == gS.h && CVPixelBufferGetPlaneCount(pb) == 2;
}

// the motion for a pair: pyramids, the picture's shift, the search level by level, the fill, the pick into gS.vec
static void encodeErase(id<MTLComputeCommandEncoder> e, id<MTLTexture> prevY, id<MTLTexture> curY, id<MTLTexture> prevC, id<MTLTexture> curC, bool again);
static bool fadeUp();
static void encodeSolve(id<MTLComputeCommandEncoder> e, id<MTLTexture> prevY, id<MTLTexture> curY, bool shift, int how,
                        id<MTLTexture> prevC = nil, id<MTLTexture> curC = nil, bool again = false) {
    bool small = how & kSmall, sides = how & kSides;
    int levels = (int)gS.pa.size(), top = levels - 1;
    bool er = (how & kErase) && prevC && curC;
    if (!er) { gS.eFresh = true; gS.eHaveLast = false; gS.ePrev = gS.eCur = NULL; }
    gS.erased = er;
    for (int i = 0; i < levels; i++) {
        for (auto [to, from] : {std::pair{gS.pa[i], i ? gS.pa[i - 1] : prevY}, std::pair{gS.pb[i], i ? gS.pb[i - 1] : curY}}) {
            [e setTexture:to atIndex:0]; [e setTexture:from atIndex:1];
            run(e, gS.halve, to.width, to.height);
        }
        if (i == 0 && er) encodeErase(e, prevY, curY, prevC, curC, again); // level 1 and the full planes erased, the rest from them
    }
    if (shift) {
        GP gp = {kShiftRange, (float)(2 << top)};
        bool fade = gSet.genShiftFade && fadeUp();
        [e setTexture:gS.pa[top] atIndex:0]; [e setTexture:gS.pb[top] atIndex:1];
        if (fade) {
            [e setComputePipelineState:gS.fadeBars];
            [e setBuffer:gS.bars offset:0 atIndex:0];
            [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
            [e setBuffer:gS.bars offset:0 atIndex:1];
        }
        [e setComputePipelineState:fade ? gS.shiftFade : gS.shiftCost];
        [e setBuffer:gS.cost offset:0 atIndex:0];
        [e setBytes:&gp length:sizeof gp atIndex:7];
        [e dispatchThreadgroups:MTLSizeMake(2 * kShiftRange + 1, 2 * kShiftRange + 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [e setComputePipelineState:gS.shiftBest];
        [e setTexture:gS.pan atIndex:0];
        [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
    }
    for (int i = top; i >= 0; i--) { // from the top level down
        Lv lv = {i == top ? 3 : 2, 1, i == top ? kRangeTop : i ? 1 : 0, i ? 1.0f : 0.5f, (float)(2 << i), kLam, kZeroSearch,
                 small && i < top ? kRawReach : -1, small && i == kWideLevel && i < top ? kWideReach : 0, kWideOver,
                 how & kBorder ? kBorderPx / (float)(2 << i) : 0};
        [e setComputePipelineState:gS.search];
        [e setTexture:gS.raw[i] atIndex:0];
        [e setTexture:gS.pa[i] atIndex:1]; [e setTexture:gS.pb[i] atIndex:2];
        [e setTexture:i < top ? gS.field[i + 1] : shift ? gS.pan : gS.none atIndex:3];
        [e setTexture:i < top ? gS.raw[i + 1] : gS.none atIndex:4]; // raw above: what it searched, before its medoid
        [e setBytes:&lv length:sizeof lv atIndex:7];
        [e dispatchThreadgroups:MTLSizeMake(gS.raw[i].width, gS.raw[i].height, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [e setTexture:gS.field[i] atIndex:0]; [e setTexture:gS.raw[i] atIndex:1];
        run(e, gS.medoid, gS.raw[i].width, gS.raw[i].height);
    }
    float lsize[2] = {(float)gS.pa[0].width, (float)gS.pa[0].height};
    [e setTexture:gS.raw[0] atIndex:0]; [e setTexture:gS.field[0] atIndex:1]; // raw is free again by now
    [e setBytes:lsize length:sizeof lsize atIndex:7];
    run(e, gS.fill, gS.raw[0].width, gS.raw[0].height);
    PK pk = {kCellShare, kZeroShare, how & kStill ? kStillTie : 0, kStillGap, kStillTex};
    [e setTexture:gS.vec atIndex:0]; [e setTexture:gS.pickCost atIndex:1];
    [e setTexture:gS.pa[0] atIndex:2]; [e setTexture:gS.pb[0] atIndex:3]; [e setTexture:gS.raw[0] atIndex:4];
    [e setBytes:&pk length:sizeof pk atIndex:7];
    run(e, gS.pick, gS.vec.width, gS.vec.height);
    if (how & kBand) {
        BF bf = {kBandOver, kBandTol, kBandSteps};
        [e setBytes:&bf length:sizeof bf atIndex:7];
        for (int k = 0; k < kBandPasses; k++) {
            [e setTexture:gS.vecB atIndex:0]; [e setTexture:gS.vec atIndex:1]; [e setTexture:gS.pickCost atIndex:2];
            run(e, gS.band, gS.vec.width, gS.vec.height);
            std::swap(gS.vec, gS.vecB);
        }
    }
    if (how & kWhole) {
        float over = kWholeOver;
        [e setBuffer:gS.unfitN offset:0 atIndex:0]; [e setTexture:gS.pickCost atIndex:0];
        [e setBytes:&over length:sizeof over atIndex:7];
        run(e, gS.unfit, gS.vec.width, gS.vec.height);
    }
    if (!sides) return;
    SD sd = {kOwnLo, kOwnHi, kOwnSig, kOwnStep};
    [e setBuffer:gS.owner offset:0 atIndex:0];
    run(e, gS.ownClear, gS.vec.width, gS.vec.height * 2);
    [e memoryBarrierWithScope:MTLBarrierScopeBuffers];
    [e setTexture:gS.vec atIndex:0]; [e setTexture:gS.pickCost atIndex:1];
    run(e, gS.ownHit, gS.vec.width, gS.vec.height);
    [e memoryBarrierWithScope:MTLBarrierScopeBuffers];
    [e setTexture:gS.side2 atIndex:0]; [e setTexture:gS.vec atIndex:1]; [e setTexture:gS.pickCost atIndex:2];
    [e setBytes:&sd length:sizeof sd atIndex:7];
    run(e, gS.sideOwn, gS.vec.width, gS.vec.height);
    [e setTexture:gS.side atIndex:0]; [e setTexture:gS.side2 atIndex:1]; [e setTexture:gS.vec atIndex:2];
    run(e, gS.sideSmooth, gS.vec.width, gS.vec.height);
}

// one frame at t from gS.vec and the pair's planes
static void encodeFrame0(id<MTLComputeCommandEncoder> e, id<MTLTexture> const pair[4], id<MTLTexture> outY, id<MTLTexture> outC,
                         float t, int how, bool doubt);
// erased: the warp reads the erased planes, and what was taken out goes back after
static void encodeFrame(id<MTLComputeCommandEncoder> e, id<MTLTexture> const pair[4], id<MTLTexture> outY, id<MTLTexture> outC,
                        float t, int how, bool doubt) {
    if (!gS.erased) { encodeFrame0(e, pair, outY, outC, t, how, doubt); return; }
    id<MTLTexture> ep[4] = {gS.eY[0], gS.eC[0], gS.eY[1], gS.eC[1]};
    encodeFrame0(e, ep, gS.eOutY, gS.eOutC, t, how, doubt);
    [e setTexture:outY atIndex:0]; [e setTexture:outC atIndex:1];
    [e setTexture:pair[0] atIndex:2]; [e setTexture:pair[2] atIndex:3]; [e setTexture:pair[1] atIndex:4]; [e setTexture:pair[3] atIndex:5];
    [e setTexture:gS.emask atIndex:6]; [e setTexture:gS.eOutY atIndex:8]; [e setTexture:gS.eOutC atIndex:9];
    [e setBytes:&t length:sizeof t atIndex:7];
    run(e, gS.putBack, outC.width, outC.height);
}
static void encodeFrame0(id<MTLComputeCommandEncoder> e, id<MTLTexture> const pair[4], id<MTLTexture> outY, id<MTLTexture> outC,
                         float t, int how, bool doubt) {
    MP mp = {{(float)gS.w, (float)gS.h}, kSideSig, kSideFloor, t, doubt, (how & kRelook) != 0, (how & kTimeBlend) != 0,
             (how & kFallback) != 0, kApartLo, kApartHi, (how & kSides) != 0 && gS.sides, (how & kNear) != 0, (how & kCrisp) != 0,
             (how & kDetail) != 0, (how & kMean) != 0};
    [e setTexture:outY atIndex:0]; [e setTexture:outC atIndex:1];
    [e setTexture:pair[0] atIndex:2]; [e setTexture:pair[2] atIndex:3]; [e setTexture:pair[1] atIndex:4]; [e setTexture:pair[3] atIndex:5];
    [e setTexture:gS.vec atIndex:6]; [e setTexture:gS.side ?: gS.none atIndex:7]; // side: read only with kSides
    [e setBytes:&mp length:sizeof mp atIndex:7];
    if (!(how & (kCrisp | kDetail | kMean))) { run(e, gS.mixer, outC.width, outC.height); return; }
    [e setTexture:gS.made atIndex:8]; [e setTexture:gS.lost atIndex:9];
    run(e, gS.mixerX, outC.width, outC.height);
    if (!(how & kDetail)) return;
    float gain = how & kCrisp ? kDetailCrisp : kDetailGain;
    [e setTexture:outY atIndex:0]; [e setTexture:gS.made atIndex:1]; [e setTexture:gS.lost atIndex:2];
    [e setBytes:&gain length:sizeof gain atIndex:7];
    run(e, gS.detail, outY.width, outY.height);
}

// measure: the cells of gS.vec, and its probe pass after the solve
static MTLSize probeCells() { return MTLSizeMake((gS.vec.width + 7) / 8, (gS.vec.height + 7) / 8, 1); }
static void encodeProbe(id<MTLComputeCommandEncoder> e) {
    float over = kWholeOver;
    [e setBuffer:gS.probeOut offset:0 atIndex:0];
    [e setTexture:gS.vec atIndex:0]; [e setTexture:gS.pickCost atIndex:1];
    [e setBytes:&over length:sizeof over atIndex:7];
    MTLSize c = probeCells();
    run(e, gS.probe, c.width, c.height);
}
// medians, means and the unfit share from what probe wrote. on the generator thread, about 8000 cells at 1080p
static void readProbe() {
    MTLSize c = probeCells();
    int n = (int)(c.width * c.height);
    const float (*p)[4] = (const float (*)[4])gS.probeOut.contents;
    std::vector<float> x(n), y(n);
    double len = 0, err = 0, bad = 0;
    for (int i = 0; i < n; i++) {
        x[i] = p[i][0]; y[i] = p[i][1];
        len += sqrt((double)p[i][0] * p[i][0] + (double)p[i][1] * p[i][1]); err += p[i][2]; bad += p[i][3];
    }
    std::nth_element(x.begin(), x.begin() + n / 2, x.end());
    std::nth_element(y.begin(), y.begin() + n / 2, y.end());
    gS.fig = {x[n / 2], y[n / 2], (float)(len / n), (float)(err / n), (float)(bad / n)};
    gS.figOk = true;
}
// the fallback's weight at t for frame i of a frames() round, counted into gS.fallN[i]. the mixer's own numbers: with
// still things out it warped the erased planes, so those are read here too
static MTLSize fallGrid() { return MTLSizeMake((gS.vec.width + 3) / 4, (gS.vec.height + 3) / 4, 1); }
static void encodeFall(id<MTLComputeCommandEncoder> e, id<MTLTexture> const held[4], float t, int how, int i) {
    id<MTLTexture> pair[4] = {held[0], held[1], held[2], held[3]};
    if (gS.erased) { pair[0] = gS.eY[0]; pair[1] = gS.eC[0]; pair[2] = gS.eY[1]; pair[3] = gS.eC[1]; }
    MP mp = {{(float)gS.w, (float)gS.h}, kSideSig, kSideFloor, t, 0, (how & kRelook) != 0, 0, 1, kApartLo, kApartHi, 0, 0,
             (how & kCrisp) != 0, 0, (how & kMean) != 0};
    [e setBuffer:gS.fallN offset:i * sizeof(uint32_t) atIndex:0];
    [e setTexture:pair[0] atIndex:0]; [e setTexture:pair[2] atIndex:1]; [e setTexture:gS.vec atIndex:2];
    [e setBytes:&mp length:sizeof mp atIndex:7];
    MTLSize g = fallGrid();
    run(e, gS.fallCount, g.width, g.height);
}
static bool measureUp();
static bool aheadReady();
static int ready(int how);

static bool finish(id<MTLCommandBuffer> cb) {
    [cb commit];
    [cb waitUntilCompleted];
    bool ok = cb.status == MTLCommandBufferStatusCompleted;
    if (ok) gS.gpuMs = (cb.GPUEndTime - cb.GPUStartTime) * 1000;
    return ok;
}

static id<MTLTexture> image(int w, int h, MTLPixelFormat f, MTLStorageMode m);
// genHudErase: its kernels (the main source with its own after it, so the main library stays as it was) and memory,
// on first use
static bool eraseReady() {
    std::atomic<bool> &failed = gEraseFailed;
    if (failed) return false;
    if (!gS.eLib) {
        NSError *err = nil;
        id<MTLLibrary> lib = [gS.dev newLibraryWithSource:[kKernels stringByAppendingString:kEraseSrc] options:nil error:&err];
        auto ps = [&](NSString *n) -> id<MTLComputePipelineState> { id<MTLFunction> f = [lib newFunctionWithName:n]; return f ? [gS.dev newComputePipelineStateWithFunction:f error:nil] : nil; };
        id<MTLComputePipelineState> k[11] = {ps(@"stillUp"), ps(@"lockMap"), ps(@"lockPool"), ps(@"maskPre"), ps(@"maskOut"), ps(@"pull0"), ps(@"pullUp"), ps(@"pushDown"), ps(@"push0"), ps(@"fillY"), ps(@"putBack")};
        for (auto p : k) if (!p) { failed = true; logLine("block generator: erase kernels: %s", err ? err.localizedDescription.UTF8String : "a kernel could not be set up"); return false; }
        gS.stillUp = k[0]; gS.lockMap = k[1]; gS.lockPool = k[2]; gS.maskPre = k[3]; gS.maskOut = k[4]; gS.pull0 = k[5]; gS.pullUp = k[6];
        gS.pushDown = k[7]; gS.push0 = k[8]; gS.fillY = k[9]; gS.putBack = k[10];
        gS.eLib = lib;
    }
    if (gS.emask) return true;
    int w = (int)gS.pa[0].width, h = (int)gS.pa[0].height;
    bool ok = true;
    for (int i = 0; i < 2; i++) {
        ok = ok && (gS.est[i] = image(w, h, MTLPixelFormatRG16Float, MTLStorageModePrivate)) && (gS.elast[i] = image(w, h, MTLPixelFormatR16Float, MTLStorageModePrivate))
                && (gS.eY[i] = image(gS.w, gS.h, MTLPixelFormatR8Unorm, MTLStorageModePrivate)) && (gS.eC[i] = image(w, h, MTLPixelFormatRG8Unorm, MTLStorageModePrivate));
    }
    ok = ok && (gS.elock = image(w, h, MTLPixelFormatR16Float, MTLStorageModePrivate)) && (gS.epre = image(w, h, MTLPixelFormatR16Float, MTLStorageModePrivate))
            && (gS.epool = image((w + 7) / 8, (h + 7) / 8, MTLPixelFormatR16Float, MTLStorageModePrivate));
    for (int lw = w, lh = h, lv = 0;; lw = (lw + 1) / 2, lh = (lh + 1) / 2, lv++) {
        for (auto v : {&gS.epp, &gS.eppB}) { v->push_back(image(lw, lh, MTLPixelFormatRGBA16Float, MTLStorageModePrivate)); ok = ok && v->back(); }
        // the fill's own level 0 is never made or read (pushDown stops at 1, push0 reads 1): a place, no texture
        for (auto v : {&gS.eff, &gS.effB}) { v->push_back(lv ? image(lw, lh, MTLPixelFormatRGBA16Float, MTLStorageModePrivate) : nil); ok = ok && (!lv || v->back()); }
        if (lw <= 4 && lh <= 4) break;
    }
    ok = ok && (gS.espare = image(w, h, MTLPixelFormatR16Float, MTLStorageModePrivate))
            && (gS.eOutY = image(gS.w, gS.h, MTLPixelFormatR8Unorm, MTLStorageModePrivate)) && (gS.eOutC = image(gS.w / 2, gS.h / 2, MTLPixelFormatRG8Unorm, MTLStorageModePrivate));
    ok = ok && (gS.eN = [gS.dev newBufferWithLength:sizeof(uint32_t) options:MTLResourceStorageModeShared]);
    if (ok) ok = (gS.emask = image(w, h, MTLPixelFormatR16Float, MTLStorageModePrivate)) != nil;
    gS.eFresh = true; gS.eHaveLast = false;
    if (!ok) { gS.emask = nil; failed = true; logLine("block generator: no memory for the erase"); }
    return ok;
}

// the erase, after level 1 of both is made: the still state one step (not for the same pair again), the mask, the fill
// of both frames, level 1 swapped for the filled one, the full size luma for the warp. again: the pair was stepped already
static void encodeErase(id<MTLComputeCommandEncoder> e, id<MTLTexture> prevY, id<MTLTexture> curY, id<MTLTexture> prevC, id<MTLTexture> curC, bool again) {
    int w = (int)gS.pa[0].width, h = (int)gS.pa[0].height, nw = gS.eAt ^ 1;
    if (!again || gS.eFresh) {
        struct { float tol; int32_t fresh, haveLast; } su = {kEraseTol, gS.eFresh, gS.eHaveLast};
        [e setTexture:gS.est[nw] atIndex:0]; [e setTexture:gS.elast[nw] atIndex:1]; [e setTexture:gS.est[gS.eAt] atIndex:2];
        [e setTexture:gS.pa[0] atIndex:3]; [e setTexture:gS.pb[0] atIndex:4]; [e setTexture:prevC atIndex:5]; [e setTexture:curC atIndex:6];
        [e setTexture:gS.elast[gS.eAt] atIndex:7];
        [e setBytes:&su length:sizeof su atIndex:7];
        run(e, gS.stillUp, w, h);
        gS.eAt = nw; gS.eFresh = false; gS.eHaveLast = true;
    }
    [e setTexture:gS.elock atIndex:0]; [e setTexture:gS.est[gS.eAt] atIndex:1];
    run(e, gS.lockMap, w, h);
    [e setTexture:gS.epool atIndex:0]; [e setTexture:gS.elock atIndex:1];
    run(e, gS.lockPool, gS.epool.width, gS.epool.height);
    struct { float rect[8][4]; int32_t n; float aLo, aHi; int32_t grow; } mk = {};
    mk.n = std::min(gSet.hudN.load(), kHudMax);
    for (int i = 0; i < mk.n; i++) {
        float x = gSet.hudRect[4 * i], y = gSet.hudRect[4 * i + 1];
        mk.rect[i][0] = x * w; mk.rect[i][1] = y * h; mk.rect[i][2] = (x + gSet.hudRect[4 * i + 2]) * w; mk.rect[i][3] = (y + gSet.hudRect[4 * i + 3]) * h;
    }
    mk.aLo = kEraseAgreeLo; mk.aHi = kEraseAgreeHi; mk.grow = kEraseGrow;
    [e setTexture:gS.epre atIndex:0]; [e setTexture:gS.elock atIndex:1]; [e setTexture:gS.est[gS.eAt] atIndex:2]; [e setTexture:gS.epool atIndex:3];
    [e setBytes:&mk length:sizeof mk atIndex:7];
    run(e, gS.maskPre, w, h);
    [e setTexture:gS.emask atIndex:0]; [e setTexture:gS.elock atIndex:1]; [e setTexture:gS.epre atIndex:2]; [e setTexture:gS.pa[0] atIndex:3]; [e setTexture:gS.pb[0] atIndex:4];
    *(uint32_t *)gS.eN.contents = 0;
    [e setBuffer:gS.eN offset:0 atIndex:0];
    run(e, gS.maskOut, w, h); // elock is the gated mask from here on
    int L = (int)gS.epp.size();
    [e setTexture:gS.epp[0] atIndex:0]; [e setTexture:gS.eppB[0] atIndex:1]; [e setTexture:gS.pa[0] atIndex:2]; [e setTexture:gS.pb[0] atIndex:3];
    [e setTexture:prevC atIndex:4]; [e setTexture:curC atIndex:5]; [e setTexture:gS.elock atIndex:6];
    run(e, gS.pull0, w, h);
    for (int i = 1; i < L; i++) {
        [e setTexture:gS.epp[i] atIndex:0]; [e setTexture:gS.eppB[i] atIndex:1]; [e setTexture:gS.epp[i - 1] atIndex:2]; [e setTexture:gS.eppB[i - 1] atIndex:3];
        run(e, gS.pullUp, gS.epp[i].width, gS.epp[i].height);
    }
    for (int i = L - 1; i >= 1; i--) {
        int32_t top = i == L - 1;
        [e setTexture:gS.eff[i] atIndex:0]; [e setTexture:gS.effB[i] atIndex:1]; [e setTexture:gS.epp[i] atIndex:2]; [e setTexture:gS.eppB[i] atIndex:3];
        [e setTexture:top ? gS.epp[i] : gS.eff[i + 1] atIndex:4]; [e setTexture:top ? gS.eppB[i] : gS.effB[i + 1] atIndex:5];
        [e setBytes:&top length:sizeof top atIndex:7];
        run(e, gS.pushDown, gS.eff[i].width, gS.eff[i].height);
    }
    // the erased level 1 into epre and espare (free by now), which then take level 1's places; the old ones are the spares
    [e setTexture:gS.epre atIndex:0]; [e setTexture:gS.eC[0] atIndex:1]; [e setTexture:gS.espare atIndex:2]; [e setTexture:gS.eC[1] atIndex:3];
    [e setTexture:gS.pa[0] atIndex:4]; [e setTexture:prevC atIndex:5]; [e setTexture:gS.pb[0] atIndex:6]; [e setTexture:curC atIndex:7];
    [e setTexture:gS.elock atIndex:8]; [e setTexture:L > 1 ? gS.eff[1] : gS.epp[0] atIndex:9]; [e setTexture:L > 1 ? gS.effB[1] : gS.eppB[0] atIndex:10];
    run(e, gS.push0, w, h);
    std::swap(gS.pa[0], gS.epre); std::swap(gS.pb[0], gS.espare);
    [e setTexture:gS.eY[0] atIndex:0]; [e setTexture:gS.eY[1] atIndex:1]; [e setTexture:prevY atIndex:2]; [e setTexture:curY atIndex:3];
    [e setTexture:gS.pa[0] atIndex:4]; [e setTexture:gS.pb[0] atIndex:5]; [e setTexture:gS.emask atIndex:6];
    run(e, gS.fillY, gS.w, gS.h);
}

// after the wait: the share taken out (for the overlay) and which pair was stepped
static uint64_t seedOf(CVPixelBufferRef pb) {
    IOSurfaceRef s = CVPixelBufferGetIOSurface(pb);
    return s ? (uint64_t)IOSurfaceGetID(s) << 32 | IOSurfaceGetSeed(s) : 0;
}
static bool samePair(CVPixelBufferRef prev, CVPixelBufferRef cur) {
    return prev == gS.ePrev && cur == gS.eCur && seedOf(prev) == gS.eSeed[0] && seedOf(cur) == gS.eSeed[1] && gS.eSeed[0];
}
static void erasedDone(bool ok, CVPixelBufferRef prev, CVPixelBufferRef cur) {
    if (!gS.erased) { gErased = -1; return; }
    if (!ok) { gS.ePrev = gS.eCur = NULL; return; }
    gErased = *(const uint32_t *)gS.eN.contents / float(gS.pa[0].width * gS.pa[0].height);
    gS.ePrev = prev; gS.eCur = cur; gS.eSeed[0] = seedOf(prev); gS.eSeed[1] = seedOf(cur);
}

bool generate(CVPixelBufferRef prev, CVPixelBufferRef cur, CVPixelBufferRef dst, bool, bool, int how) {
    if (!gS.up || !fits(prev) || !fits(cur) || !fits(dst)) return false;
    how = ready(how | (gSet.genHudErase ? kErase : 0));
    bool shift = gSet.genShift, doubt = gSet.genDoubt;
    std::vector<CVMetalTextureRef> keep;
    id<MTLTexture> pair[4] = {plane(prev, 0, false, keep), plane(prev, 1, false, keep), plane(cur, 0, false, keep), plane(cur, 1, false, keep)};
    id<MTLTexture> outY = plane(dst, 0, true, keep), outC = plane(dst, 1, true, keep);
    bool ok = pair[0] && pair[1] && pair[2] && pair[3] && outY && outC;
    if (ok) {
        id<MTLCommandBuffer> cb = [gS.queue commandBuffer];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        bool again = samePair(prev, cur);
        encodeSolve(e, pair[0], pair[2], shift, how, pair[1], pair[3], again);
        gS.sides = how & kSides; // until letGo() below
        encodeFrame(e, pair, outY, outC, 0.5f, how & (kFallback | kSides | kNear | kCrisp | kDetail | kMean), doubt);
        [e endEncoding];
        ok = finish(cb);
        erasedDone(ok, prev, cur);
    }
    for (CVMetalTextureRef t : keep) CFRelease(t);
    CVMetalTextureCacheFlush(gS.cache, 0); // the cache would otherwise hold on to every frame's planes
    letGo(); // gS.vec is this pair's now, not the held one's: and the held pair is not wanted after the any-rate path
    gS.aCur = NULL; // nor a guess's
    return ok;
}

bool solve(CVPixelBufferRef prev, CVPixelBufferRef cur, bool, bool, bool motion, int how) {
    letGo();
    if (!motion || !(how & kWhole)) gS.whole = false; // a cut guard switched on again starts from a picture that fits
    const bool ah = how & kAhead; // guess ahead: the camera's motion read back too, the field of the pair before kept
    CVPixelBufferRef last = gS.aCur;
    gS.aCur = NULL; gS.aChain = false; // until this one is through
    if (gMeasure || ah) gS.figOk = false;
    if (!gS.up || !fits(prev) || !fits(cur) || (ah && !aheadReady())) return false;
    gS.held[0] = (CVPixelBufferRef)CFRetain(prev);
    gS.held[1] = (CVPixelBufferRef)CFRetain(cur);
    for (int k = 0; k < 2; k++) {
        gS.heldY[k] = plane(gS.held[k], 0, false, gS.heldKeep);
        gS.heldC[k] = plane(gS.held[k], 1, false, gS.heldKeep);
    }
    if (!gS.heldY[0] || !gS.heldC[0] || !gS.heldY[1] || !gS.heldC[1]) { letGo(); return false; }
    if (!motion) return gS.solved = true; // a time blend reads no vectors: holding the pair is all it needs (vecOwn stays false)
    how = ready(how | (gSet.genHudErase ? kErase : 0));
    id<MTLCommandBuffer> cb = [gS.queue commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    *(uint32_t *)gS.unfitN.contents = 0;
    if (ah && last) { std::swap(gS.vec, gS.aLast); gS.aChain = last == prev && seedOf(prev) == gS.aSeed && gS.aSeed; }
    encodeSolve(e, gS.heldY[0], gS.heldY[1], gSet.genShift, how, gS.heldC[0], gS.heldC[1], samePair(prev, cur));
    bool probe = (gMeasure || ah) && measureUp(); // the frame log, and the brake's camera
    if (probe) encodeProbe(e);
    [e endEncoding];
    gS.solved = gS.vecOwn = finish(cb);
    if (probe && gS.solved) readProbe();
    erasedDone(gS.solved, prev, cur);
    if (gS.solved && (how & kWhole)) {
        gS.unfitShare = *(uint32_t *)gS.unfitN.contents / float(gS.vec.width * gS.vec.height);
        gS.whole = gS.whole ? gS.unfitShare >= kWholeOut : gS.unfitShare > kWholeIn;
    }
    gS.sides = gS.solved && (how & kSides);
    if (ah && gS.solved && !gS.whole) { gS.aCur = cur; gS.aSeed = seedOf(cur); } // after a cut the field is no motion to go on from
    if (!gS.solved) letGo();
    return gS.solved;
}

bool frames(const float *t, CVPixelBufferRef const *dst, int n, int how) {
    if (!gS.up || !gS.solved || n < 1) return false;
    if (!(how & kTimeBlend) && !gS.vecOwn) return false; // a pair held without its vectors: another pair's would warp it
    for (int i = 0; i < n; i++) if (!fits(dst[i]) || !(t[i] >= 0 && t[i] <= 1)) return false;
    how = ready(how);
    bool doubt = gSet.genDoubt;
    id<MTLTexture> pair[4] = {gS.heldY[0], gS.heldC[0], gS.heldY[1], gS.heldC[1]};
    std::vector<CVMetalTextureRef> keep;
    id<MTLCommandBuffer> cb = [gS.queue commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    bool ok = true;
    bool fall = gMeasure && measureUp(); // the frame log only
    if (fall) { gS.fallFrames = 0; memset(gS.fallN.contents, 0, kFallMax * sizeof(uint32_t)); }
    for (int i = 0; i < n && ok; i++) {
        id<MTLTexture> outY = plane(dst[i], 0, true, keep), outC = plane(dst[i], 1, true, keep);
        ok = outY && outC;
        // kWhole while the picture gave up its vectors: the time blend, or with kNear the nearer real frame
        bool give = (how & kWhole) && gS.whole;
        float at = give && (how & kNear) ? (t[i] < 0.5f ? 0.0f : 1.0f) : t[i];
        if (ok) encodeFrame(e, pair, outY, outC, at, give ? how | kTimeBlend : how, doubt);
        if (ok && fall && i < kFallMax && !give && !(how & kTimeBlend)) encodeFall(e, pair, at, how, i);
    }
    [e endEncoding];
    ok = ok && finish(cb); // a command buffer that was not committed is simply dropped
    if (fall && ok) {
        MTLSize g = fallGrid();
        bool blend = (how & kTimeBlend) || ((how & kWhole) && gS.whole);
        for (int i = 0; i < n && i < kFallMax; i++) gS.fall[i] = blend ? 1 : ((const uint32_t *)gS.fallN.contents)[i] / float(g.width * g.height);
        gS.fallFrames = std::min(n, kFallMax);
    }
    for (CVMetalTextureRef k : keep) CFRelease(k);
    CVMetalTextureCacheFlush(gS.cache, 0);
    return ok;
}

bool frame(float t, CVPixelBufferRef dst, int how) { return frames(&t, &dst, 1, how); }

// ahead(): its kernels and memory on first use. a failure is logged once and nothing is made ahead (the real frame stays)
static bool aheadReady() {
    if (gS.ahead && gS.aheadTurn && gS.aLast && gS.aN) return true;
    static bool told = false;
    if (!gS.ahead) {
        NSError *err = nil;
        id<MTLLibrary> lib = [gS.dev newLibraryWithSource:[kKernels stringByAppendingString:kAheadSrc] options:nil error:&err];
        id<MTLFunction> a = [lib newFunctionWithName:@"ahead"], tu = [lib newFunctionWithName:@"aheadTurn"];
        id<MTLComputePipelineState> pa = a ? [gS.dev newComputePipelineStateWithFunction:a error:nil] : nil;
        id<MTLComputePipelineState> pt = tu ? [gS.dev newComputePipelineStateWithFunction:tu error:nil] : nil;
        if (!pa || !pt) {
            if (!told) { told = true; logLine("block generator: ahead kernels: %s", err ? err.localizedDescription.UTF8String : "a kernel could not be set up"); }
            return false;
        }
        gS.aLib = lib; gS.ahead = pa; gS.aheadTurn = pt;
    }
    if (!gS.aLast) gS.aLast = image(gS.w / 2, gS.h / 2, MTLPixelFormatRG32Float, MTLStorageModePrivate);
    if (!gS.aN) gS.aN = [gS.dev newBufferWithLength:4 * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    if ((!gS.aLast || !gS.aN) && !told) { told = true; logLine("block generator: no memory for ahead"); }
    return gS.aLast && gS.aN;
}

float lastHoles() { return gS.aHoles; }
float lastOffEdge() { return gS.aOff; }
int lastTurned() { return gS.aTurned; }

bool ahead(float f, CVPixelBufferRef dst, int how) {
    gS.aHoles = gS.aOff = -1; gS.aTurned = -1;
    if (!gS.up || !gS.solved || !gS.vecOwn || !fits(dst) || !(f >= 0 && f <= 1) || !aheadReady()) return false;
    bool accel = (how & kAccel) && gS.aChain, turn = (how & kTurnHold) && gS.aChain, whole = (how & kWhole) && gS.whole;
    std::vector<CVMetalTextureRef> keep;
    id<MTLTexture> outY = plane(dst, 0, true, keep), outC = plane(dst, 1, true, keep);
    bool ok = outY && outC;
    if (ok) {
        id<MTLCommandBuffer> cb = [gS.queue commandBuffer];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        // with still things out the warp reads cur's erased planes and cur's own pixels go back after
        bool er = gS.erased && !whole;
        AP ap = {(float)gS.w, (float)gS.h, f, kAheadTol, kAheadMargin, kAccelMax, kAccelShare, kAheadReach, kAheadIters, accel, (how & kHoleHold) != 0, whole,
                 (how & kHoleBlend) != 0, turn, kTurnShare, kTurnMove, (uint32_t)(kTurnMin * gS.vec.width * gS.vec.height), how & kBend ? 1 : how & kBendSure ? 2 : 0, kBendNear};
        memset(gS.aN.contents, 0, 4 * sizeof(uint32_t));
        if (turn && !whole) { // its count first (serial dispatches: ahead reads it)
            [e setTexture:gS.vec atIndex:0]; [e setTexture:gS.aLast atIndex:1];
            [e setBuffer:gS.aN offset:0 atIndex:0];
            [e setBytes:&ap length:sizeof ap atIndex:7];
            run(e, gS.aheadTurn, gS.vec.width, gS.vec.height);
        }
        [e setTexture:er ? gS.eOutY : outY atIndex:0]; [e setTexture:er ? gS.eOutC : outC atIndex:1];
        [e setTexture:er ? gS.eY[1] : gS.heldY[1] atIndex:2]; [e setTexture:er ? gS.eC[1] : gS.heldC[1] atIndex:3];
        [e setTexture:gS.vec atIndex:4]; [e setTexture:gS.pickCost atIndex:5]; [e setTexture:gS.aLast atIndex:6];
        [e setTexture:gS.raw[0] atIndex:7]; // the last solve's cells, medoid and gaps filled
        [e setBuffer:gS.aN offset:0 atIndex:0];
        [e setBytes:&ap length:sizeof ap atIndex:7];
        run(e, gS.ahead, outC.width, outC.height);
        if (er) {
            float t = 1; // cur, not a mix: the hud as it is now
            [e setTexture:outY atIndex:0]; [e setTexture:outC atIndex:1];
            [e setTexture:gS.heldY[0] atIndex:2]; [e setTexture:gS.heldY[1] atIndex:3]; [e setTexture:gS.heldC[0] atIndex:4]; [e setTexture:gS.heldC[1] atIndex:5];
            [e setTexture:gS.emask atIndex:6]; [e setTexture:gS.eOutY atIndex:8]; [e setTexture:gS.eOutC atIndex:9];
            [e setBytes:&t length:sizeof t atIndex:7];
            run(e, gS.putBack, outC.width, outC.height);
        }
        [e endEncoding];
        ok = finish(cb);
        if (ok) {
            float n = float(outC.width * outC.height);
            const uint32_t *c = (const uint32_t *)gS.aN.contents;
            gS.aHoles = c[0] / n; gS.aOff = c[1] / n;
            if (turn && !whole) gS.aTurned = c[3] >= ap.turnMin && c[2] > kTurnShare * c[3];
        }
    }
    for (CVMetalTextureRef t : keep) CFRelease(t);
    CVMetalTextureCacheFlush(gS.cache, 0);
    return ok;
}


// the device, its kernels and the texture cache, once. nothing is kept unless all of it is there
static const char *setup() {
    if (gS.cache) return nullptr;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) return "no metal device";
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kKernels options:nil error:&err];
    if (!lib) {
        logLine("block generator: %s", err.localizedDescription.UTF8String ?: "?");
        return "its shaders did not compile";
    }
    auto ps = [&](NSString *n) -> id<MTLComputePipelineState> {
        id<MTLFunction> f = [lib newFunctionWithName:n];
        return f ? [dev newComputePipelineStateWithFunction:f error:nil] : nil;
    };
    id<MTLComputePipelineState> all[8] = {ps(@"halve"), ps(@"search"), ps(@"medoid"), ps(@"fill"), ps(@"shiftCost"), ps(@"shiftBest"), ps(@"pick"), ps(@"mixer")};
    for (auto p : all) if (!p) return "a kernel could not be set up";
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    CVMetalTextureCacheRef cache = NULL;
    if (!queue || CVMetalTextureCacheCreate(NULL, NULL, dev, NULL, &cache) != kCVReturnSuccess || !cache) return "no texture cache";
    gS.dev = dev; gS.queue = queue; gS.lib = lib;
    gS.halve = all[0]; gS.search = all[1]; gS.medoid = all[2]; gS.fill = all[3];
    gS.shiftCost = all[4]; gS.shiftBest = all[5]; gS.pick = all[6]; gS.mixer = all[7];
    gS.cache = cache;
    return nullptr;
}

// measure: its kernels once (the block generator's source with its own after it), its buffers per picture size. a
// failure only costs the figures: logged once, the generator runs on
static bool measureUp() {
    if (gS.probeOut && gS.fallN) return true;
    static bool failed = false;
    if (failed || !gS.vec) return false;
    if (!gS.probe) {
        NSError *err = nil;
        id<MTLLibrary> lib = [gS.dev newLibraryWithSource:[kKernels stringByAppendingString:kMeasure] options:nil error:&err];
        id<MTLFunction> p = [lib newFunctionWithName:@"probe"], f = [lib newFunctionWithName:@"fallCount"];
        id<MTLComputePipelineState> pp = p ? [gS.dev newComputePipelineStateWithFunction:p error:nil] : nil;
        id<MTLComputePipelineState> fp = f ? [gS.dev newComputePipelineStateWithFunction:f error:nil] : nil;
        if (!pp || !fp) {
            failed = true;
            logLine("block generator: no figures for the frame log: %s", err ? err.localizedDescription.UTF8String : "a kernel could not be set up");
            return false;
        }
        gS.probe = pp; gS.fallCount = fp;
    }
    MTLSize c = probeCells();
    gS.probeOut = [gS.dev newBufferWithLength:sizeof(float) * 4 * c.width * c.height options:MTLResourceStorageModeShared];
    gS.fallN = [gS.dev newBufferWithLength:sizeof(uint32_t) * kFallMax options:MTLResourceStorageModeShared];
    return gS.probeOut && gS.fallN;
}

// genShiftFade: its kernel, compiled once in the background (a pair or two keep the plain cost meanwhile, never a
// wait on this thread). a failure is logged once and shift first goes on with the plain cost
static std::atomic<int> gFadeAt{0}; // 0 not asked, 1 compiling, 2 there, 3 failed
static bool fadeUp() {
    int at = gFadeAt;
    if (at != 0) return at == 2;
    gFadeAt = 1;
    gS.bars = [gS.dev newBufferWithLength:4 * sizeof(int32_t) options:MTLResourceStorageModePrivate];
    [gS.dev newLibraryWithSource:kFadeSrc options:nil completionHandler:^(id<MTLLibrary> lib, NSError *err) {
        id<MTLFunction> f = [lib newFunctionWithName:@"shiftFade"], g = [lib newFunctionWithName:@"fadeBars"];
        id<MTLComputePipelineState> p = f ? [lib.device newComputePipelineStateWithFunction:f error:nil] : nil;
        id<MTLComputePipelineState> q = g ? [lib.device newComputePipelineStateWithFunction:g error:nil] : nil;
        if (p && q && gS.bars) { gS.shiftFade = p; gS.fadeBars = q; gFadeAt = 2; return; }
        logLine("block generator: shift through fades could not be set up, shift first uses its plain cost: %s", err ? err.localizedDescription.UTF8String : "a kernel could not be set up");
        gFadeAt = 3;
    }];
    return false;
}
int shiftFadeState() { return gFadeAt; }
static void fadeWait() { for (int i = 0; i < 2000 && gFadeAt == 1; i++) usleep(1000); } // start and the self-test only

static id<MTLTexture> image(int w, int h, MTLPixelFormat f, MTLStorageMode m = MTLStorageModePrivate) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.width = w; d.height = h; d.pixelFormat = f;
    d.storageMode = m;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    return [gS.dev newTextureWithDescriptor:d];
}

// the parts of the newer switches in how, made the first time they are asked for at this size. how comes back
// without the bits whose part could not be made (logged once): those frames are made as if the switch were off
static bool eraseReady();
static int ready(int how) {
    auto ps = [](__strong id<MTLComputePipelineState> &p, NSString *n) {
        if (p) return true;
        id<MTLFunction> f = [gS.lib newFunctionWithName:n];
        p = f ? [gS.dev newComputePipelineStateWithFunction:f error:nil] : nil;
        return p != nil;
    };
    auto tex = [](__strong id<MTLTexture> &t, int w, int h, MTLPixelFormat f) { if (!t) t = image(w, h, f); return t != nil; };
    int w = gS.w / 2, h = gS.h / 2, lost = 0;
    if ((how & kBand) && !(ps(gS.band, @"band") && tex(gS.vecB, w, h, MTLPixelFormatRG32Float))) lost |= kBand;
    if ((how & kWhole) && !ps(gS.unfit, @"unfit")) lost |= kWhole;
    if ((how & kSides) && !(ps(gS.ownClear, @"ownClear") && ps(gS.ownHit, @"ownHit") && ps(gS.sideOwn, @"sideOwn") && ps(gS.sideSmooth, @"sideSmooth")
                            && tex(gS.side, w, h, MTLPixelFormatR16Float) && tex(gS.side2, w, h, MTLPixelFormatR16Float)
                            && (gS.owner ?: (gS.owner = [gS.dev newBufferWithLength:sizeof(uint32_t) * w * h * 2 options:MTLResourceStorageModePrivate]))))
        lost |= kSides;
    if ((how & (kCrisp | kDetail | kMean)) && !(ps(gS.mixerX, @"mixerX") && tex(gS.made, gS.w, gS.h, MTLPixelFormatR16Float) && tex(gS.lost, w, h, MTLPixelFormatRG16Float)))
        lost |= kCrisp | kDetail | kMean;
    if ((how & kDetail) && !ps(gS.detail, @"detail")) lost |= kDetail;
    if ((how & kErase) && !eraseReady()) lost |= kErase;
    static bool told = false;
    if (lost && !told) { told = true; logLine("block generator: a newer switch's kernel or memory could not be set up (how %d), made without it", lost); }
    return how & ~lost;
}

static CVPixelBufferRef blank(int w, int h) {
    NSDictionary *a = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}, (id)kCVPixelBufferMetalCompatibilityKey: @YES};
    CVPixelBufferRef pb = NULL;
    CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, (__bridge CFDictionaryRef)a, &pb);
    return pb;
}

bool start(int w, int h) {
    stop();
    @autoreleasepool {
        if (w < 64 || h < 64 || w % 2 || h % 2 || w > 8192 || h > 8192) {
            char why[64];
            snprintf(why, sizeof why, "picture size %dx%d", w, h);
            return refuse(why);
        }
        if (const char *why = setup()) return refuse(why);
        gS.w = w; gS.h = h;
        for (int lw = (w + 1) / 2, lh = (h + 1) / 2;; lw = (lw + 1) / 2, lh = (lh + 1) / 2) {
            gS.pa.push_back(image(lw, lh, MTLPixelFormatR16Float));
            gS.pb.push_back(image(lw, lh, MTLPixelFormatR16Float));
            gS.raw.push_back(image((lw + 7) / 8, (lh + 7) / 8, MTLPixelFormatRG32Float));
            gS.field.push_back(image((lw + 7) / 8, (lh + 7) / 8, MTLPixelFormatRG32Float));
            if (lw <= kTopMax) break; // 8192 wide: 6 levels
        }
        gS.vec = image(w / 2, h / 2, MTLPixelFormatRG32Float);
        gS.pickCost = image(w / 2, h / 2, MTLPixelFormatR16Float);
        gS.unfitN = [gS.dev newBufferWithLength:sizeof(uint32_t) options:MTLResourceStorageModeShared];
        gS.none = image(1, 1, MTLPixelFormatRG32Float, MTLStorageModeShared);
        gS.pan = image(1, 1, MTLPixelFormatRG32Float, MTLStorageModePrivate);
        gS.cost = [gS.dev newBufferWithLength:sizeof(float) * (2 * kShiftRange + 1) * (2 * kShiftRange + 1) options:MTLResourceStorageModePrivate];
        bool have = gS.vec && gS.unfitN && gS.pickCost && gS.none && gS.pan && gS.cost;
        for (size_t i = 0; i < gS.pa.size(); i++) have = have && gS.pa[i] && gS.pb[i] && gS.raw[i] && gS.field[i];
        if (!have) return refuse("out of gpu memory");
        float zero[2] = {0, 0};
        [gS.none replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:zero bytesPerRow:sizeof zero];
        gS.up = true;
        if (gMeasure) measureUp(); // its compile here, not on the first pair
        // a throwaway frame now: metal compiles and allocates on first use, better here than on the first real pair
        CVPixelBufferRef a = blank(w, h), b = blank(w, h), d = blank(w, h);
        bool ran = a && b && d && generate(a, b, d, false, false);
        if (a) CFRelease(a);
        if (b) CFRelease(b);
        if (d) CFRelease(d);
        if (!ran) return refuse("the first frame did not come out");
        // switches already on: their kernels and memory now too, not on the first real pair
        ready((gSet.genSides ? kSides : 0) | (gSet.genOutline ? kBand : 0) | (gSet.genCutGuard ? kWhole : 0) | (gSet.genFallback ? kMean : 0) | (gSet.genSharp ? kCrisp | kDetail : 0) | (gSet.genHudErase ? kErase : 0));
        if (gSet.genShift && gSet.genShiftFade) { fadeUp(); fadeWait(); } // while starting, not on the first pair
        if (gSet.genAhead) { aheadReady(); measureUp(); }
    }
    return true;
}


// --self-test: kErase on made-up frames at 640x360. a textured ground panning 6 px a frame, and on it: a still checked
// box (a hud), a still striped oval (a character the camera follows), and a box whose brightness flips every frame up
// to frame 61 and then stands still: only just still, nothing takes it out until it is marked as a hud area
static CVPixelBufferRef testFrame(int i, int w, int h, int wob = 0) { // wob: the hud's luma up by that every other frame
    CVPixelBufferRef pb = blank(w, h);
    if (!pb) return NULL;
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0), *c = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    size_t ry = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), rc = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    for (int r = 0; r < h; r++)
        for (int x = 0; x < w; x++) {
            int gx = x + 6 * i; // the ground, panned
            unsigned n = (unsigned)(gx * 73856093u) ^ (unsigned)(r * 19349663u);
            float v = 120 + 45 * sinf(gx * 0.21f + r * 0.13f) + 25 * sinf(gx * 0.05f - r * 0.17f) + (float)(n % 17) - 8;
            float dx = (x - 320) / 40.0f, dy = (r - 200) / 70.0f;
            if (x >= 20 && x < 140 && r >= 20 && r < 80) v = (((x / 4 + r / 4) & 1) ? 200 : 40) + (i & 1) * wob; // the hud
            else if (dx * dx + dy * dy <= 1) v = (x / 3) & 1 ? 170 : 60;                                // the character
            else if (x >= 500 && x < 560 && r >= 280 && r < 330) v = (((x / 5 + r / 5) & 1) ? 150 : 80) + ((i & 1) && i < 62) * 40; // flips
            y[r * ry + x] = (uint8_t)fminf(235, fmaxf(16, v));
        }
    for (int r = 0; r < h / 2; r++) for (int x = 0; x < w; x++) c[r * rc + x] = 128;
    CVPixelBufferUnlockBaseAddress(pb, 0);
    return pb;
}
// ahead()'s ground: value noise on a 12 px grid (smooth between) and a little per pixel, panned px to the left
static CVPixelBufferRef groundFrame(int px, int w, int h) {
    CVPixelBufferRef pb = blank(w, h);
    if (!pb) return NULL;
    auto hash = [](int x, int y) { unsigned n = (unsigned)x * 73856093u ^ (unsigned)y * 19349663u; n = (n ^ (n >> 13)) * 1274126177u; return (float)((n >> 8) % 1000) / 1000.0f; };
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0), *c = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    size_t ry = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), rc = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    for (int r = 0; r < h; r++)
        for (int x = 0; x < w; x++) {
            int gx = x + px, cx = gx / 12, cy = r / 12;
            float fx = (gx % 12) / 12.0f, fy = (r % 12) / 12.0f;
            float v = (hash(cx, cy) * (1 - fx) + hash(cx + 1, cy) * fx) * (1 - fy) + (hash(cx, cy + 1) * (1 - fx) + hash(cx + 1, cy + 1) * fx) * fy;
            y[r * ry + x] = (uint8_t)(40 + 150 * v + 20 * hash(gx, r + 7777));
        }
    for (int r = 0; r < h / 2; r++) for (int x = 0; x < w; x++) c[r * rc + x] = 128;
    CVPixelBufferUnlockBaseAddress(pb, 0);
    return pb;
}
static std::vector<uint8_t> lumaOf(CVPixelBufferRef pb) {
    int w = (int)CVPixelBufferGetWidth(pb), h = (int)CVPixelBufferGetHeight(pb);
    std::vector<uint8_t> v((size_t)w * h);
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    const uint8_t *y = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    size_t ry = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    for (int r = 0; r < h; r++) memcpy(&v[(size_t)r * w], y + r * ry, w);
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    return v;
}
static std::vector<uint8_t> planesOf(CVPixelBufferRef pb) { // both planes, for byte compares
    std::vector<uint8_t> v = lumaOf(pb);
    int w = (int)CVPixelBufferGetWidth(pb), h = (int)CVPixelBufferGetHeight(pb);
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    const uint8_t *c = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    size_t rc = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    for (int r = 0; r < h / 2; r++) v.insert(v.end(), c + r * rc, c + r * rc + w);
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    return v;
}
// a texture's bytes, read back (px: bytes a pixel). empty when it did not come
static std::vector<uint8_t> bytesOf(id<MTLTexture> t, size_t px) {
    if (!t) return {};
    size_t w = t.width, h = t.height;
    id<MTLBuffer> b = [gS.dev newBufferWithLength:w * h * px options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [gS.queue commandBuffer];
    id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
    [bl copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
               toBuffer:b destinationOffset:0 destinationBytesPerRow:w * px destinationBytesPerImage:w * h * px];
    [bl endEncoding];
    [cb commit]; [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) return {};
    return std::vector<uint8_t>((const uint8_t *)b.contents, (const uint8_t *)b.contents + w * h * px);
}
// the gated mask of the last solve (level 1), read back
static bool maskOf(std::vector<float> &m) {
    std::vector<uint8_t> b = bytesOf(gS.elock, 2);
    const _Float16 *s = (const _Float16 *)b.data();
    m.assign(s, s + b.size() / 2);
    return !m.empty();
}

int selfTest() {
    int bad = 0;
    auto check = [&](const char *what, bool ok) { printf("%s %s\n", ok ? "ok  " : "FAIL", what); bad += !ok; };
    const int W = 640, H = 360, L = W / 2;
    bool was = gSet.genHudErase, shift = gSet.genShift, doubt = gSet.genDoubt, fadeWas = gSet.genShiftFade;
    int hn = gSet.hudN;
    float hr[4] = {gSet.hudRect[0], gSet.hudRect[1], gSet.hudRect[2], gSet.hudRect[3]};
    gSet.genHudErase = false; gSet.genShift = false; gSet.genDoubt = false; gSet.genShiftFade = false; gSet.hudN = 0;
    retry();
    if (!start(W, H)) {
        printf("skip block generator, still things out: %s\n", note());
        gSet.genHudErase = was; gSet.genShift = shift; gSet.genDoubt = doubt; gSet.genShiftFade = fadeWas; gSet.hudN = hn; retry();
        return 0;
    }
    std::vector<CVPixelBufferRef> f;
    for (int i = 0; i < 72; i++) f.push_back(testFrame(i, W, H));
    CVPixelBufferRef dst = blank(W, H), dst2 = blank(W, H);
    bool made = dst && dst2;
    for (auto p : f) made = made && p;
    if (!made) { check("block generator, still things out: test frames made", false); }
    else {
        auto bytes = [&](int i) { generate(f[i], f[i + 1], dst, false, false); return planesOf(dst); };
        std::vector<uint8_t> offBefore = bytes(60);
        std::vector<uint8_t> offRest = lumaOf(dst);
        gSet.genHudErase = true;
        generate(f[0], f[1], dst, false, false);
        check("block generator, still things out: on a fresh start nothing is taken out yet (the overlay says so)", erasedShare() == 0);
        for (int i = 1; i < 60; i++) generate(f[i], f[i + 1], dst, false, false);
        std::vector<float> m;
        bool got = maskOf(m);
        check("block generator, still things out: after 60 pairs the hud and the still character are taken out (the middle of each)",
              erasedShare() > 0.02f && got && m[100 * L + 160] > 0.99f && m[25 * L + 40] > 0.99f);
        std::vector<uint8_t> a = lumaOf(f[59]), b = lumaOf(f[60]), out = (generate(f[60], f[61], dst, false, false), lumaOf(dst));
        got = got && maskOf(m);
        a = lumaOf(f[60]); b = lumaOf(f[61]);
        // a level 1 pixel whose 2x2 changed by more than the gate's 6 levels is never taken out
        bool never = got;
        float flip = 0;
        for (int r = 0; got && r < H / 2; r++)
            for (int x = 0; x < L; x++) {
                float d = fabsf((a[(2 * r) * W + 2 * x] + a[(2 * r) * W + 2 * x + 1] + a[(2 * r + 1) * W + 2 * x] + a[(2 * r + 1) * W + 2 * x + 1]
                                 - b[(2 * r) * W + 2 * x] - b[(2 * r) * W + 2 * x + 1] - b[(2 * r + 1) * W + 2 * x] - b[(2 * r + 1) * W + 2 * x + 1]) / 4.0f);
                if (d > 6.5f && m[r * L + x] > 1e-3f) never = false;
                if (x >= 250 && x < 280 && r >= 140 && r < 165) flip = fmaxf(flip, m[r * L + x]);
            }
        check("block generator, still things out: a pixel that changes is never taken out (the flipping box, the moving ground)", never && flip == 0);
        int worst = 0, worstOff = 0;
        for (int r = 0; r < H; r++)
            for (int x = 0; x < W; x++) {
                float dx = (x - 320) / 36.0f, dy = (r - 200) / 66.0f; // the oval, 4 px in from its outline
                bool in = dx * dx + dy * dy <= 1 || (x >= 24 && x < 136 && r >= 24 && r < 76);
                if (in) { worst = std::max(worst, abs(out[r * W + x] - b[r * W + x])); worstOff = std::max(worstOff, abs(offRest[r * W + x] - b[r * W + x])); }
            }
        char t[220];
        snprintf(t, sizeof t, "block generator, still things out: the still character and the hud come out as they are (worst %d levels, %d with it off)", worst, worstOff);
        check(t, got && worst <= 1);
        generate(f[62], f[63], dst, false, false); // the flipping box has stood still for this one pair
        float just = 0;
        got = maskOf(m);
        for (int r = 142; r < 163; r++) for (int x = 252; x < 278; x++) just = fmaxf(just, m[r * L + x]);
        check("block generator, still things out: a box that has only just stopped is not taken out by itself", got && just < 0.5f);
        gSet.hudRect[0] = 500.0f / W; gSet.hudRect[1] = 280.0f / H; gSet.hudRect[2] = 60.0f / W; gSet.hudRect[3] = 50.0f / H; gSet.hudN = 1;
        generate(f[63], f[64], dst, false, false);
        float low = 1;
        got = maskOf(m);
        for (int r = 142; got && r < 163; r++) for (int x = 252; x < 278; x++) low = fminf(low, m[r * L + x]);
        check("block generator, still things out: a marked hud area joins the mask at once", got && low > 0.99f);
        gSet.hudN = 0;
        generate(f[64], f[65], dst, false, false);
        std::vector<uint8_t> g = planesOf(dst);
        bool sv = solve(f[64], f[65], false, false, true, 0) && frame(0.5f, dst2, 0);
        check("block generator, still things out: generate() is solve() and frame(0.5), byte for byte", sv && g == planesOf(dst2));
        float ts[2] = {1 / 3.0f, 0.75f};
        CVPixelBufferRef two[2] = {dst, dst2};
        bool fr = frames(ts, two, 2, 0);
        std::vector<uint8_t> o1 = lumaOf(dst), o2 = lumaOf(dst2), still = lumaOf(f[65]);
        int w2 = 0;
        for (int r = 24; r < 76; r++) for (int x = 24; x < 136; x++) w2 = std::max({w2, abs(o1[r * W + x] - still[r * W + x]), abs(o2[r * W + x] - still[r * W + x])});
        check("block generator, still things out: at t 1/3 and 3/4 (an output rate) the hud comes out as it is", fr && w2 <= 1);
        { // the frame log's fall share reads the planes the mixer warped: with the still hud and character filled in, less
          // of the picture falls back than with them in (where the pan's vectors miss them)
            measure(true);
            float half = 0.5f;
            CVPixelBufferRef one[1] = {dst};
            bool m1 = frames(&half, one, 1, 0);
            float fOn = lastFall(0);
            gSet.genHudErase = false;
            bool m2 = solve(f[64], f[65], false, false, true, 0) && frames(&half, one, 1, 0);
            float fOff = lastFall(0);
            measure(false);
            char tf[200];
            snprintf(tf, sizeof tf, "block generator, still things out: the frame log's fall share reads the erased planes (%.1f %% with it on, %.1f %% off)", fOn * 100, fOff * 100);
            check(tf, m1 && m2 && fOn >= 0 && fOff > 2 * fOn && fOff > fOn + 0.002f);
        }
        gSet.genHudErase = false;
        check("block generator, still things out: off again, the same bytes as before it was on", bytes(60) == offBefore && erasedShare() < 0);
        // a hud that flickers by 3 or 4 levels (a glow, grain over it, a noisy capture): still to the still rule, so taken
        // out, and put back whole as the mean of the two frames (the paste-back's gate starts where the fill's ends)
        for (int wob : {3, 4}) {
            stop();
            if (!start(W, H)) { check("block generator, still things out: a fresh start for the flickering hud", false); break; }
            gSet.genHudErase = true;
            std::vector<CVPixelBufferRef> fw;
            bool all = true;
            for (int i = 0; i < 72; i++) { fw.push_back(testFrame(i, W, H, wob)); all = all && fw.back(); }
            int worst = 0;
            float share = 0;
            for (int i = 0; all && i < 70; i++) {
                generate(fw[i], fw[i + 1], dst, false, false);
                if (i < 60) continue; // the still state settles first
                share = erasedShare();
                std::vector<uint8_t> o = lumaOf(dst), p = lumaOf(fw[i]), q = lumaOf(fw[i + 1]);
                for (int r = 24; r < 76; r++) for (int x = 24; x < 136; x++) worst = std::max(worst, abs(2 * o[r * W + x] - p[r * W + x] - q[r * W + x]));
            }
            snprintf(t, sizeof t, "block generator, still things out: a hud flickering by %d levels is taken out and comes back as the two frames' mean (worst %.1f levels)", wob, worst / 2.0);
            check(t, all && share > 0.02f && worst <= 2);
            for (auto p : fw) if (p) CFRelease(p);
            gSet.genHudErase = false;
        }
    }
    if (made) { // ahead(). testFrame's ground repeats every 30 px or so: the search finds a vector that fits the pair one period
      // off (fine for a frame in between, wrong for one ahead), so this ground is value noise that does not repeat
        stop();
        char t[260];
        if (!start(W, H)) check("block generator, ahead: a fresh start", false);
        else {
            auto bytes = [&](int i) { generate(f[i], f[i + 1], dst, false, false); return planesOf(dst); };
            std::vector<uint8_t> genBefore = bytes(30);
            CVPixelBufferRef g[5] = {groundFrame(60, W, H), groundFrame(72, W, H), groundFrame(78, W, H), groundFrame(84, W, H), groundFrame(90, W, H)};
            bool ok = g[0] && g[1] && g[2] && g[3] && g[4];
            auto off = [&](CVPixelBufferRef a, CVPixelBufferRef b) { // mean levels between two, away from the edges
                std::vector<uint8_t> p = lumaOf(a), q = lumaOf(b);
                double e = 0; int n = 0;
                for (int r = 40; r < H - 40; r++) for (int x = 40; x < W - 60; x++) { e += abs(p[r * W + x] - q[r * W + x]); n++; }
                return e / n;
            };
            // the pair pans 12 px: half a step past it is 6 px on, a whole one 12, from one solve
            ok = ok && solve(g[0], g[1], false, false, true, kAhead);
            float cx = 0, cy = 0;
            bool cam = ok && camera(cx, cy);
            double held = ok ? off(g[1], g[2]) : 0, half = ok && ahead(0.5f, dst, 0) ? off(dst, g[2]) : 99, full = ok && ahead(1.0f, dst, 0) ? off(dst, g[3]) : 99;
            snprintf(t, sizeof t, "block generator, ahead: a pan half a step and a step past the newest frame lands where the pan goes on (off by %.2f and %.2f levels, %.1f held)", half, full, held);
            check(t, half < 1.0 && full < 1.0 && held > 10 && lastHoles() >= 0);
            snprintf(t, sizeof t, "block generator, ahead: the camera of a 12 px pan is read as 12 px (%.2f, %.2f)", cx, cy);
            check(t, cam && fabsf(cx + 12) < 0.25f && fabsf(cy) < 0.25f);
            // the pan goes left: 6 px come in at the right edge, nothing shows them, the newest frame's own pixels stay there
            std::vector<uint8_t> e1 = ok && ahead(0.5f, dst, 0) ? lumaOf(dst) : std::vector<uint8_t>(W * H), n1 = lumaOf(g[1]);
            int same = 0, rows = 0;
            for (int r = 40; r < H - 40; r++) { bool eq = true; for (int x = W - 5; x < W; x++) eq = eq && e1[r * W + x] == n1[r * W + x]; same += eq; rows++; }
            snprintf(t, sizeof t, "block generator, ahead: what slides in at an edge is the newest frame's own pixels, not its last column repeated (%d of %d rows)", same, rows);
            check(t, ok && same > rows * 9 / 10 && lastOffEdge() > 0);
            check("block generator, ahead: no step gives the newest frame as it is", ok && ahead(0, dst, 0) && planesOf(dst) == planesOf(g[1]));
            // the smoothed motion: the same pan, by the cells (a wrong unit or half a cell off would miss it), and no holes in the first
            double b1 = ok && ahead(0.5f, dst, kBend | kHoleBlend) ? off(dst, g[2]) : 99;
            float h1 = lastHoles();
            double b2 = ok && ahead(0.5f, dst, kBendSure | kHoleBlend) ? off(dst, g[2]) : 99, b3 = ok && ahead(0.5f * 0.7f, dst, kBend) ? off(dst, g[2]) : 0;
            snprintf(t, sizeof t, "block generator, ahead: motion smoothed and smoothed where sure land a pan where it goes on (off by %.2f and %.2f levels, 70 %% of the step %.2f), the first with no holes", b1, b2, b3);
            check(t, b1 < 1.0 && b2 < 1.0 && b3 > 2 * b1 && b3 < held && h1 == 0);
            check("block generator, ahead: motion smoothed, no step gives the newest frame as it is, both ways", ok && ahead(0, dst, kBend) && planesOf(dst) == planesOf(g[1]) && ahead(0, dst, kBendSure) && planesOf(dst) == planesOf(g[1]));
            { // the field a pixel moved off the search's cells: as found goes by it, smoothed never does, where sure only from 4 px on
                std::vector<float> was(2 * gS.vec.width * gS.vec.height);
                id<MTLBuffer> buf = [gS.dev newBufferWithLength:was.size() * 4 options:MTLResourceStorageModeShared];
                auto blit = [&](bool out) {
                    id<MTLCommandBuffer> cb = [gS.queue commandBuffer];
                    id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
                    MTLSize z = MTLSizeMake(gS.vec.width, gS.vec.height, 1);
                    if (out) [e copyFromTexture:gS.vec sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:z toBuffer:buf destinationOffset:0 destinationBytesPerRow:z.width * 8 destinationBytesPerImage:was.size() * 4];
                    else [e copyFromBuffer:buf sourceOffset:0 sourceBytesPerRow:z.width * 8 sourceBytesPerImage:was.size() * 4 sourceSize:z toTexture:gS.vec destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                    [e endEncoding];
                    return finish(cb);
                };
                bool mv = ok && buf && blit(true);
                if (mv) memcpy(was.data(), buf.contents, was.size() * 4);
                std::vector<uint8_t> got[3][3]; // moved by 0, 2, 24 px; as found, smoothed, where sure
                const float by[3] = {0, 2, 24};
                const int hw[3] = {0, kBend, kBendSure};
                for (int m = 0; m < 3 && mv; m++) {
                    for (size_t i = 0; i < was.size(); i++) ((float *)buf.contents)[i] = was[i] + (i % 2 ? 0 : by[m]);
                    mv = blit(false);
                    for (int h = 0; h < 3 && mv; h++) { mv = ahead(0.5f, dst, hw[h]); got[m][h] = lumaOf(dst); }
                }
                auto apart = [&](int a, int b, int h) { int n = 0; for (int r = 40; mv && r < H - 40; r++) for (int x = 60; x < W - 60; x++) n += got[a][h][r * W + x] != got[b][h][r * W + x]; return n; };
                if (buf && !was.empty()) { memcpy(buf.contents, was.data(), was.size() * 4); blit(false); }
                snprintf(t, sizeof t, "block generator, ahead: a field moved 2 and 24 px off the search's cells: as found follows (%d, %d pixels), smoothed never (%d, %d), where sure only the far one (%d, %d)",
                         apart(0, 1, 0), apart(0, 2, 0), apart(0, 1, 1), apart(0, 2, 1), apart(0, 1, 2), apart(0, 2, 2));
                check(t, mv && apart(0, 1, 0) > 1000 && apart(0, 2, 0) > 1000 && !apart(0, 1, 1) && !apart(0, 2, 1) && !apart(0, 1, 2) && apart(0, 2, 2) > 1000);
            }
            if (CVPixelBufferRef wave = blank(W, H)) { // a field that slopes: the surface through the cells is the slope itself, so smoothed and as found land in the same place
                CVPixelBufferLockBaseAddress(wave, 0);
                uint8_t *y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(wave, 0), *c = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(wave, 1);
                size_t ry = CVPixelBufferGetBytesPerRowOfPlane(wave, 0), rc = CVPixelBufferGetBytesPerRowOfPlane(wave, 1);
                for (int r = 0; r < H; r++) for (int x = 0; x < W; x++) y[r * ry + x] = (uint8_t)(20 + 2 * abs((x + r) % 200 - 100)); // soft, so the two kernels read alike
                for (int r = 0; r < H / 2; r++) memset(c + r * rc, 128, W);
                CVPixelBufferUnlockBaseAddress(wave, 0);
                bool sl = solve(wave, wave, false, false, true, kAhead);
                for (auto [tx, cell] : {std::pair{gS.vec, 1.0f}, std::pair{gS.raw[0], 8.0f}}) { // chroma px a texel
                    size_t w = tx.width, h = tx.height;
                    id<MTLBuffer> b = [gS.dev newBufferWithLength:w * h * 8 options:MTLResourceStorageModeShared];
                    for (size_t k = 0; b && k < w * h; k++) { float *v = (float *)b.contents + 2 * k; v[0] = 0.25f * ((k % w + 0.5f) * cell - W / 4); v[1] = 0.25f * ((k / w + 0.5f) * cell - H / 4); }
                    id<MTLCommandBuffer> cb = [gS.queue commandBuffer];
                    id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
                    if (b) [e copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:w * 8 sourceBytesPerImage:w * h * 8 sourceSize:MTLSizeMake(w, h, 1) toTexture:tx destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                    [e endEncoding];
                    sl = sl && b && finish(cb);
                }
                CVPixelBufferRef two = blank(W, H);
                double apart = sl && two && ahead(0.5f, dst, 0) && ahead(0.5f, two, kBend) ? off(dst, two) : 99, went = apart < 99 ? off(dst, wave) : 0;
                snprintf(t, sizeof t, "block generator, ahead: where the motion slopes the smoothed surface has the slope, place and size of its cells right (%.2f levels from as found, %.1f from no step)", apart, went);
                check(t, apart < 0.7 && went > 5);
                if (two) CFRelease(two);
                CFRelease(wave);
                ok = ok && solve(g[0], g[1], false, false, true, kAhead); // back to the pan: the next row's pair goes on from it
            }
            // the change of motion: 12 px, then 6. it goes by the pair just before only, and shortens the step
            bool chained = ok && solve(g[1], g[2], false, false, true, kAhead) && gS.aChain;
            std::vector<uint8_t> plain = chained && ahead(1.0f, dst, 0) ? planesOf(dst) : std::vector<uint8_t>(), accel = chained && ahead(1.0f, dst, kAccel) ? planesOf(dst) : plain;
            bool loose = ok && solve(g[3], g[4], false, false, true, kAhead) && !gS.aChain;
            std::vector<uint8_t> plain2 = loose && ahead(1.0f, dst, 0) ? planesOf(dst) : std::vector<uint8_t>(), accel2 = loose && ahead(1.0f, dst, kAccel) ? planesOf(dst) : std::vector<uint8_t>();
            check("block generator, ahead: the change of motion goes by the pair just before, and by no other", chained && loose && !plain.empty() && accel != plain && !plain2.empty() && accel2 == plain2);
            check("block generator, ahead: generate() makes the same bytes after it", bytes(30) == genBefore);
            { // the motion and strength picks are for guesses only: set, and their bits given to it, a frame in between is the same
                gSet.aheadField = 1; gSet.aheadStep = 70;
                CVPixelBufferRef odd = groundFrame(73, W, H); // 13 px: half way sits between pixels, where the kernels differ
                bool set = bytes(30) == genBefore, bits = odd && generate(g[0], odd, dst, false, false);
                std::vector<uint8_t> a = planesOf(dst);
                bits = bits && generate(g[0], odd, dst, false, false, kBend | kBendSure) && planesOf(dst) == a;
                if (odd) CFRelease(odd);
                gSet.aheadField = 0; gSet.aheadStep = 100;
                check("block generator, ahead: the motion and strength picks change nothing in a frame in between", set && bits);
            }
            check("block generator, ahead: nothing is made from a pair solved for something else", ok && generate(g[0], g[1], dst, false, false) && !ahead(0.5f, dst, 0));
            for (auto p : g) if (p) CFRelease(p);
            // a cut: nothing in prev fits, kWhole gives cur as it is
            CVPixelBufferRef noise = blank(W, H);
            if (noise) {
                CVPixelBufferLockBaseAddress(noise, 0);
                uint8_t *y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(noise, 0), *c = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(noise, 1);
                size_t ry = CVPixelBufferGetBytesPerRowOfPlane(noise, 0), rc = CVPixelBufferGetBytesPerRowOfPlane(noise, 1);
                for (int r = 0; r < H; r++) for (int x = 0; x < W; x++) y[r * ry + x] = (uint8_t)(16 + ((unsigned)(x * 2654435761u ^ r * 40503u) >> 7) % 220);
                for (int r = 0; r < H / 2; r++) for (int x = 0; x < W; x++) c[r * rc + x] = 128;
                CVPixelBufferUnlockBaseAddress(noise, 0);
            }
            bool cut = noise && solve(noise, f[20], false, false, true, kAhead | kWhole) && ahead(0.5f, dst, kWhole | kBend) && planesOf(dst) == planesOf(f[20]) && ahead(0.5f, dst, kWhole);
            check("block generator, ahead: across a cut kWhole gives the newest frame as it is", cut && planesOf(dst) == planesOf(f[20]) && !gS.aCur);
            if (noise) CFRelease(noise);
            // still things out: after a second of pairs the hud and the still character come out as cur has them
            gSet.genHudErase = true;
            for (int i = 0; i < 60; i++) generate(f[i], f[i + 1], dst, false, false);
            bool hk = solve(f[60], f[61], false, false, true, kAhead) && ahead(0.5f, dst, 0);
            std::vector<uint8_t> o = lumaOf(dst), c61 = lumaOf(f[61]);
            int worst = 0;
            for (int r = 0; r < H; r++)
                for (int x = 0; x < W; x++) {
                    float dx = (x - 320) / 36.0f, dy = (r - 200) / 66.0f;
                    if (dx * dx + dy * dy <= 1 || (x >= 24 && x < 136 && r >= 24 && r < 76)) worst = std::max(worst, abs(o[r * W + x] - c61[r * W + x]));
                }
            snprintf(t, sizeof t, "block generator, ahead: with still things out the hud and the still character are the newest frame's (worst %d levels)", worst);
            check(t, hk && erasedShare() > 0.02f && worst <= 1);
            gSet.genHudErase = false;
        }
    }
    if (made) { // known work skipped (a repeated vector's cost, the reads of a whole pixel offset) against the same source with
      // nothing skipped: the vectors, their costs and the frames, for the switches whose passes differ, at
      // t 1/2, 1/3 and 1/4, both paths. two pairs: random ground panned 12 px (whole offsets at each t) and 7, 5 (hardly
      // any), on it a still checked box and one that goes the other way. and that there was something to skip
        auto scene = [&](int i, int px, int py) {
            CVPixelBufferRef pb = blank(W, H);
            if (!pb) return pb;
            auto rnd = [](int x, int y) { unsigned n = (unsigned)(x + 4096) * 73856093u ^ (unsigned)(y + 4096) * 19349663u; n ^= n >> 13; n *= 0x5bd1e995u; return (int)((n ^ n >> 15) & 0xffff); };
            CVPixelBufferLockBaseAddress(pb, 0);
            uint8_t *y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0), *c = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
            size_t ry = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), rc = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
            for (int r = 0; r < H; r++)
                for (int x = 0; x < W; x++) {
                    int gx = x + i * px, gy = r + i * py, bx = x - i * 16 - 380, by = r - 200;
                    int v = 50 + rnd((gx + 512) / 9, (gy + 512) / 9) % 120 + rnd(gx, gy) % 13;
                    if (x >= 60 && x < 180 && r >= 60 && r < 130) v = ((x / 5 + r / 5) & 1) ? 190 : 60;
                    else if (bx >= 0 && bx < 90 && by >= 0 && by < 90) v = 70 + rnd(bx / 6, by / 6 + 900) % 140;
                    y[r * ry + x] = (uint8_t)v;
                }
            for (int r = 0; r < H / 2; r++) for (int x = 0; x < W; x++) c[r * rc + x] = 100 + rnd((x / 2 + i * px / 2 + 512) / 7, (r + 512) / 7 + (x & 1) * 700) % 56;
            CVPixelBufferUnlockBaseAddress(pb, 0);
            return pb;
        };
        CVPixelBufferRef s[4] = {scene(0, 12, 0), scene(1, 12, 0), scene(0, 7, 5), scene(1, 7, 5)};
        const int hows[5] = {0, kStill | kBand | kBorder, kFallback | kMean, kFallback, kCrisp | kDetail};
        int whole = 0, sides = 0;
        auto all = [&](std::vector<std::vector<uint8_t>> &o) {
            for (int k : {0, 2})
                for (int how : hows) {
                    if (!solve(s[k], s[k + 1], false, false, true, how)) return false;
                    o.push_back(bytesOf(gS.vec, 8)); o.push_back(bytesOf(gS.pickCost, 2));
                    if (o.back().empty() || o[o.size() - 2].empty()) return false;
                    const float *v = (const float *)o[o.size() - 2].data();
                    for (int i = 0; i < L * H / 2; i++) { whole += v[2 * i] * 0.5f == floorf(v[2 * i] * 0.5f) && v[2 * i + 1] * 0.5f == floorf(v[2 * i + 1] * 0.5f); sides++; }
                    for (float t : {0.5f, 1 / 3.0f, 0.25f}) { if (!frame(t, dst, how)) return false; o.push_back(planesOf(dst)); }
                    if (!generate(s[k], s[k + 1], dst, false, false, how)) return false;
                    o.push_back(planesOf(dst));
                }
            return true;
        };
        std::vector<std::vector<uint8_t>> quick, plain;
        MTLCompileOptions *op = [MTLCompileOptions new];
        op.preprocessorMacros = @{@"PLAIN": @1};
        bool ok = s[0] && s[1] && s[2] && s[3] && start(W, H) && all(quick);
        id<MTLLibrary> lib = [gS.dev newLibraryWithSource:kKernels options:op error:nil];
        auto ps = [&](NSString *n) -> id<MTLComputePipelineState> { id<MTLFunction> k = [lib newFunctionWithName:n]; return k ? [gS.dev newComputePipelineStateWithFunction:k error:nil] : nil; };
        id<MTLComputePipelineState> old[3] = {gS.pick, gS.mixer, gS.mixerX}, now[3] = {ps(@"pick"), ps(@"mixer"), ps(@"mixerX")};
        ok = ok && old[2] && now[0] && now[1] && now[2];
        if (ok) { gS.pick = now[0]; gS.mixer = now[1]; gS.mixerX = now[2]; ok = all(plain); gS.pick = old[0]; gS.mixer = old[1]; gS.mixerX = old[2]; }
        // each solve gives its vectors, their costs and four frames. the first two must be the same bytes. another gpu or
        // shader compiler may round a pixel of a frame the other way: a level off is let through, and said, in up to 16
        // bytes of a frame's 345600. one read in the fallback branch too is also only a level off, in some 100
        int fields = 0, frames = 0, off = 0, most = 0, worst = 0; size_t bytes = 0;
        ok = ok && quick.size() == plain.size();
        for (size_t i = 0; ok && i < quick.size(); i++) {
            if (i % 6 < 2) { fields += quick[i] != plain[i]; continue; }
            int n = 0;
            for (size_t b = 0; b < quick[i].size(); b++) if (int d = abs(quick[i][b] - plain[i][b])) { n++; worst = std::max(worst, d); }
            frames += n > 0; off += n; most = std::max(most, n); bytes += quick[i].size();
        }
        if (off) printf("note block generator: known work skipped: %d of %zu bytes in %d of the made frames differ, by %d at most, %d in one frame%s\n", off, bytes, frames, worst, most, worst <= 1 && most <= 16 ? ": this gpu's rounding" : "");
        char t[260];
        snprintf(t, sizeof t, "block generator: known work skipped, the same vectors, costs and frames as with nothing skipped (%d fields differ, %d bytes of the frames, %.0f %% of the picture a whole pixel off at t 1/2)", fields, off, 100.0 * whole / std::max(sides, 1));
        check(t, ok && !fields && worst <= 1 && most <= 16 && whole > sides / 4 && whole < sides);
        for (auto p : s) if (p) CFRelease(p);
    }
    { // genShiftFade, ground brighter to one side panned 100 px a pair (past the search's reach at this size, about 40
      // px). a 30 % fade: the plain cost took a far shift, through fades finds the pan. each rule alone: a fade to grey
      // (contrast down to 0.3, the mean kept) and an offset up of 0.35 of the range (contrast kept) trust no shift, the
      // bytes of shift first off. a pillarboxed pan with 10 % less light finds the pan (the bars left out; with them in,
      // the fixed bars held the shift at zero). the same with grey bars (128): bars of any level, as long as they stay.
      // off again: the bytes from before
        auto ground = [&](int pan, float gain, float add, float mid, int bar, int barY = 16) {
            CVPixelBufferRef pb = blank(W, H);
            if (!pb) return pb;
            CVPixelBufferLockBaseAddress(pb, 0);
            uint8_t *y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0), *c = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
            size_t ry = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), rc = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
            for (int r = 0; r < H; r++)
                for (int x = 0; x < W; x++) {
                    int gx = x + pan;
                    unsigned n = (unsigned)(gx * 73856093u) ^ (unsigned)(r * 19349663u);
                    float v = 50 + 130 * (0.5f + 0.5f * sinf(gx * 0.006f)) + 20 * sinf(gx * 0.21f + r * 0.13f) + (float)(n % 17) - 8;
                    y[r * ry + x] = x < bar || x >= W - bar ? (uint8_t)barY : (uint8_t)fminf(235, fmaxf(16, mid + (v - mid) * gain + add));
                }
            for (int r = 0; r < H / 2; r++) for (int x = 0; x < W; x++) c[r * rc + x] = 128;
            CVPixelBufferUnlockBaseAddress(pb, 0);
            return pb;
        };
        auto psnrOf = [&](std::vector<uint8_t> m, std::vector<uint8_t> t, int bar) { // inside 64 px of the edges (and the bars), what both frames show
            double se = 0, n = 0;
            for (int r = 64; r < H - 64; r++) for (int x = 64 + bar; x < W - 114 - bar; x++) { double d = m[r * W + x] - t[r * W + x]; se += d * d; n++; }
            return se <= 0 ? 99.0 : 10 * log10(255.0 * 255 * n / se);
        };
        CVPixelBufferRef a = ground(0, 1, 0, 16, 0), b = ground(100, 0.7f, 0, 16, 0), mid = ground(50, 0.85f, 0, 16, 0);
        CVPixelBufferRef grey = ground(100, 0.3f, 0, 115, 0), lowA = ground(0, 0.4f, 0, 115, 0), lowB = ground(100, 0.4f, 0.35f * 255, 115, 0);
        CVPixelBufferRef pa = ground(0, 1, 0, 16, 80), pb = ground(100, 0.9f, 0, 16, 80), pmid = ground(50, 0.95f, 0, 16, 80);
        CVPixelBufferRef ga = ground(0, 1, 0, 16, 80, 128), gb = ground(100, 0.9f, 0, 16, 80, 128), gmid = ground(50, 0.95f, 0, 16, 80, 128);
        bool ok = a && b && mid && grey && lowA && lowB && pa && pb && pmid && ga && gb && gmid && dst && start(W, H);
        auto out = [&](CVPixelBufferRef p, CVPixelBufferRef q) { ok = ok && generate(p, q, dst, false, false); return planesOf(dst); };
        std::vector<uint8_t> offGrey, offLow, plainOut, onGrey, onLow;
        double plain = 0, fade = 0, boxPlain = 0, boxFade = 0, greyPlain = 0, greyFade = 0;
        if (ok) {
            offGrey = out(a, grey); offLow = out(lowA, lowB);
            gSet.genShift = true;
            plainOut = out(a, b); plain = psnrOf(lumaOf(dst), lumaOf(mid), 0);
            out(pa, pb); boxPlain = psnrOf(lumaOf(dst), lumaOf(pmid), 80);
            out(ga, gb); greyPlain = psnrOf(lumaOf(dst), lumaOf(gmid), 80);
            gSet.genShiftFade = true;
            out(a, b); fadeUp(); fadeWait(); // the first pair asks for the kernel, it comes in the background
            out(a, b); fade = psnrOf(lumaOf(dst), lumaOf(mid), 0);
            onGrey = out(a, grey); onLow = out(lowA, lowB);
            out(pa, pb); boxFade = psnrOf(lumaOf(dst), lumaOf(pmid), 80);
            out(ga, gb); greyFade = psnrOf(lumaOf(dst), lumaOf(gmid), 80);
            gSet.genShiftFade = false;
            ok = ok && out(a, b) == plainOut;
            gSet.genShift = false;
        }
        char t[220];
        snprintf(t, sizeof t, "block generator, shift through fades: a 100 px pan with 30 %% less light comes out %.1f db (%.1f with the plain cost)", fade, plain);
        check(t, ok && fade > 27 && fade > plain + 6); // the same pan without the fade is exact: the rest is the pick's plain cost on a fade
        check("block generator, shift through fades: a fade to grey (contrast to 0.3, the mean kept) trusts no shift", ok && onGrey == offGrey);
        check("block generator, shift through fades: an offset of 0.35 of the range (contrast kept) trusts no shift", ok && onLow == offLow);
        snprintf(t, sizeof t, "block generator, shift through fades: a pillarboxed pan with 10 %% less light finds the pan, the bars left out (%.1f db, %.1f plain)", boxFade, boxPlain);
        check(t, ok && boxFade > 27 && boxFade > boxPlain + 6);
        snprintf(t, sizeof t, "block generator, shift through fades: the same with grey bars (128), the bars left out too (%.1f db, %.1f plain)", greyFade, greyPlain);
        check(t, ok && greyFade > 27 && greyFade > greyPlain + 6);
        check("block generator, shift through fades: off again, the bytes from before", ok);
        for (CVPixelBufferRef p : {a, b, mid, grey, lowA, lowB, pa, pb, pmid, ga, gb, gmid}) if (p) CFRelease(p);
    }
    for (auto p : f) if (p) CFRelease(p);
    if (dst) CFRelease(dst);
    if (dst2) CFRelease(dst2);
    stop();
    gSet.genHudErase = was; gSet.genShift = shift; gSet.genDoubt = doubt; gSet.genShiftFade = fadeWas;
    for (int k = 0; k < 4; k++) gSet.hudRect[k] = hr[k];
    gSet.hudN = hn;
    return bad;
}

}
