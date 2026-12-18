// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
#pragma once
#include <dispatch/dispatch.h>
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <vector>
#include "common.h"

// the size apple's interpolator is handed, and the cpu shrink that makes the copy. header only: the renderer and the
// command-line harnesses use the same code. genFit: a source over the interpolator's limit (macos 27 says 1920 a side,
// 1920x1080 in pixels, on an m4 max; an m1 pro on macos 26 refuses over 1280x720 in pixels) starts a session and then
// fails every call. fitted, it gets a shrunk copy that fits, and the made frame is enlarged back like generate at's.
// real frames are never touched
namespace fit {

// the shrink, moved here unchanged from renderer.mm (genSmall's sizes in between):
// a plain area shrink for any factor up to 2: every small sample is the mean of what it covers. rows first, then
// across; three neighbours each way, weights in 256ths. chroma keeps its place: on the left luma sample of each pair
// across (centre 0.25 of a sample), between the two rows down
struct AreaTap { uint16_t at, w[3]; };
static std::vector<AreaTap> areaTaps(int nin, int nout, double centre) {
    std::vector<AreaTap> t(nout);
    double r = (double)nin / nout, off = centre - 0.5; // input sample i covers i + off .. i + off + 1
    for (int j = 0; j < nout; j++) {
        double a = (j + centre) * r - r / 2, b = a + r, w[3] = {0, 0, 0};
        int i0 = (int)floor(a - off), first = std::min(std::max(i0, 0), nin - 3);
        for (int i = i0; i < (int)ceil(b - off); i++) {
            double ov = fmin(b, i + off + 1) - fmax(a, i + off);
            if (ov > 0) w[std::min(std::max(std::min(std::max(i, 0), nin - 1) - first, 0), 2)] += ov; // past the edge: the edge sample
        }
        int q[3], sum = 0, big = 0;
        for (int k = 0; k < 3; k++) { q[k] = (int)lround(w[k] / r * 256); sum += q[k]; if (q[k] > q[big]) big = k; }
        q[big] += 256 - sum;
        t[j] = {(uint16_t)first, {(uint16_t)q[0], (uint16_t)q[1], (uint16_t)q[2]}};
    }
    return t;
}
// one plane, ch samples to a pixel (1 luma, 2 chroma). in bands side by side, it is on the way to the generator:
// both planes together add about 0.6 ms to the conversion
static void areaPlane(const uint8_t *s, size_t srb, int win, int ch, uint8_t *d, size_t drb, const std::vector<AreaTap> &tx, const std::vector<AreaTap> &ty) {
    const size_t bands = 6, rows = ty.size();
    const std::vector<AreaTap> *px = &tx, *py = &ty;
    dispatch_apply(bands, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t bi) {
        uint16_t tmp[4096];
        for (size_t r = rows * bi / bands; r < rows * (bi + 1) / bands; r++) {
            const AreaTap &v = (*py)[r];
            const uint8_t *a = s + v.at * srb, *b = a + srb, *c = b + srb;
            int w0 = v.w[0], w1 = v.w[1], w2 = v.w[2];
            for (int x = 0; x < win * ch; x++) tmp[x] = (uint16_t)(w0 * a[x] + w1 * b[x] + w2 * c[x]);
            uint8_t *o = d + r * drb;
            for (const AreaTap &t : *px)
                for (int k = 0; k < ch; k++, o++) {
                    const uint16_t *p = tmp + t.at * ch + k;
                    *o = (uint8_t)((p[0] * t.w[0] + p[ch] * t.w[1] + p[2 * ch] * t.w[2] + 32768) >> 16);
                }
        }
    });
}
// both 420 planes, W x H to w x h. the taps are kept for the sizes they were made for (a new source or size: new ones)
struct Taps { int W = 0, H = 0, w = 0, h = 0; std::vector<AreaTap> yx, yy, cx, cy; };
static inline void shrink(Taps &ta, const uint8_t *y, size_t yrb, const uint8_t *c, size_t crb, int W, int H, uint8_t *y2, size_t yrb2, uint8_t *c2, size_t crb2, int w, int h) {
    if (ta.W != W || ta.H != H || ta.w != w || ta.h != h) {
        ta.yx = areaTaps(W, w, 0.5); ta.yy = areaTaps(H, h, 0.5); ta.cx = areaTaps(W / 2, w / 2, 0.25); ta.cy = areaTaps(H / 2, h / 2, 0.5);
        ta.W = W; ta.H = H; ta.w = w; ta.h = h;
    }
    areaPlane(y, yrb, W, 1, y2, yrb2, ta.yx, ta.yy);
    areaPlane(c, crb, W / 2, 2, c2, crb2, ta.cx, ta.cy);
}

// the interpolator's limit for a source frame: dim the most either side may be, px the most pixels
struct Limit { int dim = 0; long px = 0; };
inline bool within(int w, int h, Limit l) { return w <= l.dim && h <= l.dim && (long)w * h <= l.px; }
// the pixels a session start refused at says the mac takes (macos 26 on an m1 pro, 1920x1080 asked: "Output
// resolution 1920x1080 is not supported, must not exceed 921600"). of every "must not exceed" in the text, the first
// number under the size asked and over any side (a side's limit is not taken for pixels). 0: none, the refusal is
// not taken for a size limit
inline long refusedPx(const char *err, long asked) {
    static const char kSaid[] = "must not exceed";
    for (const char *p = err ? strstr(err, kSaid) : nullptr; p; p = strstr(p + 1, kSaid)) {
        long n = strtol(p + sizeof kSaid - 1, nullptr, 10);
        if (n > 16384 && n < asked) return n;
    }
    return 0;
}
// the shrink above takes at most half each way, and a row of at most 4096 samples
inline bool shrinkable(int W, int H, int w, int h) { return W <= 4096 && w > 0 && h > 0 && W <= 2 * w && H <= 2 * h; }
// the copy at most 2 % off the source's shape (1344x768 of a 16:9 source is 1.6 %)
inline bool shapeOk(int W, int H, int w, int h) { return fabs((double)w / h / ((double)W / H) - 1) <= 0.02; }
// the fitted size for a source over the limit: the largest near the source's shape that `ok` takes (the
// interpolator asks for no padding there: its own check, run once a source size). first the size the scale gives,
// then sizes on a 32 grid going down (those need no padding; measured on macos 27). an even size, at most 2 %
// off the shape: the whole frame goes onto the whole copy and comes back by position, a small shape error only
// stretches the motion a little. 1 fitted, 0 within the limit already, -1 none (fw, fh 0)
enum { kNone = -1, kWithin = 0, kFitted = 1 };
template <class Ok> int pick(int W, int H, Limit l, Ok ok, int &fw, int &fh) {
    fw = fh = 0;
    if (W < 2 || H < 2 || l.dim < 2 || l.px < 4) return kNone;
    if (within(W, H, l)) return kWithin;
    double s = std::min({(double)l.dim / W, (double)l.dim / H, sqrt((double)l.px / ((double)W * H))});
    auto tryAt = [&](int w, int h) {
        if (w < 64 || h < 64 || !within(w, h, l) || !shrinkable(W, H, w, h)) return false; // as blocks' start: under 3 chroma samples the taps read outside the plane
        if (!shapeOk(W, H, w, h) || !ok(w, h)) return false;
        fw = w; fh = h;
        return true;
    };
    int h0 = (int)floor(H * s / 2) * 2, w0 = (int)floor(W * s / 2) * 2;
    if (tryAt(w0, h0)) return kFitted;
    for (int h = (int)floor(H * s / 32) * 32, k = 0; h >= 32 && k < 16; h -= 32, k++) { // 16 steps: 512 lines down, far past any use
        int w = (int)lround((double)W * h / H / 32) * 32;
        if (tryAt(w, h) || tryAt(w - 32, h)) return kFitted;
    }
    // none below: the grid row just above, its width held to the limit's grid. 3840x1080 and 3840x1200 (32:9, 16:5)
    // land there: 1920x544 and 1920x608, under 1.5 % off the shape. tried last, so no size found above changes
    int h = (int)ceil(H * s / 32) * 32, w = std::min((int)lround((double)W * h / H / 32) * 32, l.dim / 32 * 32);
    if (h <= H && w <= W && (tryAt(w, h) || tryAt(w - 32, h))) return kFitted; // never larger than the source (1921x63)
    return kNone;
}

// what apple's interpolator is handed, by the renderer's gate, pure (the self-test runs it). sm: genSmall's step at
// work (gSmall), w, h: the copy's size, 0 = the source itself, how: fit's verdict (0 not asked or not needed, 1
// fitted, -1 over the limit and no size found). without genFit, or for another generator, exactly the old gate:
// genSmall's sizes on a 1920x1080 source only (the metalfx generator: 1280x720 only, its fast size); on, apple's
// generator's size over a limit learned from a refusal (1536x864 where 1280x720 is the most) goes to the fit. fitted:
// genSmall's size when it is smaller than the fitted one, near the source's shape (shapeOk) and the one shrink reaches
// it, else the fitted size
struct Gen { int sm = 0, w = 0, h = 0, how = 0; };
template <class Ok> Gen gate(bool on, int gm, int gs, bool genFit, int pw, int ph, Limit l, Ok ok) {
    Gen g;
    g.sm = on && (!gm || (gm == 4 && gs == 1)) && pw == 1920 && ph == 1080 ? gs : 0; // the old gate
    if (g.sm && !gm && genFit && !within(kGenSmallW[g.sm], kGenSmallH[g.sm], l)) g.sm = 0; // over a limit learned under it: fitted below
    if (g.sm) { g.w = kGenSmallW[g.sm]; g.h = kGenSmallH[g.sm]; return g; }
    if (!on || gm || !genFit || pw < 2 || ph < 2 || within(pw, ph, l)) return g;
    int fw, fh;
    if (pick(pw, ph, l, ok, fw, fh) != kFitted) { g.how = -1; return g; }
    g.how = 1;
    g.w = fw; g.h = fh;
    if (gs >= 1 && gs <= 3 && (long)kGenSmallW[gs] * kGenSmallH[gs] < (long)fw * fh && shrinkable(pw, ph, kGenSmallW[gs], kGenSmallH[gs]) && shapeOk(pw, ph, kGenSmallW[gs], kGenSmallH[gs])) {
        g.sm = gs; g.w = kGenSmallW[gs]; g.h = kGenSmallH[gs];
    }
    return g;
}

} // namespace fit
