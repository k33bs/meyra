// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
//
// app shell: window, menus, source picker, status overlay text, updates, command line flags for automated runs.
#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <ImageIO/ImageIO.h>
#include "audio.h"
#include "audiomatch.h"
#include "audioout.h"
#include "rtcap.h"
#include "awake.h"
#include "capcheck.h"
#include "common.h"
#include "display.h"
#include "framegen.h"
#include "cadence.h"
#include "fit.h"
#include "detail.h"
#include "flyhigh.h"
#include "blocks.h"
#include "mfxgen.h"
#include "superres.h"
#include "nets.h"
#include "noise.h"
#include "probe.h"
#include "record.h"
#include "renderer.h"
#include "picture.h"
#include "sitemeasure.h"
#include "source.h"
#include "update.h"
#include "phase.h"
#include "guess.h"
#include "debugreport.h"
#include "waits.h"
#include <functional>
#include <set>
#include <mach/mach_time.h>

static const unsigned kAudioIoFrames = 128;     // output buffer. research ran at 64; 128 leaves room on a busy machine
static const double kDefaultVideoDelay = 0.03;  // seconds, for the audio until the picture delay has been measured

struct Args {
    std::string source, log, snapshot, captureTest, screen;
    double seconds = 0, snapshotAt = -1, captureAt = -1;
    bool listDevices = false, ids = false, debugReport = false, fullscreen = false, test = false;
    int winW = 0, winH = 0;
    std::vector<std::pair<std::string, std::string>> set;
    std::vector<std::string> commands;
    bool menuDump = false;
};
static Args gArgs;

static NSString *ns(const std::string &s) { return @(s.c_str()); }


@interface MeyraView : NSView
@property (nonatomic, strong) NSTextField *message;
@property (nonatomic) BOOL marking;      // the next drag on the picture marks a hud area
- (NSRect)pictureRect;                   // where the picture is in the view, in points. empty without a picture
- (void)showAreas:(double)seconds;       // draw the hud areas' outlines: while marking, with hudShow, or for this long
@end

@interface AppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, NSMenuItemValidation>
- (void)command:(NSString *)cmd;
- (void)hudAreaAdd:(NSRect)r;            // in parts of the picture, y from the top. empty: the drag marked nothing
- (void)say:(NSString *)t;               // a hint line that no command's table row covers
- (NSScreen *)reportScreen;              // the debug report's parts from the running app
- (void)reportLive:(const std::function<void(const char *, const std::string &)> &)section;
- (void)fillOutMenu:(NSMenu *)m;         // audio > output, as the devices are now
- (int)overlayTest:(const char *)dir;     // --self-test: the full overlay laid out at the window sizes, every switch on
@end

static AppDelegate *gApp;

// audio > output's own delegate: filled when it opens. it has no key equivalents, so appkit does not fill it (a full
// device enumeration) on every key-equivalent lookup
@interface OutMenuDelegate : NSObject <NSMenuDelegate>
@end
@implementation OutMenuDelegate
- (void)menuNeedsUpdate:(NSMenu *)m { [gApp fillOutMenu:m]; }
- (BOOL)menuHasKeyEquivalent:(NSMenu *)m forEvent:(NSEvent *)e target:(id *)t action:(SEL *)a { return NO; }
@end
static std::string reportText(AppDelegate *app);

static NSString *const kCmp[] = {@"off", @"left | right", @"above / below", @"diagonal", @"side by side", @"stacked", @"stage strips", @"same strip"};
static NSString *const kCmpLong[] = {@"off", @"original left, final right", @"original above, final below", @"diagonal", @"side by side, the same part", @"one above the other, the same part", @"every stage, strips of the picture", @"every stage, the same strip"};

// presets: a whole set of switches at once, keys 1..9 and 0. each starts from the same plain base, so the same key
// always gives the same thing. levels, colour, audio, window and display settings are left as they are
static const char *const kLookName[] = {"off", "mild", "middle", "strong"};
static const char *const kLevelName[] = {"off", "low", "medium", "high"}; // banding removal, clarity
static NSString *levelText(int v, int st) { return !v ? @"off" : [NSString stringWithFormat:@"%s%s", kLevelName[v & 3], st == 1 ? "" : st < 0 ? ", idle: could not be set up" : st == 2 ? ", idle: picture too small" : ", idle"]; } // st: renderer::bandState
static int levelArg(NSString *a) { NSUInteger i = [@[@"off", @"low", @"medium", @"high"] indexOfObject:a.lowercaseString ?: @""]; return i != NSNotFound ? (int)i : std::clamp(a.intValue, 0, 3); }
// any rate (gSet.rate): what it is set to, in a few words. num as the renderer reads it (0: 60 fps resp. times 2)
// the real frames menu (rateSnap): the choice a value falls under, and its name. other values (set by hand) take the nearest
static float snapKey(float s) { return s < 0.075f ? 0.05f : s < 0.125f ? 0.1f : s < 0.3f ? 0.15f : 0.45f; }
static NSString *snapName(float s) { float k = snapKey(s); NSString *n = k == 0.05f ? @"fewest" : k == 0.1f ? @"some" : k == 0.15f ? @"more" : @"all"; return fabsf(s - k) > 1e-4f ? [NSString stringWithFormat:@"%@ (%.2f)", n, s] : n; }
// ride out dropped frames (rateCushion): ticks of delay held on purpose, and the price at a 60 hz signal
// rateEnhanceMade's state for the overlay (renderer.h RateInfo net)
static NSString *netMadeName(const renderer::RateInfo &ri) {
    if (!gSet.rateEnhanceMade) return @"off";
    if (!rateRuns() || !ri.on) return @"idle: the output rate is not running";
    if (ri.net == 2) return @"idle: enhance is off";
    if (ri.net == 4) return @"idle: the chain runs the net before frame generation, or not at all";
    if (ri.net == 3) return [NSString stringWithFormat:@"stepped aside: gpu %.1f ms a frame of a %.1f ms slot%@, again in %.0f s", ri.netGpu, ri.netSlot, ri.netLate > 0.02 ? [NSString stringWithFormat:@", %.0f %% made late", ri.netLate * 100] : @"", ri.netAgain];
    return ri.netGpu > 0 ? [NSString stringWithFormat:@"on, gpu %.1f ms a frame of %.1f", ri.netGpu, ri.netSlot] : @"on";
}
// made frames give way (rateYield) can act: rates 4 and 5, or rate 0 on the early schedule with frame generation on,
// not in turns (the deep path: its timing is the stages', give way stays out of it)
static bool yieldActs() { return rateRuns() ? gSet.rate == 4 || gSet.rate == 5 : !gSet.rate && effFrameGen() && framegen::available() && gSet.early && !renderer::deepNow(); }
// line up with the screen's refresh (ratePhase): what it does now, from the render thread's last word
static NSString *phaseName(const renderer::RateInfo &ri) {
    if (!gSet.ratePhase) return @"off";
    if (!rateRuns() || !ri.on) return @"idle: the output rate is not running";
    switch (ri.phase) {
    case 1: return [NSString stringWithFormat:@"on, a frame every %d refreshes, %.0f %% waited", ri.phaseK, ri.phaseHeld * 100];
    case 2: return @"idle: a frame is not a whole 2 or more refreshes";
    case 3: return @"idle: full screen on a variable refresh screen, nothing to line up with";
    case 4: return @"idle: every screen refresh lines up already";
    case 5: return @"idle: nothing on the glass yet";
    }
    return @"idle";
}
// the display line's tail (a long info line goes on over the next lines): full screen on a screen whose variable range holds the source, and match display refresh is
// not automatic (every screen refresh keeps the screen's rate on purpose: nothing said)
static NSString *refreshNote() {
    if (!display::couldVary() || display::variable() || (gSet.rate == 2 && rateRuns())) return @"";
    return gSet.refresh == 2 ? display::noMatch() ? @". match display refresh source rate: no mode at the source rate here, meyra leaves the mode alone and times frames as for a fixed rate"
                                                  : @". variable refresh not used: match display refresh source rate sets a fixed mode"
         : gSet.refresh == 0 ? @". match display refresh off: meyra leaves the mode alone and times frames as for a fixed rate" : @"";
}
// genFit acting without a generate at size: ", at 1920×1080 (fitted)", else ""
static NSString *fitAt() {
    int w, h;
    return renderer::genFitNow() == 1 && renderer::genSizeNow(w, h) ? [NSString stringWithFormat:@", at %d×%d (fitted)", w, h] : @"";
}
// genMulti in a few words: "" while it acts, else why not (the overlay row, the menu title, the status line)
static NSString *multiWhy() {
    if (!gSet.genMulti) return @"off";
    if (!rateRuns()) return @"idle: needs an output rate";
    if (gSet.rateBlend || framegen::model()) return @"idle: apple's generator only";
    if (*framegen::multiNote()) return [@"refused here, " stringByAppendingString:@(framegen::multiNote())];
    if (framegen::multiActs()) return @"";
    int w, h, fw, fh, up, sw, sh;
    renderer::lastSize(w, h, fw, fh, up);
    if ((renderer::genSizeNow(sw, sh) ? (long)sw * sh : (long)w * h) <= framegen::kMultiPx) return @"idle";
    // can generate at get this source to 1536x864 at all? 4k is more than one shrink away, a shape far from 16:9 has
    // none of its sizes, and a size under the limit other than 1080p has no generate at. where a refusal lowered the
    // limit, the largest of its sizes still under it (1280x720), and the fitted size itself may be small enough. the
    // gate as the renderer asks it, the size check stood in for (sizeOk is the render thread's): it does not decide
    // the generate at part
    auto any = [](int, int) { return true; };
    fit::Limit l = framegen::limit();
    int st = 3;
    while (st && !fit::within(kGenSmallW[st], kGenSmallH[st], l)) st--;
    NSString *at = [NSString stringWithFormat:@"%d×%d", kGenSmallW[st], kGenSmallH[st]];
    if (st && fit::gate(true, 0, st, gSet.genFit, w, h, l, any).sm) return [NSString stringWithFormat:@"idle: needs generate at %@ or smaller", at];
    if (!gSet.genFit) {
        fit::Gen f = fit::gate(true, 0, st, true, w, h, l, any);
        if (f.sm) return [NSString stringWithFormat:@"idle: needs fit larger sources and generate at %@ or smaller", at];
        if (f.how == 1 && (long)f.w * f.h <= framegen::kMultiPx) return @"idle: needs fit larger sources";
    }
    return st ? [NSString stringWithFormat:@"idle: this source is over %@ and generate at cannot make it smaller", at] : @"idle: generate at cannot make this source small enough";
}
// genMulti acting: what it gets done now (the drop rule leaves out what has no time before the next pair)
static NSString *multiDoing() {
    int s = framegen::multiNow();
    return s == 2 ? @"on, middle only now: no time for the quarters" : s == 1 ? @"on, some quarters left out now: no time for all" : @"on, apple's makes 1/4, 1/2, 3/4";
}
// which generator makes only the middle of a gap (any rate): one place for every generator that does, so a later one
// says it here too (a line of its own; until then "this generator"). apple's with every in-between on: why it is idle
static NSString *onlyMiddle(int gm) {
    if (gm == 0 && gSet.genMulti) return [NSString stringWithFormat:@"apple's makes only the middle (every in-between: %@)", multiWhy()];
    if (gm <= 2) return @"apple's and the second generator make only the middle";
    if (gm == 4) return @"the metalfx generator makes only the middle";
    return @"this generator makes only the middle";
}
// even out late frames acting with a generator that makes only the middle: its slots sit anywhere in the gap, so most
// of them show a real frame. nil: blend, block matching, or apple's making every in-between
static NSString *evenMiddle() {
    int gm = framegen::model();
    if (gSet.rateBlend || gm == 3 || (gm == 0 && gSet.genMulti && framegen::multiActs())) return nil;
    return [onlyMiddle(gm) stringByAppendingString:@", so most slots show a real frame: apple's generator makes every in-between frame at 1536×864 or smaller, or block matching, or blend"];
}
// audio > ride out sound stalls (audioCushion): the step and its sound delay
static NSString *soundCushionName() {
    int c = gSet.audioCushion;
    if (c == audioout::kCushionAuto) return audio::running() && audio::autoDepth() >= 0 ? [NSString stringWithFormat:@"automatic (now +%.0f ms)", audio::autoDepth() * 1000] : @"automatic";
    return c >= 1 && c <= 3 ? [NSString stringWithFormat:@"%@ (+%.0f ms)", c == 1 ? @"small" : c == 2 ? @"medium" : @"large", audioout::cushion(c) * 1000] : @"off"; }
static const char *aheadFieldName() { return gSet.aheadField == 1 ? "smoothed" : gSet.aheadField == 2 ? "smoothed where sure" : "as found"; } // guess ahead
static NSString *cushionName() { int c = gSet.rateCushion; return c == 1 ? @"one tick (+17 ms)" : c == 2 ? @"two ticks (+33 ms)" : c == 3 ? @"three ticks (+50 ms)" : @"off"; }
static NSString *rateText() {
    int r = gSet.rate;
    double n = r == 3 ? (gSet.rateNum > 0 ? gSet.rateNum.load() : 60) : fmin(8, fmax(2, round(gSet.rateNum)));
    switch (r) {
    case 1: return @"every signal tick";
    case 2: return @"every screen refresh";
    case 3: return [NSString stringWithFormat:@"fixed %.0f fps", n];
    case 4: return [NSString stringWithFormat:@"times %.0f", n];
    case 5: return [NSString stringWithFormat:@"times %.0f following the gap", n];
    case 6: return @"source rate";
    default: return @"off";
    }
}
struct Preset { const char *name, *what; NSDictionary *set; NSArray<NSString *> *nets; };
static const std::vector<Preset> &presets() {
    static const std::vector<Preset> p = {
        {"standard", "a net trained on gta vi on real frames, metalfx with supersample, medium sharpening, the middle look, apple's frame generation on the tick with the soft still rule and hud lock. no dither removal",
            @{@"deband": @NO, @"enhanceReal": @YES, @"superSample": @YES, @"look": @2, @"genStill": @1, @"hudLock": @YES}, @[@"look 6x16 perc", @"look 6x16", @"look 8x24"]},
        {"untouched", "plain passthrough: the frames as they came, nothing processed, nothing generated", @{@"passthrough": @YES}, nil},
        {"fastest", "no generated frames, light sharpening: the least delay, for when reaction time matters", @{@"frameGen": @NO, @"sharpen": @0.3}, nil},
        {"smooth", "frame generation with the soft still rule, hud lock and the better cut test: steadier huds", @{@"genStill": @1, @"hudLock": @YES, @"cutTest": @YES}, nil},
        {"smooth, less delay", "the same on the early schedule: frames a few ms sooner, motion a little less even", @{@"early": @YES, @"genStill": @1, @"hudLock": @YES, @"cutTest": @YES}, nil},
        {"second generator", "the second frame generator at 480 lines (needs its files, downloaded on request): sharper generated frames, keeps thin things in pans", @{@"genModel": @1, @"genStill": @1, @"hudLock": @YES, @"cutTest": @YES}, nil},
        {"second generator, less delay", "the second generator on the early schedule: frames a few ms sooner, motion a little less even (needs its files, downloaded on request)", @{@"genModel": @1, @"early": @YES, @"genStill": @1, @"hudLock": @YES, @"cutTest": @YES}, nil},
        {"GTA6 clean", "a net trained on gta vi on real frames against grain and jagged edges, light sharpening, steadier huds", @{@"enhanceReal": @YES, @"sharpen": @0.3, @"genStill": @1, @"hudLock": @YES, @"cutTest": @YES},
            @[@"teach general 6x16", @"detail pix 6x16", @"fsrcnnx"]},
        {"GTA6 clean, second generator", "the net trained on gta vi on real frames with the second generator on the early schedule: the cleanest picture of the generating presets (needs its files, downloaded on request)",
            @{@"enhanceReal": @YES, @"sharpen": @0.3, @"genModel": @1, @"early": @YES, @"genStill": @1, @"hudLock": @YES, @"cutTest": @YES}, @[@"teach general 6x16", @"detail pix 6x16", @"fsrcnnx"]},
        {"GTA6 everything", "the net trained on gta vi and most experiments at once, on the tick",
            @{@"genStill": @3, @"hudLock": @YES, @"cutTest": @YES, @"repeatTol": @YES, @"ptsTime": @YES, @"enhanceReal": @YES, @"enhanceHold": @YES, @"superSample": @YES, @"sharpen": @0.3},
            @[@"teach general 6x16", @"detail gan 6x16", @"fsrcnnx"]},
    };
    return p;
}

// game mode: macos turns it on for a full screen app whose Info.plist says it is a game and supports it (the build's
// does, so it is on unless switched off). off is macos' own per-app switch, the one the game mode item in the menu bar
// sets: a per-user flag in launch services, the bundle is not touched (update.mm). 0.5.0 and older took the keys out
// of the installed app's Info.plist instead: that broke the signature, and macos then refused the camera without asking.
// the flag belongs to the app at its path. "gameModeOff" keeps the choice for a moved or new copy, "gameModePath" is
// where the flag was last seen. "gameMode" was 0.5.0's and its plist edit runs when it is off: it goes, so an old
// copy that is gone back to leaves its plist alone
static NSURL *appURL() { return NSBundle.mainBundle.bundleURL; }
static bool gameModeOn() {
    int f = update::gameModeOff(appURL());
    return f < 0 ? ![NSUserDefaults.standardUserDefaults boolForKey:@"gameModeOff"] : f == 0;
}
static bool setGameMode(bool on) {
    if (!update::setGameModeOff(appURL(), !on)) return false;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setBool:!on forKey:@"gameModeOff"];
    [d setObject:appURL().path forKey:@"gameModePath"];
    logLine("game mode: %s for this app (macos' per-app switch)", on ? "allowed" : "off");
    return true;
}
static void gameModeAtLaunch() {
    NSURL *app = appURL();
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    // a plist edited by an older meyra: the signed bytes back if it kept them for this build, else the camera message
    // says what to do (permissionText)
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:[app URLByAppendingPathComponent:@"Contents/Info.plist"]];
    if (info && !info[@"LSSupportsGameMode"] && !update::verifies(app) && update::restoreSignedPlist(app)) {
        [NSFileManager.defaultManager setAttributes:@{NSFileModificationDate: NSDate.date} ofItemAtPath:app.path error:nil];
        LSRegisterURL((__bridge CFURLRef)app, true); // launch services reads a bundle again only when its date changes
        logLine("game mode: the Info.plist an older version edited is the signed one again");
    }
    NSDictionary *saved = [d persistentDomainForName:NSBundle.mainBundle.bundleIdentifier];
    if (saved[@"gameMode"] && !saved[@"gameModeOff"]) [d setBool:![saved[@"gameMode"] boolValue] forKey:@"gameModeOff"];
    [d removeObjectForKey:@"gameMode"];
    int f = update::gameModeOff(app);
    if (f < 0) return;
    // here before: the flag is the truth, also when it was switched in macos' menu. elsewhere: only off is carried
    // over, on is the default anyway and must not undo an off made in macos
    if ([[d stringForKey:@"gameModePath"] isEqual:app.path]) [d setBool:f == 1 forKey:@"gameModeOff"];
    else if ([d boolForKey:@"gameModeOff"] && f == 0) setGameMode(false);
    else {
        if (f == 1) [d setBool:YES forKey:@"gameModeOff"];
        [d setObject:app.path forKey:@"gameModePath"];
    }
}

// camera refused while the bundle does not verify: the switch in system settings cannot help, a fresh copy does
static NSString *permissionText(const std::string &err) {
    NSString *m = @(err.c_str());
    if ([m rangeOfString:@"Privacy & Security > Camera"].location == NSNotFound) return m;
    static int ok = -1;
    if (ok < 0) ok = update::verifies(appURL());
    if (ok) return m;
    return [NSString stringWithFormat:@"macOS refuses Meyra the camera without asking: this copy of Meyra was changed after it was signed "
            @"(Meyra 0.5.0 and older did that when Game Mode was turned off). The switch in System Settings does not help.\n"
            @"Replace this copy with a fresh download from Meyra's releases page, open it and allow camera access. "
            @"If no question comes, run tccutil reset Camera %@ in Terminal and open Meyra again.", NSBundle.mainBundle.bundleIdentifier];
}

// the enhance net chosen, where it sits, and why it is not running when it is not
// the net list moves when files are added, so the choice is kept by name beside the number
static void saveNetName() {
    int n = gSet.enhance;
    [NSUserDefaults.standardUserDefaults setObject:n > 0 && n <= nets::count() ? @(nets::name(n)) : @"" forKey:@"enhanceNet"];
}
static void restoreNet() {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if ([d volatileDomainForName:NSArgumentDomain][@"enhance"]) return; // a test run names its net by number
    for (auto &kv : gArgs.set) if (kv.first == "enhance") { saveNetName(); return; } // --set enhance=N: that number, and its name from now on
    NSString *name = [d stringForKey:@"enhanceNet"];
    if (!name.length) return; // saved before names were kept: the number as it is
    for (int i = 1; i <= nets::count(); i++) if ([name isEqual:@(nets::name(i))]) { gSet.enhance = i; settingsSave("enhance"); return; }
    gSet.enhance = 0; // its file is gone
}
static NSString *enhanceText() {
    int n = gSet.enhance;
    if (!n || n > nets::count()) return @"off";
    static NSString *const kAt[] = {@"after dither removal", @"before dither removal", @"after the upscaler"};
    NSString *t = [NSString stringWithFormat:@"%@, %@, %@ to smaller windows", @(nets::name(n)), kAt[gSet.enhanceAt % 3], gSet.enhanceDown ? @"lanczos" : @"area"];
    if (gSet.passthrough) return [t stringByAppendingString:@" (off in passthrough)"];
    return *nets::status(n) ? [t stringByAppendingFormat:@" (%@)", @(nets::status(n))] : t;
}

// which upscaler ran this second, and why it is not the chosen one when it is not
static NSString *upscalerText(int up, const renderer::Stats &s, const superres::Stats &r) {
    if (int n = renderer::enhanceRan()) { // the net made the larger picture, or (placed after the upscaler) worked on the upscaler's
        NSString *t = [NSString stringWithFormat:@"enhance %@", @(nets::name(n))];
        return up == 1 ? [@"MetalFX + " stringByAppendingString:t] : up == 3 ? [@"edge-aware FSR 1 + " stringByAppendingString:t] : up == 4 ? [@"edge-aware SGSR 1 + " stringByAppendingString:t] : up == 5 ? [@"hashed filters + " stringByAppendingString:t] : t;
    }
    NSString *t = s.sr ? [NSString stringWithFormat:@"Apple SR %.1f avg %.1f max ms", r.n ? r.sumMs / r.n : 0, r.maxMs] : up == 1 ? @"MetalFX" : up == 3 ? @"edge-aware FSR 1" : up == 4 ? @"edge-aware SGSR 1" : up == 5 ? @"hashed filters" : @"plain";
    if (srYields()) t = [t stringByAppendingString:rateRuns() && gSet.srWithGen ? @" (Apple SR waits while made frames go up)" : @" (Apple SR waits while frame generation is on)"];
    else if (s.srLate) t = [t stringByAppendingFormat:@", %d frames by MetalFX (late)", s.srLate];
    else if (effUpscale() == 2 && !s.sr && *superres::status()) t = [t stringByAppendingFormat:@" (Apple SR %s)", superres::status()];
    return t;
}

// one table for the overlay's hint line and the menus' tooltips: what a command is called and what it does.
// key: the command as the menus carry it, a row with its value before the one without ("genstill:1", "genstill");
// "@" and the selector for items appkit runs itself; "#" and the title for a submenu; "-" for lines that only tell
struct Tip { const char *key, *name, *what; };
static const Tip kTips[] = {
    {"fullscreen", "full screen", "the picture fills the screen, esc leaves it. a screen with variable refresh then shows each frame as it comes, with much less delay, while match display refresh is on automatic (source rate sets a fixed mode). with an output rate, the one variable refresh screen tried did not follow it: a fixed 60 hz mode was smoother"},
    {"@toggleFullScreen:", 0, "the picture fills the screen, esc leaves it. a screen with variable refresh then shows each frame as it comes, with much less delay, while match display refresh is on automatic (source rate sets a fixed mode). with an output rate, the one variable refresh screen tried did not follow it: a fixed 60 hz mode was smoother"},
    {"overlay", "status overlay", "source, frame rate, delay, the order things run in, and most switches with their key and what they are set to"},
    {"framegen", "frame generation", "makes a frame between every two real ones when the source repeats frames (a 30 fps game in a 60 hz signal). 60 fps content is shown as it is. one cpu core stays busy"},
    {"schedule:1", 0, "generated and real frames go up a few ms sooner (about 3)"},
    {"schedule:0", 0, "frames go up on the capture tick: the steadiest motion"},
    {"genahead", "guess ahead, no wait", "each real frame goes up the moment it comes, and until the next one guesses at where things are going, made from the last two real frames: one on the tick after for a 30 fps game, one between ticks for a 60 fps game on a 120 hz screen. nothing waits for the next real frame, so the delay is about that of frame generation off. a guess is wrong for a moment when motion stops, starts or turns, and torn at the edges of things that move off ground they covered. made by block matching whatever generator is picked; idle with an output rate on. for this session (experimental)"},
    {"aheadholes:0", 0, "guess ahead's holes (ground just uncovered, where nothing came from): what is next to them, stretched. torn edges on moving limbs (experimental)"},
    {"aheadholes:1", 0, "guess ahead's holes: the real frame's own pixel there. the thing that moved away stays behind as a second copy (experimental)"},
    {"aheadholes:2", 0, "guess ahead's holes: half of each. the fewest fragments, a faint double edge (experimental)"},
    {"aheadbrake:0", 0, "guess ahead goes the whole step whatever the camera does: the most even motion, a camera that slows down runs past by a little (experimental)"},
    {"aheadbrake:1", 0, "guess ahead goes shorter while the camera slows or turns: by as much as it slowed over the last real frame, not at all when it turned round (experimental)"},
    {"aheadbrake:2", 0, "the same twice over: nearest to the real picture while the camera slows or turns, less even everywhere else (experimental)"},
    {"aheadfield:0", 0, "the motion guess ahead goes by, as block matching found it: a vector for every pixel. sharp borders, but they flip from pixel to pixel and pair to pair, and edges and fine texture flicker (experimental)"},
    {"aheadfield:1", 0, "guess ahead goes by one smooth, bent surface of motion: edges bend instead of crumbling, the least flicker. small and thin things go along with what is around them. it finds no holes, so the picks for those do nothing (experimental)"},
    {"aheadfield:2", 0, "guess ahead goes by the smooth motion only where it is within 4 pixels of what was found there: less changes, less is gained (experimental)"},
    {"aheadstep:100", 0, "guess ahead goes its whole step: the most even motion (experimental)"},
    {"aheadstep:85", 0, "guess ahead goes 85 % of its step: less wrong where it is wrong, the motion a little less even (experimental)"},
    {"aheadstep:70", 0, "guess ahead goes 70 % of its step: less flicker still, the motion clearly less even (experimental)"},
    {"aheadkeep", "guess ahead: keep the guess through a dropped frame", "when a game frame comes late or not at all, the last guess stays up for one more game frame instead of the real frame showing again: no step back in the middle of motion, but where motion really stopped the wrong guess stands that much longer. on unless turned off (experimental)"},
    {"aheadaccel", "guess ahead: change of motion", "the guess goes on with the change of motion since the pair before, not only the motion (experimental)"},
    {"aheadturn", "guess ahead: real frame where motion changes", "when much of what moves changed its motion over the last pair (a stop, a start, a turn), the real frame shows again instead of a guess: no overshoot, a step at the game's rate there instead (experimental)"},
    {"schedule", "frame schedule", "when generated and real frames go up: early, or on the tick"},
    {"genmodel:0", 0, "generated frames come from apple's interpolator, on the neural engine: about 11 ms a frame whatever the gpu is doing. a little soft"},
    {"genmodel:1", 0, "generated frames come from a small flow net on the gpu, working at 480 lines: sharper, holds up on fast pans, small still things can double. shares the gpu with everything else. needs its files in application support, meyra/flyhighfg (experimental)"},
    {"genmodel:2", 0, "the same net working at 720 lines: finer on slow motion, loses fast pans. needs its files in application support, meyra/flyhighfg (experimental)"},
    {"genmodel:3", 0, "generated frames come from block matching on the gpu, no net and no files. quicker than apple's, searches pans up to about 160 px a frame, edges of moving things can tear (experimental)"},
    {"genmodel:4", 0, "generated frames come from apple's metalfx interpolator on the gpu, led by motion the media engine measures between the two real frames. as close to the real frames as apple's on test clips, worse on fades, at about 8 ms a frame at 1080p. a change of scene or a very fast turn usually shows the real frame instead. macos 26 (experimental)"},
    {"genmodel", "frame generator", "which generator makes the frames in between: apple's, a second one that is not part of meyra and runs from files you download or install yourself, block matching, which needs no files, or apple's metalfx with motion vectors"},
    {"#Frame Generator", 0, "which generator makes the frames in between: apple's, a second one that is not part of meyra and runs from files you download or install yourself, block matching, which needs no files, or apple's metalfx with motion vectors"},
    {"genshift", "shift first", "block matching: the shift of the whole picture is searched first and used as the start, for pans faster than about 160 px a frame (experimental)"},
    {"genshiftfade", "shift through fades", "block matching, with shift first: the shifts are compared with the brightness difference of the two frames taken out, so a fast fade or a flash no longer sends the whole picture sliding by a far, wrong shift (experimental)"},
    {"gensmallfast", "small fast things", "block matching: small things that move fast (a character, a ball) are followed into the made frames instead of left behind or smeared, where the search used to lose them. the search takes 2.0 to 2.6 ms a pair with it (experimental)"},
    {"genoutline", "keep the followed character whole", "block matching: a still or slowly moving thing in front of moving scenery (the character the camera follows) keeps its outline, ground that only one of the two frames shows is filled from around it, and the picture's border is left alone. about 0.3 ms more a pair (experimental)"},
    {"genhuderase", "keep still things out of the search", "block matching: what has stood still for about a second (the hud, the minimap, a logo) and the hud areas you marked are taken out of both frames before the motion is searched, filled in from around, and put back after the frame is made. the scenery passing behind a hud no longer sticks to it or smears its edges. a thing that moves is never taken out. about 0.8 ms more a pair (experimental)"},
    {"gensharp", "made frames as sharp as real ones", "block matching: the fine detail the shift loses is given back, held inside what is around each pixel so nothing rings. a slightly wrong match gets sharper too. a made frame takes 0.2 to 0.5 ms more, the more moves the less (experimental)"},
    {"gencutguard", "real frame across a cut", "block matching, output rate: when most of the picture fits no motion (a cut, a camera whip), the slots show the nearer real frame instead of a made one torn between two pictures, until most fits again (experimental)"},
    {"gensides", "one side, steady", "block matching: where something covers or uncovers what is behind it, the side to show is chosen once for the pair and smoothed, so it does not turn into noise the way \"one side where frames disagree\" can. the search takes 0.4 to 0.5 ms longer a pair (experimental)"},
    {"genfallback", "soft where the match is bad", "block matching with an output rate: where the frame before and the one after still disagree after both are moved into place, the made frame is a cross-fade of the two there. soft instead of torn edges around moving things. a made frame takes 0.4 to 0.7 ms, the less moves the quicker (experimental)"},
    {"gendoubt", "one side where frames disagree", "block matching: where the frame before and the one after disagree about what moves where, the side that fits its surroundings is taken instead of a double image (experimental)"},
    {"gensmall:0", 0, "apple's interpolator gets the frames at full size: about 11 ms a frame, the sharpest generated frames"},
    {"gensmall:3", 0, "apple's interpolator gets a copy at 1536x864 and the result is scaled back up: about 7 ms instead of 11 a frame, a little softer. 1080p sources, and 1440p with fit larger sources"},
    {"gensmall:2", 0, "apple's interpolator gets a copy at 1344x768 and the result is scaled back up: about 6 ms instead of 11 a frame, softer. 1080p sources, and 1440p with fit larger sources"},
    {"gensmall:1", 0, "apple's interpolator gets a copy at 1280x720, its fast size, and the result is scaled back up: about 4 ms instead of 11 a frame, the softest generated frames. 1080p sources, and 1440p with fit larger sources. also the metalfx generator: about 4 ms instead of 8, much softer, 1080p sources only"},
    {"gensmall", "generate at", "the size apple's interpolator works at. smaller is quicker and softer, real frames are not touched. 1080p sources, and 1440p with fit larger sources. the metalfx generator takes full size or 1280x720 only, 1280x720 on 1080p sources only"},
    {"genfit", "fit larger sources", "a source larger than apple's interpolator takes (1440p, 4k; macos 27 tells the limit, an m4 max says 1920 a side and 1920x1080 in pixels; macos 26 has no query and the same is assumed, and a smaller one it names when it refuses a size is taken from that: an m1 pro on macos 26 takes 1280x720 in pixels, so 1080p is fitted there too) gets a copy shrunk to fit, and the made frame is enlarged back. real frames are not touched. off: such a source makes no frames. at 1440p generate at's sizes work too, at 4k the fitted size is the only one"},
    {"gendetail", "detail from the real frames", "with generate at 1280x720 only: the made frame is enlarged and the fine detail of the two real frames is moved into it along motion vectors from the media engine, where the two real frames agree along them. on calmer pictures ahead of 1536x864, on fast camera turns about level with it, softer than full size. still areas can shimmer more than without it. about 0.7 ms more a frame than 1280x720 alone, the slowest about 1 ms more. 1080p sources only, macos 26, idle while the noise filter is on (experimental). option + t turns it on and off, on also sets 1280x720"},
    {"gentrust", "only vectors that come back", "with detail from the real frames: a second vector field the other way, and a side whose vector does not come back gives no detail. measured on test clips: no gain, a hair worse. for looking at by eye (experimental)"},
    {"#Generate At", 0, "the size apple's interpolator works at. smaller is quicker and softer, real frames are not touched. 1080p sources, and 1440p with fit larger sources"},
    {"gendeadline:0", 0, "early schedule: a generated frame is waited for as long as the slowest recent one took, and never less than 12 ms (6 while bring back detail acts). few late frames, more delay than a quick generator needs"},
    {"gendeadline:1", 0, "early schedule: a generated frame is waited for as long as 95 in 100 of the last 120 took, plus 2 ms. less delay with a quick generator, the slow few come too late"},
    {"gendeadline", "generated frame deadline", "early schedule: how long a generated frame is waited for before the picture goes on without it"},
    {"#Generated Frame Deadline", 0, "early schedule: how long a generated frame is waited for before the picture goes on without it"},
    {"rate:0", 0, "off: the frame schedule makes one frame between every two real ones, and only when the source repeats every frame"},
    {"rate:1", 0, "a frame for every tick of the signal: with block matching or blend every gap between two real frames is filled at the signal's rate, also when the game dips below 30 or runs unlocked (apple's and the second generator fill the middle only, apple's every in-between with that switch on). needs a screen at the signal's rate or variable (experimental)"},
    {"rate:2", 0, "a frame for every refresh of the screen, at the screen's own rate (100, 120, 144 hz): with block matching or blend most of what you see is made, not real. the display is left at its rate, match display refresh stays out of it. on a screen a little off the source (60.00 hz for 59.94) nearly every frame is made, at a phase that rolls through the gap every 16 s, and the delay is about a refresh more (experimental)"},
    {"rate:3:30", 0, "30 frames a second at even times, whatever the source sends. needs a screen at a multiple of it or variable (experimental)"},
    {"rate:3:50", 0, "50 frames a second at even times, whatever the source sends. needs a screen at a multiple of it or variable (experimental)"},
    {"rate:3:60", 0, "60 frames a second at even times, whatever the source sends: with block matching or blend 25 or 40 fps filled to 60. needs a screen at a multiple of it or variable (experimental)"},
    {"rate:4:2", 0, "twice the source's frames: one made in the middle of every gap, however long. needs a screen at least that fast: a slower one gets fewer, or only the real frames (60 fps content on a 60 hz screen) (experimental)"},
    {"rate:4:3", 0, "three times the source's frames: with block matching or blend two made in every gap, evenly spaced (apple's with every in-between: at 1/4 and 3/4). needs a screen at least that fast: a slower one gets fewer, or only the real frames (60 fps content on a 60 hz screen) (experimental)"},
    {"rate:4:4", 0, "four times the source's frames: with block matching or blend three made in every gap, evenly spaced (apple's too with every in-between). needs a screen at least that fast: a slower one gets fewer, or only the real frames (60 fps content on a 60 hz screen) (experimental)"},
    {"rate:5:2", 0, "twice the usual frame rate, and with block matching or blend as many made in a longer gap as fit it (apple's with every in-between: up to three, at the quarters): meant to keep the output steady when the game dips. needs a screen at least that fast: a slower one gets fewer, or only the real frames (experimental)"},
    {"rate:6", 0, "the source's own frames at their own times, nothing made in between: each a fixed delay after it came, as even as the source sends them. needs frame generation on (experimental)"},
    {"rate", "output rate", "how many frames a second go to the screen and when. the frames in between are made at any point between two real ones: block matching makes any, apple's and the second generator only the middle (apple's 1/4, 1/2 and 3/4 with every in-between on), the rest then show the nearer real frame. once made frames are more than one in ten, the enhance net after generation, apple super resolution and stabilise step aside until they are under one in twenty-five for 3 s (a made frame alone goes up without the net), the frame schedule switches (schedule, deadline, late frames) decide nothing, and the capture clock times the frames whatever its switch says (experimental)"},
    {"#Output Rate", 0, "how many frames a second go to the screen and when. the frames in between are made at any point between two real ones: block matching makes any, apple's and the second generator only the middle (apple's 1/4, 1/2 and 3/4 with every in-between on), the rest then show the nearer real frame. once made frames are more than one in ten, the enhance net after generation, apple super resolution and stabilise step aside until they are under one in twenty-five for 3 s (a made frame alone goes up without the net), the frame schedule switches (schedule, deadline, late frames) decide nothing, and the capture clock times the frames whatever its switch says (experimental)"},
    {"ratesnap:0.05", 0, "fewest real frames: a picture goes up as itself only where a slot comes within 5 % of a gap of it, its other slots are made. the evenest motion, a step at most 1.6 ms off its time (30 fps on 100 hz: 10 of the 30 real)"},
    {"ratesnap:0.1", 0, "some real frames, the default: within 10 % of a gap. steps up to 3-4 ms off (30 fps on 100 hz: 20 of 30 real, 25 on 60: 12 of 25)"},
    {"ratesnap:0.15", 0, "more real frames: within 15 % of a gap. steps up to 4-6 ms off (30 fps on 100 hz: all 30, 40 on 100: 30 of 40, 25 on 60: 18 of 25)"},
    {"ratesnap:0.45", 0, "all real frames: every picture goes up as itself at the slot nearest to it. steps up to half a refresh off (5 ms at 100 hz, 8 at 60)"},
    {"ratecushion:0", 0, "off: delay only as the frames need it. a game frame that comes late holds the picture once and the delay rises, then falls back (a short speed-up)"},
    {"ratecushion:1", 0, "one signal tick of delay held on purpose, +17 ms at 60 hz: a game frame that comes a tick late (a 50 ms gap in a 30 fps game) is still in time, the gap is filled with made frames at even steps. no hold, no rise. a frame later than that (the game missed one outright, a 66 ms gap) holds a slot and goes on, the delay stays: no catch-up after it. two ticks cover it"},
    {"ratecushion:2", 0, "two signal ticks held on purpose, +33 ms at 60 hz: a frame the 30 fps game missed (a 66 ms gap, the next one shown twice) is still in time, made frames fill it at even steps. a frame later still (83 or 100 ms) holds a slot or two and goes on, the delay stays: no catch-up after it"},
    {"ratecushion:3", 0, "three signal ticks held on purpose, +50 ms at 60 hz: a 30 fps game that misses two frames in a row (a 100 ms gap) holds one slot, not two, and one that misses one and a half (83 ms) none. for games whose misses come in pairs"},
    {"#Ride Out Dropped Frames", 0, "delay held on purpose so that a game frame that comes one to three ticks late (the game dropped a frame or two) is still in time: no hold and no catch-up, the longer gap is filled with made frames at even steps. the price is that delay all the time: +17 ms a tick at a 60 hz signal, 20 ms at 50 hz (experimental)"},
    {"rateevenlate", "even out late frames", "output rate, with ride out dropped frames: a game frame that comes late is shown one frame's step after the one before, not by when it came. most games at 30 fps move their picture a fixed step a frame, late or not (measured: a 50 ms frame moved as far as a 33 ms one), and by arrival such a frame crawls at two thirds speed for three refreshes, a rattle on near detail while turning. the content then plays a little slower while the game is late, the speed eased over a third of a second, and the delay floats inside the cushion. acts at every signal tick, every screen refresh and fixed fps only, greyed at the others. costs about a tick and a half more delay at the same cushion, and nearly every frame is a made one. wrong for a game that catches up after a late frame (moves by the time passed): that one gets the rattle instead. a missed frame (66 ms and more) and a freeze go by arrival as before. its slots sit anywhere in a gap: apple's generator (unless it makes every in-between), the second generator and the metalfx generator make only the middle, so with them most slots show a real frame; apple's generator makes every in-between frame at 1536×864 or smaller, block matching or blend fill them (experimental)"},
    {"ratecatchup", "catch up after a hiccup", "output rate every screen refresh, or fixed fps with ride out dropped frames: after a hiccup of ours (meyra late with a frame, a short stall; a capture that delivers late is not ours and does not count) the delay can stay a refresh higher than it needs, for good on fixed fps and up to 30 s on every screen refresh. every screen refresh: the hiccup's frame is kept out of what the delay follows, it comes back in seconds. fixed fps: it steps back to the earliest delay that still holds: after two seconds a refresh over it, down over a third of a second, the content that long 5 % slower. at most once in 5 s, only where the most budget of the last minute fits, and twice the wait (up to 5 minutes) each time the delay had to rise again within 30 s. it stands aside while hiccups come in a series (a second within a minute) until two quiet minutes. the delay it keeps may sit up to a tenth of a refresh (1.7 ms at 60 hz) under what ride out asks for, never under the most a frame needed lately. greyed with even out late frames on: the delay floats in the cushion there by design. gains simulated only, not yet checked on a screen (experimental)"},
    {"rateyield", "made frames give way", "a made frame that would push the next game frame to a later refresh is left out: game frames are never shown later because of a made one. it trades made frames for delay. times and times following the gap: a made frame the screen's one a refresh would hold past its due goes. on a game that drops a frame a second about 3 % (times) to 8 % (times following the gap) of the made frames go, the delay to the glass from 61-73 to 53-61 ms (simulated); the wait moves to the screen's queue, one more frame there. output rate off, on the early schedule (not in turns) with a game at 55 fps and up, held a second (off again under about 51): the frame after a dropped one goes up at once without an in-between, 53 to 36 ms (simulated); a game that swings between 45 and 60 gets a refresh's step at each swing down. every screen refresh and fixed fps have one slot a refresh and never push: greyed there (experimental)"},
    {"ratephase", "line up with the screen's refresh", "output rate: where one output frame spans two or more refreshes of the screen (60 fps on a 120 hz screen, fixed 30 on a 60 hz one), a frame about to go up less than 4 ms before a refresh waits until just after it. without it such a frame lands on that refresh or the next by a fraction of a ms, and while the output and the screen drift apart that comes in bursts every few seconds: uneven steps, 300 to 450 a minute, about 40 with it. the cost: a frame that waits goes up a whole refresh later (8 ms at 120 hz). on average about 2 ms more delay; with even out late frames 2 to 7 ms more. where the screen runs locked to the game that is every frame or none, for as long as it stays locked: mostly where frames would flip without it, but also for a frame handed over 3 to 4 ms before the refresh, which would have been fine. idle at one frame a refresh, at 60 on 100 hz, in full screen on a variable refresh screen, and at every screen refresh (it lines up already). simulated only, not yet checked on a screen (experimental)"},
    {"rateenhancemade", "enhance made frames", "output rate: the enhance net keeps running while made frames go up, on every frame that goes up, made or real. without it the net steps aside as soon as more than one frame in ten is made, and with even out late frames nearly every frame is: the picture loses the net's sharpness. the net then runs on twice as many frames or more, a 6x16 net at 1080p costs several ms each; when the gpu cannot keep up (a frame's gpu time past nine tenths of a slot, or made frames coming late) it steps aside for 15 s on all frames and tries again, longer each time. with enhance real frames only, made frames get the net itself here, not the real frame's kept change. a net in the chain before frame generation needs none of this (experimental)"},
    {"ratecushion", "ride out dropped frames", "output rate: delay held on purpose so that a game frame that comes late (the game dropped one) is still in time: no hold and no catch-up, the longer gap is filled with made frames at even steps. the price is that delay all the time: +17 ms a tick at 60 hz, 20 ms at 50 hz (experimental)"},
    {"ratesnap", "real frames", "output rate, where the screen's rate is not a whole multiple of the source's (30 fps on 100 hz, 25 on 60): how many pictures go up as themselves instead of a made frame a little off their time. more real pictures: fewer made ones and their faults, a little less even motion, as a real one is shown up to a few ms from its own time. a whole multiple (30 on 60 or 120) shows them all whatever this says (experimental)"},
    {"genmulti", "every in-between", "output rate, apple's generator: it makes every in-between the slots ask for, not only the middle. 1/4, 1/2 and 3/4 of a gap, each handed on the moment it is out, and a slot shows the nearest of them; a slot within an eighth of a gap of a real frame shows the real one. times 2 and every tick: the middle, as before. times 3: 1/4 and 3/4 instead of the thirds, a twelfth of a gap off (3 ms at 30 fps). times 4, every refresh at 120 hz: on time. every refresh at 100 hz: up to an eighth of a gap off (4 ms at 30 fps), the steps a little uneven. even out late frames: its slots sit anywhere in the gap; without this most of them show a real frame, with it most get a made one, up to an eighth of a gap off. block matching makes each at its own time. use it at generate at 1536×864 (for a 60 fps game 1344×768: at 1536×864 the quarters are hit and miss there): at 1280×720 the made frames are softer, on some scenes no better than the real ones, and 1536×864 is softer than full size too, so it is worth it only where slots fall off the middle (times 3 and 4, every refresh at 100 or 144 hz, even out). all three take about 10 ms at 1280×720 and 20 at 1536×864, against 4 and 7 for the middle alone; the delay rises by up to about 3 ms at 1280×720, 7 at 1536×864, and while more than a few pairs in a hundred get quarters it is held up on every pair, not only on theirs: about 2-3 ms at 1280×720, 5-6 at 1536×864 (a 30 fps game with even out: no change, most of its pairs get quarters anyway). at full size it is idle. a pair gets only the frames that are out before the next one is due, else the middle as before: the overlay says \"middle only now\" then. detail from the real frames idles while it makes quarters. the first calls are checked: one that fails turns it off until frame generation is off for a few seconds, and so do three calls that did not finish in time within 10 s; two calls given up on that were still running 3 s later turn it off until meyra is started again. the overlay says which (experimental)"},
    {"rateblend", "blend in-betweens", "output rate: the frames in between are a cross-fade of the two real frames by time, not generated. no motion to go wrong, softer, little gpu time. works whichever generator is chosen, but needs block matching to start on this mac (experimental)"},
    {"genlatenext", "late generated frames", "a generated frame that is not ready when due is shown when it comes, a refresh later, instead of being left out. only on a screen that refreshes faster than the source sends (100, 120 hz, variable): at 60 hz the next refresh is the real frame's"},
    {"nethalf", "half precision", "the enhance net does the sums of its layers of up to 24 features in half precision: about 1.2 times quicker on 4x8 and 8x24 nets, next to nothing on 6x16 ones, the picture differs by a level or two of 255 at most. nets of 32 features are slower that way and stay as they are"},
    {"presentstats", "log where frames wait", "for a log: two more lines a second say where each frame waited between the present call and the screen (our command buffer late, or done on the gpu in time and held by macos), how the window stands (covered, in front, full screen, its screen's refresh, a scaled mode; other windows over it only when turned on here) and how busy the processor is (time meyra's threads waited for a core, the load). the frame log gets three more columns. on by itself for a run started with --log or -frameLog (-presentStats NO: not). costs about 30 ns a frame and half a ms a second on the main thread, measured outside the app; its effect on frame pacing on a screen is not measured yet"},
    {"gpuawake", "keep the gpu awake", "a tiny job keeps the gpu busy so it does not slow its clock between frames: the enhance net and the second generator then run about one and a half times as quick, unless something else already has the gpu full. it uses more power and makes more heat for as long as meyra is in front with a picture and gpu work runs for every frame: an enhance net, a generator on the gpu (the second one, block matching, metalfx) or bring back detail"},
    {"rtcapture", "capture on time", "on a busy mac (big builds running), the thread that brings each picture and its sound in from a blackmagic device waits its turn for the processor: the picture stutters and the sound breaks up. with this on it is woken on time, the way meyra's own drawing thread is, ahead of every ordinary thread. next to no extra work (measured in a test program, not yet with a card). if the system takes it back (the thread ran too long) or it keeps running past its slot, it gives up, says so in the overlay and the log, and the thread gets its earlier scheduling back (not its earlier priority class: macos does not allow that, the log says at what priority it goes on). only with a blackmagic device's (blackmagic driver) entry; other entries are greyed, unless it is on already: then it stays clickable so it can be turned off. it may change nothing if the delay comes from further up (the device's own software). not yet tried with a card"},
    {"genstill:0", 0, "unmoved pixels in generated frames come from the real frames, only where the two real pixels are the same. safe, does little on game pictures"},
    {"genstill:1", 0, "unmoved pixels in generated frames come from the real frames, small dither differences allowed. steadier huds and backgrounds"},
    {"genstill:2", 0, "compares how much a pixel changed with how much contrast is around it. steadiest backgrounds, can fade a thin line moving over a busy area"},
    {"genstill:3", 0, "by motion against contrast, more forgiving. steadiest of all, can erase thin moving things"},
    {"genstill:4", 0, "for tests: generated frames are shown as guessed, nothing is taken from the real frames"},
    {"genstill", "still areas", "pixels that did not change between two real frames are taken from the real frames in generated ones, so huds and backgrounds do not shimmer. the rules differ in what counts as unchanged"},
    {"passthrough", "plain passthrough", "all processing off, frames shown as they came, repeats included (one is left out when the screen's queue has backed up). the other settings are kept"},
    {"levels:0", 0, "the range is told from the darkest values the source sends"},
    {"levels:1", 0, "the source's black is 16 and its white 235. pick it when blacks look grey"},
    {"levels:2", 0, "the source's black is 0 and its white 255. pick it when shadows look crushed"},
    {"levels", "levels", "which range of values the source sends. if blacks look grey or shadows look crushed, pick it by hand"},
    {"colour:0", 0, "the video standard, what the source says its colours are. on macos 27 shown as a tv shows it: deeper shadows, best in a dim room"},
    {"colour:1", 0, "the computer standard: lighter shadows and mid-tones than bt.709 on macos 27, easier in a bright room"},
    {"colour:2", 0, "no colour management: most saturated, and different on each screen"},
    {"colour", "colour", "how the picture's colours are handed to macos"},
    {"chromareal", "real frames keep the source's colour detail", "while frames are generated, real frames are shown from the source's 4:2:2 colour instead of the 4:2:0 copy the interpolator is given, which has half the colour rows: finer coloured edges and text on real frames. made frames stay 4:2:0, so a fine coloured edge can differ a little between real and made frames. a filtered real frame (noise filter, a chain before the interpolator) stays as it is (experimental)"},
    {"chromaluma", "colour from brightness", "the colour, which the source sends at half the width (and with frame generation at half the height too), is brought to full size guided by the brightness: where colour and brightness change together the colour edge follows the brightness edge, elsewhere the plain blend as before. sharper coloured edges and text, on every frame (experimental)"},
    {"chromaexact", "colour read once", "without frame generation and the noise filter: the source's colour is blended between its samples once, instead of by the graphics chip's own 4:2:2 read and then again. finer coloured edges and text. with colour from brightness on that is used instead: it reads each sample as sent itself (experimental)"},
    {"chromasite:0", 0, "colour samples where the standard puts them, with the left pixel of each pair"},
    {"chromasite:1", 0, "blue-difference shown 1 pixel further left, red-difference 1 pixel further right: where they were measured on recordings from a blackmagic recorder with an xbox. colour edges otherwise sit about 1 pixel off on each side. other numbers: -chromaCb, -chromaCr at launch (a negative one with a space in front, ' -1'). kept per source; idle on an rgb signal (converted here, standard siting), a source that sends 4:2:0 and a replayed clip"},
    {"chromameasure", "measure the colour position", "looks at the source's own frames for ten seconds or more and finds where its two colour channels sit against the brightness, to a tenth of a pixel. play something colourful that moves. while it runs this entry stops it. nothing changes until the result, an entry of its own then, is picked here; not sure changes nothing. needs the source's own 4:2:2: idle on an rgb signal, a source that sends 4:2:0 and frames macos converts (experimental)"},
    {"chromameasure:forget", 0, "takes the measured numbers off this menu. what is set stays set"},
    {"chromasite", "colour position", "where the source's two colour channels really sit against the brightness, each on its own (experimental)"},
    {"deband", "dither removal", "takes out the fine checker or noise pattern games add to hide banding, before upscaling and sharpening turn it into grain"},
    {"denoise", "noise filter", "apple's temporal noise filter on the real frames: averages out what flickers. about 10 ms a frame, hard to see on a clean signal"},
    {"hudlock", "hud lock", "pixels that stood still for over a second are taken from the real frame in generated ones, so a hud stays put (experimental)"},
    {"hudmark", "mark hud area", "the next drag on the picture marks a rectangle that always comes from the real frame in generated ones: a minimap, a health bar, subtitles. up to 8, kept as parts of the picture so they fit any window size. esc cancels"},
    {"hudclear", "hud areas", "forgets every marked rectangle"},
    {"hudshow", "show hud areas", "outlines the marked rectangles on the picture while the status overlay is on, compact or with the switches. with the overlay off the picture is clean"},
    {"cuttest", "cut test", "a closer look at whether two frames are a scene cut, so no frame is generated across one. a flash does not count as a cut (experimental)"},
    {"repeatalt", "repeats by their rhythm", "a 30 fps game whose repeated frames come back too different for the repeat tests (some usb cards): while the steps between frames go small, large, small, large, the small ones are taken as repeats. it ends at the first repeat that changes like a new picture (a dropped frame, most 60 fps content) and nothing is assumed. turn it off for 60 fps games. for this session (experimental)"},
    {"assume30", "assume 30 fps", "for known 30 fps content in a 60 hz capture: use every other input frame for interpolation. disable for 60 fps content (experimental)"},
    {"repeattol", "tolerant repeats", "a repeated frame may differ by a few levels and still count as a repeat. for capture devices with a noisy signal (experimental)"},
    {"ptstime", "capture clock", "frames are timed by the capture device's clock instead of by when they arrived (experimental)"},
    {"repeatroll", "skip after a lasting backlog", "a frame is only skipped to catch up when the screen has been behind for half a second without a break, not at the first late frame (experimental)"},
    {"stabilise", "stabilise", "the frame before, moved along the picture's motion and held to what is around each pixel now, is mixed in a little. meant to steady edges, the effect is small. steps aside while frames are generated (experimental)"},
    {"grain:0", 0, "no grain"},
    {"grain", "grain", "fine grain in the last pass, strongest in dark and mid tones, none in black and white. meant to cover the plastic look of cleaned areas (experimental)"},
    {"sidefill:0", 0, "black bars, as always"},
    {"sidefill:1", 0, "the bars are one flat dark grey instead of black, darker or lighter with the brightness steps below: easier on the eyes than black next to a bright picture. the picture itself is not touched, snapshots and recordings leave the bars out. next to no gpu (experimental)"},
    {"sidefill:2", 0, "the bars glow in the colours of the picture's edge next to them, softer and darker further out, and follow the picture a little late so a flash, even a long one, does not strobe there; a cut reaches them about an eighth of a second later. the picture itself is not touched, snapshots and recordings leave the bars out. the gpu work is done after the frame is handed to the screen, so the frame's own work is only the bars (about 0.02 to 0.04 ms) (experimental)"},
    {"sidefill:3", 0, "the glow, and over it what the picture showed beside its edge a moment ago, carried out into the bar as the picture moves: a pan fills the bar on the side the picture moves away from, darker and fading into the glow. where it is unsure (the side the camera turns towards, cuts, zoom, flat areas, things moving at different depths) it is the glow. marked hud areas and parts that do not move with the picture are kept out. not with the side stretch, not with an output rate: the glow then, and not while the letterbox crop fills the window. the cpu work (about 0.4 ms a new frame, about twice that at 4k) runs after the frame has gone to the screen, so it does not add to the delay (experimental)"},
    {"sidefill", "side bars", "what the window leaves free beside the picture, or above and below it: black, a flat dark grey, or a dim glow from the picture's edge, or the glow with what the picture showed there before (experimental)"},
    {"sidedim", "side bar brightness", "how dark the glow is against the picture's edge. dark keeps it well below the picture, so a screen that dims on bright frames does not darken the game"},
    {"sideblur", "side bar softness", "how fast the glow goes soft away from the picture. softer shows less shape and less movement at the side of the eye"},
    {"sidesmooth", "side bar lag", "how long the glow takes to follow the picture, in ms (30 to 1000, 200 if unset). longer is calmer through flashes, shorter keeps up with cuts"},
    {"letterboxcrop", "letterbox crop", "when the game shows a wide picture with black bands above and below it (a cutscene in 2.39:1), steady for a second, the picture is made larger so the band fills the window. lets go at once when anything shows in the bands, a dark scene does not count. snapshots stay the whole picture; recording while it fills the window keeps only the middle: the outer parts of the wide picture are not in the file. not with a compare view. a little softer than without: the finished picture is scaled once more (experimental)"},
    {"sidestretch:0", 0, "the picture keeps its shape, as always"},
    {"sidestretch:1", 0, "the picture is made wider into a third of the side bars. the middle stays as it is, the stretch grows towards the edges: faces in the middle keep their shape, things at the edges get wider. snapshots stay unstretched; recording while stretched keeps only the middle of the screen: the file holds the bent middle, not the outer parts of the picture. not with a compare view, the letterbox crop wins when it fills the window (experimental)"},
    {"sidestretch:2", 0, "the picture is made wider into two thirds of the side bars. the middle stays as it is, the stretch grows towards the edges: faces in the middle keep their shape, things at the edges get wider. snapshots stay unstretched; recording while stretched keeps only the middle of the screen: the file holds the bent middle, not the outer parts of the picture. not with a compare view, the letterbox crop wins when it fills the window (experimental)"},
    {"sidestretch:3", 0, "the picture is made wider into all of the side bars. the middle stays as it is, the stretch grows towards the edges: faces in the middle keep their shape, things at the edges get wider. snapshots stay unstretched; recording while stretched keeps only the middle of the screen: the file holds the bent middle, not the outer parts of the picture. not with a compare view, the letterbox crop wins when it fills the window (experimental)"},
    {"sidestretch", "side stretch", "when the window is wider than the picture, the picture can grow into the side bars instead of leaving them empty: true in the middle, wider towards the edges. a third, two thirds or all of the bars (experimental)"},
    {"enhancereal", "enhance real frames only", "the enhance net runs on real frames only, generated frames reuse what it added where the picture is still (experimental)"},
    {"enhancehold", "steady enhance", "what the enhance net adds is held steady over time where the picture is still, against flicker (experimental)"},
    {"banding:0", 0, "steps in skies, fog and dark gradients stay as they come"},
    {"banding:1", 0, "steps of one and two levels are smoothed: what an eight bit signal cannot help"},
    {"banding:2", 0, "steps of up to about three levels"},
    {"banding:3", 0, "steps of up to about five levels: old games, films, squeezed video. on steps of one level it does no more than low"},
    {"banding", "banding removal", "smooths flat steps in skies, fog and dark gradients. texture and edges are left as they are, and a game that hides its steps under noise has none to remove. not dither removal, which goes for the noise (experimental)"},
    {"clarity:0", 0, "the contrast as it comes"},
    {"clarity:1", 0, "a little: about 9 % more contrast between things that lie next to each other"},
    {"clarity:2", 0, "about 17 % more"},
    {"clarity:3", 0, "about 27 % more. edges start to show a glow"},
    {"clarity", "clarity", "more contrast between things that lie next to each other, strongest in the mid tones, held back at outlines. brightness only, the picture as a whole gets no brighter or darker (experimental)"},
    {"look:0", 0, "the picture's colours and brightness as they come"},
    {"look:1", 0, "mild: highlights a little lower, colours a little weaker. fitted on gta vi gameplay, day and night"},
    {"look:2", 0, "the middle between mild and strong"},
    {"look:3", 0, "strong: bright parts well down, shadows up. fitted on one dark gta vi cutscene, daylight gets dull"},
    {"look", "look", "a tone curve like the one of the dlss 5 look in gta vi videos. it changes brightness and colour only, no detail (experimental)"},
    {"supersample", "supersample", "the upscaler makes the picture at twice the window's size, then it is shrunk to the window. smoother edges, more gpu work (experimental)"},
    {"srpad", "super resolution padding", "apple super resolution: 16 mirrored pixels are drawn around each tile, because the scaler rings at the outer edge of what it is given"},
    {"srgen", "super resolution with frame generation", "the two take turns, about 9 ms more delay. off: metalfx is used while frame generation is on"},
    {"enhance:0", 0, "no net, the upscaler chosen under upscaling does its work"},
    {"enhance", "enhance", "a small neural net on every frame, at any window size. most make the picture at twice the size and stand in for the upscaler (experimental)"},
    {"enhanceat:0", 0, "the net runs after dither removal: the normal place"},
    {"enhanceat:1", 0, "the net runs before dither removal: there to compare"},
    {"enhanceat:2", 0, "the net runs on the upscaler's picture, at window size: there to compare"},
    {"enhanceat", "enhance runs", "where the enhance net sits among the other steps"},
    {"enhancedown:0", 0, "in a window smaller than twice the source the net's picture is brought down by averaging"},
    {"enhancedown:1", 0, "in a window smaller than twice the source the net's picture is brought down with lanczos, which keeps more of what the net added"},
    {"enhancedown", "enhance to smaller windows", "how the net's larger picture is brought down to the window"},
    {"upscale:0", 0, "bilinear. soft, free, changes nothing else"},
    {"upscale:1", 0, "apple's spatial upscaler. sharpest, but it also sharpens grain and whatever dither is left"},
    {"upscale:2", 0, "apple's super resolution scaler. cleaner than metalfx but softer, and every frame waits about 9 ms for it. metalfx stands in while it starts"},
    {"upscale:3", 0, "cleaner edges than plain, less grain and crunch than metalfx. costs nothing worth measuring"},
    {"upscale:4", 0, "only touches edges and leaves flat areas as plain, so grain stays as it came"},
    {"upscale:5", 0, "a small trained filter per pixel, chosen by the edge under it, makes the picture at twice the size, which is then brought to the window. cannot ring, can look softer than metalfx (experimental)"},
    {"upscale", "upscaling", "how the picture gets from the source's size to the window's. it only runs when the window is larger than the source"},
    {"sharp:0", 0, "no sharpening"},
    {"sharp:0.3", 0, "a little. brightness only, colour is left alone. the one to pick with an enhance net on"},
    {"sharp:0.6", 0, "the usual amount, also with metalfx upscaling. brightness only, colour is left alone, edges get no bright halos"},
    {"sharp:0.9", 0, "a lot. brightness only, edges get no bright halos, grain gets sharper too"},
    {"sharp+", 0, "one step sharper. brightness only, colour is left alone"},
    {"sharp-", 0, "one step softer"},
    {"sharp", "sharpening", "brightness only, colour is left alone, and limited so edges get no bright halos. with an enhance net on, go lower"},
    {"audio", "audio", "the source's sound, held back so it lands with the picture. switching it restarts the source"},
    {"trim-", "audio", "the sound 5 ms earlier, for when lips and voices are off"},
    {"trim+", "audio", "the sound 5 ms later, for when lips and voices are off"},
    {"trim0", "audio", "back to the measured delay, no nudge"},
    {"audiofollow", "follow the picture's delay", "the sound always follows the picture's measured delay, moving halfway to it each second. on: a change of more than 10 ms is taken at once, one short fade instead of a few over several seconds. halfway still: past half a second, a small or repeated jump back within two figures, and with even out, as that picture swings on purpose (experimental)"},
    {"audiocushion:0", 0, "off: the sound plays with the least delay it can, about 15 ms past what the output adds. when a busy mac hands the sound over late, it breaks up for a moment"},
    {"audiocushion:1", 0, "60 ms held in reserve, about 63 ms more sound delay with the output's own call: a stall of the mac up to about 60 ms is ridden out, not heard. on headphones or speakers that wait for the picture anyway (frame generation, wired) this costs little or nothing; where the sound is already behind the picture (bluetooth) it is about 63 ms more behind"},
    {"audiocushion:2", 0, "100 ms held in reserve, about 103 ms more sound delay with the output's own call: a stall of the mac up to about 100 ms is ridden out, not heard. where the sound is already behind the picture (bluetooth) it is about 103 ms more behind"},
    {"audiocushion:3", 0, "150 ms held in reserve, about 153 ms more sound delay with the output's own call: a stall of the mac up to about 150 ms is ridden out, not heard. where the sound is already behind the picture (bluetooth) it is about 153 ms more behind: lips are visibly off"},
    {"audiocushion:4", 0, "as much sound delay as the stalls of the last minutes asked for, 10 to 150 ms and a few ms more. it starts low; a stall after a calm spell is heard once, as a short pause after which the sound goes on where it stopped, at least 10 ms, and the ones after it, no larger, are ridden out. nothing is played twice. five minutes without a stall that large and it falls back slowly. where the sound is already behind the picture (bluetooth) it is about 13 to 33 ms more behind while the mac is calm, up to 150 ms while it stalls"},
    {"audiocushion", "ride out sound stalls", "sound delay held on purpose, so that a busy mac handing the sound over late does not break it up. it is the least delay the sound keeps: where the sound waits for a later picture anyway, that wait is the cushion and nothing is added. earlier / later and follow the picture's delay act as before above it. a stall longer than the cushion fades out and back in once, in step (experimental)"},
    {"audioout", "audio output", "where the sound plays. automatic follows the output chosen in system settings. a chosen device is kept: while it is not connected the default plays, and it plays again when it is back. switching keeps the picture running"},
    {"#Output", 0, "where the sound plays. automatic follows the output chosen in system settings. a chosen device is kept: while it is not connected the default plays, and it plays again when it is back. switching keeps the picture running"},
    {"volume+", "volume", "meyra's own volume one step up (5 %), not the mac's. recordings keep the full level"},
    {"volume-", "volume", "meyra's own volume one step down (5 %), not the mac's. recordings keep the full level"},
    {"audiomute", "mute", "meyra's sound off and on again, the mac's volume is left alone. recordings keep the sound. every start is unmuted"},
    {"refresh:0", 0, "the display's mode is left alone. on a variable refresh screen in full screen meyra times frames as for a fixed rate"},
    {"refresh:1", 0, "the display is only switched when its rate is not a multiple of the source's, and only while meyra runs. a variable refresh screen in full screen is left alone and follows each frame, where the source's rate is inside its range"},
    {"refresh:2", 0, "the display runs at the source's rate while meyra runs: a fixed mode, also on a variable refresh screen in full screen. a screen with no mode at that rate is left alone"},
    {"refresh", "match display refresh", "whether meyra may switch the display's refresh rate to fit the source"},
    {"source", "source", "show this source"},
    {"format", "format", "the signal format asked of the device. choosing one restarts the source"},
    {"layout:", 0, "uncompressed: the picture as the device sends it, the least delay. what meyra always used"},
    {"layout", "layout", "compressed (mjpeg): the device sends jpeg pictures that the mac unpacks, a little more delay. some usb cards only reach their format's full frame rate this way. choosing one restarts the source. "
                         "a repeated frame can come unpacked a little differently: if frame generation says the source sends no repeated frames, turn on tolerant repeats (P). "
                         "if black looks dark grey (darkest about 30), the card packs video levels as full range jpeg: levels cannot undo that, uncompressed or a lower format can (experimental)"},
    {"debugreport", 0, "copies a text about this mac, its screens, the capture devices and their formats, what runs now and the changed settings, to paste into a message to the developer. serial numbers, folders and the owner names it recognises are left out: read it first"},
    {"ain", "audio input", "where the sound is taken from. automatic looks for the card's own sound. a camera (built-in, iphone, camera or webcam in its name) gets none; "
                           "a webcam without such a word can get its microphone: choose none here if it echoes. choosing one restarts the source"},
    {"restart", "source", "stopped and started again, the levels are detected afresh"},
    {"replay", 0, "plays a folder of recorded raw frames (NAME_f000.uyvy, ...) as the source"},
    {"picker", 0, "the capture device, its format and its audio input in one window"},
    {"snapshot", "snapshot", "one processed frame as png in pictures, without the overlay"},
    {"actual", "window", "one picture pixel per screen pixel: the source's own size"},
    {"winsize+", "window size", "steps through 720p, 900p, 1080p, 1440p, 2160p, whatever fits the screen. in full screen: the size the picture is made at"},
    {"winsize-", "window size", "steps back through 2160p, 1440p, 1080p, 900p, 720p, whatever fits the screen. in full screen: the size the picture is made at"},
    {"winsize", "window size", "the picture this many pixels high, the width follows the source's shape"},
    {"keys", 0, "the list of single keys that work while the picture has focus"},
    {"helpfixes", 0, "opens the help on the project page in the browser: tearing, stutter, too slow, too much delay, no picture, sound, each with what to do"},
    {"discord", 0, "opens meyra's discord in the browser: questions, problems, ideas. paste a debug report there"},
    {"updates", 0, "asks github whether there is a newer meyra"},
    {"updatesAtLaunch", "check for updates at launch", "asks once at every start, quiet unless there is something newer"},
    {"revertUpdate", 0, "back to the version that was installed before the last update"},
    {"record", "recording", "what is on screen goes to a .mov in the movies folder (meyra), encoded by the mac's video encoder, with the sound. the picture on screen never waits for it. while the last seconds are kept, this saves them instead"},
    {"reckeep", "keep the last seconds", "the last 30 seconds are held in memory all the time, already encoded, and tab writes them to a file: for what just happened. an amber dot in the corner shows it is on"},
    {"recoverlay", "overlay in recordings", "the status overlay and the hint lines are part of the file. off: the picture only, the mark in the corner is never in it"},
    {"recsize", "recording size", "how high the file is at most. a bigger picture is scaled down on the gpu before it is encoded: smaller files, less work for the encoder. as shown: every pixel the window draws"},
    {"recrate", "recording bitrate", "megabits a second of video. more: a bigger file, less lost in fast motion"},
    {"recfolder", 0, "opens the folder the recordings go to"},
    {"freeze", "freeze the picture", "the newest real frame stays up and every switch but the noise filter still acts on it, to compare without it moving. the sound and the source run on"},
    {"compare:0", "compare view", "off: the finished picture alone"},
    {"compare:1", 0, "cut: the original left, the finished picture right. the original's half keeps the game's own frame rate"},
    {"compare:2", 0, "cut: the original above, the finished picture below"},
    {"compare:3", 0, "cut: a diagonal line, the original left and below it, the finished picture right and above"},
    {"compare:4", 0, "side by side: the same middle half of the picture, the original left, the finished one right"},
    {"compare:5", 0, "one above the other: the same middle half of the picture, the original above, the finished one below"},
    {"compare:6", 0, "the picture in strips, left to right as the chain goes: each strip one stage further on, the last the result"},
    {"compare:7", 0, "the same middle strip of the picture from every stage, side by side: what each stage does to the same thing"},
    {"compare", "compare view", "the original against the finished picture, or every stage of the chain, on the picture"},
    {"keepres", "full screen keeps the window's resolution", "renders at the window's size and stretches that to the screen, instead of rendering at the screen's size. lighter on the gpu"},
    {"power", 0, "off: the capture device is let go and nothing is drawn, generated or played, as if meyra were closed. the window, the settings and what the last seconds kept stay. on: the same source starts again"},
    {"vsync", "vsync", "frames wait for the display. off shows them a few ms sooner and can tear"},
    {"latedrawable", "late screen buffer", "the screen's buffer is asked for after the frame's gpu work is written down, not before: a waiting buffer no longer holds the work up. costs gpu time (about twice the work in one test). measured at 100 hz: no gain in delay; at 60 hz not measured (experimental)"},
    {"drawables", "two screen buffers", "the layer cycles two buffers, not three: one frame less can queue before the screen, can stall when a frame takes long (experimental)"},
    {"gamemode", "game mode", "meyra tells macos it is a game, so full screen gets game mode: more cpu and gpu priority. off is macos' own per-app switch, the same as in the game mode item in the menu bar, the app itself is not changed. it may count only from the next start"},
    {"@orderFrontStandardAboutPanel:", 0, "version and licence"},
    {"@hide:", 0, "hides meyra. macos stops updating a window that is hidden"},
    {"@hideOtherApplications:", 0, "hides every other app"},
    {"@unhideAllApplications:", 0, "brings hidden apps back"},
    {"@quit", 0, "stops the source, gives the display its mode back and quits"},
    {"@performMiniaturize:", 0, "the window goes to the dock. macos stops updating it there"},
    {"@performZoom:", 0, "the window as large as the screen lets it be"},
    {"@arrangeInFront:", 0, "meyra's windows in front of the other apps'"},
    {"#Compare", 0, "the original against the finished picture, or every stage of the chain, on the picture"},
    {"#Presets", 0, "ten sets of switches on the number keys 1 … 9, 0. shift + a number key saves the switches as they are now on that key"},
    {"#Save Current Switches As", 0, "keeps the switches a preset sets, as they are now, under a number key (also: shift + that number key)"},
    {"#Meyra", 0, "the app itself: vsync, screen buffers, game mode, updates"},
    {"#Source", 0, "which device or recording is shown, its format and sound, snapshots"},
    {"#Picture", 0, "what is done to every frame: levels, colour, dither removal, upscaling, enhance, sharpening"},
    {"#Motion", 0, "frame generation and how the display's refresh rate is matched"},
    {"#Audio", 0, "the source's sound and when it plays"},
    {"#Window", 0, "full screen, window size, the status overlay"},
    {"#Help", 0, "the single keys, a debug report, common problems and fixes, discord"},
    {"#Services", 0, "what other apps offer here"},
    {"#Still Areas in Generated Frames", 0, "pixels that did not change between two real frames are taken from the real frames in generated ones, so huds and backgrounds do not shimmer. the rules differ in what counts as unchanged"},
    {"-nodevices", 0, "connect a capture device, or open a replay folder"},
    {"-driver", 0, "this maker's own driver is not installed. usb capture devices need nothing extra"},
    {"@makeKeyAndOrderFront:", 0, "brings this window to the front"},
    {"-", 0, "only a label, nothing to choose"},
};
static const Tip *tipRow(NSString *key) {
    for (auto &t : kTips) if ([key isEqualToString:@(t.key)]) return &t;
    return nullptr;
}
// the row for a command with its value ("genstill:1"), else the one for the command alone
static const Tip *tipFor(NSString *cmd) {
    NSRange colon = [cmd rangeOfString:@":"];
    const Tip *t = tipRow(cmd);
    return t || colon.location == NSNotFound ? t : tipRow([cmd substringToIndex:colon.location]);
}
static NSString *tipText(NSMenuItem *i) {
    NSString *c = [i.representedObject isKindOfClass:NSString.class] ? i.representedObject : nil;
    const Tip *t = nullptr;
    if (i.submenu) {
        t = tipRow([@"#" stringByAppendingString:i.title]);
        // a submenu of one setting's values says what the setting is
        NSString *first = i.submenu.itemArray.firstObject.representedObject;
        if (!t && [first isKindOfClass:NSString.class]) t = tipRow([first componentsSeparatedByString:@":"].firstObject);
    } else if (c) t = tipFor(c);
    else if (i.action) t = tipRow([@"@" stringByAppendingString:NSStringFromSelector(i.action)]);
    else t = tipRow(@"-");
    return t ? @(t->what) : nil;
}
static void setTips(NSMenu *m) {
    for (NSMenuItem *i in m.itemArray) {
        if (i.separatorItem) continue;
        if (!i.toolTip.length) i.toolTip = tipText(i);
        if (i.submenu) setTips(i.submenu);
    }
}

// -muteOutput YES (tests: the sound path runs, the speakers stay quiet) counts on the command line only, so a
// --set or defaults write of it cannot leave the speakers silent behind a ticked play audio
static bool muteOutput() { return [[[NSUserDefaults.standardUserDefaults volatileDomainForName:NSArgumentDomain][@"muteOutput"] description] boolValue]; }

// the I and M keys: every choice the menu has, in turn. I without the second generator's files stops on it once
// (return downloads it there), not twice, and skips metalfx where the menu greys it. M skips apple super resolution
// where the menu greys it
static int nextGenModel(int g, bool missing, bool mfx) {
    static const int kMissing[5] = {1, 3, 3, 4, 0};
    g = ((g % 5) + 5) % 5;
    int n = missing ? kMissing[g] : (g + 1) % 5;
    return n == 4 && !mfx ? 0 : n;
}
// shift + I: one back, the same stops: without the files the second generator once (as 480), no metalfx where greyed
static int prevGenModel(int g, bool missing, bool mfx) {
    static const int kMissing[5] = {4, 0, 1, 1, 3};
    g = ((g % 5) + 5) % 5;
    int n = missing ? kMissing[g] : (g + 4) % 5;
    return n == 4 && !mfx ? 3 : n;
}
// T: full, 864, 768, 720 lines, full. with metalfx only full and 720 act, the key steps between those
static int nextGenSmall(int s, bool mfx) { return mfx ? (s == 1 ? 0 : 1) : (s + 3) % 4; }
// shift + T: 720, 768, 864, full, 720. metalfx: the same two
static int prevGenSmall(int s, bool mfx) { return mfx ? (s == 0 ? 1 : 0) : (s + 1) % 4; }
static int nextUpscale(int u, bool srThere) {
    int n = (((u % 6) + 6) % 6 + 1) % 6;
    return n == 2 && !srThere ? 3 : n;
}
static int prevUpscale(int u, bool srThere) {
    int n = (((u % 6) + 6) % 6 + 5) % 6;
    return n == 2 && !srThere ? 1 : n;
}
// N: off, then each net in turn, one back with shift. slow(i): the still-picture net, too slow to land on by key (the
// menu has it)
static int stepEnhance(int n, int count, bool back, const std::function<bool(int)> &slow) {
    do n = (n + (back ? count : 1)) % (count + 1); while (n && slow(n));
    return n;
}
// H: off, compact, every switch, off (0, 1, 2). shift: the other way
static int stepOverlay(int st, bool back) { return (st + (back ? 2 : 1)) % 3; }
// W in a window: the next height up that fits the screen, after the biggest the smallest. back: the next one down,
// from the smallest the biggest that fits (none fits: the smallest)
static int stepWindowed(const int *sizes, int n, double cur, bool back, const std::function<bool(int)> &fits) {
    int px = sizes[0];
    if (!back) { for (int i = 0; i < n; i++) if (sizes[i] > cur + 1 && fits(sizes[i])) { px = sizes[i]; break; } return px; }
    for (int i = n - 1; i >= 0; i--) if (fits(sizes[i])) { px = sizes[i]; break; }
    for (int i = n - 1; i >= 0; i--) if (sizes[i] < cur - 1 && fits(sizes[i])) { px = sizes[i]; break; }
    return px;
}
// W in full screen: the height the picture is made at, 0 for the screen's own. up: the next size under the screen,
// after the biggest the screen's own, from there the smallest. back: the same the other way
static int stepFull(const int *sizes, int n, double cur, double top, bool keep, bool back) {
    int next = 0;
    if (!back) {
        for (int i = 0; i < n; i++) if (sizes[i] > cur + 1 && sizes[i] < top - 1) { next = sizes[i]; break; }
        if (!next && !keep) next = sizes[0]; // from the screen's own size around to the smallest
        return next;
    }
    for (int i = n - 1; i >= 0; i--) if (sizes[i] < top - 1 && (!keep || sizes[i] < cur - 1)) { next = sizes[i]; break; }
    return next; // none under it: the screen's own
}
// the single keys while the picture has focus. k: the key's character as typed (shift included), what 0.7.0 looked up;
// base: the same key with no modifiers; code: the key code (option + t also by where t is, for a layout that types
// no latin letter there). a cycle key with shift steps one back; option + t is bring back detail; every
// other key as k says (shift + a switch's key does nothing, a layout that types a key's character with shift keeps it).
// nil: not one of these (the caller's other rules, then the menu). pure, --self-test walks it
static NSDictionary<NSString *, NSString *> *keyMap() {
    static NSDictionary *m = @{@"f": @"fullscreen", @"v": @"vsync", @"w": @"winsize+", @"h": @"overlay", @"g": @"framegen", @"e": @"schedule", @"z": @"passthrough", @"r": @"levels+", @"c": @"colour+", @"x": @"keepres",
                               @"b": @"deband", @"m": @"upscale+", @"n": @"enhance+", @"d": @"denoise", @"s": @"genstill+", @"t": @"gensmall", @"i": @"genmodel+", @"l": @"hudlock", @"k": @"cuttest", @"p": @"repeattol", @"j": @"ptstime", @"o": @"enhancereal", @"y": @"enhancehold", @"u": @"supersample", @".": @"look+", @"q": @"hudmark", @"[": @"sharp-", @"]": @"sharp+", @"a": @"audio", @";": @"trim-", @"'": @"trim+"};
    return m;
}
static NSDictionary<NSString *, NSString *> *keyBack() {
    static NSDictionary *m = @{@"w": @"winsize-", @"h": @"overlay-", @"r": @"levels-", @"c": @"colour-", @"m": @"upscale-", @"n": @"enhance-", @"s": @"genstill-", @"t": @"gensmall-", @"i": @"genmodel-", @".": @"look-"};
    return m;
}
static NSString *keyCommand(NSString *k, NSString *base, bool shift, bool option, int code = -1) {
    // 17: t's place, for layouts that type no latin letter there (cjk, cyrillic, greek ...). where a latin letter sits
    // at 17 (colemak g, dvorak y, turkish f o) only the key that types t counts, else option + g would turn detail on
    bool latin = base.length == 1 && [base characterAtIndex:0] < 128 && isalpha([base characterAtIndex:0]);
    if (option) return !shift && ([base isEqual:@"t"] || (code == 17 && !latin)) ? @"gendetail:key" : nil;
    if (shift && base && keyBack()[base]) return keyBack()[base];
    return k ? keyMap()[k] : nil;
}
// the menu items that carry a single key (no command key): taken from the table above, so the two cannot differ
struct MenuKey { const char *cmd, *key; NSEventModifierFlags mods; };
static const MenuKey kMenuKeys[] = {{"vsync", "v", 0}, {"hudmark", "q", 0}, {"winsize+", "w", 0}, {"winsize-", "W", NSEventModifierFlagShift}, {"gendetail", "t", NSEventModifierFlagOption}};
// option + t: why bring back detail cannot go on now, null when it can. w 0: no picture yet, it may still be 1080p
static const char *detailKeyWhy(bool pass, bool usable, const char *note, bool fgThere, int model, int w, int h) {
    return pass ? "does nothing while plain passthrough is on" : !usable ? note : !fgThere ? "frame generation is not on this mac"
         : model ? "apple's generator only (I chooses it)" : w && (w != 1920 || h != 1080) ? "1080p sources only" : nullptr;
}
// on, but nothing to see yet: said after "on"
static const char *detailKeyIdle(bool noise, bool frameGen) { return !frameGen ? ", idle: frame generation off (G)" : noise ? ", idle: noise filter on" : ""; }

// overlay text: a label and its parts, wrapped so that nothing is wider than the picture. the renderer draws the
// overlay at its own size, what does not fit is cut off
static const NSUInteger kLabelW = 9;
static void addLine(NSMutableArray<NSString *> *out, NSString *label, NSArray<NSString *> *parts, NSString *sep, NSUInteger cols) {
    NSString *indent = [@"" stringByPaddingToLength:kLabelW withString:@" " startingAtIndex:0];
    NSString *lead = [sep stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]; // an arrow goes along to the next line
    NSMutableString *cur = [[label stringByPaddingToLength:kLabelW withString:@" " startingAtIndex:0] mutableCopy];
    bool first = true;
    for (NSString *p in parts) {
        if (!p.length) continue;
        if (first) [cur appendString:p];
        else if (cur.length + sep.length + p.length <= cols) [cur appendFormat:@"%@%@", sep, p];
        else {
            [out addObject:cur];
            cur = [indent mutableCopy];
            if (lead.length) [cur appendFormat:@"%@ ", lead];
            [cur appendString:p];
        }
        first = false;
        while (cur.length > cols) { // one part longer than a line: break it at a space
            NSRange sp = [cur rangeOfString:@" " options:NSBackwardsSearch range:NSMakeRange(kLabelW + 3, cols - kLabelW - 2)];
            if (sp.location == NSNotFound) break;
            [out addObject:[cur substringToIndex:sp.location]];
            cur = [[NSString stringWithFormat:@"%@  %@", indent, [cur substringFromIndex:sp.location + 1]] mutableCopy];
        }
    }
    [out addObject:cur];
}

// frame rates as people say them: 59 or 61 counted in a second is 60
static int roundRate(int v) {
    for (int c : {24, 25, 30, 50, 60, 100, 120}) if (abs(v - c) <= 1) return c;
    return v;
}

@implementation MeyraView {
    NSView *_areasView;                  // the outlines, a layer of its own above the picture. hidden when there is nothing to draw
    CAShapeLayer *_areas;
    BOOL _dragging;
    NSPoint _from, _to;
    double _areasUntil;
}
- (instancetype)initWithFrame:(NSRect)r {
    if ((self = [super initWithFrame:r])) {
        self.wantsLayer = YES;
        _message = [NSTextField wrappingLabelWithString:@""];
        _message.textColor = [NSColor colorWithWhite:0.85 alpha:1];
        _message.font = [NSFont systemFontOfSize:15 weight:NSFontWeightRegular];
        _message.alignment = NSTextAlignmentCenter;
        _message.translatesAutoresizingMaskIntoConstraints = NO;
        _message.selectable = NO;
        [self addSubview:_message];
        [NSLayoutConstraint activateConstraints:@[
            [_message.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_message.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_message.widthAnchor constraintLessThanOrEqualToAnchor:self.widthAnchor multiplier:0.8],
        ]];
    }
    return self;
}
- (CALayer *)makeBackingLayer { return renderer::layer(); }
- (BOOL)wantsUpdateLayer { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)isOpaque { return YES; }
static CGSize gWindowed; // the picture's size in the window, what full screen keeps with keepRes. w steps it in full screen
- (void)fit {
    CGFloat s = self.window.backingScaleFactor ?: 1;
    renderer::layer().contentsScale = s;
    // keepRes: full screen goes on drawing at the size the window had, and the layer stretches that to the screen
    // (same shape, black at the sides if the screen is wider). the chain then does in full screen what it did in the window
    CGSize now = CGSizeMake(self.bounds.size.width * s, self.bounds.size.height * s);
    bool full = (self.window.styleMask & NSWindowStyleMaskFullScreen) != 0;
    if (!full) gWindowed = now;
    bool keep = full && gSet.keepRes && gWindowed.width > 0;
    // the drawable keeps the screen's shape and is only made smaller, so that the picture in it is as large as it was
    // in the window. the renderer centres the picture in the drawable, so its ratio holds on any screen (a drawable in
    // the window's shape was stretched to fill an ultrawide one: the layer's gravity does not hold a metal layer back)
    CGSize draw = now;
    if (keep) {
        int w, h, fw, fh, up;
        renderer::lastSize(w, h, fw, fh, up);
        double a = w > 0 && h > 0 ? (double)w / h : 16.0 / 9;
        double was = fmin(gWindowed.width, gWindowed.height * a), is = fmin(now.width, now.height * a); // the picture's width then and now
        double k = fmin(1, was / fmax(1, is));
        draw = CGSizeMake(round(now.width * k), round(now.height * k));
    }
    renderer::layer().contentsGravity = kCAGravityResize;
    renderer::layer().drawableSize = draw;
    renderer::setScale(s);
}
- (void)setFrameSize:(NSSize)z { [super setFrameSize:z]; [self fit]; [self showAreas:0]; }
// the renderer centres the picture in the drawable (fitSize), and the layer stretches the drawable over the view, or
// with keepRes in full screen fits it in with its shape kept. the same two steps here, in points, y up
- (NSRect)pictureRect {
    int w, h, fw0, fh0, up;
    renderer::lastSize(w, h, fw0, fh0, up);
    CAMetalLayer *l = renderer::layer();
    CGSize d = l.drawableSize;
    NSSize b = self.bounds.size;
    if (w <= 0 || h <= 0 || d.width < 2 || d.height < 2 || b.width <= 0 || b.height <= 0) return NSZeroRect;
    size_t dw = (size_t)d.width, dh = (size_t)d.height, fw, fh;
    renderer::fitSize(dw, dh, w, h, fw, fh);
    double x0 = (double)((dw - fw) / 2), y0 = (double)((dh - fh) / 2); // from the drawable's top left
    double sx = b.width / dw, sy = b.height / dh, ox = 0, oy = 0;
    if ([l.contentsGravity isEqual:kCAGravityResizeAspect]) { sx = sy = fmin(sx, sy); ox = (b.width - dw * sx) / 2; oy = (b.height - dh * sy) / 2; }
    int ca[4] = {}, cs[4] = {};
    renderer::cropRects(ca, cs);
    if (ca[2] > 0) { x0 = ca[0]; y0 = ca[1]; fw = (size_t)ca[2]; fh = (size_t)ca[3]; } // letterbox crop: the whole picture, past the view's edges
    return NSMakeRect(ox + x0 * sx, b.height - (oy + (y0 + fh) * sy), fw * sx, fh * sy);
}
// where a picture fraction f (0..1) lands across the stretched picture (0..1): the middle true, the edges pulled out
static double stretchX(double f, float r, float c) {
    double x = 2 * f - 1, m = 1 - c, a = fabs(x), y = a;
    if (a > c) { double t = (a - c) / m; y = c + m * t + (r - 1) * t * t * t; }
    return 0.5 + 0.5 * (x < 0 ? -y : y) / r;
}
- (void)showAreas:(double)seconds {
    if (seconds > 0) {
        _areasUntil = nowSec() + seconds;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((seconds + 0.05) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self showAreas:0]; });
    }
    NSRect pr = self.pictureRect;
    float stR = 1, stC = 0;
    renderer::stretchNow(stR, stC);
    CGMutablePathRef path = CGPathCreateMutable();
    if (pr.size.width > 0 && (_marking || (gSet.hudShow && gSet.overlay) || nowSec() < _areasUntil)) // shown: only with the overlay
        for (int i = 0, n = gSet.hudN; i < n; i++) {
            double x = gSet.hudRect[4 * i], y = gSet.hudRect[4 * i + 1], rw = gSet.hudRect[4 * i + 2], rh = gSet.hudRect[4 * i + 3];
            if (stR > 1.001f) { // stretched: the left and right edges go through the same mapping as the picture
                double gl = stretchX(x, stR, stC), gr = stretchX(x + rw, stR, stC);
                CGPathAddRect(path, NULL, CGRectMake(pr.origin.x + gl * pr.size.width, NSMaxY(pr) - (y + rh) * pr.size.height, (gr - gl) * pr.size.width, rh * pr.size.height));
            } else
                CGPathAddRect(path, NULL, CGRectMake(pr.origin.x + x * pr.size.width, NSMaxY(pr) - (y + rh) * pr.size.height, rw * pr.size.width, rh * pr.size.height));
        }
    if (_dragging) CGPathAddRect(path, NULL, NSIntersectionRect(NSMakeRect(fmin(_from.x, _to.x), fmin(_from.y, _to.y), fabs(_to.x - _from.x), fabs(_to.y - _from.y)), pr));
    if (!_areasView && !CGPathIsEmpty(path)) {
        _areas = [CAShapeLayer layer];
        _areas.fillColor = NULL;
        _areas.strokeColor = [NSColor colorWithRed:1 green:0.86 blue:0.45 alpha:1].CGColor;
        _areas.lineWidth = 1.5;
        _areas.shadowOpacity = 1; _areas.shadowRadius = 1.5; _areas.shadowOffset = CGSizeZero; // a dark rim, so the line shows on a bright picture too
        _areasView = [[NSView alloc] initWithFrame:self.bounds];
        _areasView.layer = _areas;
        _areasView.wantsLayer = YES;
        _areasView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [self addSubview:_areasView];
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _areas.path = path;
    _areasView.hidden = CGPathIsEmpty(path);
    [CATransaction commit];
    CGPathRelease(path);
}
- (void)setMarking:(BOOL)m {
    _marking = m;
    if (!m) _dragging = NO;
    [self.window invalidateCursorRectsForView:self];
    [self showAreas:0];
}
- (void)resetCursorRects { if (_marking) [self addCursorRect:self.bounds cursor:NSCursor.crosshairCursor]; }
- (void)mouseDown:(NSEvent *)ev {
    if (!_marking) { [super mouseDown:ev]; return; }
    _from = _to = [self convertPoint:ev.locationInWindow fromView:nil];
    _dragging = YES;
}
- (void)mouseDragged:(NSEvent *)ev {
    if (!_dragging) { [super mouseDragged:ev]; return; }
    _to = [self convertPoint:ev.locationInWindow fromView:nil];
    [self showAreas:0];
}
- (void)mouseUp:(NSEvent *)ev {
    if (!_dragging) { [super mouseUp:ev]; return; }
    _to = [self convertPoint:ev.locationInWindow fromView:nil];
    NSRect pr = self.pictureRect, r = NSIntersectionRect(NSMakeRect(fmin(_from.x, _to.x), fmin(_from.y, _to.y), fabs(_to.x - _from.x), fabs(_to.y - _from.y)), pr);
    self.marking = NO;
    // a click, or a drag beside the picture: nothing
    bool ok = pr.size.width > 0 && r.size.width >= 4 && r.size.height >= 4;
    [gApp hudAreaAdd:ok ? NSMakeRect((r.origin.x - pr.origin.x) / pr.size.width, (NSMaxY(pr) - NSMaxY(r)) / pr.size.height, r.size.width / pr.size.width, r.size.height / pr.size.height) : NSZeroRect];
}
- (void)viewDidChangeBackingProperties { [super viewDidChangeBackingProperties]; [self fit]; }
// single key shortcuts. only reach here while the picture has focus, never while typing in a text field
- (void)keyDown:(NSEvent *)ev {
    if (ev.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) { [super keyDown:ev]; return; }
    NSString *k = ev.charactersIgnoringModifiers, *base = [ev charactersByApplyingModifiers:0] ?: k.lowercaseString; // base: the key with no shift or option
    bool shift = ev.modifierFlags & NSEventModifierFlagShift;
    if (ev.modifierFlags & NSEventModifierFlagOption) { // option + t, by where t is or by what the key types. any other: the menu
        if (NSString *c = keyCommand(k, base, shift, true, ev.keyCode)) { if (!ev.isARepeat) [gApp command:c]; }
        else [super keyDown:ev];
        return;
    }
    NSDictionary *map = keyMap();
    static const int kDigit[] = {29, 18, 19, 20, 21, 23, 22, 26, 28, 25}; // key codes of 0..9, shift changes the character
    int digit = -1;
    for (int i = 0; i < 10; i++) if (ev.keyCode == kDigit[i]) digit = i;
    if (ev.keyCode == 53 && _marking) [gApp command:@"hudmark"]; // esc: not this time
    // the number row by where the keys are, and before the letters: on a french keyboard the 4 key types an apostrophe,
    // which is the audio trim key, and a plain press must not save
    else if (ev.keyCode == 48) { if (!ev.isARepeat) [gApp command:(ev.modifierFlags & NSEventModifierFlagShift) ? @"reckeep" : @"record"]; } // tab
    else if (ev.keyCode == 49) { if (!ev.isARepeat) [gApp command:@"freeze"]; } // space
    else if ((ev.keyCode == 36 || ev.keyCode == 76) && (gSet.genModel == 1 || gSet.genModel == 2) && framegen::available() && !flyhigh::complete()) { if (!ev.isARepeat) [gApp command:[NSString stringWithFormat:@"genget:%d", gSet.genModel.load()]]; } // return: while the second generator is chosen and missing
    else if (digit >= 0) [gApp command:[NSString stringWithFormat:(ev.modifierFlags & NSEventModifierFlagShift) ? @"presetsave:%d" : @"preset:%d", digit ? digit : 10]];
    else if (ev.keyCode == 126 || ev.keyCode == 69) [gApp command:@"volume+"]; // up arrow, number pad plus. held: repeats
    else if (ev.keyCode == 125 || ev.keyCode == 78) [gApp command:@"volume-"]; // down arrow, number pad minus
    else if (ev.keyCode == 39 && !map[k]) [gApp command:@"trim+"]; // the apostrophe's place: a french keyboard has the apostrophe on the 4, which is a preset
    else if (ev.keyCode == 42 && !map[k]) { if (!ev.isARepeat) [gApp command:@"audiomute"]; } // the backslash's place, by the return key on every layout
    else if (NSString *c = keyCommand(k, base, shift, false)) [gApp command:c]; // before the slash's place: dvorak types z there, turkish and russian a full stop
    else if (ev.keyCode == 44 || ev.keyCode == 75 || [k isEqual:@"/"] || [k isEqual:@"?"]) [gApp command:(ev.modifierFlags & NSEventModifierFlagShift) ? @"compare-" : @"compare+"]; // slash by what the key types or where it is, and the number pad's
    else if (k.length == 1 && [k characterAtIndex:0] >= '0' && [k characterAtIndex:0] <= '9') [gApp command:[NSString stringWithFormat:@"preset:%d", k.intValue ? k.intValue : 10]]; // the number pad
    else if (ev.keyCode == 53 && (self.window.styleMask & NSWindowStyleMaskFullScreen)) [self.window toggleFullScreen:nil];
    else [super keyDown:ev];
}
@end


// held while a source may run: the activity ends when it is given back. display sleep off too: a controller is no
// input to the mac, the screen would dim mid-game
static void liveActivity(bool on) {
    static id act;
    if (on == (act != nil)) return;
    if (on) act = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical | NSActivityIdleDisplaySleepDisabled reason:@"live video"];
    else { [NSProcessInfo.processInfo endActivity:act]; act = nil; }
}

static int recMaxH() { id v = [NSUserDefaults.standardUserDefaults objectForKey:@"recMaxHeight"]; return v ? [v intValue] : 1080; } // as shown: 0

// --self-test (overlayTest): the overlay laid out for a picture of this size and backing scale instead of the
// window's, written as a png there; what it measured comes back. 0: the window's own
static int gOvlTestW, gOvlTestH;
static CGFloat gOvlTestScale;
static NSString *gOvlTestPng;
static NSSize gOvlTestSize;
static int gOvlTestCut; // labels and keys that would touch what follows them (a value goes on over the next rows instead)
static NSDictionary<NSString *, NSString *> *gOvlTestVals; // rows' longest real values, by command or by "now" name
static CGFloat gOvlTestPt; // the size it was drawn at
static bool gOvlTestSmall; // drawn without the switches' table
static bool gOvlTestMeasure; // the row of a running colour position measurement in it

// chromaSites with this source's colour position put in ("cb cr"). the standard is no entry. a replayed clip gets none
// either (its id is a path). pure, for the self-test
static NSDictionary *sitesWith(NSDictionary *was, const std::string &id, float cb, float cr) {
    NSMutableDictionary *m = [was mutableCopy] ?: [NSMutableDictionary new];
    if (id.empty()) return m;
    if ((cb == 0 && cr == 0) || id.rfind("replay:", 0) == 0) [m removeObjectForKey:ns(id)];
    else m[ns(id)] = [NSString stringWithFormat:@"%g %g", cb, cr];
    return m;
}

// what colour position does with a source (renderer::setSiteSource): 0 a capture device's own 4:2:2 gets it, 1 a replay
// does not, 2 a replay told to (-chromaReplay YES, for tests)
static int siteKind(const std::string &id) {
    return id.rfind("replay:", 0) != 0 ? 0 : [[NSUserDefaults.standardUserDefaults volatileDomainForName:NSArgumentDomain][@"chromaReplay"] boolValue] ? 2 : 1;
}

@implementation AppDelegate {
    NSWindow *_win;
    MeyraView *_view;
    std::unique_ptr<Source> _source;
    std::string _sourceId, _sourceName;
    std::vector<std::string> _sourceNames; // every source started this run: the debug report scrubs their kept lines by name
    std::vector<std::string> _audioNames;  // the same for every audio input opened this run, also one that is gone since
    SourceStatus _status;
    int _sourceRun;  // counts the starts: a status message says which one it is from
    bool _sourceAudio;
    bool _hadFrames;
    bool _goingFull; // entering full screen, or in it
    bool _off;       // turned off by hand: no source runs, the window stays
    int _framesLastSecond;
    double _fps;
    int _aspectW, _aspectH;
    std::string _missingId;        // saved device that is not connected; started when it shows up
    NSPanel *_picker;
    NSPopUpButton *_pickSource, *_pickFormat, *_pickAudio;
    NSTextField *_pickFormatLabel, *_pickAudioLabel, *_pickNote;
    std::vector<SourceInfo> _pickList;
    renderer::Stats _last;
    framegen::Stats _lastGen;
    superres::Stats _lastSr;
    int _noiseN;
    NSString *_lastCmd;            // the command last run, its row is marked in the overlay
    int _presetWas;                // the preset the switches came from before one was changed by hand
    int _preset;                   // the preset last chosen (1..), 0 once a switch was changed by hand
    int _genWant;                  // the generator to switch to when its download ends, 0 once something else was chosen
    NSString *_hint;               // what the last command set and what that does, shown until _hintUntil
    double _hintUntil;
    CGFloat _ovlPt;                // the overlay's text size last drawn, for the picture height and scale beside it
    double _ovlH, _ovlScale;
    NSUInteger _ovlLines, _ovlLinesAt; // the lines of the last layout; of the one the size was taken at
    double _videoDelay, _noiseMs;
    audioout::FollowState _follow; // audio > follow the picture's delay: its last jump
    NSMenu *_sourceMenu;
    NSMenu *_outMenu;
    std::string _curDefaultFormat;
    bool _updating;
    NSPopUpButton *_pickLayout;
    NSTextField *_pickLayoutLabel;
    SourceInfo _sourceInfo;        // the running source as listed when it started: its formats and layouts
    // a card that sends far fewer frames than its format's rate (see checkStarved)
    int _starveRun, _starveOk, _starveGot;
    bool _starved;
    CaptureCounts _cap;            // what the device delivered last second (system capture), see Source::takeCounts
    CaptureCounts _capAll;         // the counts since the source started, for the debug report
    bool _hasCap, _signalRateNoted, _starvePinned;
    std::set<std::string> _autoPacked; // sources switched to a compressed layout on their own this run, once each
    NSString *_lastMessage;        // the last message shown in the window, for the debug report
    double _lastMessageAt, _lastMessageGone; // when it came up, when it went (0: still shown), sinceStart()
    // presentStats: the window's state as last logged, the overlap part of it, and the observers while it is on
    std::string _waitState, _waitOver;
    NSMutableArray *_waitObs;
    int _measureWas, _measureAgain; // the colour position measurement's state as last logged, how often it began again, and when it ended
    double _measureEnd;
    sitemeasure::Kept _kept;       // what it found, per source
    NSMenu *_colourMenu;
    NSArray<NSMenuItem *> *_siteItems; // its entries for the position, in sitemeasure::entries' order
}


- (void)applicationDidFinishLaunching:(NSNotification *)n {
    gApp = self;
    if (!gArgs.test) gameModeAtLaunch(); // before any source asks for the camera
    nets::load([NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"nets"]);
    // your own weights: any *.net dropped here is listed after the ones that ship
    nets::load([NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"Meyra/nets"]);
    restoreNet();
    [self buildMenus];
    NSString *shaderPath = [NSBundle.mainBundle pathForResource:@"Shaders" ofType:@"metal"];
    NSString *shader = shaderPath ? [NSString stringWithContentsOfFile:shaderPath encoding:NSUTF8StringEncoding error:nil] : nil;
    std::string err;
    if (!shader || !renderer::init(shader, err)) {
        NSAlert *a = [NSAlert new];
        a.messageText = @"Meyra cannot start";
        a.informativeText = shader ? ns(err) : @"The app bundle is incomplete (Shaders.metal is missing).";
        [a runModal];
        [NSApp terminate:nil];
        return;
    }
    record::init(renderer::layer().device, ^(NSString *t) { [self say:t]; });
    record::overlay([NSUserDefaults.standardUserDefaults boolForKey:@"recOverlay"]);
    record::limit(recMaxH());
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"recKeep"]) { renderer::layer().framebufferOnly = NO; record::keep(true); }
    renderer::startThread();
    framegen::startThread();
    superres::startThread();
    noise::startThread();

    NSRect frame = NSMakeRect(0, 0, gArgs.winW ?: 1280, gArgs.winH ?: 720);
    _win = [[NSWindow alloc] initWithContentRect:frame
                                       styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable
                                         backing:NSBackingStoreBuffered defer:NO];
    // a stable title, so window pickers (screen sharing, streaming, recording) can find and keep finding it
    _win.title = @"Meyra";
    _win.delegate = self;
    _win.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    _win.sharingType = NSWindowSharingReadOnly; // the default, stated so nobody turns capture off by accident
    _win.backgroundColor = NSColor.blackColor;
    _win.contentAspectRatio = NSMakeSize(16, 9);
    _win.contentMinSize = NSMakeSize(320, 180);
    _win.releasedWhenClosed = NO;
    _aspectW = 16; _aspectH = 9;
    _view = [[MeyraView alloc] initWithFrame:frame];
    _win.contentView = _view;
    [_win center];
    if (!gArgs.test) [_win setFrameAutosaveName:@"Main"];
    if (!gArgs.screen.empty())
        for (NSScreen *sc in NSScreen.screens)
            if ([sc.localizedName rangeOfString:ns(gArgs.screen) options:NSCaseInsensitiveSearch].location != NSNotFound) {
                NSRect f = sc.visibleFrame;
                [_win setFrameOrigin:NSMakePoint(NSMidX(f) - _win.frame.size.width / 2, NSMidY(f) - _win.frame.size.height / 2)];
            }
    [_win makeKeyAndOrderFront:nil];
    [_win makeFirstResponder:_view];
    // option + t goes to the picture before the menu: the menu item shows the key, and while it is greyed it would take
    // the key and say nothing. the picture's key says why
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
        if (e.window != self->_win || self->_win.firstResponder != self->_view || !(e.modifierFlags & NSEventModifierFlagOption)
            || (e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagShift))
            || !keyCommand(e.charactersIgnoringModifiers, [e charactersByApplyingModifiers:0] ?: e.charactersIgnoringModifiers.lowercaseString, false, true, e.keyCode)) return e;
        [self->_view keyDown:e];
        return nil;
    }];
    [_view fit];
    // activate (hidden): a test window that stays behind the others is never put on screen, and nothing about the display can be measured
    if (!gArgs.test || [NSUserDefaults.standardUserDefaults boolForKey:@"activate"]) [NSApp activateIgnoringOtherApps:YES];
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"gpuAwakeBack"]) awake::setFront(true);
    if (gArgs.fullscreen) { _goingFull = true; [_win toggleFullScreen:nil]; } // the will-enter callback can come after the first frame
    // -probe 1 (hidden): once the window is up, it has to be on screen to be offered
    if (gSet.probe) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ probe::start((__bridge void *)self->_win); });

    liveActivity(true);
    [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *) { [self second]; }];
    watchDevices([self] { [self devicesChanged]; });
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidChangeScreenNotification object:_win queue:nil usingBlock:^(NSNotification *) { [self applyRefresh]; }];
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidChangeScreenParametersNotification object:nil queue:nil usingBlock:^(NSNotification *) { display::modeChanged(self->_win.screen); }];

    [self chooseInitialSource];
    // --command NAME[@SECONDS]: run a menu command after launch (or that many seconds later), the same path a menu
    // click or key press takes
    for (auto &c : gArgs.commands) {
        size_t at = c.find('@');
        std::string name = c.substr(0, at);
        double t = at == std::string::npos ? 0 : atof(c.c_str() + at + 1);
        void (^run)(void) = ^{ logLine("command: %s", name.c_str()); [self command:ns(name)]; };
        if (t > 0) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(t * NSEC_PER_SEC)), dispatch_get_main_queue(), run);
        else run();
    }

    if (gArgs.snapshotAt < 0 && gArgs.seconds > 0) gArgs.snapshotAt = gArgs.seconds * 0.6;
    if (gArgs.captureAt < 0 && gArgs.seconds > 0) gArgs.captureAt = gArgs.seconds * 0.7;
    if (!gArgs.snapshot.empty())
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(fmax(0.5, gArgs.snapshotAt) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ renderer::snapshot(ns(gArgs.snapshot)); });
    if (!gArgs.captureTest.empty())
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(fmax(0.5, gArgs.captureAt) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self captureTest]; });
    if (gArgs.menuDump)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self dumpMenu:NSApp.mainMenu depth:0]; });
    if (gArgs.seconds > 0)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(gArgs.seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self quit]; });
    // on by default, quiet unless there is something newer. it contacts api.github.com, the manual says what is sent
    if (!gArgs.test && [NSUserDefaults.standardUserDefaults boolForKey:@"checkUpdatesAtLaunch"]) [self checkForUpdates:YES];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { return YES; }

// an open sheet would otherwise make appkit refuse to quit
- (void)quit {
    if (_win.attachedSheet) [_win endSheet:_win.attachedSheet];
    [NSApp terminate:nil];
}

// order matters: nothing may still feed or run a thread when static objects start going away at exit
// gpuAwake only works while meyra is the app in front
- (void)applicationDidBecomeActive:(NSNotification *)n { awake::setFront(true); }
- (void)applicationDidResignActive:(NSNotification *)n {
    static const bool back = [NSUserDefaults.standardUserDefaults boolForKey:@"gpuAwakeBack"]; // hidden, for tests: also behind other apps
    awake::setFront(back);
}

- (void)applicationWillTerminate:(NSNotification *)n {
    awake::stop();
    if (gSet.probe) probe::stop();
    _measureWas = 0; // no word about a measurement on the way out
    [self stopSource];
    for (auto &l : rtcap::lines()) logLine("%s", l.c_str()); // keep capture on time: the give-back at the source's stop (the per-second log is over)
    renderer::stopThread();
    record::finish(); // closes the file
    framegen::stopThread();
    superres::stopThread();
    noise::stopThread();
    audio::stop();
    display::restore();
    logLine("quit");
}

- (void)chooseInitialSource {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (!gArgs.source.empty()) { [self startSource:gArgs.source persist:NO]; return; }
    NSString *saved = [d stringForKey:@"source"];
    auto list = listSources();
    if (saved.length) {
        std::string id = saved.UTF8String;
        bool present = id.rfind("replay:", 0) == 0;
        for (auto &s : list) if (s.id == id) present = true;
        if (present) { [self startSource:id persist:NO]; return; }
        _missingId = id;
        NSString *name = [d stringForKey:@"sourceName"] ?: @"The last used device";
        [self showMessage:[NSString stringWithFormat:@"%@ is not connected.\nConnect it, or choose another source from the Source menu.", name]];
        [self showPicker];
        return;
    }
    std::vector<SourceInfo> devices;
    for (auto &s : list) if (s.captureDevice) devices.push_back(s);
    if (devices.size() == 1) { [self startSource:devices[0].id persist:YES]; return; }
    [self showMessage:devices.empty() ? @"No capture device found.\nConnect one, or open a folder of recorded frames with Source > Open Replay Folder."
                                      : @"Choose a source from the Source menu."];
    [self showPicker];
}


- (SourceOptions)optionsFor:(const std::string &)id {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    SourceOptions o;
    o.format = [[d dictionaryForKey:@"formats"][ns(id)] description].UTF8String ?: "";
    o.audioInput = [[d dictionaryForKey:@"audioInputs"][ns(id)] description].UTF8String ?: "auto";
    o.layout = [[d dictionaryForKey:@"layouts"][ns(id)] description].UTF8String ?: "";
    o.audio = gSet.audio;
    o.mayPrompt = !gArgs.test;
    return o;
}

- (void)stopSource {
    if (_source) {
        _source->stop(); // first: capture threads may still be reporting
        _source->onStatus = nullptr;
        _source.reset();
    }
    [self measureTick]; // one that ended within the last second is kept and said
    // said after the hint of whatever did it (A, a format, unplugged)
    if (_measureWas == sitemeasure::kWorking) dispatch_async(dispatch_get_main_queue(), ^{ [self say:@"measuring the colour position ended: the source was stopped or started again. nothing changed"]; });
    sitemeasure::stop();
    _measureWas = 0;
}

- (void)startSource:(const std::string &)id persist:(BOOL)persist {
    [self stopSource];
    _missingId.clear();
    _off = false;
    liveActivity(true);
    bool same = id == _sourceId;
    _sourceId = id;
    // colour position: this source's, and only on a capture device's own 4:2:2 (replay: only when told, for tests)
    renderer::setSiteSource(siteKind(id));
    [self applySite];
    _sourceName = id.rfind("replay:", 0) == 0 ? "Replay" : id;
    _sourceInfo = SourceInfo();
    for (auto &s : listSources()) if (s.id == id) { _sourceName = s.name; _sourceInfo = s; }
    _starveRun = _starveOk = _starveGot = 0;
    _starved = false;
    _cap = _capAll = CaptureCounts(); _hasCap = _signalRateNoted = _starvePinned = false;
    if (id.rfind("replay:", 0) == 0) _sourceName = std::string("Replay: ") + [ns(id.substr(7)) lastPathComponent].UTF8String;
    if (std::find(_sourceNames.begin(), _sourceNames.end(), _sourceName) == _sourceNames.end()) _sourceNames.push_back(_sourceName);
    _win.subtitle = ns(_sourceName);
    _hadFrames = false;
    gSet.freeze = false;
    _fps = 0;
    _status = {SourceState::Starting, "Starting"};
    _source = makeSource(id, [self optionsFor:id]);
    if (!_source) { [self showMessage:@"Unknown source."]; return; }
    __weak AppDelegate *weak = self;
    int run = ++_sourceRun;
    _source->onStatus = [weak, run](const SourceStatus &st) {
        SourceStatus copy = st;
        dispatch_async(dispatch_get_main_queue(), ^{
            AppDelegate *a = weak;
            if (a && a->_sourceRun == run) [a statusChanged:copy]; // not a late one of the source before
        });
    };
    renderer::beginSource(_source->frameDuration(), same);
    if (!same && gSet.assume30) { gSet.assume30 = false; logLine("assume 30 fps: off (another source)"); } // the contributor's rule: for the session's source only
    renderer::clear();
    audio::stop();
    audio::reset();
    // replay has no sound; capture sources start the output now so it is ready when the first packet comes
    _sourceAudio = id.rfind("replay:", 0) != 0 && gSet.audio;
    audio::setMute(muteOutput());
    audio::setOutput(gSet.audioOut); // nothing runs yet: start() takes it
    audio::setGain(gSet.audioVol, gSet.audioMute);
    if (_sourceAudio && !audio::start(kAudioIoFrames)) logLine("audio output could not start");
    std::string err;
    logLine("source: %s (%s)", _sourceName.c_str(), id.c_str());
    if (id.rfind("avf:", 0) == 0) { // kept for the debug report, without the id
        SourceOptions o = [self optionsFor:id];
        logPin("source start: %s, format %s, layout %s", _sourceName.c_str(), o.format.empty() ? "default" : o.format.c_str(), o.layout.empty() ? "uncompressed" : o.layout.c_str());
    }
    if (!_source->start(err)) {
        logLine("source failed: %s", err.c_str());
        _status = {SourceState::Error, err};
        _source.reset();
        audio::stop();
        [self showMessage:permissionText(err)];
        return;
    }
    [self showMessage:@"Starting…"];
    if (persist) {
        [NSUserDefaults.standardUserDefaults setObject:ns(id) forKey:@"source"];
        [NSUserDefaults.standardUserDefaults setObject:ns(_sourceName) forKey:@"sourceName"];
    }
}

- (void)statusChanged:(const SourceStatus &)st {
    if (!_source) return;
    _status = st;
    logLine("status: %s", st.text.c_str());
    if (st.state == SourceState::Gone) {
        _missingId = _sourceId;
        [self stopSource];
        gSet.freeze = false;
        renderer::clear();
        [self showMessage:[NSString stringWithFormat:@"%@ was disconnected.\nIt will start again when it is plugged back in.", ns(_sourceName)]];
    } else if (st.state == SourceState::Error) {
        [self showMessage:permissionText(st.text)];
    }
    _fps = _source ? 1 / _source->frameDuration() : 0;
    [self applyRefresh];
}

- (void)devicesChanged {
    auto list = listSources();
    if (!_missingId.empty()) {
        for (auto &s : list) if (s.id == _missingId) { logLine("device back: %s", s.name.c_str()); [self startSource:_missingId persist:NO]; return; }
    }
    if (_source && _sourceId.rfind("replay:", 0) != 0) {
        bool present = false;
        for (auto &s : list) if (s.id == _sourceId) present = true;
        if (!present) {
            SourceStatus gone{SourceState::Gone, "disconnected"};
            [self statusChanged:gone];
        }
    }
    if (_picker.visible) [self fillPicker];
}

// presentStats: the window's state, logged when it changes. the observers are there only while it is on
- (void)windowEvent:(const char *)why {
    if (!waits::on() || !_win) return;
    std::string st = waits::windowText(_win, false) + _waitOver;
    if (st == _waitState) return;
    _waitState = st;
    logLine("window state: %s (%s)", st.c_str(), why);
}
- (void)watchWindow {
    bool on = waits::on();
    if (on == (_waitObs != nil)) return;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    if (!on) { for (id o in _waitObs) [nc removeObserver:o]; _waitObs = nil; _waitState.clear(); _waitOver.clear(); return; }
    _waitObs = [NSMutableArray new];
    __weak AppDelegate *me = self;
    const struct { NSNotificationName n; const char *why; bool app; } kWatch[] = {
        {NSWindowDidChangeOcclusionStateNotification, "occlusion", false}, {NSWindowDidBecomeKeyNotification, "key", false}, {NSWindowDidResignKeyNotification, "not key", false},
        {NSWindowDidChangeScreenNotification, "screen", false}, {NSWindowDidChangeBackingPropertiesNotification, "backing", false}, {NSWindowDidEnterFullScreenNotification, "full screen", false},
        {NSWindowDidExitFullScreenNotification, "windowed", false}, {NSWindowDidMiniaturizeNotification, "minimised", false}, {NSWindowDidDeminiaturizeNotification, "back from the dock", false},
        {NSApplicationDidBecomeActiveNotification, "in front", true}, {NSApplicationDidResignActiveNotification, "behind", true}};
    for (auto &w : kWatch) {
        const char *why = w.why;
        [_waitObs addObject:[nc addObserverForName:w.n object:w.app ? NSApp : _win queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *) { [me windowEvent:why]; }]];
    }
    [self windowEvent:"on"];
}

// once a second: stats, log, overlay, messages

- (void)second {
    flyhigh::installed(); // the look at the disk happens here, on the main thread
    renderer::Stats s = renderer::takeStats();
    framegen::Stats g = framegen::takeStats();
    superres::Stats r = superres::takeStats();
    audio::Stats a = audio::takeStats();
    noise::Stats nz = noise::takeStats();
    _noiseMs = nz.n ? nz.sumMs / nz.n : 0;
    _noiseN = nz.n;
    if (!s.drawn) memcpy(s.did, _last.did, sizeof s.did); // nothing drawn this second (a still picture): the order line keeps what it knew
    _last = s; _lastGen = g; _lastSr = r;
    _framesLastSecond = s.in;
    [self measureTick];
    // audio follows the picture: aim at the measured capture -> glass time of real frames
    // any rate: by glass - content time of the frames that moved content on, what the eye gets. its real frames can
    // come late or not at all
    bool rateOn = renderer::rateInfo().on;
    double vg = rateOn && s.cNewN ? s.cNewSum / s.cNewN : s.toGlassN ? s.toGlassSum / s.toGlassN : 0;
    if (vg > 0) {
        double vd = vg / 1000 + (s.lagN ? s.lagSum / s.lagN / 1000 : 0);
        // halfway each second: steady, still quick. audio > follow the picture's delay: see audioout::follow
        _videoDelay = audioout::follow(_videoDelay, vd, gSet.audioFollow, true, rateOn && renderer::rateInfo().even, _follow); // true: the figure is sound at its source now (renderer.mm), a second of changed repeats counts too
    }
    // muteOutput: automated tests keep the speakers quiet while still measuring the sound path
    { AudioInputInfo ai = _source ? _source->audioInput() : AudioInputInfo();
      audio::setInput(ai.state == 1 ? ai.name + ", " + ai.how : "");
      if (!ai.name.empty() && std::find(_audioNames.begin(), _audioNames.end(), ai.name) == _audioNames.end()) _audioNames.push_back(ai.name); }
    audio::follow(); // a chosen output that went or came back. automatic: nothing to do
    audio::retarget(_videoDelay > 0 ? _videoDelay : kDefaultVideoDelay, gSet.audioTrim, !gSet.audio || muteOutput(), audioout::cushion(gSet.audioCushion),
                    gSet.audioCushion == audioout::kCushionAuto);

    int w, h, fw, fh, up;
    renderer::lastSize(w, h, fw, fh, up);
    if (w > 0 && h > 0 && (w * _aspectH != h * _aspectW)) {
        _aspectW = w; _aspectH = h;
        _win.contentAspectRatio = NSMakeSize(w, h);
        if (!(_win.styleMask & NSWindowStyleMaskFullScreen)) {
            NSRect f = _win.frame;
            NSSize c = [_win contentRectForFrameRect:f].size;
            [_win setContentSize:NSMakeSize(c.width, round(c.width * h / w))];
        }
    }

    _cap = CaptureCounts();
    _hasCap = _source && _source->takeCounts(_cap);
    if (_hasCap) { // a burst at start would be gone from the ring by the time a report is copied
        _capAll.frames += _cap.frames; _capAll.noImage += _cap.noImage; _capAll.late += _cap.late;
        _capAll.outOfBuffers += _cap.outOfBuffers; _capAll.discontinuity += _cap.discontinuity; _capAll.otherDrop += _cap.otherDrop;
    }
    [self checkStarved:s];
    // what to tell the user when there is no picture
    if (s.in > 0 && _source) { // not the last frames of a source that was just stopped: its message stays
        if (!_hadFrames) {
            _hadFrames = true;
            [self applyRefresh];
            // turned down and saved: said once over the first picture, not over a line already up
            if (_sourceAudio && audioout::percent(gSet.audioVol) < 100 && !(_hint && nowSec() < _hintUntil)) [self showVolume];
        }
        static bool fmtOk = true; // the source's format decides whether rate 2 can run: match display refresh follows it
        if (renderer::rateSourceOk() != fmtOk) { fmtOk = !fmtOk; if (gSet.rate == 2) [self applyRefresh]; }
        [self showMessage:nil];
    } else if (_source) {
        NSString *m;
        if (_status.state == SourceState::Error) m = ns(_status.text);
        else if (_status.state == SourceState::NoSignal || s.nosignal > 0) m = [NSString stringWithFormat:@"%@\nCheck that the source is switched on and the cable is connected.", ns(_status.text.empty() ? "No signal" : _status.text)];
        else if (_status.state == SourceState::Running) m = [NSString stringWithFormat:@"No picture from %@ (%@).\nIf the source sends a mode this device cannot capture, set it to 1080p.\nMore in Help → Common Problems and Fixes.", ns(_sourceName), ns(_status.text)];
        else m = [NSString stringWithFormat:@"%@…", ns(_status.text)];
        if (_hadFrames) { _hadFrames = false; gSet.freeze = false; renderer::clear(); }
        [self showMessage:m];
    }

    // t, and everything from "chain" on: for the test harness. chain and sched say what really runs, gpu busy counts
    // every command buffer, pre is how long the interpolator waited for the stages before it
    static const bool snapQuit = [NSUserDefaults.standardUserDefaults boolForKey:@"snapQuit"]; // hidden: quit once the numbered snapshots are saved
    if (snapQuit && renderer::snapsLeft() == 0) dispatch_async(dispatch_get_main_queue(), ^{ [self quit]; });
    const char *genState = !effFrameGen() ? "off" : !framegen::available() ? "unavailable" : *framegen::status() ? framegen::status() : gSet.early ? "early" : "tick";
    logLine("t %.1f in %d real %d repeat %d (%d inexact) late %d nosignal %d rolled %d | drawn %d superseded %d | on screen: %d uneven gaps of %d, longest %.1f ms, %d never shown | "
            "gen %s made %d late %d skipped %d, %.1f avg %.1f max ms, convert %.2f ms | gpu %.2f avg %.2f max ms | tick %.1f max, drawable wait %.1f max ms, timed wake late %.2f max ms | "
            "real->present %.1f ms | real->glass %.1f avg %.1f min %.1f max ms (%d) | %dx%d -> %dx%d %s sharpen %.1f deband %d levels %s (darkest %d) | enhance %s | "
            "chain %s sched %s thermal %d | gpu busy %.1f ms/s pre %.2f avg %.2f max noise %.1f avg %.1f max (%d raw) | "
            "net %d runs %.0f Mpx through its passes | real only %s | steady %s | supersample %s | drained %d | hud areas %d",
            sinceStart(), s.in, s.real, s.repeats, s.nearRepeats, s.late, s.nosignal, s.rolled, s.drawn, s.superseded, s.gapBad, s.gapN, s.gapMax, s.notShown,
            genState, s.gen, s.genLate, s.genSkipped, g.n ? g.sumMs / g.n : 0, g.maxMs, s.convN ? s.convSum / s.convN : 0,
            s.gpuN ? s.gpuSum / s.gpuN : 0, s.gpuMax, s.tickMax, s.drawableMax, s.schedLateMax,
            s.toPresN ? s.toPresSum / s.toPresN : 0, s.toGlassN ? s.toGlassSum / s.toGlassN : 0, s.toGlassN ? s.toGlassMin : 0, s.toGlassMax, s.toGlassN,
            w, h, fw, fh, upscalerText(up, s, r).lowercaseString.UTF8String, effSharpen(), (int)effDeband(), renderer::fullRange() ? "full" : "video", s.in ? s.darkest : -1, enhanceText().UTF8String,
            chainText(renderer::chainNow()).c_str(), !effFrameGen() ? "off" : renderer::deepNow() ? "deep" : gSet.genAhead && renderer::aheadWhy() == guess::kActs ? "ahead" : gSet.early ? "early" : "tick", (int)NSProcessInfo.processInfo.thermalState,
            s.gpuBusy, g.waitN ? g.waitSum / g.waitN : 0, g.waitMax, _noiseMs, nz.maxMs, s.noiseRaw,
            s.net, s.netPx / 1e6, renderer::extraText(0, s).c_str(), renderer::extraText(1, s).c_str(), renderer::extraText(2, s).c_str(), s.drained, gSet.hudN.load());
    if (gSet.hudShow || _view.marking) [_view showAreas:0]; // the picture's place can have changed
    if (gSet.probe) probe::second(display::period()); // the window server's count, next to "on screen" above
    // the experimental switches: a line of their own, only while one is on
    if (gSet.hudLock || gSet.cutTest || gSet.repeatTol || gSet.ptsTime || renderer::rateClock())
        logLine("extras: hud lock %.2f%% of the picture locked (-100: not counted) | cuts %d flashes %d | repeats: most samples over the band %d, largest block shift %.3f | "
                "capture clock: deviation %.2f ms margin %.2f ms, ignored %d followed %d restarts %d",
                renderer::hudLocked() * 100, s.cuts, s.flashes, s.repOver, s.repShift, s.ptsJit, s.ptsMargin, s.ptsIgnored, s.ptsMoved, s.ptsResets);
    // the speed switches: the same, only while one is on
    if (gSet.genDeadline || gSet.genLateNext || gSet.gpuAwake)
        logLine("speed: deadline %s %.1f ms after arrival | late frames shown a refresh on %d (room %d) | gpu awake %s, job %.2f ms",
                gSet.genDeadline ? "by the usual" : "by the slowest", renderer::genBudgetMs(), s.genNext, (int)renderer::genLateRoom(), awake::running() ? "running" : gSet.gpuAwake ? "resting" : "off", awake::jobMs());
    if (effFrameGen() && framegen::model() == 4) { // metalfx: pairs asked, primed first (the history chain broke), handed back. this second
        static long lp, lpr, lb;
        long p, pr, b;
        mfxgen::counts(p, pr, b);
        logLine("metalfx: pairs %ld primed %ld handed back %ld", p - lp, pr - lpr, b - lb);
        lp = p; lpr = pr; lb = b;
    }
    // the frame log's pair figures (any rate, block generator, see framegen::Figures): only while it is on
    if (blocks::measuring()) {
        framegen::PairStats p = framegen::takePairStats();
        if (p.n) {
            float lo = 1e9f, hi = 0;
            double sum = 0;
            int lng = 0, k = p.nFig ? p.nFig : 1;
            for (int i = 0; i < p.nGap; i++) { lo = fminf(lo, p.gap[i]); hi = fmaxf(hi, p.gap[i]); sum += p.gap[i]; }
            for (int i = 0; i < p.nGap; i++) lng += p.gap[i] > lo * 1.25f;
            logLine("pairs: %d solved (%d with figures), gap %.1f min %.1f avg %.1f max ms, %d over 1.25 x the shortest | motion %.1f avg %.1f max px, "
                    "median vector %.1f %.1f px avg | err %.4f unfit %.2f%% | fall %.2f%% avg %.2f%% max (%d frames)",
                    p.n, p.nFig, lo, sum / p.nGap, hi, lng, p.lenSum / k, p.lenMax, p.vxSum / k, p.vySum / k, p.errSum / k, p.unfitSum / k * 100,
                    p.fallN ? p.fallSum / p.fallN * 100 : 0, p.fallMax * 100, p.fallN);
        }
    }
    if (audio::running())
        logLine("   audio %d frames/s | delay %.0f ms (video %.0f, trim %+.0f) | underruns %d overruns %d resyncs %d gaps %d | jitter %.1f ms | "
                "peak in %.3f %.3f (any channel %.3f) out %.3f | %s%s%s",
                a.frames, a.delayMs, _videoDelay * 1000, gSet.audioTrim * 1000, a.underruns, a.overruns, a.resyncs, a.gaps, a.jitterMs,
                a.peakL, a.peakR, a.rawPeak, a.outPeak, [self soundText].UTF8String, (std::string(gSet.audioFollow ? " | follows the picture's delay" : "") +
                (gSet.audioCushion == audioout::kCushionAuto ? " | cushion automatic, now " + std::to_string(lround(a.depthMs)) + " ms (target " + std::to_string(lround(a.targetMs)) +
                                                                   "), late packets " + std::to_string(a.late) + ", picked up " + std::to_string(a.picked)
                 : gSet.audioCushion ? " | cushion " + std::to_string(lround(audioout::cushion(gSet.audioCushion) * 1000)) + " ms, late packets " + std::to_string(a.late) : "")).c_str(), // only when on: off logs as before
                s.leftOut ? [NSString stringWithFormat:@" | left out %d", s.leftOut].UTF8String : ""); // samples of the delay renderer.mm left out
    for (auto &l : rtcap::lines()) logLine("%s", l.c_str()); // keep capture on time: its line a second only while on, a give-back once
    if (s.in) logLine("   order %s | cadence %s%s%s", [[self orderParts:s] componentsJoinedByString:@" -> "].UTF8String, [self cadence:s].UTF8String,
                      gSet.frameGen && [self genWhy:s] ? " | not generating: " : "", gSet.frameGen ? ([self genWhy:s] ?: @"").UTF8String : "");
    // content time per present (renderer.h): even motion moves content exactly as far as the presents are apart. only
    // while the any-rate path runs: rate 0's log stays as it was (the frame log has the times)
    renderer::RateInfo ri = renderer::rateInfo();
    if (ri.on && (s.callN || s.cGlassN))
        logLine("   content: step against present spacing, at the call %d off %d mean %.2f max %.1f ms, on the glass %d off %d mean %.2f max %.1f ms | glass - content %.1f avg %.1f min %.1f max ms (%d)",
                s.callN, s.callOff, s.callN ? s.callErr / s.callN : 0, s.callMax, s.stepN, s.stepOff, s.stepN ? s.stepErr / s.stepN : 0, s.stepMax,
                s.cGlassN ? s.cGlassSum / s.cGlassN : 0, s.cGlassN ? s.cGlassMin : 0, s.cGlassMax, s.cGlassN);
    static const char *const kWhy[] = {"start", "rise", "fall", "fast", "pause", "drift"}; // slots.h
    if (ri.on)
        logLine("   rate: %s | slots real %d made %d late %d nearer %d held %d passed over %d left out %d (of the nearer: off the middle %d) | planner d %.1f ms (%s) budget %.1f ms period %.2f ms num %.2f | rises %d steps %d late %d pauses %d held %d%s%s%s%s%s",
                rateText().UTF8String, s.slotReal, s.slotGen, s.slotLate, s.slotFall, s.slotHold, s.slotSkip, s.drained, s.slotMid, ri.d * 1000, ri.why >= 0 && ri.why < 6 ? kWhy[ri.why] : "?",
                ri.budget * 1000, ri.period * 1000, ri.num, ri.rises, ri.steps, ri.late, ri.pauses, ri.held, [NSString stringWithFormat:@"%@%@%@", ri.lag >= 0 ? [NSString stringWithFormat:@" | glass lag %.1f ms", ri.lag * 1000] : @"", ri.screen > 0 ? [NSString stringWithFormat:@" | the screen takes %.0f /s", ri.screen] : @"",
                                                                                                  ri.hz > 0 ? [NSString stringWithFormat:@" | screen %.3f hz", ri.hz] : @""].UTF8String,
                s.slotMid ? " | " : "", s.slotMid ? [self rateNote:s].UTF8String : "",
                ri.even ? [NSString stringWithFormat:@" | late frames evened: speed %.3f level %.1f ms, by count %ld by arrival %ld kept under the cushion %ld", ri.speed, ri.level * 1000, ri.counted, ri.byArrival, ri.capped].UTF8String : "",
                !ri.net ? "" : [NSString stringWithFormat:@" | enhance on made frames: %s, gpu %.1f ms a frame (p95) of a %.1f ms slot, made late %.1f %%, stepped aside %d times%@", ri.net == 1 ? "on" : ri.net == 2 ? "idle (enhance is off)" : ri.net == 4 ? "idle (no net after the interpolator in the chain)" : "stepped aside",
                                                           ri.netGpu, ri.netSlot, ri.netLate * 100, ri.netTrips, ri.net == 3 ? [NSString stringWithFormat:@", again in %.0f s", ri.netAgain] : @""].UTF8String);
    if (gSet.rateCatchUp || gSet.rateYield) // the two switches: what they did this second
        logLine("   rate: catch up %s, %ld caught, %ld late pictures kept out of the peak | made give way %s, %d given up", !gSet.rateCatchUp ? "off" : ri.on && ri.catchUp ? "on" : "idle",
                ri.on ? ri.caught : 0L, ri.on ? ri.lateOut : 0L, !gSet.rateYield ? "off" : yieldActs() ? "on" : "idle", s.yielded);
    if (gSet.ratePhase) logLine("   rate: line up with the refresh: %s", phaseName(ri).UTF8String);
    if (gSet.genMulti) { long a, b; framegen::multiCuts(a, b); // the drop rule this second: pairs that got fewer quarters than they asked
        logLine("   rate: every in-between %s, pairs cut to fit before asking %ld, after waiting %ld", ri.on && framegen::multiActs() ? multiDoing().UTF8String : "idle", a, b); }
    if (s.stageN) logLine("   stages %s | their sum %.2f of %.2f ms, the gpu time of the %d command buffers measured", [[self stageParts:s] componentsJoinedByString:@"  "].UTF8String,
                          [self stageSum:s], s.stageCb, s.stageN);
    if (_hasCap) logLine("   capture %s", [self capText].UTF8String); // system capture: what the device itself delivered
    waits::sync(); // a setting written from outside (defaults, --command) counts from the next second
    if (gSet.repeatAlt) { // for a card's log: would the guard (cadence::AltLock) keep its repeats out
        renderer::AltGuardStats g = renderer::altGuardTake();
        if (g.n || g.blocked)
            logLine("   repeats by rhythm: %d steps small enough for a repeat, samples more than %d levels off: mean %.2f %%, most %.2f %%, %d over %.0f %% (never taken)%s; the guard alone kept the rhythm from being taken %d time%s",
                    g.n, cadence::kAltBand, g.n ? 100 * g.sum / g.n : 0.0, 100 * g.max, g.over, 100 * cadence::kAltOver, renderer::altGuardOn() ? "" : " (guard off: taken anyway)", g.blocked, g.blocked == 1 ? "" : "s");
    }
    if (gSet.banding || gSet.clarity) logLine("   picture: banding removal %s, clarity %s", gSet.passthrough ? "idle: passthrough" : levelText(gSet.banding, renderer::bandState()).UTF8String, gSet.passthrough ? "idle: passthrough" : levelText(gSet.clarity, renderer::clearState()).UTF8String);
    if (gSet.genAhead) logLine("   guess ahead: %s | %d refresh%s a tick | shown %d late %d left out %d, of those shown the real frame again for a change of motion %d | holes %.2f %% | motion %s, %d %% of the step | brake %s, %.2f of the step left | holes %s, change of motion %s, real frame at a change %s, guess kept through a dropped frame %s",
                               guess::words(renderer::aheadWhy()), renderer::aheadPer(), renderer::aheadPer() == 1 ? "" : "es", s.aheadShown, s.genLate, s.drained, s.aheadHeld, s.aheadHolesN ? 100 * s.aheadHoles / s.aheadHolesN : 0.0,
                               aheadFieldName(), gSet.aheadStep.load(), gSet.aheadBrake == 2 ? "strong" : gSet.aheadBrake == 1 ? "soft" : "off", s.aheadShown ? s.aheadGain / s.aheadShown : 1.0,
                               gSet.aheadHoles == 2 ? "blended" : gSet.aheadHoles == 1 ? "keep the real frame" : "stretched", gSet.aheadAccel ? "on" : "off", gSet.aheadTurn ? "on" : "off", gSet.aheadKeep ? "on" : "off");
    if (int n = renderer::assume30Turns()) logLine("   assume 30 fps: the repeat phase turned %d time%s from the frames (a game frame dropped or shown once)", n, n == 1 ? "" : "s");
    [self watchWindow];
    if (waits::on()) { // presentStats: where frames waited, the window, the processor. off: nothing read, nothing logged
        static const bool overlap = argOn([NSUserDefaults.standardUserDefaults volatileDomainForName:NSArgumentDomain][@"presentOverlap"], true); // hidden: -presentOverlap NO leaves the window list alone
        int over = -1;
        // other apps' windows: only when asked for by name (the menu, a saved on, -presentStats YES), never for a run the
        // switch is on by itself for (--log, -frameLog): a log must not read the window list unasked
        std::string ov = overlap && gSet.presentStats ? waits::overlapText(_win, over) : "";
        _waitOver = over < 0 ? "" : over ? ", other windows over it" : ", no other window over it";
        [self windowEvent:"second"];
        logLine("   present %s | %s%s%s", waits::presentText().c_str(), waits::windowText(_win, true).c_str(), ov.empty() ? "" : ", ", ov.c_str());
        std::string cpu = waits::cpuText();
        if (!cpu.empty()) logLine("   cpu %s", cpu.c_str());
    }
    [self updateOverlay:s gen:g sr:r];
    if (_win.styleMask & NSWindowStyleMaskFullScreen) [NSCursor setHiddenUntilMouseMoves:YES];
}

// the sound line for the overlay and the log. a system capture source without an audio input says so and where to
// pick one, instead of the output's "no sound coming in"
- (NSString *)soundText {
    if (!audio::running()) return audio::stalled() ? @"nothing plays: the output did not start, tried again" : @"off";
    AudioInputInfo ai = _source ? _source->audioInput() : AudioInputInfo();
    if (ai.state == 2)
        return ai.off == 1 ? @"no audio input: set to none in source > audio input"
             : ai.off == 2 ? @"no audio input: no microphone access, allow it in system settings > privacy & security"
                           : @"no audio input: choose one in source > audio input";
    return ns(utf8Valid(audio::statusLine())); // never nil: the debug report appends it
}

- (void)showMessage:(NSString *)m {
    if (m.length) {
        if (![m isEqual:_lastMessage] || _lastMessageGone) _lastMessageAt = sinceStart();
        _lastMessage = m;
        _lastMessageGone = 0;
    } else if (_lastMessage.length && !_lastMessageGone) _lastMessageGone = sinceStart();
    _view.message.stringValue = m ?: @"";
    _view.message.hidden = m == nil;
}

// the running source's format and layout as it opened them: the saved one where the device still offers it, else the default
- (std::string)curFormat {
    NSString *v = [NSUserDefaults.standardUserDefaults dictionaryForKey:@"formats"][ns(_sourceId)];
    for (auto &c : _sourceInfo.formats) if (v && c.id == v.description.UTF8String) return c.id;
    return _sourceInfo.defaultFormat;
}
- (const std::vector<Choice> *)curLayouts {
    auto it = _sourceInfo.layouts.find([self curFormat]);
    return it == _sourceInfo.layouts.end() ? nullptr : &it->second;
}
- (std::string)curLayout { // "" uncompressed, as always
    NSString *v = [NSUserDefaults.standardUserDefaults dictionaryForKey:@"layouts"][ns(_sourceId)];
    if (const std::vector<Choice> *l = [self curLayouts]) for (auto &c : *l) if (v && c.id == v.description.UTF8String) return c.id;
    return "";
}

// what to try when the card sends too few frames
- (NSString *)starveHint {
    NSString *who = _sourceInfo.kind == "camera" ? @"the camera" : @"the card";
    if (_hasCap && _cap.mismatch) // the device runs something else than was set: no use changing ports or layouts
        return [NSString stringWithFormat:@"macos runs %@ at %s, not the chosen %s: choose the format again, and if it stays send Help → Copy Debug Report",
                                          who, _cap.active.c_str(), _cap.asked.c_str()];
    const std::vector<Choice> *l = [self curLayouts];
    bool packedOffer = l && [self curLayout].empty();
    NSString *head = [NSString stringWithFormat:@"%@ delivers %d of %.0f frames a second in this format: ", who, _starveGot, _fps];
    if (packedOffer) return [head stringByAppendingFormat:@"try Source → Format → %@, a lower format, or a usb 3 port without a hub", ns(l->front().name)];
    return [head stringByAppendingString:@"try a lower format in Source → Format, or a usb 3 port without a hub"];
}

// what the device itself delivered last second, for the log and the debug report
- (NSString *)capText {
    const CaptureCounts &c = _cap;
    NSMutableString *t = [NSMutableString stringWithFormat:@"%d frames from the device", c.frames];
    if (c.steps && c.stepMed > 0)
        [t appendFormat:@", its timestamps %.1f ms apart (most %.1f-%.1f, %.1f-%.1f) = %.2f a second", c.stepMed * 1000, c.stepLo * 1000, c.stepHi * 1000, c.stepMin * 1000, c.stepMax * 1000, c.stepMean > 0 ? 1 / c.stepMean : 0];
    [t appendFormat:@" | dropped by avfoundation: late %d, out of buffers %d, discontinuity %d, other %d | no image %d", c.late, c.outOfBuffers, c.discontinuity, c.otherDrop, c.noImage];
    if (!c.active.empty()) [t appendFormat:@" | macos runs %s%@", c.active.c_str(), c.mismatch ? [NSString stringWithFormat:@", asked %s", c.asked.c_str()] : @""];
    return t;
}

// a capture card whose frames stay well under its format's rate (under 70 % for 3 s) while the gpu keeps up and
// nothing is thrown away here: the card itself sends too few. cheap usb cards do this with uncompressed 1080p60.
// cameras are not watched (they lower their rate in low light), nor a signal that is evenly slower by the device's own
// clock at a rate sources send (24/25/30 into a 60 format)
- (void)checkStarved:(const renderer::Stats &)s {
    const CaptureCounts &c = _cap;
    int drops = _hasCap ? c.drops() : 0, got = s.in + s.rolled;
    double gpu = s.gpuN ? s.gpuSum / s.gpuN : 0, budget = _fps > 0 ? 1000 / _fps : 0;
    bool watch = _source && _hasCap && _sourceInfo.kind != "camera" && _status.state == SourceState::Running && _fps > 0 && s.in > 0;
    bool low = watch && got < 0.7 * _fps && drops <= 0.05 * _fps && gpu < budget;
    capcheck::Steps st;
    st.n = c.steps; st.mean = c.stepMean; st.med = c.stepMed; st.lo = c.stepLo; st.hi = c.stepHi;
    if (low && !c.mismatch && capcheck::evenSignalRate(st, _fps)) { // macos running another rate than asked is never the signal's
        if (!_signalRateNoted) logPin("source: %.2f frames a second, evenly by the device's clock, in a %.2f format: the signal's own rate, no hint", 1 / c.stepMean, _fps);
        _signalRateNoted = true;
        low = false;
    }
    _starveRun = low ? _starveRun + 1 : 0;
    _starveOk = low ? 0 : _starveOk + 1;
    if (low) _starveGot = got;
    if (_starved && _starveOk >= 2) { _starved = false; logLine("source: frames back at the format's rate"); }
    if (_starved || _starveRun < 3) return;
    _starved = true;
    NSString *hint = [self starveHint];
    if (!_starvePinned) logPin("source: starved, %d of %.0f frames a second (drops %d, gpu %.1f of %.1f ms): %s", got, _fps, drops, gpu, budget, hint.UTF8String); // the first one kept: a card at the edge would push the start facts out
    else logLine("source: starved, %d of %.0f frames a second (drops %d, gpu %.1f of %.1f ms): %s", got, _fps, drops, gpu, budget, hint.UTF8String);
    _starvePinned = true;
    // hidden, off by default: once per source and run, switch to the compressed layout by itself. only while the
    // user has never chosen a layout for this source, and macos runs what was asked
    const std::vector<Choice> *l = [self curLayouts];
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if ([d boolForKey:@"autoCompressed"] && l && !c.mismatch && ![d dictionaryForKey:@"layouts"][ns(_sourceId)] && !_autoPacked.count(_sourceId)) {
        _autoPacked.insert(_sourceId);
        int was = got;
        double fps = _fps;
        std::string name = l->front().name;
        [self setPerSource:@"layouts" value:ns(l->front().id)]; // restarts the source
        [self say:[NSString stringWithFormat:@"switched to %@: the card delivered only %d of %.0f frames a second uncompressed. Source → Format → Uncompressed goes back", ns(name).lowercaseString, was, fps]];
        return;
    }
    if (!gSet.overlay) [self say:hint]; // with the overlay up the hint is its own line under the numbers
}

- (void)applyRefresh {
    bool fs = _goingFull || (_win.styleMask & NSWindowStyleMaskFullScreen) != 0;
    // a source that is (re)starting keeps the matched mode: giving it back and taking it again is two black re-syncs
    if (!_hadFrames || _fps <= 0) { if (!_source) display::apply(_win.screen, 0, 0, fs); return; }
    display::apply(_win.screen, _fps, gSet.rate == 2 && rateRuns() ? 0 : gSet.refresh.load(), fs); // any rate 2 follows the screen's own rate: not switched, while it can run
}


static NSString *oo(bool b) { return b ? @"on" : @"off"; }

// why frame generation is on and makes nothing, in a few words. nil: it is generating
- (NSString *)genWhy:(const renderer::Stats &)s {
    if (gSet.passthrough) return @"off in plain passthrough";
    if (!framegen::available()) return @"not available on this macos (needs macos 26 and apple silicon)";
    if (rateRuns() && gSet.rateBlend && blocks::refused()) return [@"blend is the block generator's and it did not start: " stringByAppendingString:@(blocks::note())]; // see tick: no other generator stands in
    const char *st = framegen::status();
    if (!strcmp(st, "starting")) return @"starting";
    if (*st && renderer::genFitNow() == -1) { fit::Limit l = framegen::limit(); return [NSString stringWithFormat:@"failed, too large for apple's interpolator, and no size it takes is near this picture's shape and at least half its size (it takes up to %d a side, %ld pixels%s)", l.dim, l.px, framegen::limitLearned() ? ", learned from its refusal" : ""]; } // genFit on, and no size found
    if (*st && !gSet.genFit && !framegen::model() && framegen::limitLearned()) { // off: the size it refused stays refused (until off and on)
        int w, h, fw, fh, up, sw, sh;
        renderer::lastSize(w, h, fw, fh, up);
        if (renderer::genSizeNow(sw, sh)) { w = sw; h = sh; }
        fit::Limit l = framegen::limit();
        if (w && !fit::within(w, h, l)) return [NSString stringWithFormat:@"failed, %d×%d is too large for apple's interpolator on this mac (it takes up to %ld pixels, learned from its refusal): turn on fit larger sources", w, h, l.px];
    }
    if (*st) return [@"failed, " stringByAppendingString:@(st)];
    if (s.gen > 0) return nil;
    if (!s.in) return @"no picture";
    if (!s.real) return @"the picture is still";
    if (gSet.rate == 6 && rateRuns()) return @"output rate: source rate, nothing in between";
    if (s.repeats * 4 < s.in && !rateRuns()) // any rate fills gaps of any length. a card sending too few: say that instead
        return _starved ? [NSString stringWithFormat:@"the card sends only %d of %.0f frames a second", _starveGot, _fps]
             : !gSet.repeatTol && ![self curLayout].empty() ? @"source sends no repeated frames (compressed: a repeat is unpacked a little differently, try tolerant repeats, P)" // mjpeg noise hides repeats
             : @"source sends no repeated frames";
    if (s.genSkipped) return @"too much changes from frame to frame";
    if (s.genBack) return @"the metalfx generator handed back the real frame (a cut or a fast turn)";
    if (s.genLate) return @"generated frames not ready in time";
    return @"waiting for a pair of frames";
}

// any rate: slots that fell back to a real frame because this generator only makes the middle of a gap
- (NSString *)rateNote:(const renderer::Stats &)s {
    return renderer::rateInfo().on && s.slotMid ? [onlyMiddle(framegen::model()) stringByAppendingString:@": pick block matching or blend"] : nil;
}

// new frames in the signal's frames, as counted this second
- (NSString *)cadence:(const renderer::Stats &)s {
    int in = roundRate(s.in), real = roundRate(s.real);
    if (s.in && renderer::assuming30()) return [NSString stringWithFormat:@"%d frames, every other one taken for a repeat (assume 30 fps)", in]; // assumed, not counted
    NSString *what = !s.in ? @"" : !s.real ? @" (still picture)" : _starved ? @" (too few frames from the card)" : s.repeats * 4 < s.in ? @" (no repeated frames)" : abs(2 * real - in) <= 2 ? @" (every frame comes twice)" : @"";
    return [NSString stringWithFormat:@"%d in %d%@", real, in, what];
}

// the order line: what the frames drawn this second went through, in the order it happened. a stage that is switched
// on and did not run is named with the reason
// side bars: there are some, the window leaves room around the picture
static bool sideBarsNow() {
    int w, h, fw, fh, up;
    renderer::lastSize(w, h, fw, fh, up);
    CGSize d = renderer::layer().drawableSize;
    int ca[4] = {}, cs[4] = {};
    renderer::cropRects(ca, cs);
    if (cs[2] > 0) return cs[2] < d.width || cs[3] < d.height;
    return w && (fw < d.width || fh < d.height);
}
static NSString *sideDimName() { float v = gSet.sideDim; return v > 0.78f ? @"very dark" : v > 0.62f ? @"dark" : v > 0.47f ? @"medium" : @"light"; }
- (NSArray<NSString *> *)orderParts:(const renderer::Stats &)s {
    int w, h, fw, fh, up;
    renderer::lastSize(w, h, fw, fh, up);
    using namespace renderer; // kDid*, kSt*
    NSMutableArray<NSString *> *o = [NSMutableArray new];
    bool pass = gSet.passthrough;
    auto did = [&](int i) { return s.did[i] > 0; };
    if (!s.in && !s.drawn) return @[@"no picture yet"];
    [o addObject:h ? [NSString stringWithFormat:@"input %dp%@", h, gSet.repeatTol && !pass ? @" (tolerant repeats)" : @""] : @"input"];
    if (effNoise() || (gSet.denoise && !pass && !(gSet.chain & kChainSet))) [o addObject:_noiseN ? @"noise filter" : *noise::status() ? [NSString stringWithFormat:@"noise filter idle: %s", noise::status()] : @"noise filter idle"];
    int en = gSet.enhance, ran = renderer::enhanceRan();
    NSString *net = [NSString stringWithFormat:@"enhance (%@%@%@%@)", @(nets::name(ran ?: en)).lowercaseString, gSet.enhanceReal ? @", real frames only" : @"", gSet.enhanceHold ? @", steady" : @"", nets::half(ran ?: en) ? @", half" : @""];
    if (did(kDidPreD)) [o addObject:@"dither removal"];
    if (did(kDidPreE)) [o addObject:net];
    // the interpolator works on the frames as they came, before levels
    if (gSet.frameGen && !pass) {
        NSString *why = [self genWhy:s];
        int gm = framegen::model();
        NSString *by = gm == 4 ? @", metalfx with motion vectors" : gm == 3 ? [NSString stringWithFormat:@", block matching%@%@%@%@%@%@%@%@%@", gSet.genShift ? gSet.genShiftFade ? @", shift first through fades" : @", shift first" : @"", gSet.genDoubt ? @", one side" : @"", gSet.genSmallFast ? @", small fast things" : @"", gSet.genFallback && renderer::rateInfo().on ? @", soft where bad" : @"", gSet.genSides ? @", one side steady" : @"", gSet.genOutline ? @", character whole" : @"", gSet.genHudErase ? blocks::erasedShare() == 0 ? @", still things out (nothing still)" : @", still things out" : @"", gSet.genCutGuard && renderer::rateInfo().on ? @", real frame at a cut" : @"", gSet.genSharp ? @", sharp" : @""]
                     : gm ? [NSString stringWithFormat:@", second generator at %d lines", gm == 2 ? 720 : 480] : *framegen::modelNote() ? [NSString stringWithFormat:@", apple's: %s", framegen::modelNote()] : @"";
        bool rateOn = renderer::rateInfo().on; // set but not running (another picture format, starting): the usual schedule names it
        bool ahead = gSet.genAhead && renderer::aheadWhy() == guess::kActs; // block matching's, with what a guess is made with (renderer::aheadHow)
        if (ahead) by = [NSString stringWithFormat:@", block matching%@%@", gSet.genShift ? gSet.genShiftFade ? @", shift first through fades" : @", shift first" : @"", gSet.genHudErase ? blocks::erasedShare() > 0 ? @", still things out" : @", still things out (nothing still)" : @""];
        if (rateOn) by = gSet.rateBlend ? @", blend" : by;
        if (rateOn && !gm && !gSet.rateBlend && framegen::multiActs()) by = [by stringByAppendingString:@", every in-between"];
        NSString *rt = rateOn ? [@"output rate: " stringByAppendingString:rateText()] : nil;
        if (rt && why && gSet.rate == 6) [o addObject:[NSString stringWithFormat:@"frame generation (%@)", rt]]; // nothing in between is what was asked
        else if (!why) [o addObject:[NSString stringWithFormat:@"frame generation (%@%@%@%@%@%@)", rt ?: ahead ? @"guess ahead" : renderer::deepNow() ? @"in turns" : gSet.early ? @"early" : @"tick", by,
                               renderer::genSmallNow() ? [NSString stringWithFormat:@", at %dp%@%@", kGenSmallH[renderer::genSmallNow()], renderer::detailNow() && detail::usable() ? gSet.genTrust ? @", detail, trust" : @", detail" : @"", renderer::genFitNow() == 1 ? @" (fitted)" : @""] : fitAt(), gSet.hudLock ? @", hud lock" : @"", gSet.cutTest ? @", cut test" : @"",
                               gSet.hudN ? [NSString stringWithFormat:@", %d hud area%s", gSet.hudN.load(), gSet.hudN == 1 ? "" : "s"] : @""]];
        else if ([why isEqual:@"starting"]) [o addObject:@"frame generation starting"];
        else [o addObject:[@"frame generation idle: " stringByAppendingString:[why componentsSeparatedByString:@" ("].firstObject]];
    }
    if (gSet.assume30) [o addObject:renderer::assuming30() ? @"assume 30 fps active" : @"assume 30 fps idle"];
    if (gSet.repeatAlt && !renderer::assuming30()) [o addObject:renderer::repeatAltLocked() ? @"repeats by rhythm taken" : @"repeats by rhythm idle"];
    [o addObject:renderer::fullRange() ? @"levels (full range)" : @"levels (video range)"];
    if (gSet.chromaReal && !pass) [o addObject:renderer::chromaRealNow() == 1 ? @"real frames' colour" : @"real frames' colour idle"];
    if (gSet.chromaLuma && !pass) [o addObject:renderer::cflState() < 0 ? @"colour from brightness idle: could not be set up" : renderer::cflState() != 1 ? @"colour from brightness setting up" : @"colour from brightness"];
    if ((gSet.chromaCb != 0 || gSet.chromaCr != 0) && !pass) [o addObject:renderer::sitePosState() == 1 ? @"colour position" : @"colour position idle"];
    if (std::string m = sitemeasure::text(sitemeasure::now()); !m.empty()) [o addObject:[@"colour position " stringByAppendingString:ns(m)]];
    if (gSet.chromaExact && !pass) [o addObject:renderer::readOnceState() == 1 ? @"colour read once" : @"colour read once idle"];
    bool anyNet = did(kDidPreE) || did(kDidE0) || did(kDidE1) || did(kDidE2);
    if (did(kDidE1)) [o addObject:net];
    if (did(kDidD)) [o addObject:@"dither removal"];
    if (gSet.stabilise && !pass) [o addObject:renderer::stabRan() ? @"stabilise" : gSet.frameGen && ![self genWhy:s] ? @"stabilise idle: steps aside while frames are made" : @"stabilise idle"];
    if (did(kDidE0)) [o addObject:net];
    if (en && !pass && !anyNet) {
        const char *st = en > nets::count() ? "no such net" : nets::status(en);
        [o addObject:renderer::rateInfo().on ? @"enhance idle: not after frame generation with an output rate, made and real frames would differ in sharpness"
                     : !strcmp(st, "starting") ? @"enhance starting" : *st ? [NSString stringWithFormat:@"enhance idle: %@", @(st)] : @"enhance idle"];
    }
    NSString *sharp = [NSString stringWithFormat:@"sharpen %.1f", effSharpen()];
    if (did(kDidSharpFirst)) [o addObject:sharp];
    static NSString *const kUp[] = {@"plain", @"metalfx", @"apple super resolution", @"edge-aware fsr 1", @"edge-aware sgsr 1", @"hashed filters"};
    int best = 0, want = gSet.upscale;
    for (int i = 1; i <= 5; i++) if (s.did[kDidUp + i] > (best ? s.did[kDidUp + best] : 0)) best = i;
    if (best) {
        NSString *t = [NSString stringWithFormat:@"%@ %d×%d%@", kUp[best], fw, fh, gSet.superSample ? @" (supersample)" : @""];
        if (want == 2 && best != 2) t = [t stringByAppendingFormat:@" (apple super resolution %s)", srYields() ? (rateRuns() && gSet.srWithGen ? "waits while made frames go up" : "waits while frame generation is on") : anyNet && effFrameGen() ? "steps aside for the enhance net while frame generation is on" : *superres::status() ? superres::status() : "was late"];
        [o addObject:t];
    } else if (!pass && w) {
        bool larger = fw > w && fh > h;
        if (want && !larger) [o addObject:[kUp[want] stringByAppendingString:@" idle: window not larger than source"]];
        else if (want && anyNet) [o addObject:[kUp[want] stringByAppendingString:@" idle: enhance made the larger picture"]];
        else if (want) [o addObject:[kUp[want] stringByAppendingString:@" idle"]];
        if (!anyNet && fw != w) [o addObject:[NSString stringWithFormat:@"plain %@ %d×%d", fw > w ? @"upscale" : @"shrink", fw, fh]];
    }
    if (did(kDidE2)) [o addObject:net];
    if (did(kDidDown)) [o addObject:[NSString stringWithFormat:@"shrink %d×%d", fw, fh]];
    if (gSet.banding && !pass) [o addObject:[@"banding removal " stringByAppendingString:levelText(gSet.banding, renderer::bandState())]];
    if (gSet.look && !pass) [o addObject:[NSString stringWithFormat:@"look %s", kLookName[gSet.look]]];
    if (gSet.clarity && !pass) [o addObject:[@"clarity " stringByAppendingString:levelText(gSet.clarity, renderer::clearState())]];
    if (gSet.grain > 0 && !pass) [o addObject:[NSString stringWithFormat:@"grain %.2f", gSet.grain.load()]];
    if (did(kDidSharp)) [o addObject:sharp];
    if (gSet.sideFill && !pass && sideBarsNow()) [o addObject:gSet.sideFill == 1 ? @"side bars grey" : gSet.sideFill == 3 ? (gSet.sideStretch > 0 || gSet.rate != 0 || renderer::cropOn() ? @"side bars canvas, glow only" : @"side bars canvas") : @"side bars glow"];
    if (renderer::cropOn() && !pass) [o addObject:@"letterbox crop"];
    { float sr = 1, sc = 0; renderer::stretchNow(sr, sc); if (sr > 1.001f && !pass) [o addObject:@"side stretch"]; }
    if (gSet.freeze) [o addObject:@"frozen"];
    [o addObject:pass ? @"screen (plain passthrough: all else is off)" : gSet.ptsTime || renderer::rateClock() ? @"screen (capture clock)" : @"screen"];
    return o;
}

// gpu ms per stage and drawn frame. what ran between our own passes is the net, metalfx, or both
- (NSArray<NSString *> *)stageParts:(const renderer::Stats &)s {
    using namespace renderer; // kDid*, kSt*
    NSMutableArray<NSString *> *o = [NSMutableArray new];
    if (!s.stageN || !s.gpuN) return o;
    bool net = s.did[kDidPreE] || s.did[kDidE0] || s.did[kDidE1] || s.did[kDidE2], fx = s.did[kDidUp + 1] > 0;
    double v[kStN];
    for (int i = 0; i < kStN; i++) v[i] = s.stage[i] / s.gpuN;
    if (!net) v[kStEnhance] = 0; // the gap in front of dither removal, with nothing in it
    if (net != fx) { v[net ? kStEnhance : kStUpscale] += v[kStBetween]; v[kStBetween] = 0; }
    else if (!net) v[kStBetween] = 0;
    static NSString *const kName[kStN] = {@"convert", @"dither", @"enhance", @"upscale", @"net+scale", @"shrink", @"sharpen", @"overlay", @"stabilise", @"banding", @"clarity"};
    for (int i = 0; i < kStN; i++) if (v[i] >= 0.005) [o addObject:[NSString stringWithFormat:@"%@ %.1f", i == kStSharpen && effSharpen() <= 0 ? @"output" : kName[i], v[i]]];
    return o;
}
- (double)stageSum:(const renderer::Stats &)s { double t = 0; for (double x : s.stage) t += x; return t; }

// the order line and the hint, wrapped to the overlay's width, without a label column
- (NSArray<NSString *> *)orderLines:(const renderer::Stats &)s cols:(NSUInteger)cols {
    NSMutableArray<NSString *> *o = [NSMutableArray new], *out = [NSMutableArray new];
    addLine(o, @"", [self orderParts:s], @" → ", cols + kLabelW);
    for (NSString *l in o) [out addObject:[l substringFromIndex:MIN(kLabelW, l.length)]];
    return out;
}
- (NSArray<NSString *> *)wrap:(NSString *)t cols:(NSUInteger)cols {
    NSMutableArray<NSString *> *o = [NSMutableArray new], *out = [NSMutableArray new];
    addLine(o, @"", @[t], @" ", cols + kLabelW);
    for (NSString *l in o) [out addObject:[l substringFromIndex:MIN(kLabelW, l.length)]];
    return out;
}

// the compare view's captions: one per strip, centred in it, as wide as the picture
- (void)updateLabels {
    std::string names = renderer::compareNames();
    int w, h, fw, fh, up;
    renderer::lastSize(w, h, fw, fh, up);
    if (names.empty() || fw < 64) { renderer::setLabels(nil); return; }
    NSArray<NSString *> *parts = [@(names.c_str()) componentsSeparatedByString:@"|"];
    CGFloat sc = _win.backingScaleFactor ?: 1;
    NSDictionary *at = @{NSFontAttributeName: [NSFont monospacedSystemFontOfSize:11 * sc weight:NSFontWeightSemibold], NSForegroundColorAttributeName: NSColor.whiteColor};
    size_t tw = (size_t)fw, th = (size_t)(22 * sc);
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(NULL, tw, th, 8, tw * 4, cs, kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
    double sw = (double)tw / parts.count;
    for (NSUInteger i = 0; i < parts.count; i++) {
        NSString *t = gSet.compare <= 5 ? parts[i] : [NSString stringWithFormat:@"%lu  %@", (unsigned long)i + 1, parts[i]];
        NSSize z = [t sizeWithAttributes:at];
        if (z.width > sw - 8 * sc) { t = [NSString stringWithFormat:@"%lu", (unsigned long)i + 1]; z = [t sizeWithAttributes:at]; } // too narrow for the name: the number, the overlay has the names
        NSRect r = NSMakeRect(i * sw + (sw - z.width) / 2 - 5 * sc, 2 * sc, z.width + 10 * sc, th - 4 * sc);
        [[NSColor colorWithWhite:0 alpha:0.7] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:r xRadius:4 * sc yRadius:4 * sc] fill];
        [t drawAtPoint:NSMakePoint(r.origin.x + 5 * sc, r.origin.y + (r.size.height - z.height) / 2) withAttributes:at];
    }
    [NSGraphicsContext restoreGraphicsState];
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:tw height:th mipmapped:NO];
    id<MTLTexture> tex = [renderer::layer().device newTextureWithDescriptor:d];
    [tex replaceRegion:MTLRegionMake2D(0, 0, tw, th) mipmapLevel:0 withBytes:CGBitmapContextGetData(ctx) bytesPerRow:tw * 4];
    CGContextRelease(ctx); CGColorSpaceRelease(cs);
    renderer::setLabels(tex);
}

// the overlay fits the picture's height: laid out at 11 points, and if it is taller than the room, again smaller (the
// columns get wider too, so fewer values wrap), down to 8 points. still too tall there: the switches' table is left
// out and a line says so, the header, the legend and the hint stay
static const CGFloat kOvlPt = 11, kOvlPtMin = 8;
- (void)updateOverlay:(const renderer::Stats &)s gen:(const framegen::Stats &)g sr:(const superres::Stats &)r {
    [self updateLabels];
    // the size it fitted at last time, while the picture's height and the scale are the same: one layout a second.
    // it starts again from 11 only when they change, or when it fitted smaller and now has fewer lines than then
    int w, h, fw, fh, up;
    renderer::lastSize(w, h, fw, fh, up);
    double H = gOvlTestW ? gOvlTestH : fh, sc = gOvlTestW ? gOvlTestScale : (_win.backingScaleFactor ?: 1);
    bool same = _ovlPt > 0 && H == _ovlH && sc == _ovlScale;
    CGFloat pt = same ? _ovlPt : kOvlPt;
    for (int i = 0; i < 24; i++) { // 11 to 8 in quarter points is 12 steps at most, and one start over
        CGFloat need = [self buildOverlay:s gen:g sr:r pt:pt small:false final:pt <= kOvlPtMin];
        if (need <= 0) { // drawn (or nothing to draw)
            if (same && pt < kOvlPt && _ovlLines < _ovlLinesAt) { same = false; pt = kOvlPt; continue; } // room to grow, maybe
            _ovlPt = pt; _ovlH = H; _ovlScale = sc; _ovlLinesAt = _ovlLines;
            return;
        }
        pt = fmax(kOvlPtMin, fmin(pt - 0.25, floor(pt * need * 4) / 4)); // need: the share of the height that fits; quarter points
    }
}
// lays the overlay out at pt points. returns 0 when it was drawn, else (too tall, not final) the share of its height
// that fits. final and still too tall: drawn without the switches' table
- (CGFloat)buildOverlay:(const renderer::Stats &)s gen:(const framegen::Stats &)g sr:(const superres::Stats &)r pt:(CGFloat)pt small:(bool)small final:(bool)final {
    bool hinting = _hint && nowSec() < _hintUntil;
    if (!gSet.overlay && !hinting) { renderer::setHud(nil); return 0; }
    bool full = gSet.overlayFull && !small;
    int w, h, fw, fh, up;
    renderer::lastSize(w, h, fw, fh, up);
    CGFloat scaleF = _win.backingScaleFactor ?: 1;
    if (gOvlTestW) { w = 1920; h = 1080; fw = gOvlTestW; fh = gOvlTestH; scaleF = gOvlTestScale; }
    NSFont *font = [NSFont monospacedSystemFontOfSize:pt * scaleF weight:NSFontWeightMedium];
    NSDictionary *attrs = @{NSFontAttributeName: font, NSForegroundColorAttributeName: NSColor.whiteColor};
    size_t pad = (size_t)(10 * scaleF);
    // as many characters as the picture is wide (the renderer leaves 12 points around the overlay)
    double room = (fw > 0 ? fw : _view.bounds.size.width * scaleF) - 2 * 12 * scaleF - 2 * pad;
    // what fits. the table may use it all. never under 48: one row of the table (a dot, a key, a name, a value) is about
    // that wide, so a narrower picture (under about 280 points with the margins, at 8 points) cannot show it whole whatever the
    // wrap; there the renderer cuts the overlay at the picture's edge, the output rate's lines included
    NSUInteger wide = (NSUInteger)fmax(48, floor(room / [@"0" sizeWithAttributes:attrs].width));
    NSUInteger cols = MIN((NSUInteger)140, wide); // and no wider than reads well
    // two sizes: compact is the order line and one line of numbers, full adds every switch as a row in two columns
    // (key, name, what it is set to). off is dimmed, so what is on stands out
    NSColor *dim = [NSColor colorWithWhite:0.6 alpha:1], *faint = [NSColor colorWithWhite:0.52 alpha:1], *keyC = [NSColor colorWithRed:0.55 green:0.8 blue:1 alpha:1],
            *idleC = [NSColor colorWithRed:1 green:0.75 blue:0.4 alpha:1], *hintC = [NSColor colorWithRed:1 green:0.86 blue:0.45 alpha:1];
    NSMutableAttributedString *text = [NSMutableAttributedString new];
    auto put = [&](NSString *t, NSColor *c) {
        NSMutableDictionary *at = [attrs mutableCopy];
        at[NSForegroundColorAttributeName] = c;
        [text appendAttributedString:[[NSAttributedString alloc] initWithString:t attributes:at]];
    };
    auto fit = [](NSString *t, NSUInteger n) { // exactly n wide
        if (t.length > n) return [[t substringToIndex:n - 1] stringByAppendingString:@"…"];
        return [t stringByPaddingToLength:n withString:@" " startingAtIndex:0];
    };
    if (gSet.overlay) {
    NSString *why = gSet.frameGen ? [self genWhy:s] : nil;
    int gmSet = gSet.genModel, gmNow = framegen::model();
    int gs = gSet.genStill;
    const bool guessing = gSet.genAhead && renderer::aheadWhy() == guess::kActs;
    NSString *still = guessing && gs != 1 && gs < 4 ? @"soft, in guesses" : gs == 0 ? @"exact" : gs == 1 ? @"soft" : gs == 2 ? @"by motion" : gs == 3 ? @"by motion, soft" : @"not kept (test)";
    NSString *levels = gSet.levels == 1 ? @"video range" : gSet.levels == 2 ? @"full range" : renderer::fullRange() ? @"full range (auto)" : @"video range (auto)";
    if (s.in) levels = [levels stringByAppendingFormat:@", darkest %d", s.darkest]; // 16 on black = the source sends video range
    NSString *scale = w ? [NSString stringWithFormat:@"%d×%d → %d×%d %@", w, h, fw, fh, upscalerText(up, s, r).lowercaseString] : @"–";
    // the line says what ran. when that is not the one chosen with M, say which is chosen and why it is idle: the
    // key looked dead in a window no larger than the source
    static NSString *const kUp[] = {@"plain", @"metalfx", @"apple sr", @"edge-aware fsr 1", @"edge-aware sgsr 1", @"hashed filters"};
    int want = gSet.upscale;
    if (w && gSet.passthrough) scale = [scale stringByAppendingFormat:@" (%@ chosen, off in passthrough)", kUp[want]];
    else if (renderer::enhanceRan()) { if (want && !up && fw > w) scale = [scale stringByAppendingFormat:@" (in place of %@)", kUp[want]]; }
    else if (w && want && (fw <= w || fh <= h)) scale = [scale stringByAppendingFormat:@" (%@ chosen, idle: the picture is not larger than the source)", kUp[want]];
    double gpu = s.gpuN ? s.gpuSum / s.gpuN : 0, budget = _fps > 0 ? 1000 / _fps : 0;
    NSString *gpuT = [NSString stringWithFormat:@"%.1f of %.1f ms a frame (%.0f%%)", gpu, budget, budget > 0 ? 100 * gpu / budget : 0];
    NSArray<NSString *> *stages = [self stageParts:s];
    if (gOvlTestW) stages = @[@"convert 0.3", @"dither 0.3", @"enhance 1.2", @"upscale 3.6", @"net+scale 2.1", @"shrink 0.4", @"sharpen 0.2", @"overlay 0.1", @"stabilise 0.5", @"banding 0.4", @"clarity 0.2"]; // --self-test: a running picture's
    { // the chain left to right as it ran: each step with a dot (green ran, amber on but idle) and its key
        NSColor *ranC = [NSColor colorWithRed:0.45 green:0.9 blue:0.5 alpha:1];
        static NSString *const kKey[][2] = {{@"noise filter", @"D"}, {@"dither removal", @"B"}, {@"enhance", @"N"}, {@"frame generation", @"G"}, {@"levels", @"R"}, {@"sharpen", @"[ ]"}, {@"look", @"."},
                                            {@"plain", @"M"}, {@"metalfx", @"M"}, {@"apple super", @"M"}, {@"edge-aware", @"M"}, {@"hashed", @"M"}};
        NSArray<NSString *> *parts = [self orderParts:s];
        NSUInteger col = 0;
        for (NSUInteger i = 0; i < parts.count; i++) {
            NSString *t = parts[i], *key = nil;
            for (auto &k : kKey) if ([t hasPrefix:k[0]]) key = k[1];
            bool idle = [t containsString:@" idle"] || [t hasSuffix:@"starting"], ends = [t hasPrefix:@"input"] || [t hasPrefix:@"screen"] || [t isEqual:@"no picture yet"]; // input and screen are not steps
            NSUInteger len = t.length + (ends ? 0 : 2) + (key ? key.length + 1 : 0) + (i ? 3 : 0);
            if (col && col + len > cols) { put(@"\n", dim); col = 0; }
            if (i) { put(@" → ", faint); col += 3; }
            if (!ends) put(idle ? @"◐ " : @"● ", idle ? idleC : ranC);
            if (key) put([key stringByAppendingString:@" "], keyC);
            put(t, ends ? dim : idle ? idleC : NSColor.whiteColor);
            col += len - (i ? 3 : 0);
        }
        put(@"\n", dim);
    }
    double vg = renderer::rateInfo().on && s.cNewN ? s.cNewSum / s.cNewN : s.toGlassN ? s.toGlassSum / s.toGlassN : 0; // any rate: glass - content, as the audio
    double delay = vg > 0 ? vg + (s.lagN ? s.lagSum / s.lagN : 0) : 0;
    renderer::RateInfo ri = renderer::rateInfo(); // (the cushion: part of the delay, held on purpose to ride out dropped frames)
    put([NSString stringWithFormat:@"%d fps in, %d new   delay %@%@   gpu %@", s.in, s.real, delay > 0 ? [NSString stringWithFormat:@"%.0f ms", delay] : @"-", // -: nothing new reached the screen
                                   ri.on && ri.cushion > 0 && delay > 0 ? [NSString stringWithFormat:@" (%.0f held for drops)", ri.cushion * 1000] : @"", gpuT], dim);
    if (gSet.audioMute) put(@"   muted", idleC); // meyra's own volume, only when it is not full
    else if (audioout::percent(gSet.audioVol) < 100) put([NSString stringWithFormat:@"   vol %d %%", audioout::percent(gSet.audioVol)], dim);
    if (gSet.audioCushion == audioout::kCushionAuto && audio::running() && audio::autoDepth() >= 0) put([NSString stringWithFormat:@"   sound +%.0f ms for stalls (automatic)", audio::autoDepth() * 1000], dim);
    else if (gSet.audioCushion && gSet.audioCushion != audioout::kCushionAuto && audio::running()) put([NSString stringWithFormat:@"   sound +%.0f ms for stalls", audioout::cushion(gSet.audioCushion) * 1000], dim);
    NSString *outT = nil, *noteT = nil; // any rate: lines of their own, wrapped to the width (they ran past a small window's edge)
    if (ri.on) { // any rate: what went up this second, by kind. nearer real: the in-between was never asked for
        int all = s.slotReal + s.slotGen + s.slotLate + s.slotFall + s.slotHold;
        outT = ([NSString stringWithFormat:@"out %d /s: %d real %d made %d nearer real %d late %d held%@%@%@", all, s.slotReal, s.slotGen, s.slotFall, s.slotLate, s.slotHold,
                                       s.drained || s.yielded ? [NSString stringWithFormat:@" %d left out", s.drained + s.yielded] : @"",
                                       ri.even ? [NSString stringWithFormat:@", late evened: %.1f %% speed, %+.0f ms", ri.speed * 100, ri.level * 1000] : @"",
                                       ri.screen > 0 ? [NSString stringWithFormat:@", the screen takes %.0f /s", ri.screen] : ri.hz > 0 ? [NSString stringWithFormat:@", screen %.2f hz", ri.hz] : @""]);
        noteT = [self rateNote:s] ?: why ? [@"not generating: " stringByAppendingString:why] : nil;
    } else if (gSet.frameGen) put([NSString stringWithFormat:@"   %@", why ? [@"not generating: " stringByAppendingString:why] : [NSString stringWithFormat:@"generating %d /s%@", s.gen, s.genBack ? [NSString stringWithFormat:@", %d handed back", s.genBack] : @""]], why ? idleC : dim);
    if (gOvlTestW) { // --self-test: a running output rate's longest numbers and its note, as a picture gives them
        outT = @"out 120 /s: 60 real 58 made 2 nearer real 1 late 3 held 2 left out, late evened: 99.9 % speed, +12 ms, the screen takes 120 /s";
        noteT = @"apple's makes only the middle (every in-between: idle: this source is over 1536×864 and generate at cannot make it smaller): pick block matching or blend";
    }
    put(gSet.overlayFull ? @"   [H] hide\n" : @"   [H] the switches\n", keyC);
    if (outT) for (NSString *l in [self wrap:outT cols:cols]) put([l stringByAppendingString:@"\n"], dim);
    if (noteT) for (NSString *l in [self wrap:noteT cols:cols]) put([l stringByAppendingString:@"\n"], idleC);
    if (gSet.overlayFull && small) put(@"the switches need a taller window (full screen, or W for a larger size)\n", idleC);
    if (_starved) for (NSString *l in [self wrap:[self starveHint] cols:cols]) put([l stringByAppendingString:@"\n"], idleC); // the card sends too few frames
    { // the ten presets in a row, the one in use lit. changed by hand since: amber, with a mark
        NSColor *onP = [NSColor colorWithRed:0.45 green:0.9 blue:0.5 alpha:1];
        NSUInteger col = 0;
        auto item = [&](NSString *t, NSColor *c) { if (col && col + t.length > cols) { put(@"\n         ", dim); col = 9; } put(t, c); col += t.length; };
        item(@"presets  ", dim);
        for (int i = 1; i <= (int)presets().size(); i++) {
            bool own = [NSUserDefaults.standardUserDefaults dictionaryForKey:[NSString stringWithFormat:@"customPreset%d", i]] != nil;
            NSString *name = own ? @"your own" : @(presets()[i - 1].name);
            if (i == _preset) item([NSString stringWithFormat:@"● %d %@   ", i % 10, name], onP);
            else if (i == _presetWas) item([NSString stringWithFormat:@"◐ %d %@ (changed)   ", i % 10, name], idleC);
            else { NSUInteger c0 = col; (void)c0; if (col && col + name.length + 5 > cols) { put(@"\n         ", dim); col = 9; } put([NSString stringWithFormat:@"%d ", i % 10], keyC); put([name stringByAppendingString:@"   "], faint); col += name.length + 5; }
        }
        put(@"\n", dim);
    }
    if (full) {
        // one row per switch: a dot for its state (green on, amber on but idle, hollow off, small for a choice), the
        // key, the name, a short value. the long story is the hint line. rows sit under what they belong to
        enum { kOff, kOn, kIdle, kPick, kHead, kGap, kInfo };
        struct Row { int st; NSString *key, *name, *val, *cmd; bool more = false; }; // more: the rest of the value above, on a row of its own
        auto sw = [](bool on) { return on ? kOn : kOff; };
        auto ex = [&](int i) { std::string t = renderer::extraText(i, s); return t.rfind("off", 0) == 0 ? kOff : t.rfind("idle", 0) == 0 ? kIdle : kOn; };
        auto word = [](int st) { return st == kOn ? @"on" : st == kIdle ? @"idle" : @"off"; };
        static NSString *const kUpS[] = {@"plain", @"metalfx", @"apple sr", @"fsr 1", @"sgsr 1", @"hashed"};
        bool upIdle = !gSet.passthrough && want && ((renderer::enhanceRan() && !up) || (w && (fw <= w || fh <= h)));
        int en = gSet.enhance;
        bool enOn = en && en <= nets::count() && !gSet.passthrough;
        NSString *enName = enOn ? [@(nets::name(en)).lowercaseString stringByReplacingOccurrencesOfString:@"-" withString:@" "] : @"off";
        int noiseSt = !(gSet.chain & kChainSet ? effNoise() : (int)gSet.denoise) ? kOff : effNoise() && !*noise::status() ? kOn : kIdle;
        int genSt = !gSet.frameGen ? kOff : why ? kIdle : kOn;
        int e0 = ex(0), e1 = ex(1), e2 = ex(2);
        int smallSt = !gSet.genSmall ? kOff : renderer::genSmallNow() ? kOn : kIdle, hudN = gSet.hudN;
        renderer::RateInfo netRi = renderer::rateInfo(); // rateEnhanceMade's row
        int sw4, sh4, sfw4, sfh4, sup4; // metalfx: why its size is idle
        renderer::lastSize(sw4, sh4, sfw4, sfh4, sup4);
        NSString *idle4 = gSet.genSmall >= 2 ? @", idle: metalfx takes 1280×720 only" : sw4 && (sw4 != 1920 || sh4 != 1080) ? @", idle: 1080p sources only" : @", idle";
        NSString *smallT = !gSet.genSmall ? @"full size" : [NSString stringWithFormat:@"%d×%d%@", kGenSmallW[gSet.genSmall], kGenSmallH[gSet.genSmall], smallSt == kIdle ? framegen::model() == 4 ? idle4 : @", idle" : @""];
        // genFit: on while a larger source gets a fitted copy. generate at then says the size it runs at
        int fitHow = renderer::genFitNow(), fitW = 0, fitH = 0;
        bool fitting = fitHow == 1 && renderer::genSizeNow(fitW, fitH);
        if (fitting && !renderer::genSmallNow()) smallT = gSet.genSmall ? [NSString stringWithFormat:@"%d×%d, idle: this source runs at the fitted %d×%d", kGenSmallW[gSet.genSmall], kGenSmallH[gSet.genSmall], fitW, fitH]
                                                                       : [NSString stringWithFormat:@"%d×%d (fitted)", fitW, fitH];
        if (fitting && !renderer::genSmallNow() && !gSet.genSmall) smallSt = kOn;
        int fitSt = !gSet.genFit ? kOff : fitting ? kOn : kIdle;
        NSString *fitT = !gSet.genFit ? @"off" : fitting ? [NSString stringWithFormat:@"on, %d×%d at %d×%d", sw4, sh4, fitW, fitH] : !framegen::available() ? @"idle: apple's generator is not on this mac"
                       : fitHow == -1 ? @"idle: no size apple's generator takes is near this picture's shape and at least half its size"
                       : framegen::model() || (renderer::rateInfo().on && gSet.rateBlend) ? @"idle: apple's generator only" : !sw4 || !gSet.frameGen || gSet.passthrough ? @"idle" : @"idle: the source fits as it is";
        // gendetail: on while generate at 1280x720 runs without the noise filter. how many pairs came back small (late vectors) since launch
        int detSt = !gSet.genDetail ? kOff : renderer::detailNow() && detail::usable() && genSt == kOn ? kOn : kIdle;
        int dw, dh, dfw, dfh, dup;
        renderer::lastSize(dw, dh, dfw, dfh, dup);
        NSString *detT = !gSet.genDetail ? @"off" : !detail::usable() ? @"idle: not on this mac" : gSet.genSmall != 1 ? @"idle: needs 1280×720" : dw && (dw != 1920 || dh != 1080) ? @"idle: 1080p sources only"
                       : effNoise() ? @"idle: noise filter on" : framegen::model() ? @"idle: apple's generator only" : detSt == kIdle ? @"idle" : detail::skipped() ? [NSString stringWithFormat:@"on, %ld small", detail::skipped()] : @"on";
        if (detSt == kOn && rateRuns() && framegen::multiRecent()) detT = [detT stringByAppendingString:@", idle while every in-between makes quarters"];
        int trustSt = !gSet.genTrust ? kOff : detSt == kOn ? kOn : kIdle;
        // the two only act on the early schedule resp. a screen quicker than the source: amber when chosen and idle
        bool usual = gSet.genDeadline == 1, dlOn = genSt == kOn && (gSet.early || renderer::deepNow()), byRate = renderer::rateInfo().on; // the output rate decides: its own budget and holds
        NSString *dlT = [NSString stringWithFormat:@"%@%@", dlOn ? usual ? @"usual" : @"slowest" : usual ? @"by the usual" : @"by the slowest", dlOn ? [NSString stringWithFormat:@", %.1f ms", renderer::genBudgetMs()] : usual ? @", idle" : @""];
        int lateSt = !gSet.genLateNext ? kOff : genSt == kOn && renderer::genLateRoom() ? kOn : kIdle;
        // the value column is narrow: what the net was trained on and half precision get a row of their own
        NSString *enSub = @"";
        if ([enName hasPrefix:@"gta6 "]) { enName = [enName substringFromIndex:5]; enSub = @"gta6"; }
        bool half = enOn && nets::half(en);
        int awakeSt = !gSet.gpuAwake ? kOff : awake::running() ? kOn : kIdle;
        NSString *lv = gSet.levels == 1 ? @"video" : gSet.levels == 2 ? @"full" : renderer::fullRange() ? @"auto: full" : @"auto: video";
        NSString *gm = !gmSet ? @"apple's" : gmSet == 3 ? @"blocks" : gmSet == 4 ? @"metalfx" : [NSString stringWithFormat:@"second, %d", gmSet == 2 ? 720 : 480];
        // the block generator's two switches only act while it makes the frames: amber when on and it does not
        // soft where bad and real frame at a cut act only on the output rate's frames
        bool rateNow = renderer::rateInfo().on;
        // blend in-betweens runs the block generator for its time blend: none of these acts then
        auto blkA = [&](bool on) { return !on ? kOff : gmNow == 3 && genSt == kOn && !(rateNow && gSet.rateBlend) ? kOn : kIdle; }; // a guess is made with it too
        auto blk = [&](bool on) { return on && guessing ? kIdle : blkA(on); }; // for frames in between only
        auto blkR = [&](bool on) { return !on ? kOff : rateNow ? blk(on) : kIdle; };
        auto ooR = [&](bool on) { return on && !rateNow ? @"idle: needs an output rate" : oo(on); };
        // still things out: how much the last pair took out, and say so while nothing has stood still long enough yet
        float erased = blocks::erasedShare();
        bool eraseBad = gSet.genHudErase && blocks::eraseFailed();
        NSString *eraseWord = eraseBad ? @"idle: could not be set up, the log says why" : rateNow && gSet.rateBlend && gSet.genHudErase ? @"idle: blend in-betweens"
                            : !gSet.genHudErase || blk(true) != kOn || erased < 0 ? oo(gSet.genHudErase)
                            : erased < 0.0005f ? @"on, nothing still" : [NSString stringWithFormat:@"on, %.1f%% taken out", erased * 100];
        int grainSt = gSet.grain <= 0 ? kOff : gSet.passthrough ? kIdle : kOn;
        int stabSt = !gSet.stabilise ? kOff : !gSet.passthrough && renderer::stabRan() ? kOn : kIdle; // by what ran: it steps aside while frames are made
        int sideSt = !gSet.sideFill ? kOff : gSet.passthrough || !sideBarsNow() ? kIdle : kOn;
        NSString *sideW = gSet.sideFill == 1 ? @"grey" : gSet.sideFill == 3 ? (gSet.sideStretch > 0 || gSet.rate != 0 || renderer::cropOn() ? @"canvas, glow only" : @"canvas") : @"glow";
        int cropA[4] = {}, cropS[4] = {};
        renderer::cropRects(cropA, cropS);
        int cropSt = !gSet.letterboxCrop ? kOff : gSet.passthrough || gSet.compare || !renderer::cropOn() ? kIdle : kOn;
        float stR = 1, stC = 0;
        renderer::stretchNow(stR, stC);
        int stretchSt = !gSet.sideStretch ? kOff : gSet.passthrough || gSet.compare || stR <= 1.001f ? kIdle : kOn;
        int stretchV = gSet.sideStretch;
        NSString *stretchW = stretchV == 1 ? @"a third" : stretchV == 2 ? @"two thirds" : @"to fill";
        // the two colour switches: their rows only while each is on, the table as before them otherwise
        // compare view: its original half is copied from the picture as converted (1, both switches in it) or drawn plain
        int cr = renderer::chromaRealNow(), cmpO = gSet.compare >= 1 && gSet.compare <= 5 ? renderer::compareOrigNow() : 0, cs = renderer::cflState();
        int chromaRealSt = !gSet.chromaReal ? kOff : !gSet.passthrough && cr == 1 ? kOn : kIdle;
        int fx = renderer::chromaFixState(); // made frames' real pixels from the copy need a build of their own; until then from 4:2:0
        NSString *chromaRealW = chromaRealSt == kOff ? @"off" : chromaRealSt == kOn ? (fx == 2 ? @"on, setting up for made frames" : fx < 0 ? @"on, made frames take 4:2:0 (could not be set up, the log says why)"
                                                                                     : cmpO == 1 ? @"on, in both halves of the compare view" : @"on")
                              : gSet.passthrough ? @"idle: passthrough" : cr == 2 ? @"idle: real frames go up as they came" : cr == 3 ? @"idle: real frames are filtered first"
                              : cr == 4 ? @"idle: the source sends 4:2:0 itself" : cr == 5 ? @"idle: apple super resolution makes 4:2:0 tiles of it" : @"idle";
        int cflSt = !gSet.chromaLuma ? kOff : gSet.passthrough || cs != 1 ? kIdle : kOn;
        NSString *cflW = cflSt == kOff ? @"off" : gSet.passthrough ? @"idle: passthrough" : cs < 0 ? @"idle: could not be set up, the log says why" : cs != 1 ? @"idle: setting up"
                       : renderer::cflNoView() ? @"on, not on frames shown as they came (they take no rgba8 view)" : cmpO == 1 ? @"on, in both halves of the compare view"
                       : cmpO == 2 ? @"on, not in the compare view's original half" : dup == 2 ? @"on, apple super resolution makes 4:2:0 tiles after it"
                       : gSet.chromaExact && renderer::readOnceState() == 3 ? @"on, in place of colour read once" : @"on";
        // colour position and read once: their rows only while set, with why they are idle
        int ps = renderer::sitePosState(), es = renderer::readOnceState();
        int posSt = gSet.chromaCb == 0 && gSet.chromaCr == 0 ? kOff : ps == 1 ? kOn : kIdle;
        NSString *posW = posSt == kOff ? @"off" : [NSString stringWithFormat:@"%@, blue %+.2f red %+.2f", ps == 1 ? @"on" : ps == 2 || ps == 0 ? @"idle: setting up" : ps < 0 ? @"idle: could not be set up, the log says why"
                                                   : ps == 3 ? @"idle: rgb signal, converted here" : ps == 4 ? @"idle: the source sends 4:2:0" : ps == 5 ? @"idle: replay (-chromaReplay YES applies it)"
                                                   : ps == 8 ? @"idle: macos converts the device's own layout" : @"idle: passthrough",
                                                   gSet.chromaCb.load(), gSet.chromaCr.load()];
        // the measurement: its row only while there is something to say
        sitemeasure::Result ms = sitemeasure::now();
        int msSt = ms.state == sitemeasure::kNone && !gOvlTestMeasure ? kOff : ms.state == sitemeasure::kWorking ? kOn : ms.state == sitemeasure::kSure ? kPick : kIdle;
        NSString *msW = ns(sitemeasure::offerText(ms, {gSet.chromaCb, gSet.chromaCr}, siteKind(_sourceId), gSet.passthrough));
        int exSt = !gSet.chromaExact ? kOff : es == 1 ? kOn : kIdle;
        NSString *exW = exSt == kOff ? @"off" : es == 1 ? @"on" : es == 2 || es == 0 ? @"idle: setting up" : es < 0 ? @"idle: could not be set up, the log says why"
                      : es == 3 ? @"idle: colour from brightness reads each sample itself" : es == 4 ? @"idle: 4:2:0 frames (a 4:2:0 source, generation, filter)"
                      : es == 7 ? @"idle: the source's frames take no rgba8 view" : @"idle: passthrough";
        std::vector<Row> pic = {
            {kHead, nil, @"colour", nil, nil},
            {kPick, @"R", @"levels", lv, @"levels"}, {kPick, @"C", @"colour", gSet.colour == 1 ? @"srgb" : gSet.colour == 2 ? @"screen's own" : @"bt.709", @"colour"},
            {posSt, @"", @" colour position", posW, @"chromasite"}, {msSt, @"", @" position, measured", msW, @"chromameasure"}, {exSt, @"", @" colour read once", exW, @"chromaexact"},
            {chromaRealSt, @"", @" real frames' colour", chromaRealW, @"chromareal"}, {cflSt, @"", @" colour from brightness", cflW, @"chromaluma"},
            {kGap, nil, nil, nil, nil}, {kHead, nil, @"cleaning", nil, nil},
            {sw(effDeband()), @"B", @"dither removal", oo(effDeband()), @"deband"},
            {noiseSt, @"D", @"noise filter", noiseSt == kOn ? [NSString stringWithFormat:@"on, %.0f ms", _noiseMs] : word(noiseSt), @"denoise"},
            {!gSet.banding ? kOff : renderer::bandState() == 1 ? kOn : kIdle, @"", @"banding removal", levelText(gSet.banding, renderer::bandState()), @"banding"},
            {enOn ? (renderer::enhanceRan() ? kOn : kIdle) : kOff, @"N", @"enhance", enName, @"enhance"},
            {e0, @"O", @" real frames only", word(e0), @"enhancereal"}, {e1, @"Y", @" steady", word(e1), @"enhancehold"},
            {stabSt, @"", @"stabilise", stabSt == kOn ? @"on" : stabSt == kOff ? @"off" : !gSet.passthrough && genSt == kOn ? @"idle: steps aside while frames are made" : @"idle", @"stabilise"},
            {kGap, nil, nil, nil, nil}, {kHead, nil, @"size and sharpness", nil, nil},
            {gSet.passthrough ? kOff : upIdle ? kIdle : kPick, @"M", @"upscaling", upIdle ? [kUpS[want] stringByAppendingString:@", idle"] : kUpS[want], @"upscale"},
            {e2, @"U", @" supersample", word(e2), @"supersample"},
            {effSharpen() > 0 ? kPick : kOff, @"[ ]", @"sharpening", effSharpen() > 0 ? [NSString stringWithFormat:@"%.1f", effSharpen()] : @"off", @"sharp"},
            {!gSet.clarity ? kOff : renderer::clearState() == 1 ? kOn : kIdle, @"", @"clarity", levelText(gSet.clarity, renderer::clearState()), @"clarity"},
            {!gSet.look ? kOff : gSet.passthrough ? kIdle : kOn, @".", @"look", gSet.look ? @(kLookName[gSet.look]) : @"off", @"look"},
            {grainSt, @"", @"grain", grainSt == kOff ? @"off" : [NSString stringWithFormat:@"%.2f%@", gSet.grain.load(), grainSt == kIdle ? @", idle" : @""], @"grain"},
            {sideSt, @"", @"side bars", sideSt == kOff ? @"black" : sideSt == kIdle ? [sideW stringByAppendingString:@", idle"] : [[sideW stringByAppendingString:@", "] stringByAppendingString:sideDimName()], @"sidefill"},
            {cropSt, @"", @"letterbox crop", cropSt == kOff ? @"off" : cropSt == kOn ? @"filling" : @"no bands", @"letterboxcrop"},
            {stretchSt, @"", @"side stretch", stretchSt == kOff ? @"off" : stretchSt == kIdle ? [stretchW stringByAppendingString:@", idle"] : stretchW, @"sidestretch"},
            {kGap, nil, nil, nil, nil}, {kHead, nil, @"bypass", nil, nil},
            {sw(gSet.passthrough), @"Z", @"plain passthrough", oo(gSet.passthrough), @"passthrough"}};
        pic.erase(std::remove_if(pic.begin(), pic.end(), [](const Row &r) { return (!gSet.chromaReal && [r.cmd isEqual:@"chromareal"]) || (!gSet.chromaLuma && [r.cmd isEqual:@"chromaluma"])
                                                                               || (gSet.chromaCb == 0 && gSet.chromaCr == 0 && [r.cmd isEqual:@"chromasite"]) || (r.st == kOff && [r.cmd isEqual:@"chromameasure"]) || (!gSet.chromaExact && [r.cmd isEqual:@"chromaexact"]); }), pic.end());
        if (half || enSub.length) for (size_t i = 0; i < pic.size(); i++) if ([pic[i].cmd isEqual:@"enhance"]) {
            pic.insert(pic.begin() + i + 1, {kPick, @"", enSub.length ? @" trained on" : @" precision", !enSub.length ? @"half" : half ? @"gta6, half" : enSub, nil});
            break;
        }
        // through fades: on once its kernel is there (made in the background on first use), else why not
        int fadeK = gSet.genShift && blkA(gSet.genShiftFade) == kOn ? blocks::shiftFadeState() : 2;
        std::vector<Row> mot = {
            {kHead, nil, @"frame generation", nil, nil},
            {genSt, @"G", @"frame generation", genSt == kOn ? [NSString stringWithFormat:@"on, %.0f ms each", g.n ? g.sumMs / g.n : 0] : word(genSt), @"framegen"},
            {gmSet && !gmNow ? kIdle : kPick, @"I", @" generator", (gmSet == 1 || gmSet == 2) && !flyhigh::complete() ? (flyhigh::downloading() ? @"downloading" : @"⏎ downloads it") : gmSet && !gmNow ? [gm stringByAppendingString:@", idle"] : guessing && gmSet != 3 ? [gm stringByAppendingString:@", blocks guess"] : gm, @"genmodel"},
            {blkA(gSet.genShift), @"", @" shift first", oo(gSet.genShift), @"genshift"},
            {!gSet.genShift || fadeK != 2 ? kIdle : blkA(gSet.genShiftFade), @"", @"  through fades", !gSet.genShift ? @"idle: needs shift first" : fadeK == 3 ? @"idle: could not be set up, the log says why"
                                                                                       : fadeK != 2 ? @"idle: setting up" : oo(gSet.genShiftFade), @"genshiftfade"},
            {blk(gSet.genDoubt), @"", @" one side", oo(gSet.genDoubt), @"gendoubt"},
            {blk(gSet.genSmallFast), @"", @" small fast things", oo(gSet.genSmallFast), @"gensmallfast"}, {blkR(gSet.genFallback), @"", @" soft where bad", ooR(gSet.genFallback), @"genfallback"},
            {blk(gSet.genSides), @"", @" one side, steady", oo(gSet.genSides), @"gensides"},
            {blk(gSet.genOutline), @"", @" character whole", oo(gSet.genOutline), @"genoutline"},
            {eraseBad ? kIdle : blkA(gSet.genHudErase), @"", @" still things out", eraseWord, @"genhuderase"},
            {blkR(gSet.genCutGuard), @"", @" real frame at cut", ooR(gSet.genCutGuard), @"gencutguard"},
            {blk(gSet.genSharp), @"", @" made frames sharp", oo(gSet.genSharp), @"gensharp"},
            {kPick, @"S", @" still areas", still, @"genstill"},
            {sw(gSet.hudLock), @"L", @" hud lock", oo(gSet.hudLock), @"hudlock"},
            {_view.marking ? kOn : !hudN ? kPick : genSt == kOn ? kOn : kIdle, @"Q", @" hud areas", _view.marking ? @"drag one now" : hudN ? [NSString stringWithFormat:@"%d marked%@", hudN, gSet.hudShow ? @", shown" : @""] : @"mark one", @"hudmark"},
            {sw(gSet.cutTest), @"K", @" better cut test", oo(gSet.cutTest), @"cuttest"},
            {smallSt == kOff ? kPick : smallSt, @"T", @" made at", smallT, @"gensmall"},
            {fitSt, @"", @"  fit larger", fitT, @"genfit"},
            {detSt, @"⌥T", @"  detail", detT, @"gendetail"},
            {trustSt, @"", @"  trust vectors", !gSet.genTrust ? @"off" : trustSt == kOn ? @"on" : @"idle", @"gentrust"},
            {byRate ? kIdle : usual && !dlOn ? kIdle : kPick, @"", @" deadline", byRate ? @"by the output rate" : dlT, @"gendeadline"},
            {byRate ? kIdle : lateSt, @"", @" late frames", byRate ? @"by the output rate" : lateSt == kOn ? @"a refresh later" : lateSt == kIdle ? @"idle" : @"left out", @"genlatenext"},
            {kGap, nil, nil, nil, nil}, {kHead, nil, @"timing", nil, nil},
            // guess ahead takes the schedule's row while it is on (there is no room for one more with the session switches on):
            // what it does or why not, the brake, the holes, the sub-switches
            gSet.genAhead ? Row{renderer::aheadWhy() == guess::kActs ? kOn : kIdle, @"", @"guess ahead", renderer::aheadWhy() != guess::kActs ? @(guess::words(renderer::aheadWhy()))
             : [NSString stringWithFormat:@"on, %s, %d%%, brake %@%@%@%@%@", gSet.aheadField == 2 ? "smooth if sure" : gSet.aheadField == 1 ? "smooth" : "as found", gSet.aheadStep.load(), gSet.aheadBrake == 2 ? @"strong" : gSet.aheadBrake == 1 ? @"soft" : @"off", // two lines at the most
                gSet.aheadField == 1 ? @"," : [NSString stringWithFormat:@", holes %@%% %@", s.aheadHolesN ? [NSString stringWithFormat:@"%.*f", s.aheadHoles / s.aheadHolesN < 0.0995 ? 1 : 0, 100 * s.aheadHoles / s.aheadHolesN] : @"–", gSet.aheadHoles == 2 ? @"blended" : gSet.aheadHoles == 1 ? @"real" : @"stretch"],
                gSet.aheadAccel ? @" +change" : @"", gSet.aheadTurn ? @" +real" : @"", gSet.aheadKeep ? @" +kept" : @""], @"genahead"}
            : Row{byRate ? kIdle : kPick, @"E", @"schedule", byRate ? @"by the output rate" : renderer::deepNow() ? @"in turns" : gSet.early ? @"early" : @"on the tick", @"schedule"},
            {gSet.rate && !renderer::rateInfo().on ? kIdle : kPick, @"", @"output rate", gSet.rate && !rateRuns() ? [rateText() stringByAppendingString:gSet.passthrough ? @", idle in passthrough" : !gSet.frameGen ? @", needs frame generation" : !framegen::available() ? @", idle: frame generation is not there" : !renderer::rateSourceOk() ? @", idle: the source's picture format is not one it takes" : @", idle"] : gSet.rate && !renderer::rateInfo().on ? [rateText() stringByAppendingString:@", starting"] : rateText(), @"rate"},
            {rateRuns() ? sw(gSet.rateBlend) : gSet.rateBlend ? kIdle : kOff, @"", @" blend in-betweens", oo(gSet.rateBlend), @"rateblend"},
            {!gSet.genMulti ? kOff : framegen::multiActs() && rateRuns() ? kOn : kIdle, @"", @" every in-between", multiWhy().length ? multiWhy() : multiDoing(), @"genmulti"},
            {rateRuns() ? kPick : kIdle, @"", @" real frames", snapName(gSet.rateSnap), @"ratesnap"},
            {rateRuns() ? kPick : kIdle, @"", @" ride out drops", cushionName(), @"ratecushion"},
            {!rateRuns() || !gSet.rateCushion || gSet.rate > 3 ? (gSet.rateEvenLate ? kIdle : kOff) : sw(gSet.rateEvenLate), @"", @" even late frames", gSet.rateEvenLate && !gSet.rateCushion ? @"idle: needs ride out drops"
                : gSet.rateEvenLate && rateRuns() && (gSet.rate < 1 || gSet.rate > 3) ? @"idle: needs every tick, every refresh or fixed fps" : gSet.rateEvenLate && netRi.on && netRi.even && evenMiddle() ? @"on, mostly real frames: this generator makes only the middle" : oo(gSet.rateEvenLate), @"rateevenlate"},
            {!gSet.rateCatchUp ? kOff : rateRuns() && netRi.catchUp ? kOn : kIdle, @"", @" catch up", !gSet.rateCatchUp ? @"off" : rateRuns() && netRi.catchUp ? (gSet.rate == 2 ? [NSString stringWithFormat:@"on, %ld hiccups kept out", netRi.lateOut] : [NSString stringWithFormat:@"on, %ld caught", netRi.caught]) : gSet.rateEvenLate && gSet.rateCushion && (gSet.rate == 2 || gSet.rate == 3) ? @"idle: even late frames holds the delay" : @"idle: every refresh, or fixed fps with ride out", @"ratecatchup"},
            {!gSet.rateYield ? kOff : yieldActs() ? kOn : kIdle, @"", @" made give way", !gSet.rateYield ? @"off" : yieldActs() ? @"on" : @"idle: output rate off on the early schedule (not in turns), or times", @"rateyield"},
            {!gSet.ratePhase ? kOff : rateRuns() && netRi.phase == 1 ? kOn : kIdle, @"", @" line up refresh", phaseName(netRi), @"ratephase"},
            {!gSet.rateEnhanceMade ? kOff : rateRuns() && netRi.net == 1 ? kOn : kIdle, @"", @" enhance made too", netMadeName(netRi), @"rateenhancemade"},
            {renderer::rateClock() ? kIdle : sw(gSet.ptsTime), @"J", @"capture clock", renderer::rateClock() ? @"used by the rate" : oo(gSet.ptsTime), @"ptstime"}, {sw(gSet.repeatTol), @"P", @"tolerant repeats", oo(gSet.repeatTol), @"repeattol"},
            {!gSet.assume30 ? kOff : renderer::assuming30() ? kOn : kIdle, @"", @"assume 30 fps", !gSet.assume30 ? @"" : renderer::assuming30() ? @"on" : gSet.passthrough ? @"idle: passthrough"
             : !effFrameGen() ? @"idle: needs frame generation" : gSet.rate ? @"idle: needs the output rate off" : !framegen::available() ? @"idle: no frame generator here"
             : !renderer::generatingNow() ? @"idle: frame generation is not running now" : @"idle: needs a 59.94 or 60 hz input", @"assume30"},
            {!gSet.repeatAlt ? kOff : renderer::repeatAltLocked() && !renderer::assuming30() ? kOn : kIdle, @"", @"repeats by rhythm", !gSet.repeatAlt ? @"" : gSet.passthrough ? @"idle: passthrough"
             : renderer::assuming30() ? @"idle: assume 30 fps decides" : !renderer::generatingNow() ? @"idle: frame generation is not running now"
             : renderer::repeatAltLocked() ? @"on, taken" : @"on, no rhythm now", @"repeatalt"},
            {sw(gSet.repeatRoll), @"", @"skip after backlog", oo(gSet.repeatRoll), @"repeatroll"},
            {!gSet.rtCapture ? kOff : _sourceId.rfind("decklink:", 0) || *rtcap::why() ? kIdle : kOn, @"", @"capture on time", !gSet.rtCapture ? @"off" : _sourceId.rfind("decklink:", 0) ? @"idle: needs a blackmagic device's (blackmagic driver) entry"
                : *rtcap::why() ? [@"not holding: " stringByAppendingString:@(rtcap::why())] : rtcap::holding() ? @"on" : @"on, no frames yet", @"rtcapture"},
            {sw(gSet.vsync), @"V", @"vsync", oo(gSet.vsync), @"vsync"},
            {sw(gSet.lateDrawable), @"", @"late screen buffer", oo(gSet.lateDrawable), @"latedrawable"},
            {sw(gSet.drawables == 2), @"", @"screen buffers", gSet.drawables == 2 ? @"2" : @"3", @"drawables"},
            {awakeSt, @"", @"gpu kept awake", awakeSt == kOn ? @"on, uses power" : word(awakeSt), @"gpuawake"},
            {sw(waits::on()), @"", @"log where frames wait", waits::on() && !gSet.presentStats ? @"on for this run" : oo(waits::on()), @"presentstats"},
            {kGap, nil, nil, nil, nil}, {kHead, nil, @"sound", nil, nil},
            {sw(audio::running()), @"A", @"audio", !audio::running() ? @"off" : fabs(gSet.audioTrim) > 0.0005 ? [NSString stringWithFormat:@"on, %+.0f ms", gSet.audioTrim * 1000] : @"on", @"audio"},
            {kPick, @"; '", @" earlier / later", @"5 ms a press", @"trim"},
            {!gSet.audioFollow ? kOff : !audio::running() ? kIdle : kOn, @"", @" follow picture delay", !gSet.audioFollow ? @"off" : !audio::running() ? @"idle: audio is off" : renderer::rateInfo().on && renderer::rateInfo().even ? @"halfway: even out" : @"on", @"audiofollow"},
            {!audio::running() ? (gSet.audioCushion ? kIdle : kOff) : gSet.audioCushion ? kOn : kOff, @"", @" ride out stalls", gSet.audioCushion && !audio::running() ? [soundCushionName() stringByAppendingString:@", idle: audio is off"] : soundCushionName(), @"audiocushion"},
            {kPick, @"↑ ↓", @" volume", gSet.audioMute ? [NSString stringWithFormat:@"muted (%d %%)", audioout::percent(gSet.audioVol)] : [NSString stringWithFormat:@"%d %%", audioout::percent(gSet.audioVol)], @"volume"},
            {sw(gSet.audioMute), @"\\", @"mute", oo(gSet.audioMute), @"audiomute"},
            {kPick, @"", @" output", audio::outputState() == 4 ? @"nothing plays" : audio::outputState() == 5 ? @"the new one did not start, the old one plays on" : gSet.audioOut.empty() ? @"automatic" : audio::outputState() == 2 ? @"not connected" : audio::outputState() == 3 ? @"did not start" : @"chosen", @"audioout"}};
        // the two session switches' rows only while each is on (off: not worked out, left out): the table is as before them.
        // shift through fades' the same
        mot.erase(std::remove_if(mot.begin(), mot.end(), [](const Row &r) { return (!gSet.assume30 && [r.cmd isEqual:@"assume30"]) || (!gSet.repeatAlt && [r.cmd isEqual:@"repeatalt"])
                                                                               || (!gSet.genShiftFade && [r.cmd isEqual:@"genshiftfade"]); }), mot.end());
        NSString *aud = [self soundText].lowercaseString;
        std::vector<Row> inf = {
            {kHead, nil, @"now", nil, nil},
            {kInfo, nil, @"source", @(_sourceName.c_str()), nil}, {kInfo, nil, @"signal", @(_status.text.c_str()).lowercaseString, nil},
            {kInfo, nil, @"picture", w ? [NSString stringWithFormat:@"%d×%d → %d×%d", w, h, fw, fh] : @"–", nil},
            {kInfo, nil, @"cadence", [self cadence:s], nil},
            {kInfo, nil, @"frames", [NSString stringWithFormat:@"drawn %d, rolled %d, uneven %d of %d", s.drawn, s.rolled, s.gapBad, s.gapN], nil},
            {kInfo, nil, @"darkest", s.in ? [NSString stringWithFormat:@"%d (16 = video range)", s.darkest] : @"–", nil},
            {kInfo, nil, @"display", [@(display::status().c_str()).lowercaseString stringByAppendingString:refreshNote()], nil},
            {kInfo, nil, @"audio", aud, nil},
            {kGap, nil, nil, nil, nil}, {kHead, nil, @"gpu ms per stage", nil, nil}};
        { // system capture: only when there is something to see. after "frames"
            std::vector<Row> cap;
            const CaptureCounts &c = _cap;
            if (_hasCap && c.mismatch) cap.push_back({kInfo, nil, @"macos runs", [NSString stringWithFormat:@"%s, asked %s", c.active.c_str(), c.asked.c_str()], nil});
            if (_hasCap && (c.drops() || c.noImage))
                cap.push_back({kInfo, nil, @"dropped", [NSString stringWithFormat:@"by avfoundation: %d late, %d out of buffers, %d discontinuity, %d other, %d without picture", c.late, c.outOfBuffers, c.discontinuity, c.otherDrop, c.noImage], nil});
            size_t at = 1;
            while (at < inf.size() && !(inf[at].st == kInfo && [inf[at].name isEqual:@"frames"])) at++;
            if (at < inf.size()) inf.insert(inf.begin() + at + 1, cap.begin(), cap.end());
        }
        for (NSString *st in stages) inf.push_back({kInfo, nil, [st componentsSeparatedByString:@" "].firstObject, [st substringFromIndex:MIN(st.length, [[st componentsSeparatedByString:@" "].firstObject length] + 1)], nil});
        if (!stages.count) inf.push_back({kInfo, nil, @"–", @"", nil});
        inf.insert(inf.end(), {{kGap, nil, nil, nil, nil}, {kHead, nil, @"window and presets", nil, nil},
            {kPick, @"F", @"full screen", @"", @"fullscreen"}, {kPick, @"W", @"window size", @"next size", @"winsize"},
            {sw(gSet.keepRes), @"X", @"keep resolution", oo(gSet.keepRes), @"keepres"},
            {gSet.freeze ? kOn : kOff, @"␣", @"freeze picture", gSet.freeze ? @"frozen" : @"off", @"freeze"},
            {!gSet.compare ? kOff : gSet.passthrough ? kIdle : kOn, @"/", @"compare", kCmp[gSet.compare & 7], @"compare"},
            {kPick, @"1-0", @"presets", _preset ? [NSString stringWithFormat:@"%d", _preset % 10] : @"", @"preset"}, {kPick, @"⇧1-0", @"save as preset", @"", @"presetsave"},
            {kPick, @"⌘S", @"snapshot", @"", @"snapshot"}, {kPick, @"H", @"this overlay", @"hide", @"overlay"}});
        if (gOvlTestVals) // --self-test: each row with the longest value it really has
            for (auto *rows : {&pic, &mot, &inf})
                for (auto &r : *rows) if (NSString *v = gOvlTestVals[r.cmd ?: (r.st == kInfo ? r.name : @"")]) r.val = v;
        // the key and name columns as wide as the longest of them and one more, so none touches what follows; the value
        // column takes the rest of a third of the room (18 to 40), so fewer values go on over a second row
        NSUInteger keyW = 4, nameW = 21;
        for (auto *rows : {&pic, &mot, &inf})
            for (auto &r : *rows) {
                if (r.st == kHead || r.st == kGap || r.st == kInfo) continue;
                keyW = MAX(keyW, r.key.length + 1);
                nameW = MAX(nameW, ([r.name hasPrefix:@" "] ? r.name.length - 1 + 3 : r.name.length) + 1);
            }
        const NSUInteger fixedW = 4 + keyW + nameW, third = wide > 6 ? (wide - 6) / 3 : 0;
        const NSUInteger valW = third >= fixedW + 18 ? MIN((NSUInteger)40, third - fixedW) : 18, cellW = fixedW + valW;
        NSUInteger infoW = 10; // "now" and the stages: a name, then the value
        for (auto &r : inf) if (r.st == kInfo) infoW = MAX(infoW, r.name.length + 1);
        { // a long value goes on over the next lines instead of being cut off
            std::vector<Row> o;
            for (auto &r : inf) {
                if (r.st != kInfo || r.val.length <= cellW - 2 - infoW) { o.push_back(r); continue; }
                NSArray<NSString *> *ls = [self wrap:r.val cols:cellW - 2 - infoW];
                for (NSUInteger i = 0; i < ls.count; i++) o.push_back({kInfo, nil, i ? @"" : r.name, ls[i], nil});
            }
            inf = o;
        }
        for (auto *rows : {&pic, &mot, &inf}) { // a switch's long value (an idle reason) goes on over the next rows too, under the value column
            std::vector<Row> o;
            for (auto &r : *rows) {
                if (r.st == kHead || r.st == kGap || r.st == kInfo || r.val.length <= valW) { o.push_back(r); continue; }
                NSArray<NSString *> *ls = [self wrap:r.val cols:valW];
                Row first = r;
                first.val = ls.firstObject;
                o.push_back(first);
                for (NSUInteger i = 1; i < ls.count; i++) o.push_back({r.st, @"", @"", ls[i], r.cmd, true});
            }
            *rows = o;
        }
        int ncol = wide >= 3 * cellW + 6 ? 3 : wide >= 2 * cellW + 3 ? 2 : 1;
        NSColor *onC = [NSColor colorWithRed:0.45 green:0.9 blue:0.5 alpha:1];
        NSString *last = [_lastCmd stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"+-"]];
        auto cell = [&](const Row &r) {
            if (r.st == kGap) { put(fit(@"", cellW), dim); return; }
            if (r.st == kHead) { // a ruled line with the group's name: what follows belongs to it
                NSString *h = [r.name stringByAppendingString:@" "];
                put(h, dim);
                put([@"" stringByPaddingToLength:cellW > h.length ? cellW - h.length : 0 withString:@"─" startingAtIndex:0], [faint colorWithAlphaComponent:0.6]);
                return;
            }
            if (r.st == kInfo) { if (r.name.length >= infoW) gOvlTestCut++; put(@"  ", dim); put(fit(r.name, infoW), faint); put(fit(r.val ?: @"", cellW - 2 - infoW), dim); return; }
            put(@"  ", dim);
            bool mine = last && [r.cmd isEqual:last], sub = [r.name hasPrefix:@" "]; // the switch just used stands out
            if (r.more) { put(fit(@"", 2 + keyW + nameW), dim); put(fit(r.val, valW), mine ? hintC : r.st == kOff ? faint : r.st == kIdle ? idleC : r.st == kOn ? onC : NSColor.whiteColor); return; }
            put(r.st == kOn ? @"● " : r.st == kIdle ? @"◐ " : r.st == kOff ? @"○ " : @"· ", r.st == kOn ? onC : r.st == kIdle ? idleC : faint);
            if (r.key.length >= keyW || (sub ? r.name.length - 1 + 3 : r.name.length) >= nameW) gOvlTestCut++; // touches what follows
            put(fit(r.key, keyW), r.st == kOff ? [keyC colorWithAlphaComponent:0.6] : keyC);
            if (sub) put(@" └ ", faint);
            put(fit(sub ? [r.name substringFromIndex:1] : r.name, nameW - (sub ? 3 : 0)), mine ? hintC : r.st == kOff ? faint : NSColor.whiteColor);
            put(fit(r.val, valW), mine ? hintC : r.st == kOff ? faint : r.st == kIdle ? idleC : r.st == kOn ? onC : NSColor.whiteColor);
        };
        put(@"\n", dim);
        std::vector<std::vector<Row> *> colsV = {&pic, &mot, &inf};
        size_t nowN = 1; // the "now" group alone: up to the gap after it
        while (nowN < inf.size() && inf[nowN].st != kGap) nowN++;
        std::vector<Row> now(inf.begin(), inf.begin() + nowN);
        if (ncol == 2) { mot.push_back({kGap, nil, nil, nil, nil}); mot.insert(mot.end(), now.begin(), now.end()); colsV = {&pic, &mot}; } // what does not fit beside goes below
        if (ncol == 1) { pic.push_back({kGap, nil, nil, nil, nil}); pic.insert(pic.end(), mot.begin(), mot.end()); pic.push_back({kGap, nil, nil, nil, nil}); pic.insert(pic.end(), now.begin(), now.end()); colsV = {&pic}; }
        // even out the columns: the tallest one's last section (a head and its rows) goes to the end of the shortest
        // while that makes the tallest shorter. sections move whole, in their order; a column keeps its first
        for (int n = 0; colsV.size() > 1 && n < 8; n++) {
            size_t hi = 0, lo = 0;
            for (size_t k = 1; k < colsV.size(); k++) { if (colsV[k]->size() > colsV[hi]->size()) hi = k; if (colsV[k]->size() < colsV[lo]->size()) lo = k; }
            std::vector<Row> &H = *colsV[hi], &L = *colsV[lo];
            size_t at = H.size();
            while (at > 0 && H[at - 1].st != kHead) at--;
            if (at <= 1) break; // its only section
            size_t from = at - 1, cut = from > 0 && H[from - 1].st == kGap ? from - 1 : from, sec = H.size() - from;
            if (L.size() + 1 + sec >= H.size()) break; // no shorter that way
            L.push_back({kGap, nil, nil, nil, nil});
            L.insert(L.end(), H.begin() + from, H.end());
            H.erase(H.begin() + cut, H.end());
        }
        size_t rows = 0;
        for (auto c : colsV) rows = MAX(rows, c->size());
        for (size_t i = 0; i < rows; i++) {
            for (size_t k = 0; k < colsV.size(); k++) {
                if (i < colsV[k]->size()) cell((*colsV[k])[i]); else put(fit(@"", cellW), dim);
                put(k + 1 < colsV.size() ? @"   " : @"\n", dim);
            }
        }
        if (ncol < 3) { // the rest in lines
            put(@"\n", dim);
            if (stages.count) for (NSString *l in [self wrap:[@"gpu ms per stage   " stringByAppendingString:[stages componentsJoinedByString:@"   "]] cols:cols]) put([l stringByAppendingString:@"\n"], faint);
            put(@"F", keyC); put(@" full screen   ", dim); put(@"W", keyC); put(@" window size   ", dim); put(@"X", keyC); put([NSString stringWithFormat:@" keep resolution %@   ", oo(gSet.keepRes)], dim);
            put(@"⇧1 … ⇧0", keyC); put(@" save as preset   ", dim); put(@"⌘S", keyC); put(@" snapshot\n", dim);
        }
        put(@"\n● on  ", onC); put(@"◐ on, not acting now  ", idleC); put(@"○ off  · a choice or a key, with ⇧ a choice back\n", faint);
    }
    }
    if (hinting) for (NSString *l in [self wrap:_hint cols:cols]) put([l stringByAppendingString:@"\n"], hintC);
    if (text.length && [text.string hasSuffix:@"\n"]) [text deleteCharactersInRange:NSMakeRange(text.length - 1, 1)];
    _ovlLines = [text.string componentsSeparatedByString:@"\n"].count;
    NSSize ts = [text boundingRectWithSize:NSMakeSize(4000, 4000) options:NSStringDrawingUsesLineFragmentOrigin].size;
    size_t tw = (size_t)ceil(ts.width) + 2 * pad, th = (size_t)ceil(ts.height) + 2 * pad;
    { // the room: the picture's height less the renderer's 12 points above and below. the hint line counts as two lines
      // whether there is one or not, so the overlay does not jump when a hint comes
        double room = (fh > 0 ? fh : _view.bounds.size.height * scaleF) - 2 * 12 * scaleF;
        NSUInteger hintN = hinting ? [self wrap:_hint cols:cols].count : 0;
        double need = th + (hintN < 2 ? 2 - hintN : 0) * [[NSLayoutManager new] defaultLineHeightForFont:font];
        if (room > 0 && need > room) {
            if (!final) return fmax(0.01, room / need);
            if (full) { // the compact overlay instead, laid out from 11 points again (as 0.7.0 drew it), smaller only if it needs it
                for (CGFloat p2 = kOvlPt;;) {
                    CGFloat n2 = [self buildOverlay:s gen:g sr:r pt:p2 small:true final:p2 <= kOvlPtMin];
                    if (n2 <= 0) return 0;
                    p2 = fmax(kOvlPtMin, fmin(p2 - 0.25, floor(p2 * n2 * 4) / 4));
                }
            }
        }
    }
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(NULL, tw, th, 8, tw * 4, cs, kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    NSGraphicsContext *gc = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = gc;
    [[NSColor colorWithWhite:0 alpha:0.86] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(0, 0, tw, th) xRadius:8 * scaleF yRadius:8 * scaleF] fill];
    [text drawInRect:NSMakeRect(pad, pad, tw - 2 * pad, th - 2 * pad)];
    [NSGraphicsContext restoreGraphicsState];
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:tw height:th mipmapped:NO];
    id<MTLTexture> t = [renderer::layer().device newTextureWithDescriptor:d];
    [t replaceRegion:MTLRegionMake2D(0, 0, tw, th) mipmapLevel:0 withBytes:CGBitmapContextGetData(ctx) bytesPerRow:tw * 4];
    if (gOvlTestW) {
        gOvlTestSize = NSMakeSize(tw, th); gOvlTestPt = pt; gOvlTestSmall = gSet.overlayFull && !full;
        if (gOvlTestPng) {
            CGImageRef im = CGBitmapContextCreateImage(ctx);
            CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:gOvlTestPng], CFSTR("public.png"), 1, NULL);
            if (dst && im) { CGImageDestinationAddImage(dst, im, NULL); CGImageDestinationFinalize(dst); }
            if (dst) CFRelease(dst);
            if (im) CGImageRelease(im);
        }
    }
    CGContextRelease(ctx); CGColorSpaceRelease(cs);
    renderer::setHud(t);
    return 0;
}

- (int)overlayTest:(const char *)dir {
    // every switch on and no picture running: the rows show their idle reasons, the longest values they have in use;
    // a long source and signal in "now", and a hint of two lines
    gSet.overlay = true; gSet.overlayFull = true;
    gSet.frameGen = true; gSet.early = true; gSet.rate = 4; gSet.genMulti = true; gSet.ratePhase = true; gSet.rateYield = true; gSet.rateEven = true;
    gSet.rateEvenLate = true; gSet.rateCatchUp = true; gSet.rateEnhanceMade = true; gSet.audioFollow = true; gSet.audioCushion = 4; gSet.rtCapture = true;
    gSet.presentStats = true; gSet.genHudErase = true; gSet.genFit = true; gSet.genShift = true; gSet.genDoubt = true; gSet.genSmallFast = true;
    gSet.genFallback = true; gSet.genSides = true; gSet.genOutline = true; gSet.genSharp = true; gSet.genCutGuard = true; gSet.gpuAwake = true; gSet.genSmall = 3;
    gSet.genDetail = true; gSet.genTrust = true; gSet.genLateNext = true; gSet.denoise = true; gSet.hudLock = true; gSet.cutTest = true; gSet.repeatTol = true;
    gSet.ptsTime = true; gSet.enhance = 1; gSet.enhanceReal = true; gSet.enhanceHold = true; gSet.superSample = true; gSet.stabilise = true; gSet.grain = 0.5f;
    gSet.sideFill = 3; gSet.letterboxCrop = true; gSet.sideStretch = 1; gSet.keepRes = true; gSet.lateDrawable = true; gSet.netHalf = true; gSet.repeatRoll = true;
    gSet.audioMute = true; gSet.look = 1; gSet.compare = 0; gSet.banding = 2; gSet.clarity = 2;
    _sourceName = "UltraStudio Recorder 3G (Blackmagic driver)";
    _status.text = "1920x1080 @ 59.94, the signal as the card reports it";
    _hint = @"window size: 1080p — steps through 720p, 900p, 1080p, 1440p, 2160p, whatever fits the screen. in full screen: the size the picture is made at";
    _hintUntil = nowSec() + 1000;
    // a running source's capture counts ("macos runs", "dropped" in "now")
    _hasCap = true; _cap = CaptureCounts(); _cap.mismatch = true; _cap.asked = "2vuy 1920x1080 @ 60.00"; _cap.active = "420v 1920x1080 @ 59.94";
    _cap.late = 12; _cap.outOfBuffers = 3; _cap.discontinuity = 1; _cap.otherDrop = 2; _cap.noImage = 4;
    // and the rows with values longer than these states give: each the longest it really has (the code's own texts)
    gOvlTestVals = @{
        @"genfit": @"idle: no size apple's generator takes is near this picture's shape and at least half its size",
        @"genmulti": @"idle: this source is over 1536×864 and generate at cannot make it smaller",
        @"gensmall": @"1536×864, idle: this source runs at the fitted 1920×1080",
        @"genhuderase": @"idle: could not be set up, the log says why", @"genshiftfade": @"idle: could not be set up, the log says why",
        @"audioout": @"the new one did not start, the old one plays on",
        @"rtcapture": @"not holding: the system took it back, the thread ran too long",
        @"schedule": @"by the output rate",
        @"rate": @"times 2 following the gap, idle: the source's picture format is not one it takes",
        @"rateyield": @"idle: output rate off on the early schedule (not in turns), or times",
        @"rateevenlate": @"on, mostly real frames: this generator makes only the middle",
        @"stabilise": @"idle: steps aside while frames are made", @"banding": @"medium, idle: could not be set up", @"clarity": @"medium, idle: could not be set up",
        @"chromareal": @"on, made frames take 4:2:0 (could not be set up, the log says why)", @"chromaluma": @"on, not on frames shown as they came (they take no rgba8 view)",
        @"chromasite": @"idle: macos converts the device's own layout, blue -0.25 red +0.75", @"chromameasure": @"not sure: not the same across the picture (the game's own shift?)", @"chromaexact": @"idle: 4:2:0 frames (a 4:2:0 source, generation, filter)",
        @"gendetail": @"on, 9999 small, idle while every in-between makes quarters",
        @"source": @"UltraStudio Recorder 3G (Blackmagic driver)",
        @"signal": @"1920x1080 @ 59.94, the signal as the card reports it",
        @"display": @"qx27b4m 60 hz (matched while running), 100 hz before",
        @"audio": @"no sound coming in (input: ultrastudio recorder 3g (blackmagic driver), chosen; output: macbook pro speakers, chosen)",
        @"assume30": @"idle: frame generation is not running now", @"repeatalt": @"idle: frame generation is not running now",
        @"genahead": @"on, smooth if sure, 100%, brake strong, holes 9.9% stretch +change +real +kept"};
    renderer::Stats s{};
    framegen::Stats g{};
    superres::Stats r{};
    // full: the whole table must fit there. 1280x720 with a running output rate and every row at its longest, and the
    // 2x 1920x1080 window (960x540 points), give the compact overlay with its note
    struct Z { const char *n; int w, h; double sc; bool full; } zs[] = {{"1280x720", 1280, 720, 1, false}, {"1600x900", 1600, 900, 1, true}, {"1920x1080", 1920, 1080, 1, true},
                                                                        {"2560x1440", 2560, 1440, 1, true}, {"3440x1440-fullscreen-16x9", 2560, 1440, 1, true},
                                                                        {"3440x1440-fullscreen-stretched", 3440, 1440, 1, true}, {"1920x1080-2x", 1920, 1080, 2, false},
                                                                        {"2704x1520-2x-builtin", 2704, 1520, 2, true}};
    int bad = 0;
    // twice: the session switches and shift through fades off (their rows left out, the table as before them), then on
    for (int pass = 0; pass < 2; pass++) for (auto &z : zs) {
        gSet.assume30 = gSet.repeatAlt = gSet.genShiftFade = gSet.chromaReal = gSet.chromaLuma = gSet.chromaExact = gSet.genAhead = gSet.aheadAccel = gSet.aheadTurn = gSet.aheadKeep = pass;
        gSet.chromaCb = pass ? -0.25f : 0; gSet.chromaCr = pass ? 0.75f : 0; gOvlTestMeasure = pass;
        gOvlTestW = z.w; gOvlTestH = z.h; gOvlTestScale = z.sc; gOvlTestCut = 0; gOvlTestSize = NSZeroSize; _ovlPt = 0;
        gOvlTestPng = dir ? [NSString stringWithFormat:@"%s/overlay-%s%s.png", dir, z.n, pass ? "-session-switches" : ""] : nil;
        [self updateOverlay:s gen:g sr:r];
        double room = z.h - 2 * 12 * z.sc, roomW = z.w - 2 * 12 * z.sc; // the renderer draws it 12 points in from the picture's edge
        bool ok = gOvlTestSize.height > 0 && gOvlTestSize.height <= room && gOvlTestSize.width <= roomW && !gOvlTestCut && (!z.full || !gOvlTestSmall)
                  && (!gOvlTestSmall || gOvlTestPt == kOvlPt); // the compact one at full size, as 0.7.0
        printf("%s overlay at %s%s: %.0f×%.0f px of %.0f×%.0f at %.2f pt%s, %d labels touching their value\n", ok ? "ok  " : "FAIL", z.n, pass ? " (assume 30 fps and rhythm on)" : "",
               gOvlTestSize.width, gOvlTestSize.height, roomW, room, gOvlTestPt, gOvlTestSmall ? ", the switches left out" : "", gOvlTestCut);
        bad += !ok;
    }
    gSet.assume30 = gSet.repeatAlt = gOvlTestMeasure = gSet.genAhead = gSet.aheadAccel = gSet.aheadTurn = false; gSet.aheadKeep = true;
    gSet.chromaCb = gSet.chromaCr = 0;
    { // the cost: a window where it fits only smaller, once with the size to find, then as each second goes on
        gOvlTestW = 1280; gOvlTestH = 720; gOvlTestScale = 1; gOvlTestPng = nil; _ovlPt = 0;
        double t0 = nowSec();
        [self updateOverlay:s gen:g sr:r];
        double first = nowSec() - t0;
        t0 = nowSec();
        for (int i = 0; i < 10; i++) [self updateOverlay:s gen:g sr:r];
        double each = (nowSec() - t0) / 10;
        printf("note overlay at 1280x720: %.1f ms to find its size, then %.1f ms an update (kept at %.2f pt)\n", first * 1000, each * 1000, _ovlPt);
    }
    gOvlTestW = 0; gOvlTestPng = nil; gOvlTestVals = nil; _ovlPt = 0;
    return bad;
}

// --self-test: colour position's commands on the menu as built, without a source (nothing is saved for none)
- (int)siteTest {
    int bad = 0;
    auto check = [&](const char *what, bool ok) { printf("%s %s\n", ok ? "ok  " : "FAIL", what); bad += !ok; };
    float cb = gSet.chromaCb, cr = gSet.chromaCr;
    bool was = gSet.passthrough;
    NSDictionary *ad = [NSUserDefaults.standardUserDefaults volatileDomainForName:NSArgumentDomain];
    gSet.chromaCb = gSet.chromaCr = 0; gSet.passthrough = false;
    NSMenu *m = [NSMenu new];
    _colourMenu = m;
    [self addSiteItems:m];
    // as the open menu: filled, then validated. x ticked, . not, - hidden; greyed: X and :
    auto look = [&] {
        [self menuNeedsUpdate:m];
        std::string t;
        for (NSMenuItem *i in m.itemArray) { bool en = [self validateMenuItem:i], on = i.state == NSControlStateValueOn; t += i.hidden ? '-' : on ? (en ? 'x' : 'X') : en ? '.' : ':'; }
        return t;
    };
    auto click = [&](int e) { [self menuAction:m.itemArray[e]]; };
    bool ok = look() == "x.--:-"; // no source: nothing to measure
    sitemeasure::Result r;
    r.state = sitemeasure::kSure; r.cb = -1; r.cr = 0.9f;
    _kept.ended(_sourceId, r);
    ok &= look() == "x..-:.";
    click(sitemeasure::kEMeasured);
    ok &= gSet.chromaCb == -1 && gSet.chromaCr == 0.9f && look() == "..x-:-" && [_hint hasPrefix:@"colour position: blue -1.00, red +0.90 "];
    click(sitemeasure::kEStandard);
    ok &= gSet.chromaCb == 0 && gSet.chromaCr == 0 && look() == "x..-:." && [_hint hasPrefix:@"colour position: standard "];
    click(sitemeasure::kEMeasured);
    ok &= gSet.chromaCr == 0.9f && look() == "..x-:-";
    check("colour position: measured, standard, measured by the menu's own commands: the numbers stay, the ticks and the hint follow", ok);
    r.cr = 1;
    NSMenuItem *open = m.itemArray[sitemeasure::kEMeasured]; // the menu is open while another result comes in: title, tick and click stay together
    _kept.ended(_sourceId, r);
    ok = [open.title hasSuffix:@"Red +0.9)"] && [self validateMenuItem:open] && open.state == NSControlStateValueOn;
    click(sitemeasure::kEMeasured);
    ok &= gSet.chromaCr == 0.9f && look() == "...x:.";
    click(sitemeasure::kEForget);
    // run with -chromaCb / -chromaCr: what is set counts as theirs, ticked in its own entry and not as measured
    const bool args = ad[@"chromaCb"] || ad[@"chromaCr"];
    const std::string left = args ? "..-x" : "..x-";
    ok &= gSet.chromaCr == 0.9f && look() == left + ":-";
    check("colour position: a click sets what the title said, a new result can be forgotten and what is set stays", ok);
    sitemeasure::start(); // running, with plain passthrough on: it can still be stopped
    _measureWas = sitemeasure::kWorking;
    gSet.passthrough = true;
    ok = look() == (args ? "::-X.-" : "::X-.-") && [m.itemArray[sitemeasure::kEMeasure].title hasSuffix:@"Stop Measuring"];
    click(sitemeasure::kEMeasure);
    ok &= !sitemeasure::running() && !_measureWas && look() == (args ? "::-X:-" : "::X-:-") && [_hint hasSuffix:@"stopped, nothing changed"];
    check("colour position: a running measurement can be stopped with plain passthrough on", ok);
    gSet.passthrough = false;
    sitemeasure::start(); // the source goes while it runs
    _measureWas = sitemeasure::kWorking;
    _hint = nil;
    [self stopSource];
    ok = !sitemeasure::running() && !_measureWas && !_hint;
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, false); // its word comes after the hint of what stopped the source
    ok &= [_hint hasPrefix:@"measuring the colour position ended"] && look() == left + ":-";
    check("colour position: a source that stops or starts again while it is measured says so, the numbers measured before stay", ok);
    check("colour position: a replay is one that no position changes, a capture device is not", siteKind("avf:one") == 0 && (ad[@"chromaReplay"] || siteKind("replay:/clips/a") == 1));
    _colourMenu = nil; _siteItems = nil; _hint = nil;
    gSet.chromaCb = cb; gSet.chromaCr = cr; gSet.passthrough = was;
    return bad;
}

// commands from menus and single keys

- (void)menuAction:(NSMenuItem *)item { [self command:item.representedObject]; }

// the drawn picture has to be readable to be copied, and only then: switching costs a hitch of a few frames
static void recReadable(bool on) { renderer::layer().framebufferOnly = !on; }
static int recSecs() { id v = [NSUserDefaults.standardUserDefaults objectForKey:@"recKeepSeconds"]; return v ? (int)fmin(300, fmax(5, [v doubleValue])) : 30; } // hidden

// tab records, or saves the last seconds while those are kept. shift + tab switches between the two
- (void)record:(NSString *)c arg:(NSString *)arg {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    int st = record::state();
    if ([c isEqual:@"recfolder"]) {
        [NSFileManager.defaultManager createDirectoryAtPath:record::folder() withIntermediateDirectories:YES attributes:nil error:nil];
        [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:record::folder()]];
    } else if ([c isEqual:@"recsize"] || [c isEqual:@"recrate"]) { // while a file is open: it ends and the next one has the new values
        bool size = [c isEqual:@"recsize"];
        int v = std::max(0, arg.intValue);
        bool same = v == (size ? recMaxH() : (int)[d integerForKey:@"recMbit"]); // the one that is ticked: no new file for it
        [d setInteger:v forKey:size ? @"recMaxHeight" : @"recMbit"];
        if (!same) record::limit(recMaxH());
        [self say:size ? (v ? [NSString stringWithFormat:@"recordings: at most %dp", v] : @"recordings: every pixel shown")
                       : (v ? [NSString stringWithFormat:@"recordings: %d mbit", v] : @"recordings: bitrate by size")];
    } else if ([c isEqual:@"recoverlay"]) {
        BOOL on = arg.length ? arg.boolValue : ![d boolForKey:@"recOverlay"];
        [d setBool:on forKey:@"recOverlay"];
        record::overlay(on);
        [self say:on ? @"recordings: with the overlay and the hint lines" : @"recordings: the picture only"];
    } else if ([c isEqual:@"reckeep"]) {
        BOOL on = arg.length ? arg.boolValue : st != 1;
        [d setBool:on forKey:@"recKeep"];
        recReadable(on);
        record::keep(on);
        [self say:on ? [NSString stringWithFormat:@"%@keeping the last %d s  (tab saves them, shift + tab turns this off)", st == 2 ? @"recording stopped. " : @"", recSecs()]
                     : @"keeping the last seconds: off  (tab starts a recording)"];
    } else if (st == 1) record::save(); // says what it saved
    else {
        if (st == 0 && !_source) { [self say:@"recording: no source is running"]; return; }
        recReadable(st == 0);
        record::toggle();
        if (st == 0) [self say:@"recording  (tab stops it)"];
    }
}

// guess ahead and an output rate both on: the output rate decides and guess ahead idles. said when either is switched on
// next to the other (or anything else brings the two together), not only in the overlay, where it is easily missed.
// was, idle: whether guess ahead idled for that before and after the command. nil: nothing to say
static NSString *aheadRateLine(NSString *c, bool was, bool idle) {
    if (!idle) return nil;
    if ([c isEqual:@"genahead"]) return @"guess ahead is on but idle: an output rate is on, and that decides. motion > output rate > off lets it work";
    if ([c isEqual:@"rate"] || !was) return @"guess ahead is idle now: the output rate decides. motion > output rate > off brings it back";
    return nil;
}

// guess ahead acts and an enhance net runs on real frames only (guess::netSplit): said once, when the two come together
static bool aheadNetSplit() { return guess::netSplit(gSet.genAhead && effFrameGen(), rateRuns(), gSet.enhance != 0, gSet.enhanceReal); }
static NSString *aheadNetLine(bool was, bool now) {
    return now && !was ? @"with guess ahead, enhance real frames only makes the picture change its brightness between real frames and guesses. picture > enhance real frames only off, or enhance off" : nil;
}

- (void)command:(NSString *)c {
    NSString *arg = nil;
    NSRange colon = [c rangeOfString:@":"];
    if (colon.location != NSNotFound) { arg = [c substringFromIndex:colon.location + 1]; c = [c substringToIndex:colon.location]; }
    NSString *brief = nil; // a short line instead of the usual hint
    const bool idleWas = gSet.genAhead && rateRuns(), splitWas = aheadNetSplit(); // guess ahead idle for an output rate, or with the net on real frames only
    if ([c isEqual:@"preset"]) { [self applyPreset:arg.intValue]; return; }
    if ([c hasPrefix:@"rec"]) { [self record:c arg:arg]; return; }
    if ([c isEqual:@"presetsave"]) { [self savePreset:arg.intValue]; return; }
    if ([c isEqual:@"presetremove"]) {
        NSString *k = [NSString stringWithFormat:@"customPreset%d", arg.intValue];
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        if (![d dictionaryForKey:k]) return;
        [d removeObjectForKey:k];
        if (_preset == arg.intValue) _preset = 0; // what runs is no longer what that number holds
        if (_presetWas == arg.intValue) _presetWas = 0;
        [self say:[NSString stringWithFormat:@"your preset %d is gone, the built-in one is back on that key. the switches stay as they are", arg.intValue % 10]];
        return;
    }
    if ([c isEqual:@"presetreset"]) {
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        if (_preset && [d dictionaryForKey:[NSString stringWithFormat:@"customPreset%d", _preset]]) _preset = 0; // what runs is no longer what that number holds
        if (_presetWas && [d dictionaryForKey:[NSString stringWithFormat:@"customPreset%d", _presetWas]]) _presetWas = 0; // nor what the changed switches came from
        for (int i = 1; i <= (int)presets().size(); i++) [d removeObjectForKey:[NSString stringWithFormat:@"customPreset%d", i]];
        [self say:@"the built-in presets are back on every number"];
        return;
    }
    if ([c isEqual:@"huddrag"]) { [self testDrag:arg]; return; }
    // help menu: pages in the browser, nothing here changes
    if ([c isEqual:@"helpfixes"]) { [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"https://github.com/k33bs/meyra#help"]]; return; }
    if ([c isEqual:@"discord"]) { [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"https://discord.gg/UpgbaZEUj4"]]; return; }
    NSDictionary *before = presetNow(); // the preset's number stays up until one of its own switches is changed
    if (![c isEqual:@"overlay"] && ![c isEqual:@"overlay-"]) _lastCmd = [c hasPrefix:@"trim"] ? @"trim" : c;
    if ([c isEqual:@"fullscreen"]) [_win toggleFullScreen:nil];
    else if ([c isEqual:@"overlay"] || [c isEqual:@"overlay-"]) { // off -> compact -> every switch -> off, shift + h the other way
        if (arg) { gSet.overlay = !gSet.overlay; gSet.overlayFull = false; } // the menu item: on or off
        else {
            int st = stepOverlay(!gSet.overlay ? 0 : !gSet.overlayFull ? 1 : 2, [c hasSuffix:@"-"]);
            gSet.overlay = st > 0; gSet.overlayFull = st == 2;
        }
        settingsSave("overlay"); settingsSave("overlayFull");
        [_view showAreas:0]; // the hud areas' outlines go with the overlay
    }
    else if ([c isEqual:@"framegen"]) { gSet.frameGen = !gSet.frameGen; settingsSave("frameGen"); [self applyRefresh]; } // every screen refresh runs or not
    else if ([c isEqual:@"schedule"]) { gSet.early = arg ? arg.intValue != 0 : !gSet.early; settingsSave("early"); }
    else if ([c isEqual:@"gensmall"] || [c isEqual:@"gensmall-"]) { // the key steps down in size: full, 864, 768, 720 lines, full. shift + t the other way
        gSet.genSmall = arg ? MAX(0, MIN(3, arg.intValue)) : [c hasSuffix:@"-"] ? prevGenSmall(gSet.genSmall, framegen::model() == 4) : nextGenSmall(gSet.genSmall, framegen::model() == 4);
        settingsSave("genSmall");
    }
    else if ([c isEqual:@"genfit"]) { gSet.genFit = !gSet.genFit; settingsSave("genFit"); }
    else if ([c isEqual:@"gendeadline"]) { gSet.genDeadline = arg ? arg.intValue == 1 : !gSet.genDeadline; settingsSave("genDeadline"); }
    else if ([c isEqual:@"genlatenext"]) { gSet.genLateNext = !gSet.genLateNext; settingsSave("genLateNext"); }
    else if ([c isEqual:@"nethalf"]) { gSet.netHalf = !gSet.netHalf; settingsSave("netHalf"); }
    else if ([c isEqual:@"gpuawake"]) { gSet.gpuAwake = !gSet.gpuAwake; settingsSave("gpuAwake"); }
    else if ([c isEqual:@"presentstats"]) { bool was = waits::on(); gSet.presentStats = !was; waits::setRun(false); settingsSave("presentStats"); [self watchWindow]; } // on for the run (--log) counts as on
    else if ([c isEqual:@"genmodel"] || [c isEqual:@"genmodel+"] || [c isEqual:@"genmodel-"]) { // choosing it again looks at the files again
        bool missing = !flyhigh::complete();
        if (missing && arg.intValue > 0 && arg.intValue < 3) { [self command:[NSString stringWithFormat:@"genget:%d", arg.intValue]]; return; } // picked in the menu: ask. the key only hints
        _genWant = 0;
        gSet.genModel = [c hasSuffix:@"+"] ? nextGenModel(gSet.genModel, missing, mfxgen::available()) : [c hasSuffix:@"-"] ? prevGenModel(gSet.genModel, missing, mfxgen::available()) :
                         arg.intValue == 3 || arg.intValue == 4 ? arg.intValue : ((arg.intValue % 3) + 3) % 3;
        flyhigh::retry();
        blocks::retry();
        mfxgen::retry();
        settingsSave("genModel");
    }
    else if ([c isEqual:@"genget"]) { // the licence first
        if (flyhigh::downloading()) { [self say:@"second generator — still downloading"]; return; }
        if (_win.attachedSheet) return; // one at a time
        int want = arg.intValue;
        void (^get)(void) = ^{
          [self say:@"second generator — downloading its files"];
          self->_genWant = want;
          flyhigh::download(^(const std::string &err) {
            int now = self->_genWant; // 0: a preset or another generator was chosen while it ran, that choice stands
            self->_genWant = 0;
            if (err.empty() && now) [self command:[NSString stringWithFormat:@"genmodel:%d", now]]; // by the command, so the presets know
            [self say:!err.empty() ? [NSString stringWithFormat:@"second generator — not downloaded: %@", ns(err)] : now ? @"second generator — downloaded, chosen now" : @"second generator — downloaded"];
          });
        };
        if (gArgs.test && [arg hasSuffix:@"go"] && [[[NSUserDefaults.standardUserDefaults volatileDomainForName:NSArgumentDomain][@"genModelDir"] description] length]) { get(); return; } // a test folder only
        NSAlert *a = [NSAlert new];
        a.messageText = @"Download the second generator's files?";
        a.informativeText = @"FlyHighFG is a frame generation model by the FlyHigh project and is not part of Meyra. Its files (1.6 MB) come from github.com/getflyhigh/flyhigh-engine and go into Application Support/Meyra/flyhighfg.\n\n"
                            @"They are licensed CC BY-NC 4.0: free to use and share for noncommercial purposes, with attribution to the FlyHigh project. Commercial use needs a licence from them.";
        [a addButtonWithTitle:@"Download"].keyEquivalent = @""; // not on return: that is the key that opened this
        [a addButtonWithTitle:@"Cancel"].keyEquivalent = @"\033";
        [a addButtonWithTitle:@"Read the Licence"];
        void (^answer)(NSModalResponse) = ^(NSModalResponse r) {
          if (r == NSAlertFirstButtonReturn) get();
          else if (r == NSAlertThirdButtonReturn) [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"https://github.com/getflyhigh/flyhigh-engine/blob/34c3fb6383b5d94146cd36878482367f49bb06dc/models/WEIGHTS_LICENSE.md"]];
        };
        if (_win.visible) [a beginSheetModalForWindow:_win completionHandler:answer];
        else answer([a runModal]);
        return;
    }
    else if ([c isEqual:@"rate"]) { // rate:MODE or rate:MODE:NUM
        NSArray<NSString *> *v = [arg componentsSeparatedByString:@":"];
        gSet.rate = clampRate(v.firstObject.intValue);
        gSet.rateNum = clampRateNum(gSet.rate, v.count > 1 ? v[1].doubleValue : 0); // common.h: as the load does
        settingsSave("rate"); settingsSave("rateNum");
        [self applyRefresh]; // 2 leaves the screen's rate alone, the others match it again
    }
    else if ([c isEqual:@"rateblend"]) { gSet.rateBlend = !gSet.rateBlend; settingsSave("rateBlend"); }
    else if ([c isEqual:@"genmulti"]) { gSet.genMulti = !gSet.genMulti; settingsSave("genMulti"); long x, y; framegen::multiCuts(x, y); } // the log's counts start over
    else if ([c isEqual:@"ratesnap"]) { if (arg.length) { gSet.rateSnap = clampRateSnap(arg.floatValue); settingsSave("rateSnap"); } } // no number: kept, as the side commands
    else if ([c isEqual:@"ratecushion"]) { gSet.rateCushion = MIN(3, MAX(0, arg.intValue)); settingsSave("rateCushion"); }
    else if ([c isEqual:@"rateevenlate"]) { gSet.rateEvenLate = !gSet.rateEvenLate; settingsSave("rateEvenLate"); }
    else if ([c isEqual:@"ratecatchup"]) { gSet.rateCatchUp = !gSet.rateCatchUp; settingsSave("rateCatchUp"); }
    else if ([c isEqual:@"rateyield"]) { gSet.rateYield = !gSet.rateYield; settingsSave("rateYield"); }
    else if ([c isEqual:@"ratephase"]) { gSet.ratePhase = !gSet.ratePhase; settingsSave("ratePhase"); }
    else if ([c isEqual:@"rateenhancemade"]) { gSet.rateEnhanceMade = !gSet.rateEnhanceMade; settingsSave("rateEnhanceMade"); }
    else if ([c isEqual:@"genshift"]) { gSet.genShift = !gSet.genShift; settingsSave("genShift"); }
    else if ([c isEqual:@"genshiftfade"]) { gSet.genShiftFade = !gSet.genShiftFade; settingsSave("genShiftFade"); }
    else if ([c isEqual:@"gendoubt"]) { gSet.genDoubt = !gSet.genDoubt; settingsSave("genDoubt"); }
    else if ([c isEqual:@"gensmallfast"]) { gSet.genSmallFast = !gSet.genSmallFast; settingsSave("genSmallFast"); }
    else if ([c isEqual:@"gendetail"] && arg) brief = [self detailKey];
    else if ([c isEqual:@"gendetail"]) { gSet.genDetail = !gSet.genDetail; settingsSave("genDetail"); }
    else if ([c isEqual:@"gentrust"]) { gSet.genTrust = !gSet.genTrust; settingsSave("genTrust"); }
    else if ([c isEqual:@"genfallback"]) { gSet.genFallback = !gSet.genFallback; settingsSave("genFallback"); }
    else if ([c isEqual:@"gensides"]) { gSet.genSides = !gSet.genSides; settingsSave("genSides"); }
    else if ([c isEqual:@"genoutline"]) { gSet.genOutline = !gSet.genOutline; settingsSave("genOutline"); }
    else if ([c isEqual:@"genhuderase"]) { gSet.genHudErase = !gSet.genHudErase; settingsSave("genHudErase"); }
    else if ([c isEqual:@"gencutguard"]) { gSet.genCutGuard = !gSet.genCutGuard; settingsSave("genCutGuard"); }
    else if ([c isEqual:@"gensharp"]) { gSet.genSharp = !gSet.genSharp; settingsSave("genSharp"); }
    else if ([c isEqual:@"genstill"]) { gSet.genStill = ((arg.intValue % 5) + 5) % 5; settingsSave("genStill"); }
    else if ([c isEqual:@"genstill+"]) { gSet.genStill = (gSet.genStill + 1) % 4; settingsSave("genStill"); }
    else if ([c isEqual:@"genstill-"]) { gSet.genStill = (gSet.genStill + 3) % 4; settingsSave("genStill"); }
    else if ([c isEqual:@"passthrough"]) { gSet.passthrough = !gSet.passthrough; settingsSave("passthrough"); [self applyRefresh]; }
    else if ([c isEqual:@"levels"]) { gSet.levels = ((arg.intValue % 3) + 3) % 3; settingsSave("levels"); }
    else if ([c isEqual:@"levels+"]) { gSet.levels = (gSet.levels + 1) % 3; settingsSave("levels"); }
    else if ([c isEqual:@"levels-"]) { gSet.levels = (gSet.levels + 2) % 3; settingsSave("levels"); }
    else if ([c isEqual:@"colour"] || [c isEqual:@"colour+"] || [c isEqual:@"colour-"]) {
        gSet.colour = ((([c isEqual:@"colour"] ? arg.intValue : gSet.colour + ([c hasSuffix:@"-"] ? 2 : 1)) % 3) + 3) % 3;
        settingsSave("colour");
        renderer::applyColour();
    }
    else if ([c isEqual:@"deband"]) { gSet.deband = !gSet.deband; settingsSave("deband"); }
    else if ([c isEqual:@"denoise"]) { gSet.denoise = !gSet.denoise; settingsSave("denoise"); }
    else if ([c isEqual:@"hudlock"]) { gSet.hudLock = !gSet.hudLock; settingsSave("hudLock"); }
    else if ([c isEqual:@"hudmark"]) { // again, or esc: not after all
        int w, h, fw, fh, up;
        renderer::lastSize(w, h, fw, fh, up);
        int cm = gSet.passthrough ? 0 : gSet.compare.load();
        if (!_view.marking && (cm == 4 || cm == 5 || cm == 7)) { [self say:@"hud areas — not while the compare view shows the picture twice or in strips: the drag would land elsewhere. / changes the view"]; return; }
        int ca[4] = {}, cs[4] = {};
        renderer::cropRects(ca, cs);
        if (!_view.marking && renderer::cropOn()) { [self say:@"hud areas — not while the letterbox crop zooms the picture: the bands are off screen. turn it off in side bars first"]; return; }
        float sr = 1, sc = 0;
        renderer::stretchNow(sr, sc);
        if (!_view.marking && sr > 1.001f) { [self say:@"hud areas — not while the side stretch bends the picture: the drag would land elsewhere. turn it off in side bars first"]; return; }
        _view.marking = !_view.marking && gSet.hudN < kHudMax && w > 0;
    }
    else if ([c isEqual:@"hudclear"]) { gSet.hudN = 0; settingsSave("hudRects"); _view.marking = NO; logLine("hud areas: none"); }
    else if ([c isEqual:@"hudshow"]) { gSet.hudShow = !gSet.hudShow; settingsSave("hudShow"); [_view showAreas:0]; }
    else if ([c isEqual:@"cuttest"]) { gSet.cutTest = !gSet.cutTest; settingsSave("cutTest"); }
    else if ([c isEqual:@"repeatalt"]) {
        gSet.repeatAlt = arg ? arg.boolValue : !gSet.repeatAlt;
        logLine("repeats by their rhythm: %s", gSet.repeatAlt ? "on" : "off");
        brief = gSet.repeatAlt ? @"repeats by their rhythm on: a repeat may differ, the small-large rhythm of the steps tells it" : @"repeats by their rhythm off";
    }
    else if ([c isEqual:@"genahead"]) { // session only, never saved, as its sub-switches
        gSet.genAhead = arg ? arg.boolValue : !gSet.genAhead;
        if (gSet.genAhead) blocks::retry(); // as choosing it: a refusal is looked at again
        logLine("guess ahead: %s", gSet.genAhead ? "on" : "off");
        int why = guess::gate({gSet.genAhead, gSet.frameGen, gSet.passthrough, rateRuns(), renderer::deepNow(), true, true}); // as the next frame will find it
        brief = why == guess::kOff ? @"guess ahead off" : why == guess::kActs ? @"guess ahead on: real frames up at once, guesses until the next one"
              : [@"guess ahead selected, " stringByAppendingString:@(guess::words(why))];
    }
    else if ([c isEqual:@"aheadholes"]) { gSet.aheadHoles = std::clamp(arg.intValue, 0, 2); logLine("guess ahead: holes %s", gSet.aheadHoles == 2 ? "blended" : gSet.aheadHoles == 1 ? "keep the real frame" : "stretched"); }
    else if ([c isEqual:@"aheadfield"]) { gSet.aheadField = std::clamp(arg.intValue, 0, 2); logLine("guess ahead: motion %s", aheadFieldName()); }
    else if ([c isEqual:@"aheadstep"]) { gSet.aheadStep = guess::stepPick(arg.intValue); logLine("guess ahead: %d %% of the step", gSet.aheadStep.load()); }
    else if ([c isEqual:@"aheadbrake"]) { gSet.aheadBrake = std::clamp(arg.intValue, 0, 2); logLine("guess ahead: brake %s", gSet.aheadBrake == 2 ? "strong" : gSet.aheadBrake == 1 ? "soft" : "off"); }
    else if ([c isEqual:@"aheadaccel"] || [c isEqual:@"aheadturn"] || [c isEqual:@"aheadkeep"]) {
        std::atomic<bool> &v = [c isEqual:@"aheadaccel"] ? gSet.aheadAccel : [c isEqual:@"aheadturn"] ? gSet.aheadTurn : gSet.aheadKeep;
        v = arg ? arg.boolValue : !v;
        logLine("guess ahead: %s %s", c.UTF8String + 5, v ? "on" : "off");
    }
    else if ([c isEqual:@"assume30"]) {
        gSet.assume30 = arg ? arg.boolValue : !gSet.assume30;
        logLine("assume 30 fps: %s", gSet.assume30 ? "on" : "off");
        brief = !gSet.assume30 ? @"assume 30 fps off"
              : renderer::assuming30() ? @"assume 30 fps on: skips alternate input frames"
              : @"assume 30 fps selected: needs frame generation, 60 hz input and output rate off";
    }
    else if ([c isEqual:@"repeattol"]) { gSet.repeatTol = !gSet.repeatTol; settingsSave("repeatTol"); }
    else if ([c isEqual:@"ptstime"]) { gSet.ptsTime = !gSet.ptsTime; settingsSave("ptsTime"); }
    else if ([c isEqual:@"repeatroll"]) { gSet.repeatRoll = !gSet.repeatRoll; settingsSave("repeatRoll"); }
    else if ([c isEqual:@"stabilise"]) { gSet.stabilise = !gSet.stabilise; settingsSave("stabilise"); }
    else if ([c isEqual:@"chromareal"]) { gSet.chromaReal = !gSet.chromaReal; settingsSave("chromaReal"); }
    else if ([c isEqual:@"chromaluma"]) { gSet.chromaLuma = !gSet.chromaLuma; settingsSave("chromaLuma"); }
    else if ([c isEqual:@"chromaexact"]) { gSet.chromaExact = !gSet.chromaExact; settingsSave("chromaExact"); }
    else if ([c isEqual:@"chromasite"]) { // 0 the standard, 1 the preset, "cb cr" the measured numbers. a result stays on offer, so they can be compared
        [self measureTick]; // one that ended within the last second is not lost
        sitemeasure::Pos p = sitemeasure::posOf(arg.UTF8String);
        const sitemeasure::Pos *k = _kept.of(_sourceId);
        if (sitemeasure::saves(p, {gSet.chromaCb, gSet.chromaCr}, k)) [self setSite:p.cb cr:p.cr how:k && p == *k ? "measured" : "menu"];
        if (k && p == *k && !sitemeasure::running()) { sitemeasure::stop(); _measureWas = 0; } // in use: its overlay row goes, the menu keeps the numbers
    }
    else if ([c isEqual:@"chromameasure"]) { brief = [self measureSite:arg]; if (!brief) return; }
    else if ([c isEqual:@"grain"]) { gSet.grain = fminf(1, fmaxf(0, arg.floatValue)); settingsSave("grain"); }
    else if ([c isEqual:@"sidefill"]) { gSet.sideFill = arg ? arg.intValue : gSet.sideFill ? 0 : 2; clampSide(); settingsSave("sideFill"); }
    else if ([c isEqual:@"sidedim"]) { if (arg.length) { gSet.sideDim = arg.floatValue; clampSide(); settingsSave("sideDim"); } }
    else if ([c isEqual:@"sideblur"]) { if (arg.length) { gSet.sideBlur = arg.floatValue; clampSide(); settingsSave("sideBlur"); } }
    else if ([c isEqual:@"sidesmooth"]) { if (arg.length) { gSet.sideSmooth = arg.floatValue; clampSide(); settingsSave("sideSmooth"); } }
    else if ([c isEqual:@"letterboxcrop"]) { gSet.letterboxCrop = !gSet.letterboxCrop; settingsSave("letterboxCrop"); }
    else if ([c isEqual:@"sidestretch"]) { gSet.sideStretch = arg ? arg.intValue : gSet.sideStretch ? 0 : 2; clampSide(); settingsSave("sideStretch"); }
    else if ([c isEqual:@"enhancereal"]) { gSet.enhanceReal =!gSet.enhanceReal; settingsSave("enhanceReal"); }
    else if ([c isEqual:@"enhancehold"]) { gSet.enhanceHold = !gSet.enhanceHold; settingsSave("enhanceHold"); }
    else if ([c isEqual:@"banding"]) { gSet.banding = levelArg(arg); settingsSave("banding"); }
    else if ([c isEqual:@"clarity"]) { gSet.clarity = levelArg(arg); settingsSave("clarity"); }
    else if ([c isEqual:@"look"] || [c isEqual:@"look+"] || [c isEqual:@"look-"]) { gSet.look = ((([c isEqual:@"look"] ? arg.intValue : gSet.look + ([c hasSuffix:@"-"] ? 3 : 1)) % 4) + 4) % 4; settingsSave("look"); }
    else if ([c isEqual:@"supersample"]) { gSet.superSample = !gSet.superSample; settingsSave("superSample"); }
    else if ([c isEqual:@"srpad"]) { gSet.srPad = !gSet.srPad; settingsSave("srPad"); }
    else if ([c isEqual:@"srgen"]) { gSet.srWithGen = !gSet.srWithGen; settingsSave("srWithGen"); }
    else if ([c isEqual:@"enhance"]) { gSet.enhance = MAX(0, arg.intValue); settingsSave("enhance"); saveNetName(); }
    else if ([c isEqual:@"enhance+"] || [c isEqual:@"enhance-"]) { // the still-picture net takes far too long to land on by key, the menu has it
        gSet.enhance = stepEnhance(gSet.enhance, nets::count(), [c hasSuffix:@"-"], [](int i) { return nets::passes(i) > 64; });
        settingsSave("enhance"); saveNetName(); }
    else if ([c isEqual:@"enhanceat"]) { gSet.enhanceAt = ((arg.intValue % 3) + 3) % 3; settingsSave("enhanceAt"); }
    else if ([c isEqual:@"enhancedown"]) { gSet.enhanceDown = ((arg.intValue % 2) + 2) % 2; settingsSave("enhanceDown"); }
    else if ([c isEqual:@"upscale"]) { gSet.upscale = arg.intValue == 5 ? 5 : ((arg.intValue % 5) + 5) % 5; settingsSave("upscale"); }
    else if ([c isEqual:@"upscale+"]) { gSet.upscale = nextUpscale(gSet.upscale, superres::available()); settingsSave("upscale"); }
    else if ([c isEqual:@"upscale-"]) { gSet.upscale = prevUpscale(gSet.upscale, superres::available()); settingsSave("upscale"); }
    else if ([c isEqual:@"sharp"]) { gSet.sharpen = fminf(1, fmaxf(0, arg.floatValue)); settingsSave("sharpen"); }
    else if ([c isEqual:@"sharp+"]) { gSet.sharpen = fminf(1, roundf(gSet.sharpen * 10 + 1) / 10); settingsSave("sharpen"); }
    else if ([c isEqual:@"sharp-"]) { gSet.sharpen = fmaxf(0, roundf(gSet.sharpen * 10 - 1) / 10); settingsSave("sharpen"); }
    else if ([c isEqual:@"audio"]) { gSet.audio = !gSet.audio; settingsSave("audio"); [self audioToggled]; }
    else if ([c isEqual:@"trim+"]) { gSet.audioTrim = gSet.audioTrim + 0.005; settingsSave("audioTrimMs"); }
    else if ([c isEqual:@"trim-"]) { gSet.audioTrim = gSet.audioTrim - 0.005; settingsSave("audioTrimMs"); }
    else if ([c isEqual:@"trim0"]) { gSet.audioTrim = 0; settingsSave("audioTrimMs"); }
    else if ([c isEqual:@"audiofollow"]) { gSet.audioFollow = !gSet.audioFollow; settingsSave("audioFollow"); }
    else if ([c isEqual:@"audiocushion"]) { gSet.audioCushion = MIN(4, MAX(0, arg.intValue)); settingsSave("audioCushion"); } // taken at the next second, as the trim
    else if ([c isEqual:@"audioout"]) { gSet.audioOut = arg.UTF8String ?: ""; settingsSave("audioOut"); audio::setOutput(gSet.audioOut); }
    else if (!gSet.audio && ([c isEqual:@"volume+"] || [c isEqual:@"volume-"] || [c isEqual:@"audiomute"])) { [self say:@"volume: play audio is off (A turns it on)"]; return; }
    else if ([c isEqual:@"volume+"] || [c isEqual:@"volume-"]) { // a step unmutes, like any player
        gSet.audioVol = audioout::step(gSet.audioVol, [c isEqual:@"volume+"] ? 1 : -1);
        gSet.audioMute = false;
        settingsSave("audioVol");
        audio::setGain(gSet.audioVol, gSet.audioMute);
    }
    else if ([c isEqual:@"audiomute"]) { gSet.audioMute = !gSet.audioMute; audio::setGain(gSet.audioVol, gSet.audioMute); } // not saved
    else if ([c isEqual:@"refresh"]) { gSet.refresh = ((arg.intValue % 3) + 3) % 3; settingsSave("refresh"); [self applyRefresh]; }
    else if ([c isEqual:@"source"]) [self startSource:arg.UTF8String persist:YES];
    else if ([c isEqual:@"format"]) [self setPerSource:@"formats" value:arg];
    else if ([c isEqual:@"layout"]) [self setPerSource:@"layouts" value:arg ?: @""];
    else if ([c isEqual:@"debugreport"]) {
        NSString *t = ns([self debugReport]);
        if (!t.length) [self say:@"debug report: could not be made, the clipboard is left as it was"]; // never cleared for nothing
        else {
            NSPasteboard *pb = NSPasteboard.generalPasteboard;
            [pb clearContents];
            [self say:[pb setString:t forType:NSPasteboardTypeString] ? @"debug report copied: paste it into your message" : @"debug report: could not be copied, try again"];
        }
    }
    else if ([c isEqual:@"ain"]) [self setPerSource:@"audioInputs" value:arg];
    else if ([c isEqual:@"restart"]) { // a deliberate restart also forgets the detected levels
        [self measureTick]; // one that ended within the last second is kept under this source's id, not none
        std::string id = _sourceId;
        _sourceId.clear();
        if (!id.empty()) [self startSource:id persist:NO];
    }
    else if ([c isEqual:@"replay"]) [self openReplay];
    else if ([c isEqual:@"picker"]) [self showPicker];
    else if ([c isEqual:@"snapshot"]) [self saveSnapshot];
    else if ([c isEqual:@"actual"]) [self actualSize];
    else if ([c isEqual:@"winsize"]) [self windowHeight:arg.intValue back:false];
    else if ([c isEqual:@"winsize+"] || [c isEqual:@"winsize-"]) [self windowHeight:0 back:[c hasSuffix:@"-"]];
    else if ([c isEqual:@"keys"]) [self showKeys];
    else if ([c isEqual:@"updates"]) [self checkForUpdates:NO];
    else if ([c isEqual:@"keepres"]) { gSet.keepRes = !gSet.keepRes; settingsSave("keepRes"); [_view fit]; }
    else if ([c isEqual:@"rtcapture"]) { gSet.rtCapture = !gSet.rtCapture; settingsSave("rtCapture"); }
    else if ([c isEqual:@"freeze"]) gSet.freeze = !gSet.freeze;
    else if ([c isEqual:@"compare"] || [c isEqual:@"compare+"] || [c isEqual:@"compare-"]) { gSet.compare = ([c isEqual:@"compare"] ? arg.intValue : gSet.compare + ([c hasSuffix:@"-"] ? 7 : 1)) & 7; settingsSave("compare"); _view.marking = NO; } // a drag is mapped by the view it started in
    else if ([c isEqual:@"power"]) { // off: the capture device is let go, nothing is drawn, generated or played. the window and the settings stay
        if (_off) { if (!_sourceId.empty()) [self startSource:_sourceId persist:NO]; else { _off = false; [self showMessage:@"Choose a source from the Source menu."]; } }
        else {
            if (record::state() == 2) [self record:@"record" arg:nil]; // closes the file
            [self stopSource];
            audio::stop();
            liveActivity(false); // the mac may sleep its display again
            _missingId.clear();
            _off = true;
            _fps = 0; _hadFrames = false; // the display gets its own mode back
            gSet.freeze = false;
            renderer::clear();
            [self showMessage:@"Meyra is off.\nTurn it on again in the Meyra menu."];
            [self applyRefresh];
        }
    }
    else if ([c isEqual:@"vsync"]) { gSet.vsync = !gSet.vsync; settingsSave("vsync"); renderer::layer().displaySyncEnabled = gSet.vsync; }
    else if ([c isEqual:@"latedrawable"]) { gSet.lateDrawable = !gSet.lateDrawable; settingsSave("lateDrawable"); }
    else if ([c isEqual:@"drawables"]) { gSet.drawables = gSet.drawables == 2 ? 3 : 2; settingsSave("drawables"); renderer::applyDrawables(); }
    else if ([c isEqual:@"gamemode"]) {
        if (!setGameMode(!gameModeOn())) NSBeep();
    }
    else if ([c isEqual:@"updatesAtLaunch"]) {
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        [d setBool:![d boolForKey:@"checkUpdatesAtLaunch"] forKey:@"checkUpdatesAtLaunch"];
    }
    else if ([c isEqual:@"revertUpdate"]) [self revertUpdate];
    if (![before isEqual:presetNow()]) { if (_preset) _presetWas = _preset; _preset = 0; }
    if (NSString *idle = aheadRateLine(c, idleWas, gSet.genAhead && rateRuns())) [self say:idle]; // in place of the usual line
    else if (NSString *split = aheadNetLine(splitWas, aheadNetSplit())) [self say:split];
    else if (brief) { logLine("hint: %s", brief.UTF8String); [self brief:brief]; }
    else [self hint:c];
    [self updateOverlay:_last gen:_lastGen sr:_lastSr];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self updateLabels]; }); // once a frame with the new stages is drawn
}

// hud areas: the view hands over what a drag marked
- (void)hudAreaAdd:(NSRect)r {
    int n = gSet.hudN;
    if (r.size.width <= 0 || r.size.height <= 0) { [self say:@"hud area: nothing marked — the drag was too small or beside the picture. Q to try again"]; return; }
    if (n >= kHudMax) return;
    gSet.hudRect[4 * n] = (float)r.origin.x; gSet.hudRect[4 * n + 1] = (float)r.origin.y; gSet.hudRect[4 * n + 2] = (float)r.size.width; gSet.hudRect[4 * n + 3] = (float)r.size.height;
    gSet.hudN = n + 1;
    settingsSave("hudRects");
    logLine("hud areas: %s", hudRectsText().c_str());
    [_view showAreas:2.5];
    [self say:[NSString stringWithFormat:@"hud area %d of %d marked — in generated frames this part of the picture now always comes from the real frame%@. Q marks another, the motion menu clears them",
               n + 1, kHudMax, effFrameGen() ? @"" : @" (nothing to do while frame generation is off)"]];
}
// for tests: huddrag:x0,y0,x1,y1 in parts of the view, y from the top. goes through the view's own mouse handling
- (void)testDrag:(NSString *)arg {
    NSArray<NSString *> *v = [arg componentsSeparatedByString:@","];
    if (v.count != 4) return;
    NSSize b = _view.bounds.size;
    NSRect pr = _view.pictureRect;
    logLine("huddrag: view %.0fx%.0f points, picture at %.1f,%.1f %.1fx%.1f (from the bottom left)", b.width, b.height, pr.origin.x, pr.origin.y, pr.size.width, pr.size.height);
    NSEventType types[] = {NSEventTypeLeftMouseDown, NSEventTypeLeftMouseDragged, NSEventTypeLeftMouseUp};
    for (int i = 0; i < 3; i++) {
        NSPoint q = [_view convertPoint:NSMakePoint(v[i ? 2 : 0].doubleValue * b.width, (1 - v[i ? 3 : 1].doubleValue) * b.height) toView:nil];
        NSEvent *ev = [NSEvent mouseEventWithType:types[i] location:q modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:_win.windowNumber
                                          context:nil eventNumber:0 clickCount:1 pressure:i < 2 ? 1 : 0];
        if (i == 0) [_view mouseDown:ev]; else if (i == 1) [_view mouseDragged:ev]; else [_view mouseUp:ev];
    }
}

// a hint line of its own. stays while the overlay is up, else for 6 seconds
- (void)say:(NSString *)t { [self say:t for:6]; }
- (void)say:(NSString *)t for:(double)sec {
    _hint = t;
    double keep = gSet.overlay ? 1e12 : sec;
    _hintUntil = nowSec() + keep;
    logLine("hint: %s", t.UTF8String);
    if (keep < 100) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(keep * 1.01 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (nowSec() < self->_hintUntil) return; // a later line is up
        self->_hint = nil;
        [self updateOverlay:self->_last gen:self->_lastGen sr:self->_lastSr];
    });
    [self updateOverlay:_last gen:_lastGen sr:_lastSr];
}

static NSArray<NSString *> *presetKeys() {
    return @[@"passthrough", @"deband", @"upscale", @"sharpen", @"enhance", @"enhanceAt", @"enhanceReal", @"enhanceHold", @"superSample", @"denoise", @"frameGen", @"early",
             @"genSmall", @"genStill", @"genModel", @"hudLock", @"cutTest", @"repeatTol", @"ptsTime", @"vsync", @"netHalf", @"genDeadline", @"genLateNext", @"look", @"banding", @"clarity", @"enhanceDown", @"srWithGen", @"srPad",
             @"genShift", @"genDoubt", @"repeatRoll", @"grain", @"stabilise", @"rate", @"rateNum", @"rateBlend", @"genMulti",
             @"genSmallFast", @"genFallback", @"genSides", @"genOutline", @"genHudErase", @"genCutGuard", @"genSharp", @"rateSnap", @"rateCushion", @"rateEvenLate", @"rateEnhanceMade", @"genDetail", @"genTrust", @"rateCatchUp", @"rateYield", @"ratePhase", @"genFit",
             @"genShiftFade"];
}
// what those are set to right now, as the running state has them (a command line's -key value included)
static NSDictionary *presetNow() {
    return @{@"passthrough": @((bool)gSet.passthrough), @"deband": @((bool)gSet.deband), @"upscale": @(gSet.upscale.load()), @"sharpen": @(round(gSet.sharpen * 100) / 100),
             @"enhance": @(gSet.enhance.load()), @"enhanceAt": @(gSet.enhanceAt.load()), @"enhanceReal": @((bool)gSet.enhanceReal), @"enhanceHold": @((bool)gSet.enhanceHold),
             @"superSample": @((bool)gSet.superSample), @"denoise": @((bool)gSet.denoise), @"frameGen": @((bool)gSet.frameGen), @"early": @((bool)gSet.early),
             @"genSmall": @(gSet.genSmall.load()), @"genStill": @(gSet.genStill.load()), @"genModel": @(gSet.genModel.load()), @"hudLock": @((bool)gSet.hudLock),
             @"cutTest": @((bool)gSet.cutTest), @"repeatTol": @((bool)gSet.repeatTol), @"ptsTime": @((bool)gSet.ptsTime), @"vsync": @((bool)gSet.vsync),
             @"netHalf": @((bool)gSet.netHalf), @"genDeadline": @(gSet.genDeadline.load()), @"genLateNext": @((bool)gSet.genLateNext), @"look": @(gSet.look.load()), @"banding": @(gSet.banding.load()), @"clarity": @(gSet.clarity.load()),
             @"enhanceDown": @(gSet.enhanceDown.load()), @"srWithGen": @((bool)gSet.srWithGen), @"srPad": @((bool)gSet.srPad),
             @"genShift": @((bool)gSet.genShift), @"genDoubt": @((bool)gSet.genDoubt), @"repeatRoll": @((bool)gSet.repeatRoll), @"grain": @(round(gSet.grain * 100) / 100),
             @"stabilise": @((bool)gSet.stabilise), @"rate": @(gSet.rate.load()), @"rateNum": @(round(gSet.rateNum * 100) / 100), @"rateBlend": @((bool)gSet.rateBlend), @"genMulti": @((bool)gSet.genMulti),
             @"genSmallFast": @((bool)gSet.genSmallFast), @"genFallback": @((bool)gSet.genFallback), @"genSides": @((bool)gSet.genSides), @"genOutline": @((bool)gSet.genOutline), @"genHudErase": @((bool)gSet.genHudErase),
             @"genCutGuard": @((bool)gSet.genCutGuard), @"genSharp": @((bool)gSet.genSharp), @"rateSnap": @(round(gSet.rateSnap * 1000) / 1000), @"rateCushion": @(gSet.rateCushion.load()),
             @"rateEvenLate": @((bool)gSet.rateEvenLate), @"rateEnhanceMade": @((bool)gSet.rateEnhanceMade), @"genDetail": @((bool)gSet.genDetail), @"genTrust": @((bool)gSet.genTrust),
             @"rateCatchUp": @((bool)gSet.rateCatchUp), @"rateYield": @((bool)gSet.rateYield), @"ratePhase": @((bool)gSet.ratePhase), @"genFit": @((bool)gSet.genFit),
             @"genShiftFade": @((bool)gSet.genShiftFade)};
}
// the plain base every preset starts from, the same keys as presetKeys and presetNow (--self-test checks)
static NSDictionary *presetBase() {
    return @{@"passthrough": @NO, @"deband": @YES, @"upscale": @1, @"sharpen": @0.6, @"enhance": @0, @"enhanceAt": @0, @"enhanceReal": @NO, @"enhanceHold": @NO,
             @"superSample": @NO, @"denoise": @NO, @"frameGen": @YES, @"early": @NO, @"genSmall": @0, @"genStill": @0, @"genModel": @0, @"hudLock": @NO,
             @"cutTest": @NO, @"repeatTol": @NO, @"ptsTime": @NO, @"vsync": @YES, @"netHalf": @NO, @"genDeadline": @0, @"genLateNext": @NO, @"look": @0, @"banding": @0, @"clarity": @0, @"enhanceDown": @0, @"srWithGen": @YES, @"srPad": @YES,
             @"genShift": @NO, @"genDoubt": @NO, @"repeatRoll": @NO, @"grain": @0, @"stabilise": @NO, @"rate": @0, @"rateNum": @0, @"rateBlend": @NO, @"genMulti": @NO,
             @"genSmallFast": @NO, @"genFallback": @NO, @"genSides": @NO, @"genOutline": @NO, @"genHudErase": @NO, @"genCutGuard": @NO, @"genSharp": @NO,
             @"rateSnap": @0.1, @"rateCushion": @0, @"rateEvenLate": @NO, @"rateEnhanceMade": @NO, @"genDetail": @NO, @"genTrust": @NO, @"rateCatchUp": @NO, @"rateYield": @NO, @"ratePhase": @NO, @"genFit": @YES,
             @"genShiftFade": @NO};
}
// --self-test: the switches a set of preset values turns on that would sit idle by the settings alone (the screen, the
// source and the gpu decide the rest, and only a run shows those). netScale: the chosen net's (enhance, or the preset's
// nets) scale, 2 or 1 (same size out), 0 for none. each rule follows the place that decides it: validateMenuItem's
// greying, yieldActs, multiWhy, renderer.mm's tick (genSmall), the enhance gate (renderer.mm, en = 0 while made frames
// go up), netMadeTick and the supersample gate (renderer.mm: a net whose picture is wider than the source)
static NSArray<NSString *> *presetGates(NSDictionary *v, int netScale) {
    auto i = [&](NSString *k) { return [v[k] intValue]; };
    auto b = [&](NSString *k) { return [v[k] boolValue]; };
    NSMutableArray<NSString *> *o = [NSMutableArray new];
    int rate = i(@"rate"), gm = i(@"genModel"), small = i(@"genSmall"), cushion = i(@"rateCushion");
    bool gen = b(@"frameGen") && !b(@"passthrough"), rr = rate && gen, blend = rr && b(@"rateBlend");
    bool net = netScale > 0 && !b(@"passthrough");
    if (!gen) for (NSString *k in @[@"rate", @"genSmall", @"genDetail", @"genMulti", @"genModel", @"genStill", @"hudLock", @"cutTest", @"early", @"rateYield", @"rateEnhanceMade"])
        if (i(k)) [o addObject:[k stringByAppendingString:@": frame generation is off"]];
    if (!gen) return o;
    if (b(@"rateEvenLate") && !(rr && cushion > 0 && rate >= 1 && rate <= 3)) [o addObject:@"rateEvenLate: needs ride out and every signal tick, every screen refresh or a fixed rate"];
    if (b(@"rateCatchUp") && (!(rr && (rate == 2 || (rate == 3 && cushion))) || (b(@"rateEvenLate") && cushion))) [o addObject:@"rateCatchUp: needs every screen refresh or a fixed rate with ride out, not even out"];
    if (b(@"rateYield") && !(rr ? rate == 4 || rate == 5 : !rate && b(@"early"))) [o addObject:@"rateYield: needs times, times following the gap, or no rate on the early schedule"];
    if (b(@"ratePhase") && (!rr || rate == 2)) [o addObject:@"ratePhase: needs an output rate other than every screen refresh"];
    if (b(@"rateBlend") && !rr) [o addObject:@"rateBlend: needs an output rate"];
    if (b(@"rateEnhanceMade") && (!rr || !net)) [o addObject:@"rateEnhanceMade: needs an output rate and a net"];
    if (net && rr && rate != 6 && !b(@"rateEnhanceMade")) [o addObject:@"enhance: not after frame generation with an output rate (enhance made frames too is off)"];
    if (b(@"genMulti") && (!rr || blend || gm || small < 1 || small > 3)) [o addObject:@"genMulti: needs an output rate, apple's generator and generate at 1536x864 or smaller"];
    if (small && (blend || !(gm == 0 || (gm == 4 && small == 1)))) [o addObject:@"genSmall: apple's generator only (the metalfx one at 1280x720)"];
    if (b(@"genDetail") && (small != 1 || gm || blend)) [o addObject:@"genDetail: needs apple's generator at 1280x720"];
    if (b(@"genDetail") && b(@"genMulti") && rr) [o addObject:@"genDetail: idle while every in-between makes quarters"];
    if (b(@"genTrust") && !b(@"genDetail")) [o addObject:@"genTrust: needs genDetail"];
    if (rr && (b(@"early") || i(@"genDeadline") || b(@"genLateNext"))) [o addObject:@"early / genDeadline / genLateNext: the output rate decides"];
    if (!rr && i(@"genDeadline") && !b(@"early")) [o addObject:@"genDeadline: needs the early schedule"];
    for (NSString *k in @[@"genShift", @"genDoubt", @"genSmallFast", @"genSides", @"genOutline", @"genHudErase", @"genSharp", @"genFallback", @"genCutGuard", @"genShiftFade"])
        if (b(k) && (gm != 3 || (([k isEqual:@"genFallback"] || [k isEqual:@"genCutGuard"]) && !rr))) [o addObject:[k stringByAppendingString:@": block matching only"]];
    if (b(@"genShiftFade") && gm == 3 && !b(@"genShift")) [o addObject:@"genShiftFade: needs genShift"];
    if ((b(@"enhanceReal") || b(@"enhanceHold") || b(@"netHalf")) && !net) [o addObject:@"enhanceReal / enhanceHold / netHalf: no net"];
    if (b(@"superSample") && net && netScale == 2) [o addObject:@"superSample: idle with a 2x enhance net"];
    if (b(@"stabilise") && rr) [o addObject:@"stabilise: steps aside while made frames go up"];
    if (i(@"upscale") == 2 && (!b(@"srWithGen") || rr)) [o addObject:@"upscale apple super resolution: waits while frame generation is on, or while made frames go up"];
    return o;
}
// a built-in's net: the first of its names that is installed, as its number (0: none of them)
static int presetNet(NSArray<NSString *> *names) {
    for (NSString *want in names)
        for (int i = 1; i <= nets::count(); i++)
            if ([[@(nets::name(i)).lowercaseString stringByReplacingOccurrencesOfString:@"-" withString:@" "] containsString:want]) return i;
    return 0;
}
static void logPreset(const char *what, int n) {
    NSDictionary *v = presetNow();
    NSMutableArray<NSString *> *t = [NSMutableArray new];
    for (NSString *k in presetKeys()) [t addObject:[NSString stringWithFormat:@"%@ %@", k, v[k]]];
    logLine("preset %d %s: %s", n % 10, what, [t componentsJoinedByString:@" "].UTF8String);
}
// the switches as they are now, kept under a number. the built-in one comes back with "restore built-in presets"
- (void)savePreset:(int)n {
    if (n < 1 || n > (int)presets().size()) return;
    NSMutableDictionary *v = [presetNow() mutableCopy];
    int en = gSet.enhance;
    if (en > 0 && en <= nets::count()) v[@"enhanceName"] = @(nets::name(en)); // the number is the net's place in the list, which changes when nets are added
    [NSUserDefaults.standardUserDefaults setObject:v forKey:[NSString stringWithFormat:@"customPreset%d", n]];
    _preset = n;
    logPreset("saved", n);
    [self say:[NSString stringWithFormat:@"saved the switches as they are now as preset %d. key %d brings them back, shift + %d saves over it again", n % 10, n % 10, n % 10]];
}

- (void)applyPreset:(int)n {
    if (n < 1 || n > (int)presets().size()) return;
    const Preset &p = presets()[n - 1];
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSDictionary *own = [d dictionaryForKey:[NSString stringWithFormat:@"customPreset%d", n]]; // saved over this slot with shift + the number
    const bool idleWas = gSet.genAhead && rateRuns(), splitWas = aheadNetSplit();
    NSMutableDictionary *v = [presetBase() mutableCopy]; // built-ins: the base (no output rate) and their own set. your own keep theirs (saved before these keys: the defaults, what they were then)
    [v addEntriesFromDictionary:own ?: p.set];
    NSString *netNote = @"";
    if (NSString *name = v[@"enhanceName"]) { // your own: the net by its name
        int found = 0;
        for (int i = 1; i <= nets::count() && !found; i++) if ([name isEqual:@(nets::name(i))]) found = i;
        v[@"enhance"] = @(found);
        [v removeObjectForKey:@"enhanceName"];
        if (!found) netNote = [NSString stringWithFormat:@" (its enhance net, %@, is not installed: enhance is off)", name.lowercaseString];
    }
    if (p.nets && !own) { // the first of its nets that is there
        int found = presetNet(p.nets);
        v[@"enhance"] = @(found);
        netNote = found ? [NSString stringWithFormat:@" (enhance: %@)", @(nets::name(found)).lowercaseString] : @" (no enhance net found)";
    }
    for (NSString *k in v) [d setObject:v[k] forKey:k];
    settingsLoad();
    saveNetName();
    renderer::layer().displaySyncEnabled = gSet.vsync;
    if (gSet.genModel == 3) blocks::retry();
    if (gSet.genModel == 4) { mfxgen::retry(); if (!framegen::model()) netNote = [netNote stringByAppendingFormat:@" (%s, apple's stays in use)", *framegen::modelNote() ? framegen::modelNote() : "metalfx generator not in use"]; }
    if (gSet.genModel == 1 || gSet.genModel == 2) { // as choosing it in the menu: look at its files again, and say so when they are not there
        flyhigh::retry();
        if (!framegen::model()) netNote = [netNote stringByAppendingFormat:@" (second generator: %s, apple's stays in use)", !flyhigh::complete() ? "not installed, return downloads it, 1.6 mb" : *framegen::modelNote() ? framegen::modelNote() : "not in use"];
    }
    if (NSString *idle = aheadRateLine(@"preset", idleWas, gSet.genAhead && rateRuns())) netNote = [netNote stringByAppendingFormat:@" (%@)", idle];
    else if (NSString *split = aheadNetLine(splitWas, aheadNetSplit())) netNote = [netNote stringByAppendingFormat:@" (%@)", split];
    _preset = n; _presetWas = 0; _genWant = 0;
    [self applyRefresh]; // frame generation, passthrough or the rate may have changed
    logPreset("applied", n);
    // a command line's -key value outranks what a preset stores: say so, a test run would look like a broken preset
    NSMutableArray<NSString *> *kept = [NSMutableArray new];
    NSDictionary *now = presetNow();
    for (NSString *k in presetKeys()) if (fabs([now[k] doubleValue] - [v[k] doubleValue]) > 0.006) [kept addObject:k];
    if (kept.count) logLine("preset %d: not taken, set on the command line for this run: %s", n % 10, [kept componentsJoinedByString:@" "].UTF8String);
    [self say:own ? [NSString stringWithFormat:@"preset %d, your own — the switches as you saved them with shift + %d%@", n % 10, n % 10, netNote]
                  : [NSString stringWithFormat:@"preset %d, %s — %s%@. shift + %d saves the switches as they are then on this key", n % 10, p.name, p.what, netNote, n % 10]];
}

// the volume keys: the level as a bar for 1.5 s, also with the overlay off, then gone. the same hint line as other
// keys, only shorter and briefer
- (void)showVolume { [self brief:ns(audioout::bar(gSet.audioVol, gSet.audioMute))]; }
// a hint line for 1.5 s, also with the overlay up. drawn by the caller: command: and -second end with the overlay, so
// one render a key press
- (void)brief:(NSString *)t {
    _hint = t;
    _hintUntil = nowSec() + 1.5;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * 1.01 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (nowSec() < self->_hintUntil) return; // a later line is up
        self->_hint = nil;
        [self updateOverlay:self->_last gen:self->_lastGen sr:self->_lastSr];
    });
}
// option + t: bring back detail on or off. on also picks 1280x720, so the key always shows something on a 1080p
// source. off leaves the size alone and always works
- (NSString *)detailKey {
    if (!gSet.genDetail) {
        int w, h, fw, fh, up;
        renderer::lastSize(w, h, fw, fh, up);
        if (const char *why = detailKeyWhy(gSet.passthrough, detail::usable(), detail::note(), framegen::available(), framegen::model(), w, h))
            return [NSString stringWithFormat:@"bring back detail: %s", why];
    }
    gSet.genDetail = !gSet.genDetail;
    settingsSave("genDetail");
    bool sized = gSet.genDetail && gSet.genSmall != 1;
    if (sized) { gSet.genSmall = 1; settingsSave("genSmall"); }
    return !gSet.genDetail ? @"bring back detail off" : [NSString stringWithFormat:@"bring back detail on%@%s", sized ? @", generate at 1280×720" : @"", detailKeyIdle(effNoise(), gSet.frameGen)];
}

// audio > output as words: automatic, the chosen device's name, or that it is not connected
- (NSString *)outputText {
    if (gSet.audioOut.empty()) return @"automatic (system default)";
    std::vector<audioout::Out> l;
    for (auto &o : audio::outputs()) l.push_back({o.name, o.uid, o.transport});
    std::vector<std::string> t = audioout::titles(l);
    for (size_t i = 0; i < l.size(); i++) if (l[i].uid == gSet.audioOut) return ns(t[i]);
    return @"chosen one not connected, the default plays";
}

// why a greyed switch cannot act now, for the hint line after its key (a key works while its menu item is greyed)
static NSString *greyWhy(NSString *b) {
    if (gSet.passthrough) return @"does nothing while plain passthrough is on";
    if ([b isEqual:@"refresh"]) return @"every screen refresh keeps the screen's rate";
    bool sched = [b isEqual:@"schedule"] || [b isEqual:@"gendeadline"] || [b isEqual:@"genlatenext"];
    if ((sched || [b hasPrefix:@"rate"] || [b isEqual:@"genmulti"]) && !gSet.frameGen) return @"needs frame generation on";
    if (sched && rateRuns()) return @"the output rate decides";
    if ([b isEqual:@"gendeadline"]) return @"early schedule only";
    if ([b isEqual:@"enhancereal"] || [b isEqual:@"enhancehold"]) return @"needs an enhance net, N";
    if ([b isEqual:@"srpad"] || [b isEqual:@"srgen"]) return @"apple super resolution only";
    if ([b isEqual:@"rate"] && !renderer::rateSourceOk()) return @"the source's picture format is not one it takes";
    if ([b isEqual:@"rateevenlate"] && rateRuns()) return gSet.rateCushion ? @"needs every signal tick, every screen refresh or a fixed rate" : @"needs ride out dropped frames";
    return @"cannot run here";
}
// after a command: one line for about 6 seconds saying what is set now and what that does, also while the overlay
// itself is hidden (the line then stands alone and goes away again). commands that open a window say nothing
- (void)hint:(NSString *)c {
    static NSString *const kStill[] = {@"exact match only", @"soft", @"by motion against contrast", @"by motion against contrast, allows for dither", @"not kept (test)"};
    static NSString *const kLevels[] = {@"automatic", @"video range", @"full range"}, *const kColour[] = {@"bt.709", @"srgb", @"the screen's own"};
    static NSString *const kUp[] = {@"plain", @"metalfx", @"apple super resolution", @"edge-aware (fsr 1)", @"edge-aware (sgsr 1)", @"hashed filters"};
    static NSString *const kRefresh[] = {@"off", @"automatic", @"source rate"}, *const kAt[] = {@"after dither removal", @"before dither removal", @"after the upscaler"};
    if ([@[@"source", @"format", @"layout", @"ain", @"replay", @"picker", @"keys", @"updates", @"revertUpdate", @"debugreport"] containsObject:c]) return;
    if ([c isEqual:@"volume+"] || [c isEqual:@"volume-"] || [c isEqual:@"audiomute"]) { [self showVolume]; return; }
    NSString *b = [c stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"+-"]], *state = nil, *key = c;
    auto valued = [&](int v, NSString *name) { key = [NSString stringWithFormat:@"%@:%d", b, v]; state = name; };
    if ([c isEqual:@"overlay-"]) key = b; // shift + h: the same line as h
    if ([b isEqual:@"chromasite"]) state = ns(sitemeasure::setText({gSet.chromaCb, gSet.chromaCr}, siteKind(_sourceId)));
    if ([b isEqual:@"genstill"]) valued(gSet.genStill, kStill[gSet.genStill % 5]);
    else if ([b isEqual:@"genmodel"]) {
        static NSString *const kGen[] = {@"apple's", @"second generator, 480 lines", @"second generator, 720 lines", @"block matching", @"metalfx with motion vectors"};
        const char *note = framegen::modelNote();
        bool files = gSet.genModel >= 3 || flyhigh::complete(); // block matching and metalfx need no files: their own note
        valued(gSet.genModel, *note ? [NSString stringWithFormat:@"%@ (%s%s, apple's stays in use)", kGen[gSet.genModel % 5], files ? note : "not installed", files ? "" : ", return downloads it, 1.6 mb"] : kGen[gSet.genModel % 5]);
    }
    else if ([b isEqual:@"rate"]) { // the tip of the one picked, by its menu key
        int r = gSet.rate;
        double n = r == 3 ? (gSet.rateNum > 0 ? gSet.rateNum.load() : 60) : fmin(8, fmax(2, round(gSet.rateNum)));
        key = r >= 3 && r <= 5 ? [NSString stringWithFormat:@"rate:%d:%.0f", r, n] : [NSString stringWithFormat:@"rate:%d", r];
        state = rateText();
    }
    else if ([b isEqual:@"ratesnap"]) { key = [NSString stringWithFormat:@"ratesnap:%g", snapKey(gSet.rateSnap)]; state = snapName(gSet.rateSnap); }
    else if ([b isEqual:@"ratecushion"]) { key = [NSString stringWithFormat:@"ratecushion:%d", gSet.rateCushion.load()]; state = cushionName(); }
    else if ([b isEqual:@"audiocushion"]) { key = [NSString stringWithFormat:@"audiocushion:%d", gSet.audioCushion.load()]; state = soundCushionName(); }
    else if ([b isEqual:@"gensmall"]) { int n = gSet.genSmall; valued(n, n ? [NSString stringWithFormat:@"%d×%d", kGenSmallW[n], kGenSmallH[n]] : @"full size"); }
    else if ([b isEqual:@"gendeadline"]) valued(gSet.genDeadline, gSet.genDeadline ? @"by the usual" : @"by the slowest");
    else if ([b isEqual:@"levels"]) valued(gSet.levels, kLevels[gSet.levels % 3]);
    else if ([b isEqual:@"colour"]) valued(gSet.colour, kColour[gSet.colour % 3]);
    else if ([b isEqual:@"upscale"]) valued(gSet.upscale, kUp[gSet.upscale % 6]);
    else if ([b isEqual:@"refresh"]) valued(gSet.refresh, kRefresh[gSet.refresh % 3]);
    else if ([b isEqual:@"enhanceat"]) valued(gSet.enhanceAt, kAt[gSet.enhanceAt % 3]);
    else if ([b isEqual:@"enhancedown"]) valued(gSet.enhanceDown, gSet.enhanceDown ? @"lanczos" : @"area filter");
    else if ([b isEqual:@"schedule"]) valued(gSet.early, gSet.early ? @"early" : @"on the tick");
    else if ([b isEqual:@"enhance"]) { int n = gSet.enhance; valued(n, n && n <= nets::count() ? @(nets::name(n)).lowercaseString : @"off"); }
    else if ([b isEqual:@"sidefill"]) valued(gSet.sideFill, gSet.sideFill == 3 ? (gSet.rate != 0 ? @"glow with past picture, idle: output rate" : gSet.sideStretch > 0 ? @"glow with past picture, idle: stretched" : renderer::cropOn() ? @"glow with past picture, idle: cropped" : @"glow with past picture") : gSet.sideFill == 2 ? @"glow" : gSet.sideFill == 1 ? @"grey" : @"black");
    else if ([b isEqual:@"sidedim"]) state = sideDimName();
    else if ([b isEqual:@"sideblur"]) { float v = gSet.sideBlur; state = v < 0.75f ? @"less soft" : v < 1.3f ? @"soft" : @"very soft"; }
    else if ([b isEqual:@"sidesmooth"]) state = [NSString stringWithFormat:@"%.0f ms", gSet.sideSmooth.load()];
    else if ([b isEqual:@"letterboxcrop"]) state = !gSet.letterboxCrop ? @"off" : renderer::cropOn() ? @"on, filling the window" : @"on, no bands now";
    else if ([b isEqual:@"sidestretch"]) {
        float sr = 1, sc = 0;
        renderer::stretchNow(sr, sc);
        int v = gSet.sideStretch;
        state = !v ? @"off" : [NSString stringWithFormat:@"%@%@", v == 1 ? @"a third" : v == 2 ? @"two thirds" : @"all of the bars", sr <= 1.001f ? @", idle" : @""];
    }
    else if ([b isEqual:@"grain"]) { float g = gSet.grain; state = g <= 0 ? @"off" : g < 0.375f ? @"light" : g < 0.625f ? @"medium" : g < 0.875f ? @"strong" : @"full"; }
    else if ([b isEqual:@"sharp"]) state = gSet.sharpen > 0 ? [NSString stringWithFormat:@"%.1f", gSet.sharpen.load()] : @"off";
    else if ([b isEqual:@"audioout"]) state = [self outputText];
    else if ([b isEqual:@"rateevenlate"] && gSet.rateEvenLate && renderer::rateInfo().on && renderer::rateInfo().even && evenMiddle()) state = [@"on, " stringByAppendingString:evenMiddle()];
    else if ([b isEqual:@"audiofollow"] && gSet.audioFollow && renderer::rateInfo().on && renderer::rateInfo().even) state = @"on, halfway each second while even out runs";
    else if ([b hasPrefix:@"trim"]) state = fabs(gSet.audioTrim) > 0.0005 ? [NSString stringWithFormat:@"%+.0f ms", gSet.audioTrim * 1000] : @"no nudge";
    else if ([b isEqual:@"winsize"]) state = (_win.styleMask & NSWindowStyleMaskFullScreen) ? [NSString stringWithFormat:@"%.0fp%@", gSet.keepRes ? gWindowed.height : renderer::layer().drawableSize.height, gSet.keepRes ? @", stretched to the screen" : @", the screen's own"]
                                                                    : [NSString stringWithFormat:@"%.0fp", _win.contentView.bounds.size.height * (_win.backingScaleFactor ?: 1)];
    else if ([b isEqual:@"hudmark"]) {
        int w, h, fw, fh, up;
        renderer::lastSize(w, h, fw, fh, up);
        state = _view.marking ? @"drag a rectangle on the picture now" : gSet.hudN >= kHudMax ? [NSString stringWithFormat:@"all %d are in use, clear them first (motion menu)", kHudMax] : !w ? @"no picture to mark on" : @"not this time";
    }
    else if ([b isEqual:@"hudclear"]) state = @"none marked";
    else if ([b isEqual:@"banding"]) valued(gSet.banding, @(kLevelName[gSet.banding & 3]));
    else if ([b isEqual:@"clarity"]) valued(gSet.clarity, @(kLevelName[gSet.clarity & 3]));
    else if ([b isEqual:@"look"]) valued(gSet.look, @(kLookName[gSet.look]));
    else if ([b isEqual:@"compare"]) valued(gSet.compare, gSet.compare && gSet.passthrough ? @"on, shows nothing in plain passthrough" : kCmpLong[gSet.compare & 7]);
    else if ([b isEqual:@"snapshot"]) state = @"saved";
    else if ([b isEqual:@"restart"]) state = @"restarted";
    else if ([b isEqual:@"actual"]) state = @"actual size";
    // the rest are switches: the menu's own check says on or off, and whether the thing can act at all right now
    NSMenuItem *mi = [[NSMenuItem alloc] initWithTitle:@"" action:@selector(menuAction:) keyEquivalent:@""];
    mi.representedObject = key;
    bool can = [self validateMenuItem:mi];
    if (!state && ![b isEqual:@"fullscreen"]) state = mi.state == NSControlStateValueOn ? @"on" : @"off";
    if (!can && ![b isEqual:@"trim0"] && ![b isEqual:@"hudclear"]) state = [state stringByAppendingFormat:@" (%@)", greyWhy(b)];
    else if (renderer::rateInfo().on && ([b isEqual:@"schedule"] || [b isEqual:@"gendeadline"] || [b isEqual:@"genlatenext"] || ([b isEqual:@"ptstime"] && renderer::rateClock()))) state = [state ?: @"" stringByAppendingString:@" (the output rate decides)"];
    const Tip *t = tipFor(key), *named = tipRow(b) ?: tipRow(c) ?: t;
    if (!t || !named || !named->name) return;
    _hint = state ? [NSString stringWithFormat:@"%s: %@ — %s", named->name, state, t->what] : [NSString stringWithFormat:@"%s — %s", named->name, t->what];
    // with the overlay up the line stays until the next key. on a bare picture it goes away again
    double keep = gSet.overlay ? 1e12 : 6;
    _hintUntil = nowSec() + keep;
    logLine("hint: %s", _hint.UTF8String);
    if (keep < 100) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(fmin(keep, 1e6) * 1.01 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (nowSec() < self->_hintUntil) return; // a later command's line is up
        self->_hint = nil;
        [self updateOverlay:self->_last gen:self->_lastGen sr:self->_lastSr];
    });
}

// updates from github releases, see update.mm

- (void)tell:(NSString *)title text:(NSString *)text {
    NSAlert *a = [NSAlert new];
    a.messageText = title;
    a.informativeText = text;
    if (_win.attachedSheet) [a runModal];
    else [a beginSheetModalForWindow:_win completionHandler:nil];
}

- (void)checkForUpdates:(BOOL)quiet {
    if (_updating) return;
    update::check("", ^(const update::CheckResult &r) {
        logLine("update check: %s", r.message.c_str());
        if (r.newer) [self offerUpdate:r.release];
        else if (!quiet) [self tell:r.ok ? @"No update" : @"Could not check for updates" text:ns(r.message)];
    });
}

- (void)offerUpdate:(const update::Release &)r {
    NSString *notes = ns(r.notes);
    if (notes.length > 1200) notes = [[notes substringToIndex:1200] stringByAppendingString:@"…"];
    std::vector<int> mine;
    update::parseVersion(update::bundleVersion(NSBundle.mainBundle.bundleURL), mine);
    NSMutableString *t = [NSMutableString stringWithFormat:@"You have %s.%@%@", update::versionString(mine).c_str(), notes.length ? @"\n\n" : @"", notes];
    if (r.sha256.empty()) [t appendString:@"\n\nThe release notes contain no SHA-256 checksum, so Meyra will not install it. Download it from the project page instead."];
    [t appendString:@"\n\nMeyra restarts after installing. The current version is kept and can be restored from the Meyra menu."];
    NSAlert *a = [NSAlert new];
    a.messageText = [NSString stringWithFormat:@"Meyra %s is available", update::versionString(r.version).c_str()];
    a.informativeText = t;
    [a addButtonWithTitle:@"Install"];
    [a addButtonWithTitle:@"Later"];
    update::Release rel = r;
    auto go = ^(NSModalResponse resp) { if (resp == NSAlertFirstButtonReturn) [self installUpdate:rel]; };
    if (_win.attachedSheet) go([a runModal]);
    else [a beginSheetModalForWindow:_win completionHandler:go];
}

- (void)installUpdate:(const update::Release &)r {
    if (_updating) return; // two offers can be open (the launch check's sheet and one asked for): one install at a time
    _updating = true;
    NSString *sub = _win.subtitle;
    _win.subtitle = @"Downloading update…";
    update::install(r, ^(double f) { self->_win.subtitle = [NSString stringWithFormat:@"Downloading update, %.0f%%", f * 100]; },
                    ^(const std::string &err) {
        self->_updating = false;
        self->_win.subtitle = sub;
        logLine("update: %s", err.empty() ? "installed, relaunching" : err.c_str());
        if (!err.empty()) { [self tell:@"The update was not installed" text:ns(err)]; return; }
        update::relaunch();
        [self quit];
    });
}

- (void)revertUpdate {
    std::string v;
    if (_updating || !update::previousVersion(v)) return;
    NSAlert *a = [NSAlert new];
    a.messageText = [NSString stringWithFormat:@"Go back to Meyra %s?", v.c_str()];
    a.informativeText = @"Meyra restarts with the previous version. The current one is kept, so you can switch back the same way.";
    [a addButtonWithTitle:@"Revert"];
    [a addButtonWithTitle:@"Cancel"];
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    std::string err = update::revert();
    logLine("update: revert %s", err.empty() ? "done, relaunching" : err.c_str());
    if (!err.empty()) { [self tell:@"Could not go back" text:ns(err)]; return; }
    update::relaunch();
    [self quit];
}

- (void)audioToggled {
    // turning sound on or off reopens the source, since embedded audio has to be enabled before capture starts
    if (!_sourceId.empty()) [self startSource:_sourceId persist:NO];
}

// colour position is the source's: kept per source id in chromaSites ("cb cr"), standard for one never set. -chromaCb /
// -chromaCr at launch hold for the session, whatever the source
- (void)applySite {
    NSDictionary *ad = [NSUserDefaults.standardUserDefaults volatileDomainForName:NSArgumentDomain];
    float cb = gSet.chromaCb, cr = gSet.chromaCr;
    if (ad[@"chromaCb"] || ad[@"chromaCr"]) { logLine("colour position: blue %+.2f red %+.2f for %s (launch argument)", cb, cr, _sourceId.c_str()); return; } // settingsLoad has them
    NSArray *v = [[[NSUserDefaults.standardUserDefaults dictionaryForKey:@"chromaSites"][ns(_sourceId)] description] componentsSeparatedByString:@" "];
    gSet.chromaCb = v.count == 2 ? (float)fmin(2, fmax(-2, [v[0] doubleValue])) : 0;
    gSet.chromaCr = v.count == 2 ? (float)fmin(2, fmax(-2, [v[1] doubleValue])) : 0;
    _kept.loaded(_sourceId, {gSet.chromaCb, gSet.chromaCr}); // measured in an earlier run: on offer again
    if (gSet.chromaCb != cb || gSet.chromaCr != cr) logLine("colour position: blue %+.2f red %+.2f for %s (%s)", gSet.chromaCb.load(), gSet.chromaCr.load(), _sourceId.c_str(), v.count == 2 ? "saved" : "none saved, standard");
}
- (void)setSite:(float)cb cr:(float)cr how:(const char *)how {
    bool replay = _sourceId.rfind("replay:", 0) == 0;
    if (gSet.chromaCb != cb || gSet.chromaCr != cr) logLine("colour position: blue %+.2f red %+.2f for %s (%s%s)", cb, cr, _sourceId.c_str(), how, replay ? ", a replay: not saved" : "");
    gSet.chromaCb = cb; gSet.chromaCr = cr;
    if (_sourceId.empty()) return;
    NSDictionary *m = sitesWith([NSUserDefaults.standardUserDefaults dictionaryForKey:@"chromaSites"], _sourceId, cb, cr);
    if (m.count) [NSUserDefaults.standardUserDefaults setObject:m forKey:@"chromaSites"];
    else [NSUserDefaults.standardUserDefaults removeObjectForKey:@"chromaSites"];
}
// measure this source, stop, forget. returns a short line to show, nil when there is none (or it was said here)
- (NSString *)measureSite:(NSString *)what {
    [self measureTick];
    if ([what isEqual:@"forget"]) {
        NSDictionary *ad = [NSUserDefaults.standardUserDefaults volatileDomainForName:NSArgumentDomain];
        _kept.forget(_sourceId, {gSet.chromaCb, gSet.chromaCr}, ad[@"chromaCb"] || ad[@"chromaCr"]);
        if (!sitemeasure::running()) { sitemeasure::stop(); _measureWas = 0; }
        return @"colour position: the measured numbers are forgotten, what is set stays";
    }
    if ([what isEqual:@"stop"]) {
        if (!sitemeasure::running()) return nil; // it just ended by itself: said by the tick above
        sitemeasure::stop();
        _measureWas = 0;
        return @"measuring the colour position: stopped, nothing changed";
    }
    if (!_source) return nil;
    sitemeasure::start();
    _measureWas = sitemeasure::kWorking; _measureAgain = 0;
    logLine("colour position: measuring");
    [self say:@"measuring the colour position: ten seconds or more, up to a minute. play something colourful that moves. nothing changes until you pick the result. picture > colour shows that it runs and stops it" for:12];
    return nil;
}
// once a second, and before anything that would drop a result: how it ended, kept, said and logged once. a result with
// nothing to pick leaves the overlay after a minute
- (void)measureTick {
    if (!_measureWas) return;
    sitemeasure::Result r = sitemeasure::now();
    sitemeasure::Pos set{gSet.chromaCb, gSet.chromaCr};
    if (r.state != _measureWas) {
        _measureWas = r.state;
        _measureEnd = nowSec();
        _kept.ended(_sourceId, r);
        std::string t = sitemeasure::text(r);
        logPin("colour position: %s (peaks %+.2f %+.2f, across blue %+.2f %+.2f %+.2f %+.2f red %+.2f %+.2f %+.2f %+.2f, sharp %.3f %.3f, spread %.2f %.2f, %d pictures, %d rows, %.1f s, begun again %d times, %.1f ms of cpu)", t.c_str(), r.at[0], r.at[1],
               r.quarter[0][0], r.quarter[0][1], r.quarter[0][2], r.quarter[0][3], r.quarter[1][0], r.quarter[1][1], r.quarter[1][2], r.quarter[1][3], r.sharp[0], r.sharp[1], r.spread[0], r.spread[1], r.looks, r.rows, r.secs, r.restarts, r.cpuMs);
        [self say:[NSString stringWithFormat:@"colour position %@%@", ns(sitemeasure::offerText(r, set, siteKind(_sourceId), gSet.passthrough)), r.state == sitemeasure::kSure ? @"" : @". nothing changed"]];
    } else if (r.state == sitemeasure::kWorking) {
        if (r.restarts != _measureAgain) [self say:@"measuring the colour position: the signal changed, begun again"];
        _measureAgain = r.restarts;
    } else if ((r.state != sitemeasure::kSure || set == sitemeasure::Pos{r.cb, r.cr}) && nowSec() - _measureEnd > 60) {
        sitemeasure::stop();
        _measureWas = 0;
    }
}
- (void)setPerSource:(NSString *)key value:(NSString *)v {
    if (_sourceId.empty()) return;
    NSMutableDictionary *m = [[NSUserDefaults.standardUserDefaults dictionaryForKey:key] mutableCopy] ?: [NSMutableDictionary new];
    m[ns(_sourceId)] = v;
    [NSUserDefaults.standardUserDefaults setObject:m forKey:key];
    [self startSource:_sourceId persist:NO];
}

- (void)openReplay {
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.canChooseDirectories = YES;
    p.canChooseFiles = YES;
    p.allowsMultipleSelection = NO;
    p.message = @"Choose a folder of raw 1920×1080 UYVY frames named NAME_f000.uyvy, NAME_f001.uyvy, …";
    [p beginSheetModalForWindow:_win completionHandler:^(NSModalResponse r) {
        if (r != NSModalResponseOK) return;
        if (self->_picker.visible) [self->_win endSheet:self->_picker];
        [self startSource:std::string("replay:") + p.URL.path.UTF8String persist:YES];
    }];
}

- (void)saveSnapshot {
    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = @"yyyy-MM-dd 'at' HH.mm.ss";
    NSString *dir = NSSearchPathForDirectoriesInDomains(NSPicturesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *path = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"Meyra %@.png", [f stringFromDate:NSDate.date]]];
    renderer::snapshot(path);
}

// picture height in pixels for the window, width from the source's shape. 0 = the next size up that fits the screen,
// back to the smallest after the biggest (back: the next one down, stepWindowed / stepFull)
- (void)windowHeight:(int)px back:(bool)back {
    static const int sizes[] = {720, 900, 1080, 1440, 2160};
    int w, h, fw, fh, up;
    renderer::lastSize(w, h, fw, fh, up);
    double aspect = w && h ? (double)w / h : 16.0 / 9, s = _win.backingScaleFactor ?: 1;
    if (_win.styleMask & NSWindowStyleMaskFullScreen) { // no window to resize: step the size the picture is made at, the screen stretches it
        double top = _view.bounds.size.height * s, cur = gSet.keepRes ? gWindowed.height : top;
        int next = px > 0 ? (px < top - 1 ? px : 0) : stepFull(sizes, 5, cur, top, gSet.keepRes, back);
        gSet.keepRes = next > 0;
        settingsSave("keepRes");
        if (next) gWindowed = CGSizeMake(round(next * aspect), next);
        [_view fit];
        return;
    }
    NSSize room = [_win contentRectForFrameRect:_win.screen.visibleFrame].size;
    auto fits = [&](int p) { return p / s <= room.height && p * aspect / s <= room.width; };
    if (px <= 0) px = stepWindowed(sizes, 5, _win.contentView.bounds.size.height * s, back, fits);
    [_win setContentSize:NSMakeSize(round(px * aspect) / s, px / s)];
    NSRect f = _win.frame, v = _win.screen.visibleFrame; // keep it on the screen
    f.origin.x = fmax(v.origin.x, fmin(f.origin.x, NSMaxX(v) - f.size.width));
    f.origin.y = fmax(v.origin.y, fmin(f.origin.y, NSMaxY(v) - f.size.height));
    [_win setFrameOrigin:f.origin];
}

- (void)actualSize {
    int w, h, fw, fh, up;
    renderer::lastSize(w, h, fw, fh, up);
    if (!w || (_win.styleMask & NSWindowStyleMaskFullScreen)) return;
    CGFloat s = _win.backingScaleFactor ?: 1;
    [_win setContentSize:NSMakeSize(w / s, h / s)];
}

- (void)showKeys {
    NSAlert *a = [NSAlert new];
    a.messageText = @"Single-key shortcuts";
    a.informativeText = @"These work while the picture has keyboard focus. Shift + a key that steps through choices (W H R C M N S T I .) steps one back.\n\n"
                         "F  full screen        H  status overlay: compact, with the switches, off\n"
                         "G  frame generation   E  frame schedule\n"
                         "Z  plain passthrough  R  levels\n"
                         "B  dither removal     M  upscaling\n"
                         "N  enhance            D  noise filter\n"
                         "S  still areas in generated frames\n"
                         "Q  mark a hud area: drag a rectangle that always shows the real frame\n"
                         "T  generate at: full size, 864, 768, 720 lines   shift + T: the other way\n"
                         "option + T  bring back detail from the real frames on, off (on also sets 720 lines)\n"
                         "I  frame generator: apple's, second at 480 lines, second at 720 lines, block matching, metalfx\n"
                         "return  download the second generator, while it is chosen and missing\n"
                         "O  enhance on real frames only   Y  steady enhance   U  supersample\n"
                         "space  freeze the picture\n"
                         "tab  record what is on screen: start, stop. the file goes to movies/meyra\n"
                         "shift + tab  keep the last 30 s instead: tab then saves them\n"
                         "/  compare: original against final (cut, side by side), every stage, off   shift + /: back\n"
                         ".  look: off, mild, middle, strong\n"
                         "L  hud lock   K  better cut test   P  tolerant repeats   J  capture clock\n"
                         "[ ]  sharpening       A  audio on/off\n"
                         "C  colour             V  vsync\n"
                         "W  window size        X  full screen keeps the window's resolution\n"
                         "1 … 9, 0  presets\n"
                         "shift + 1 … 9, 0  save the switches as they are over that preset (the number row)\n"
                         ";  '  audio earlier / later\n"
                         "↑ ↓  volume (also the number pad's + −)   \\  mute\n"
                         "Esc  leave full screen";
    [a beginSheetModalForWindow:_win completionHandler:nil];
}


static NSMenuItem *item(NSString *title, NSString *cmd, NSString *key, NSEventModifierFlags mods = NSEventModifierFlagCommand) {
    NSMenuItem *i = [[NSMenuItem alloc] initWithTitle:title action:@selector(menuAction:) keyEquivalent:key ?: @""];
    i.keyEquivalentModifierMask = mods;
    i.representedObject = cmd;
    return i;
}

// an item whose key is a single key of the picture's (kMenuKeys)
static NSMenuItem *keyItem(NSString *title, NSString *cmd) {
    for (auto &m : kMenuKeys) if ([cmd isEqual:@(m.cmd)]) return item(title, cmd, @(m.key), m.mods);
    return item(title, cmd, nil);
}

static NSMenu *submenu(NSMenu *parent, NSString *title) {
    NSMenuItem *i = [parent addItemWithTitle:title action:nil keyEquivalent:@""];
    NSMenu *m = [[NSMenu alloc] initWithTitle:title];
    i.submenu = m;
    return m;
}

- (void)buildMenus {
    NSMenu *bar = [NSMenu new];
    NSMenu *app = submenu(bar, @"Meyra");
    [app addItemWithTitle:@"About Meyra" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [app addItem:item(@"Turn Meyra Off", @"power", nil)];
    [app addItem:NSMenuItem.separatorItem];
    [app addItem:keyItem(@"VSync", @"vsync")];
    [app addItem:item(@"Take the Screen Buffer Late", @"latedrawable", nil)];
    [app addItem:item(@"Two Screen Buffers Instead of Three", @"drawables", nil)];
    [app addItem:item(@"Game Mode in Full Screen", @"gamemode", nil)];
    [app addItem:item(@"Keep the GPU Awake (uses more power)", @"gpuawake", nil)];
    [app addItem:item(@"Log Where Frames Wait", @"presentstats", nil)];
    [app addItem:NSMenuItem.separatorItem];
    [app addItem:item(@"Check for Updates…", @"updates", nil)];
    [app addItem:item(@"Check for Updates at Launch", @"updatesAtLaunch", nil)];
    [app addItem:item(@"Revert to Previous Version…", @"revertUpdate", nil)];
    [app addItem:NSMenuItem.separatorItem];
    NSMenuItem *services = [app addItemWithTitle:@"Services" action:nil keyEquivalent:@""];
    services.submenu = [NSMenu new];
    NSApp.servicesMenu = services.submenu;
    [app addItem:NSMenuItem.separatorItem];
    [app addItemWithTitle:@"Hide Meyra" action:@selector(hide:) keyEquivalent:@"h"];
    NSMenuItem *others = [app addItemWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
    others.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [app addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [app addItem:NSMenuItem.separatorItem];
    NSMenuItem *quit = [app addItemWithTitle:@"Quit Meyra" action:@selector(quit) keyEquivalent:@"q"];
    quit.target = self;

    NSWindow.allowsAutomaticWindowTabbing = NO;
    _sourceMenu = submenu(bar, @"Source");
    _sourceMenu.delegate = self; // filled when it opens

    NSMenu *pic = submenu(bar, @"Picture");
    NSMenu *lv = submenu(pic, @"Levels");
    [lv addItem:item(@"Automatic", @"levels:0", nil)];
    [lv addItem:item(@"Video Range (16–235)", @"levels:1", nil)];
    [lv addItem:item(@"Full Range (0–255)", @"levels:2", nil)];
    NSMenu *co = submenu(pic, @"Colour");
    [co addItem:item(@"BT.709 (The Video Standard)", @"colour:0", nil)];
    [co addItem:item(@"sRGB (The Computer Standard)", @"colour:1", nil)];
    [co addItem:item(@"The Screen's Own (Most Saturated)", @"colour:2", nil)];
    [co addItem:NSMenuItem.separatorItem];
    _colourMenu = co;
    co.delegate = self; // the position's entries come and go (fillSiteItems)
    [self addSiteItems:co];
    [co addItem:NSMenuItem.separatorItem];
    [co addItem:item(@"Colour Read Once (Sharper)", @"chromaexact", nil)];
    [co addItem:item(@"Real Frames Keep the Source's Colour Detail", @"chromareal", nil)];
    [co addItem:item(@"Colour From Brightness", @"chromaluma", nil)];
    for (auto &m : {std::make_pair(@"Banding Removal", @"banding"), std::make_pair(@"Clarity", @"clarity")}) {
        NSMenu *lm = submenu(pic, m.first);
        for (int i = 0; i < 4; i++) [lm addItem:item(@[@"Off", @"Low", @"Medium", @"High"][i], [NSString stringWithFormat:@"%@:%d", m.second, i], nil)];
    }
    [pic addItem:item(@"Noise Filter", @"denoise", nil)];
    [pic addItem:item(@"Stabilise", @"stabilise", nil)];
    [pic addItem:item(@"Enhance Real Frames Only", @"enhancereal", nil)];
    [pic addItem:item(@"Steady Enhance (anti-flicker)", @"enhancehold", nil)];
    [pic addItem:item(@"Supersample (upscale 2x, then shrink)", @"supersample", nil)];
    NSMenu *lk = submenu(pic, @"Look");
    [lk addItem:item(@"Off", @"look:0", nil)];
    [lk addItem:item(@"Mild", @"look:1", nil)];
    [lk addItem:item(@"Middle", @"look:2", nil)];
    [lk addItem:item(@"Strong", @"look:3", nil)];
    NSMenu *gr = submenu(pic, @"Grain");
    [gr addItem:item(@"Off", @"grain:0", nil)];
    [gr addItem:item(@"Light", @"grain:0.25", nil)];
    [gr addItem:item(@"Medium", @"grain:0.5", nil)];
    [gr addItem:item(@"Strong", @"grain:0.75", nil)];
    [gr addItem:item(@"Full", @"grain:1", nil)];
    NSMenu *sb = submenu(pic, @"Side Bars");
    [sb addItem:item(@"Off", @"sidefill:0", nil)];
    [sb addItem:item(@"Grey", @"sidefill:1", nil)];
    [sb addItem:item(@"Glow", @"sidefill:2", nil)];
    [sb addItem:item(@"Glow with Past Picture", @"sidefill:3", nil)];
    [sb addItem:NSMenuItem.separatorItem];
    [sb addItem:item(@"Very Dark", @"sidedim:0.85", nil)];
    [sb addItem:item(@"Dark", @"sidedim:0.7", nil)];
    [sb addItem:item(@"Medium", @"sidedim:0.55", nil)];
    [sb addItem:item(@"Light", @"sidedim:0.4", nil)];
    [sb addItem:NSMenuItem.separatorItem];
    [sb addItem:item(@"Less Soft", @"sideblur:0.5", nil)];
    [sb addItem:item(@"Soft", @"sideblur:1", nil)];
    [sb addItem:item(@"Very Soft", @"sideblur:1.6", nil)];
    [sb addItem:NSMenuItem.separatorItem];
    [sb addItem:item(@"Fill the Window with Letterboxed Pictures", @"letterboxcrop", nil)];
    [sb addItem:NSMenuItem.separatorItem];
    [sb addItem:item(@"No Stretch", @"sidestretch:0", nil)];
    [sb addItem:item(@"Stretch a Third", @"sidestretch:1", nil)];
    [sb addItem:item(@"Stretch Two Thirds", @"sidestretch:2", nil)];
    [sb addItem:item(@"Stretch to Fill", @"sidestretch:3", nil)];
    [pic addItem:item(@"Dither Removal", @"deband", @"b", NSEventModifierFlagCommand | NSEventModifierFlagOption)];
    NSMenu *up = submenu(pic, @"Upscaling");
    [up addItem:item(@"Plain", @"upscale:0", nil)];
    [up addItem:item(@"MetalFX", @"upscale:1", nil)];
    [up addItem:item(@"Edge-Aware (FSR 1)", @"upscale:3", nil)];
    [up addItem:item(@"Edge-Aware (SGSR 1)", @"upscale:4", nil)];
    [up addItem:item(@"Hashed Filters (RAVU-Lite)", @"upscale:5", nil)];
    [up addItem:item(@"Apple Super Resolution", @"upscale:2", nil)];
    [up addItem:NSMenuItem.separatorItem];
    [up addItem:item(@"Super Resolution: Pad Edges", @"srpad", nil)];
    [up addItem:item(@"Super Resolution: Run with Frame Generation (9 ms more delay)", @"srgen", nil)];
    NSMenu *en = submenu(pic, @"Enhance");
    [en addItem:item(@"Off", @"enhance:0", nil)];
    for (int i = 1; i <= nets::count(); i++) [en addItem:item(ns(nets::name(i)), [NSString stringWithFormat:@"enhance:%d", i], nil)];
    [en addItem:NSMenuItem.separatorItem];
    [en addItem:item(@"After Dither Removal", @"enhanceat:0", nil)];
    [en addItem:item(@"Before Dither Removal", @"enhanceat:1", nil)];
    [en addItem:item(@"After the Upscaler", @"enhanceat:2", nil)];
    [en addItem:NSMenuItem.separatorItem];
    [en addItem:item(@"Smaller Windows: Area Filter", @"enhancedown:0", nil)];
    [en addItem:item(@"Smaller Windows: Lanczos (Keeps More Detail)", @"enhancedown:1", nil)];
    [en addItem:NSMenuItem.separatorItem];
    [en addItem:item(@"Half Precision (faster)", @"nethalf", nil)];
    NSMenu *sh = submenu(pic, @"Sharpening");
    [sh addItem:item(@"Off", @"sharp:0", nil)];
    [sh addItem:item(@"Low", @"sharp:0.3", nil)];
    [sh addItem:item(@"Medium", @"sharp:0.6", nil)];
    [sh addItem:item(@"High", @"sharp:0.9", nil)];
    [sh addItem:NSMenuItem.separatorItem];
    [sh addItem:item(@"Sharper", @"sharp+", @"]")];
    [sh addItem:item(@"Softer", @"sharp-", @"[")];
    [pic addItem:NSMenuItem.separatorItem];
    [pic addItem:item(@"Plain Passthrough", @"passthrough", @"p", NSEventModifierFlagCommand | NSEventModifierFlagShift)];

    NSMenu *mo = submenu(bar, @"Motion");
    [mo addItem:item(@"Frame Generation", @"framegen", @"g", NSEventModifierFlagCommand | NSEventModifierFlagOption)];
    NSMenu *sc = submenu(mo, @"Frame Schedule");
    [sc addItem:item(@"Early (less delay)", @"schedule:1", nil)];
    [sc addItem:item(@"On the Tick", @"schedule:0", nil)];
    [sc addItem:NSMenuItem.separatorItem];
    [sc addItem:item(@"Guess Ahead, No Wait", @"genahead", nil)];
    [sc addItem:item(@"Motion for Guesses: As Found", @"aheadfield:0", nil)];
    [sc addItem:item(@"Motion for Guesses: Smoothed", @"aheadfield:1", nil)];
    [sc addItem:item(@"Motion for Guesses: Smoothed Where Sure", @"aheadfield:2", nil)];
    [sc addItem:item(@"The Whole Step", @"aheadstep:100", nil)];
    [sc addItem:item(@"85 % of the Step", @"aheadstep:85", nil)];
    [sc addItem:item(@"70 % of the Step", @"aheadstep:70", nil)];
    [sc addItem:item(@"Brake Off", @"aheadbrake:0", nil)];
    [sc addItem:item(@"Brake Soft", @"aheadbrake:1", nil)];
    [sc addItem:item(@"Brake Strong", @"aheadbrake:2", nil)];
    [sc addItem:item(@"Holes Stretched", @"aheadholes:0", nil)];
    [sc addItem:item(@"Holes Keep the Real Frame", @"aheadholes:1", nil)];
    [sc addItem:item(@"Holes Blended", @"aheadholes:2", nil)];
    [sc addItem:item(@"Keep the Guess Through a Dropped Frame", @"aheadkeep", nil)];
    [sc addItem:item(@"Guess With the Change of Motion", @"aheadaccel", nil)];
    [sc addItem:item(@"Real Frame Again Where Motion Changes", @"aheadturn", nil)];
    NSMenu *orr = submenu(mo, @"Output Rate");
    [orr addItem:item(@"Off", @"rate:0", nil)];
    [orr addItem:item(@"Every Signal Tick", @"rate:1", nil)];
    [orr addItem:item(@"Every Screen Refresh", @"rate:2", nil)];
    [orr addItem:NSMenuItem.separatorItem];
    for (NSString *f in @[@"30", @"50", @"60"]) [orr addItem:item([NSString stringWithFormat:@"Fixed %@ fps", f], [@"rate:3:" stringByAppendingString:f], nil)];
    [orr addItem:NSMenuItem.separatorItem];
    for (NSString *m in @[@"2", @"3", @"4"]) [orr addItem:item([@"Times " stringByAppendingString:m], [@"rate:4:" stringByAppendingString:m], nil)];
    [orr addItem:item(@"Times 2 Following the Gap", @"rate:5:2", nil)];
    [orr addItem:item(@"Source Rate (real frames only)", @"rate:6", nil)]; // not match display refresh's source rate
    [orr addItem:NSMenuItem.separatorItem];
    [orr addItem:item(@"Blend In-Betweens Instead of Generating", @"rateblend", nil)];
    [orr addItem:item(@"Apple's Generator Makes Every In-Between Frame", @"genmulti", nil)];
    NSMenu *real = submenu(orr, @"Real Frames");
    [real addItem:item(@"Fewest (evenest motion)", @"ratesnap:0.05", nil)];
    [real addItem:item(@"Some", @"ratesnap:0.1", nil)];
    [real addItem:item(@"More", @"ratesnap:0.15", nil)];
    [real addItem:item(@"All", @"ratesnap:0.45", nil)];
    NSMenu *ride = submenu(orr, @"Ride Out Dropped Frames");
    [ride addItem:item(@"Off", @"ratecushion:0", nil)];
    [ride addItem:item(@"One Tick (+17 ms)", @"ratecushion:1", nil)];
    [ride addItem:item(@"Two Ticks (+33 ms)", @"ratecushion:2", nil)];
    [ride addItem:item(@"Three Ticks (+50 ms)", @"ratecushion:3", nil)];
    [orr addItem:item(@"Even Out the Game's Late Frames", @"rateevenlate", nil)];
    [orr addItem:item(@"Catch Up After a Hiccup", @"ratecatchup", nil)];
    [orr addItem:item(@"Made Frames Give Way", @"rateyield", nil)];
    [orr addItem:item(@"Line Up With the Screen's Refresh", @"ratephase", nil)];
    [orr addItem:item(@"Enhance the Made Frames Too", @"rateenhancemade", nil)];
    NSMenu *gm = submenu(mo, @"Frame Generator");
    [gm addItem:item(@"Apple's Interpolator", @"genmodel:0", nil)];
    [gm addItem:item(@"Second Generator, 480 Lines", @"genmodel:1", nil)];
    [gm addItem:item(@"Second Generator, 720 Lines", @"genmodel:2", nil)];
    [gm addItem:item(@"Block Matching (No Files)", @"genmodel:3", nil)];
    [gm addItem:item(@"MetalFX With Motion Vectors", @"genmodel:4", nil)];
    [gm addItem:NSMenuItem.separatorItem];
    [gm addItem:item(@"Find the Whole Picture's Shift First", @"genshift", nil)];
    [gm addItem:item(@"Find the Shift Through Fades and Flashes", @"genshiftfade", nil)];
    [gm addItem:item(@"Take One Side Where the Frames Disagree", @"gendoubt", nil)];
    [gm addItem:item(@"Find Small Fast Things", @"gensmallfast", nil)];
    [gm addItem:item(@"Go Soft Where the Match Is Bad", @"genfallback", nil)];
    [gm addItem:item(@"Take One Side, Steady", @"gensides", nil)];
    [gm addItem:item(@"Keep the Followed Character Whole", @"genoutline", nil)];
    [gm addItem:item(@"Keep Still Things Out of the Search", @"genhuderase", nil)];
    [gm addItem:item(@"Show a Real Frame Across a Cut", @"gencutguard", nil)];
    [gm addItem:item(@"Made Frames as Sharp as Real Ones", @"gensharp", nil)];
    NSMenu *ga = submenu(mo, @"Generate At");
    [ga addItem:item(@"Full Size", @"gensmall:0", nil)];
    [ga addItem:item(@"1536×864 (faster, a little softer)", @"gensmall:3", nil)];
    [ga addItem:item(@"1344×768 (faster, softer)", @"gensmall:2", nil)];
    [ga addItem:item(@"1280×720 (fastest, softest)", @"gensmall:1", nil)];
    [ga addItem:NSMenuItem.separatorItem];
    [ga addItem:item(@"Fit Larger Sources", @"genfit", nil)];
    [ga addItem:NSMenuItem.separatorItem];
    [ga addItem:keyItem(@"Bring Back Detail From the Real Frames", @"gendetail")];
    [ga addItem:item(@"Trust Only Vectors That Come Back", @"gentrust", nil)];
    NSMenu *gd = submenu(mo, @"Generated Frame Deadline");
    [gd addItem:item(@"By the Slowest", @"gendeadline:0", nil)];
    [gd addItem:item(@"By the Usual", @"gendeadline:1", nil)];
    [mo addItem:item(@"Show Late Generated Frames a Refresh Later", @"genlatenext", nil)];
    NSMenu *gs = submenu(mo, @"Still Areas in Generated Frames");
    [gs addItem:item(@"Exact Match Only", @"genstill:0", nil)];
    [gs addItem:item(@"Soft (allows for dither)", @"genstill:1", nil)];
    [gs addItem:item(@"By Motion Against Contrast", @"genstill:2", nil)];
    [gs addItem:item(@"By Motion Against Contrast, Allows for Dither", @"genstill:3", nil)];
    [mo addItem:item(@"Lock the HUD in Generated Frames", @"hudlock", nil)];
    [mo addItem:keyItem(@"Mark HUD Area", @"hudmark")];
    [mo addItem:item(@"Clear HUD Areas", @"hudclear", nil)];
    [mo addItem:item(@"Show HUD Areas", @"hudshow", nil)];
    [mo addItem:item(@"Better Scene Cut Test", @"cuttest", nil)];
    [mo addItem:item(@"Assume 30 FPS in 60 Hz Input", @"assume30", nil)];
    [mo addItem:item(@"Find Repeats by Their Rhythm", @"repeatalt", nil)];
    [mo addItem:item(@"Tolerant Repeat Detection", @"repeattol", nil)];
    [mo addItem:item(@"Time Frames by Capture Clock", @"ptstime", nil)];
    [mo addItem:item(@"Skip Only After a Lasting Backlog", @"repeatroll", nil)];
    [mo addItem:NSMenuItem.separatorItem];
    NSMenu *rf = submenu(mo, @"Match Display Refresh");
    [rf addItem:item(@"Off", @"refresh:0", nil)];
    [rf addItem:item(@"Automatic", @"refresh:1", nil)];
    [rf addItem:item(@"Source Rate", @"refresh:2", nil)];

    NSMenu *au = submenu(bar, @"Audio");
    [au addItem:item(@"Play Audio", @"audio", @"a", NSEventModifierFlagCommand | NSEventModifierFlagOption)];
    _outMenu = submenu(au, @"Output");
    static OutMenuDelegate *outDelegate = [OutMenuDelegate new]; // a menu holds its delegate weakly
    _outMenu.delegate = outDelegate; // filled each time it opens: devices come and go
    [au addItem:NSMenuItem.separatorItem];
    unichar upK = NSUpArrowFunctionKey, downK = NSDownArrowFunctionKey; // not plain arrows: a menu's keys come before the picker's and the alerts' own
    [au addItem:item(@"Volume Up", @"volume+", [NSString stringWithCharacters:&upK length:1])];
    [au addItem:item(@"Volume Down", @"volume-", [NSString stringWithCharacters:&downK length:1])];
    [au addItem:item(@"Mute", @"audiomute", @"\\")];
    [au addItem:NSMenuItem.separatorItem];
    [au addItem:item(@"Earlier by 5 ms", @"trim-", @";")];
    [au addItem:item(@"Later by 5 ms", @"trim+", @"'")];
    [au addItem:item(@"Reset Delay", @"trim0", nil)];
    [au addItem:item(@"Follow the Picture's Delay", @"audiofollow", nil)];
    NSMenu *stall = submenu(au, @"Ride Out Sound Stalls"); // the ms in the tooltips and the overlay
    [stall addItem:item(@"Off", @"audiocushion:0", nil)];
    [stall addItem:item(@"Small", @"audiocushion:1", nil)];
    [stall addItem:item(@"Medium", @"audiocushion:2", nil)];
    [stall addItem:item(@"Large", @"audiocushion:3", nil)];
    [stall addItem:item(@"Automatic", @"audiocushion:4", nil)];

    // no view menu: the app has one window and no tabs, so its few items live under window
    NSMenu *pm = submenu(bar, @"Presets");
    for (size_t i = 0; i < presets().size(); i++) {
        NSString *t = @(presets()[i].name);
        NSMenuItem *mi = item([[[t substringToIndex:1] uppercaseString] stringByAppendingString:[t substringFromIndex:1]], [NSString stringWithFormat:@"preset:%zu", i + 1], nil);
        mi.toolTip = @(presets()[i].what);
        [pm addItem:mi];
    }
    [pm addItem:NSMenuItem.separatorItem];
    NSMenu *ps = submenu(pm, @"Save Current Switches As");
    for (size_t i = 0; i < presets().size(); i++) {
        NSMenuItem *mi = item([NSString stringWithFormat:@"Preset %zu", (i + 1) % 10], [NSString stringWithFormat:@"presetsave:%zu", i + 1], nil);
        mi.toolTip = [NSString stringWithFormat:@"keeps the switches a preset sets, as they are now, under key %zu (also: shift + %zu). levels, colour, audio, the side bars, match display refresh, gpu awake, the hud areas, keep capture on time, log where frames wait and the overlay are not part of it", (i + 1) % 10, (i + 1) % 10];
        [ps addItem:mi];
    }
    for (size_t i = 0; i < presets().size(); i++) { // only the saved ones show, see validateMenuItem
        NSMenuItem *mi = item([NSString stringWithFormat:@"Remove My Preset %zu", (i + 1) % 10], [NSString stringWithFormat:@"presetremove:%zu", i + 1], nil);
        mi.toolTip = [NSString stringWithFormat:@"forgets the preset you saved under key %zu, the built-in one is back there", (i + 1) % 10];
        mi.hidden = YES;
        [pm addItem:mi];
    }
    NSMenuItem *pr = item(@"Restore Built-in Presets", @"presetreset", nil);
    pr.toolTip = @"forgets the presets you saved, the built-in ones are back on every number";
    [pm addItem:pr];
    NSMenu *rc = submenu(bar, @"Recording");
    [rc addItem:item(@"Start Recording (Tab)", @"record", nil)];
    [rc addItem:item(@"Keep the Last 30 Seconds (Shift + Tab)", @"reckeep", nil)];
    [rc addItem:NSMenuItem.separatorItem];
    NSMenu *rs = [[NSMenu alloc] initWithTitle:@"Size"], *rb = [[NSMenu alloc] initWithTitle:@"Bitrate"];
    [rs addItem:item(@"As Shown", @"recsize:0", nil)];
    for (NSString *h in @[@"2160", @"1440", @"1080", @"720"]) [rs addItem:item([NSString stringWithFormat:@"At Most %@p", h], [@"recsize:" stringByAppendingString:h], nil)];
    [rb addItem:item(@"Automatic: by Size (17 Mbit/s at 720p, 37 at 1080p, 66 at 1440p)", @"recrate:0", nil)];
    // what they look like at 1080p: a bigger picture wants more for the same
    NSArray *rates = @[@[@"10", @"Small File, Soft In Fast Motion"], @[@"20", @"Good, Fine For Sharing"], @[@"40", @"Very Good, For Uploads"],
                       @[@"60", @"Excellent"], @[@"100", @"Close To Lossless, Large File"]];
    for (NSArray *m in rates) [rb addItem:item([NSString stringWithFormat:@"%@ Mbit/s: %@ (%d MB A Minute)", m[0], m[1], (int)lround([m[0] intValue] * 7.5)], [@"recrate:" stringByAppendingString:m[0]], nil)];
    [[rc addItemWithTitle:@"Size" action:nil keyEquivalent:@""] setSubmenu:rs];
    [[rc addItemWithTitle:@"Bitrate" action:nil keyEquivalent:@""] setSubmenu:rb];
    [rc addItem:item(@"Include Overlay in Recordings", @"recoverlay", nil)];
    [rc addItem:NSMenuItem.separatorItem];
    [rc addItem:item(@"Open Recordings Folder", @"recfolder", nil)];
    NSMenu *wm = submenu(bar, @"Window");
    NSMenuItem *fs = [wm addItemWithTitle:@"Enter Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
    fs.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagControl;
    [wm addItem:item(@"Actual Size", @"actual", @"0")];
    [wm addItem:item(@"Full Screen Keeps the Window's Resolution", @"keepres", nil)];
    NSMenu *ws = submenu(wm, @"Window Size");
    [ws addItem:keyItem(@"Next Size", @"winsize+")];
    [ws addItem:keyItem(@"Previous Size", @"winsize-")];
    for (int z : {720, 900, 1080, 1440, 2160}) [ws addItem:item([NSString stringWithFormat:@"%dp", z], [NSString stringWithFormat:@"winsize:%d", z], nil)];
    [wm addItem:item(@"Show Status Overlay", @"overlay:menu", @"i")];
    NSMenu *cv = submenu(wm, @"Compare");
    [cv addItem:item(@"Freeze Picture (Space)", @"freeze", nil)];
    [cv addItem:NSMenuItem.separatorItem];
    [cv addItem:item(@"Off", @"compare:0", nil)];
    [cv addItem:item(@"Original Left, Final Right", @"compare:1", nil)];
    [cv addItem:item(@"Original Above, Final Below", @"compare:2", nil)];
    [cv addItem:item(@"Diagonal", @"compare:3", nil)];
    [cv addItem:item(@"Side by Side, the Same Part", @"compare:4", nil)];
    [cv addItem:item(@"One Above the Other, the Same Part", @"compare:5", nil)];
    [cv addItem:NSMenuItem.separatorItem];
    [cv addItem:item(@"Every Stage, Strips of the Picture", @"compare:6", nil)];
    [cv addItem:item(@"Every Stage, the Same Strip", @"compare:7", nil)];
    [wm addItem:NSMenuItem.separatorItem];
    [wm addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [wm addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    [wm addItem:NSMenuItem.separatorItem];
    [wm addItemWithTitle:@"Bring All to Front" action:@selector(arrangeInFront:) keyEquivalent:@""];
    wm.delegate = self;
    NSApp.windowsMenu = wm;

    NSMenu *hm = submenu(bar, @"Help");
    [hm addItem:item(@"Keyboard Shortcuts", @"keys", nil)];
    [hm addItem:item(@"Copy Debug Report", @"debugreport", nil)];
    [hm addItem:NSMenuItem.separatorItem];
    [hm addItem:item(@"Common Problems and Fixes", @"helpfixes", nil)];
    [hm addItem:item(@"Discord", @"discord", nil)];
    NSApp.helpMenu = hm;
    setTips(bar); // every item says what it does, from the same table as the overlay's hint line
    NSApp.mainMenu = bar;
}

// --menu-dump: build and validate every menu the way opening it would, and log what the user would see
- (void)dumpMenu:(NSMenu *)m depth:(int)depth {
    if (m == NSApp.servicesMenu) return;
    if ([m.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [m.delegate menuNeedsUpdate:m];
    [m update];
    for (NSMenuItem *i in m.itemArray) {
        if (i.separatorItem) continue;
        NSMutableString *k = [NSMutableString string];
        if (i.keyEquivalent.length) {
            NSEventModifierFlags f = i.keyEquivalentModifierMask;
            if (f & NSEventModifierFlagFunction) [k appendString:@"globe-"];
            if (f & NSEventModifierFlagControl) [k appendString:@"ctrl-"];
            if (f & NSEventModifierFlagOption) [k appendString:@"opt-"];
            if (f & NSEventModifierFlagShift) [k appendString:@"shift-"];
            if (f & NSEventModifierFlagCommand) [k appendString:@"cmd-"];
            [k appendString:i.keyEquivalent];
        }
        logLine("menu %*s%s%s%s%s", depth * 2, "", i.state == NSControlStateValueOn ? "[x] " : "", i.title.UTF8String,
                k.length ? [NSString stringWithFormat:@"  (%@)", k].UTF8String : "",
                [NSString stringWithFormat:@"%@%@%@", i.enabled || i.submenu ? @"" : @"  [disabled]", i.hidden ? @"  [hidden]" : @"", i.alternate ? @"  [alternate]" : @""].UTF8String);
        if (i.toolTip.length) logLine("tip  %*s%s", depth * 2, "", i.toolTip.UTF8String);
        else logLine("tip  %*s(none) for %s", depth * 2, "", i.title.UTF8String);
        if (i.submenu) [self dumpMenu:i.submenu depth:depth + 1];
    }
}

// audio > output: automatic, then what is plugged in now
- (void)fillOutMenu:(NSMenu *)m {
    [m removeAllItems];
    std::vector<audioout::Out> l;
    for (auto &o : audio::outputs()) l.push_back({o.name, o.uid, o.transport, o.channels, o.rate});
    for (auto &r : audioout::menuRows(l, gSet.audioOut)) {
        if (r.sep) { [m addItem:NSMenuItem.separatorItem]; continue; }
        NSMenuItem *i = item(ns(r.title), ns(r.cmd), nil);
        if (!r.enabled) i.tag = 1; // the chosen one, not connected: shown, greyed (validateMenuItem)
        [m addItem:i];
    }
    setTips(m);
}

// the colour menu's entries for the position, as things stand. what a click sets is what the title says, also when a
// measurement ends while the menu is open
static std::array<sitemeasure::Entry, sitemeasure::kEntries> siteEntries(const sitemeasure::Pos *kept) {
    return sitemeasure::entries({gSet.chromaCb, gSet.chromaCr}, renderer::sitePosState() == -1, kept, sitemeasure::running());
}
- (void)addSiteItems:(NSMenu *)m {
    NSMutableArray *a = [NSMutableArray new];
    for (auto &e : siteEntries(_kept.of(_sourceId))) { NSMenuItem *i = item(ns(e.title), ns(e.cmd), nil); [m addItem:i]; [a addObject:i]; }
    _siteItems = a;
    [self fillSiteItems];
}
- (void)fillSiteItems {
    [self measureTick];
    auto es = siteEntries(_kept.of(_sourceId));
    for (size_t n = 0; n < es.size() && n < _siteItems.count; n++) {
        NSMenuItem *i = _siteItems[n];
        i.title = ns(es[n].title); i.representedObject = ns(es[n].cmd); i.hidden = !es[n].show;
        i.state = es[n].on ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

- (void)menuNeedsUpdate:(NSMenu *)m {
    if (m == _colourMenu) { [self fillSiteItems]; return; }
    if (m != _sourceMenu) { setTips(m); return; } // the window menu: appkit adds items of its own
    [m removeAllItems];
    std::vector<std::string> hints;
    auto list = listSources(&hints);
    std::string group;
    const SourceInfo *cur = nullptr;
    for (auto &s : list) {
        if (s.group != group) {
            if (!group.empty()) [m addItem:NSMenuItem.separatorItem];
            group = s.group;
            [m addItem:[NSMenuItem sectionHeaderWithTitle:ns(group)]];
        }
        [m addItem:item(ns(s.name), ns("source:" + s.id), nil)];
        if (s.id == _sourceId) { cur = &s; _curDefaultFormat = s.defaultFormat; }
    }
    if (list.empty()) {
        NSMenuItem *none = [m addItemWithTitle:@"No capture devices found" action:nil keyEquivalent:@""];
        none.enabled = NO;
        none.toolTip = @(tipRow(@"-nodevices")->what);
    }
    if (_sourceId.rfind("replay:", 0) == 0) {
        [m addItem:NSMenuItem.separatorItem];
        [m addItem:item(ns(_sourceName), ns("source:" + _sourceId), nil)];
    }
    [m addItem:NSMenuItem.separatorItem];
    if (cur && !cur->formats.empty()) {
        if (cur->pickAudio || cur->formats.size() > 1) {
            NSMenu *f = submenu(m, ns(cur->formatLabel));
            // the default marked: meyra starts at 1080p even where the device offers more, the larger ones are above it
            for (auto &c : cur->formats) [f addItem:item(cur->pickAudio && c.id == cur->defaultFormat && cur->formats.size() > 1 ? [ns(c.name) stringByAppendingString:@" (default)"] : ns(c.name), ns("format:" + c.id), nil)];
            // the pixel layout, where the format in use offers a compressed one besides the uncompressed
            if (cur->id == _sourceId && (([self curLayouts]) || [[NSUserDefaults.standardUserDefaults dictionaryForKey:@"layouts"][ns(_sourceId)] length])) {
                [f addItem:NSMenuItem.separatorItem];
                [f addItem:[NSMenuItem sectionHeaderWithTitle:@"Layout"]];
                [f addItem:item(@"Uncompressed (least delay)", @"layout:", nil)];
                if (const std::vector<Choice> *l = [self curLayouts]) for (auto &c : *l) [f addItem:item(ns(c.name), ns("layout:" + c.id), nil)];
            }
        }
    }
    if (cur && cur->pickAudio) {
        NSMenu *a = submenu(m, @"Audio Input");
        [a addItem:item(@"Automatic", @"ain:auto", nil)];
        [a addItem:item(@"None", @"ain:none", nil)];
        [a addItem:NSMenuItem.separatorItem];
        for (auto &c : listAVFAudioInputs()) [a addItem:item(ns(c.name), ns("ain:" + c.id), nil)];
    }
    [m addItem:item(@"Choose Source…", @"picker", @"o", NSEventModifierFlagCommand | NSEventModifierFlagShift)];
    [m addItem:item(@"Open Replay Folder…", @"replay", @"o")];
    [m addItem:item(@"Restart Source", @"restart", @"r")];
    [m addItem:item(@"Keep Capture on Time Under Load", @"rtcapture", nil)];
    [m addItem:NSMenuItem.separatorItem];
    [m addItem:item(@"Save Snapshot", @"snapshot", @"s")];
    for (auto &h : hints) { // a vendor driver whose software is not installed
        [m addItem:NSMenuItem.separatorItem];
        NSMenuItem *n = [m addItemWithTitle:ns(h) action:nil keyEquivalent:@""];
        n.enabled = NO;
        n.toolTip = @(tipRow(@"-driver")->what);
    }
    setTips(m);
}

- (BOOL)validateMenuItem:(NSMenuItem *)mi {
    if (mi.action == @selector(toggleFullScreen:)) {
        mi.title = (_win.styleMask & NSWindowStyleMaskFullScreen) ? @"Exit Full Screen" : @"Enter Full Screen";
        return YES;
    }
    if (mi.action != @selector(menuAction:)) return YES;
    NSString *c = mi.representedObject, *arg = nil;
    NSRange colon = [c rangeOfString:@":"];
    if (colon.location != NSNotFound) { arg = [c substringFromIndex:colon.location + 1]; c = [c substringToIndex:colon.location]; }
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    bool on = false, enabled = true;
    bool pass = gSet.passthrough;
    if ([c isEqual:@"levels"]) on = gSet.levels == arg.intValue;
    else if ([c isEqual:@"colour"]) on = gSet.colour == arg.intValue;
    else if ([c isEqual:@"chromaexact"]) { on = gSet.chromaExact; enabled = !pass; } // ticked as set, so a click turns it the way the tick says. a build that failed: the overlay says why
    else if ([c isEqual:@"chromasite"]) { on = arg && sitemeasure::ticked(sitemeasure::posOf(arg.UTF8String), {gSet.chromaCb, gSet.chromaCr}, renderer::sitePosState() == -1); enabled = !pass; } // the entry's own numbers, set or not
    else if ([c isEqual:@"chromameasure"]) enabled = arg || (!pass && _source); // stop and forget always work. never ticked
    else if ([c isEqual:@"deband"]) { on = gSet.deband; enabled = !pass; }
    else if ([c isEqual:@"denoise"]) { on = gSet.denoise; enabled = !pass && noise::available(); }
    else if ([c isEqual:@"srpad"]) { on = gSet.srPad; enabled = !pass && superres::available() && gSet.upscale == 2; } // read by the apple sr scaler only
    else if ([c isEqual:@"srgen"]) { on = gSet.srWithGen; enabled = !pass && superres::available() && gSet.upscale == 2; }
    else if ([c isEqual:@"upscale"]) {
        on = gSet.upscale == arg.intValue;
        enabled = !pass && (arg.intValue != 2 || superres::available());
        if (arg.intValue == 2) { // say why it is off or not running
            const char *st = superres::status();
            mi.title = !superres::available() ? @"Apple Super Resolution (needs macOS 26 and Apple silicon)"
                     : on && srYields() ? (rateRuns() && gSet.srWithGen ? @"Apple Super Resolution (steps aside while made frames go up, using MetalFX)" : @"Apple Super Resolution (frame generation off only, using MetalFX)")
                     : on && *st && strcmp(st, "starting") ? [NSString stringWithFormat:@"Apple Super Resolution (%s, using MetalFX)", st] : @"Apple Super Resolution";
        }
    }
    else if ([c isEqual:@"enhance"]) {
        on = gSet.enhance == arg.intValue;
        enabled = !pass;
        const char *st = nets::status(arg.intValue);
        if (arg.intValue) mi.title = on && *st ? [NSString stringWithFormat:@"%@ (%@)", @(nets::name(arg.intValue)), @(st)] : ns(nets::name(arg.intValue));
    }
    else if ([c isEqual:@"enhanceat"]) { on = gSet.enhanceAt == arg.intValue; enabled = !pass && gSet.enhance; }
    else if ([c isEqual:@"enhancedown"]) { on = gSet.enhanceDown == arg.intValue; enabled = !pass && gSet.enhance; }
    else if ([c isEqual:@"sharp"]) { on = fabsf(gSet.sharpen - arg.floatValue) < 0.05f; enabled = !pass; }
    else if ([c isEqual:@"sharp+"] || [c isEqual:@"sharp-"]) enabled = !pass;
    else if ([c isEqual:@"passthrough"]) on = pass;
    else if ([c isEqual:@"framegen"]) { on = gSet.frameGen; enabled = framegen::available() && !pass; }
    else if ([c isEqual:@"schedule"]) { on = gSet.early == (arg.intValue != 0); enabled = framegen::available() && !pass && gSet.frameGen && !rateRuns(); } // only the pair schedules read it
    else if ([c isEqual:@"gensmall"]) { on = arg ? gSet.genSmall == arg.intValue : gSet.genSmall != 0; enabled = framegen::available() && !pass && (!framegen::model() || (framegen::model() == 4 && (!arg || arg.intValue < 2))); } // apple's sizes, the second generator has its own. metalfx: full and 1280x720
    else if ([c isEqual:@"genfit"]) { on = gSet.genFit; enabled = framegen::available() && !pass && !framegen::model(); } // apple's only
    else if ([c isEqual:@"gendetail"] || [c isEqual:@"gentrust"]) { // 1280x720 only, the one size measured, of a 1080p source
        int w, h, fw, fh, up;
        renderer::lastSize(w, h, fw, fh, up);
        bool trust = [c isEqual:@"gentrust"], src = !w || (w == 1920 && h == 1080); // no picture yet: not greyed for that
        on = trust ? gSet.genTrust : gSet.genDetail;
        enabled = framegen::available() && !pass && !framegen::model() && gSet.genSmall == 1 && detail::usable() && src && (!trust || gSet.genDetail);
    }
    else if ([c isEqual:@"gendeadline"]) { on = gSet.genDeadline == arg.intValue; enabled = framegen::available() && !pass && gSet.frameGen && !rateRuns() && (gSet.early || renderer::deepNow()); } // the budget of the early and in-turns paths
    else if ([c isEqual:@"genlatenext"]) { on = gSet.genLateNext; enabled = framegen::available() && !pass && gSet.frameGen && !rateRuns(); } // the pair schedules' (no room on this screen: the overlay says idle)
    else if ([c isEqual:@"nethalf"]) { on = gSet.netHalf; enabled = !pass && nets::halfApplies(gSet.enhance); }
    else if ([c isEqual:@"gpuawake"]) on = gSet.gpuAwake;
    else if ([c isEqual:@"presentstats"]) on = waits::on();
    else if ([c isEqual:@"rtcapture"]) {
        on = gSet.rtCapture;
        bool dl = _sourceId.rfind("decklink:", 0) == 0; // the sdk's thread only: avfoundation's queue cannot be held (rtcap.h)
        enabled = dl || gSet.rtCapture; // on and nothing for it to act on (another entry, a build without the sdk): it can still be turned off
        mi.title = dl ? @"Keep Capture on Time Under Load" : @"Keep Capture on Time Under Load (Blackmagic Driver Only)";
    }
    else if ([c isEqual:@"genmodel"]) {
        on = gSet.genModel == arg.intValue; enabled = framegen::available() && !pass && (arg.intValue != 4 || mfxgen::available());
        static NSString *const kTitle[] = {@"Apple's Interpolator", @"Second Generator, 480 Lines", @"Second Generator, 720 Lines"};
        if (arg.intValue > 0 && arg.intValue < 3 && mi.title.length) mi.title = !flyhigh::complete() ? [kTitle[arg.intValue] stringByAppendingString:@" (Download…)"] : *flyhigh::note() ? [NSString stringWithFormat:@"%@ (%s)", kTitle[arg.intValue], flyhigh::note()] : kTitle[arg.intValue];
    }
    else if ([c isEqual:@"rate"]) {
        NSArray<NSString *> *v = [arg componentsSeparatedByString:@":"];
        int r = v.firstObject.intValue;
        double n = r == 3 ? (gSet.rateNum > 0 ? gSet.rateNum.load() : 60) : fmin(8, fmax(2, round(gSet.rateNum)));
        on = gSet.rate == r && (v.count < 2 || fabs(n - v[1].doubleValue) < 0.01);
        enabled = !r || (framegen::available() && !pass && gSet.frameGen && renderer::rateSourceOk()); // off: always, a way out. the others as rateRuns
    }
    else if ([c isEqual:@"rateblend"]) { on = gSet.rateBlend; enabled = rateRuns(); }
    else if ([c isEqual:@"genmulti"]) { // greyed where it cannot act at all; on and idle (full size, refused): says why
        on = gSet.genMulti; enabled = rateRuns() && !gSet.rateBlend && !framegen::model();
        NSString *why = on && enabled && multiWhy().length ? [NSString stringWithFormat:@" (%@)", multiWhy()] : @"";
        mi.title = [@"Apple's Generator Makes Every In-Between Frame" stringByAppendingString:why];
    }
    else if ([c isEqual:@"ratesnap"]) { on = snapKey(gSet.rateSnap) == arg.floatValue; enabled = rateRuns(); }
    else if ([c isEqual:@"ratecushion"]) { on = gSet.rateCushion == arg.intValue; enabled = rateRuns(); }
    else if ([c isEqual:@"rateevenlate"]) { on = gSet.rateEvenLate; enabled = rateRuns() && gSet.rateCushion > 0 && gSet.rate >= 1 && gSet.rate <= 3; } // acts only there (renderer.mm rateTick: p.level)
    else if ([c isEqual:@"ratecatchup"]) { on = gSet.rateCatchUp; enabled = rateRuns() && (gSet.rate == 2 || (gSet.rate == 3 && gSet.rateCushion)) && !(gSet.rateEvenLate && gSet.rateCushion); }
    else if ([c isEqual:@"rateyield"]) { on = gSet.rateYield; enabled = yieldActs(); }
    else if ([c isEqual:@"ratephase"]) { on = gSet.ratePhase; enabled = rateRuns() && gSet.rate != 2 && !display::variable() && !display::mayVary(); } // the other idle states: the overlay says why
    else if ([c isEqual:@"rateenhancemade"]) { on = gSet.rateEnhanceMade; enabled = rateRuns(); }
    else if ([c isEqual:@"genshift"]) { on = gSet.genShift; enabled = framegen::available() && !pass && (gSet.genModel == 3 || gSet.genAhead); } // guess ahead: block matching whatever is picked
    else if ([c isEqual:@"genshiftfade"]) { on = gSet.genShiftFade; enabled = framegen::available() && !pass && (gSet.genModel == 3 || gSet.genAhead); } // its tick can go without shift first (the overlay says idle)
    else if ([c isEqual:@"gendoubt"]) { on = gSet.genDoubt; enabled = framegen::available() && !pass && gSet.genModel == 3; }
    else if ([c isEqual:@"gensmallfast"]) { on = gSet.genSmallFast; enabled = framegen::available() && !pass && gSet.genModel == 3; }
    else if ([c isEqual:@"genfallback"]) { on = gSet.genFallback; enabled = framegen::available() && !pass && gSet.genModel == 3 && rateRuns(); }
    else if ([c isEqual:@"gensides"]) { on = gSet.genSides; enabled = framegen::available() && !pass && gSet.genModel == 3; }
    else if ([c isEqual:@"genoutline"]) { on = gSet.genOutline; enabled = framegen::available() && !pass && gSet.genModel == 3; }
    else if ([c isEqual:@"genhuderase"]) { on = gSet.genHudErase; enabled = framegen::available() && !pass && (gSet.genModel == 3 || gSet.genAhead); }
    else if ([c isEqual:@"gencutguard"]) { on = gSet.genCutGuard; enabled = framegen::available() && !pass && gSet.genModel == 3 && rateRuns(); }
    else if ([c isEqual:@"gensharp"]) { on = gSet.genSharp; enabled = framegen::available() && !pass && gSet.genModel == 3; }
    else if ([c isEqual:@"hudlock"]) { on = gSet.hudLock; enabled = !pass; }
    else if ([c isEqual:@"hudmark"]) { on = _view.marking; enabled = !pass; mi.title = gSet.hudN ? [NSString stringWithFormat:@"Mark HUD Area (%d of %d marked)", gSet.hudN.load(), kHudMax] : @"Mark HUD Area"; }
    else if ([c isEqual:@"hudclear"]) enabled = gSet.hudN > 0;
    else if ([c isEqual:@"hudshow"]) on = gSet.hudShow;
    else if ([c isEqual:@"cuttest"]) { on = gSet.cutTest; enabled = !pass; }
    else if ([c isEqual:@"repeatalt"]) { on = gSet.repeatAlt; enabled = !pass || on; }
    else if ([c isEqual:@"genahead"]) { on = gSet.genAhead; enabled = (framegen::available() && !pass && gSet.frameGen) || on; } // on: it can still be turned off. an output rate: it can be ticked and the line says it idles
    else if ([c isEqual:@"aheadholes"]) { on = gSet.aheadHoles == arg.intValue; enabled = gSet.genAhead && gSet.aheadField != 1; } // smoothed has none
    else if ([c isEqual:@"aheadbrake"]) { on = gSet.aheadBrake == arg.intValue; enabled = gSet.genAhead; }
    else if ([c isEqual:@"aheadfield"]) { on = gSet.aheadField == arg.intValue; enabled = gSet.genAhead; }
    else if ([c isEqual:@"aheadstep"]) { on = gSet.aheadStep == arg.intValue; enabled = gSet.genAhead; }
    else if ([c isEqual:@"aheadkeep"]) { on = gSet.aheadKeep; enabled = gSet.genAhead; }
    else if ([c isEqual:@"aheadaccel"]) { on = gSet.aheadAccel; enabled = gSet.genAhead; }
    else if ([c isEqual:@"aheadturn"]) { on = gSet.aheadTurn; enabled = gSet.genAhead; }
    else if ([c isEqual:@"assume30"]) { on = gSet.assume30; enabled = (!pass && !gSet.rate && gSet.frameGen) || on; } // on: it can still be turned off
    else if ([c isEqual:@"repeattol"]) { on = gSet.repeatTol; enabled = !pass; }
    else if ([c isEqual:@"ptstime"]) { on = gSet.ptsTime; enabled = !pass; }
    else if ([c isEqual:@"repeatroll"]) on = gSet.repeatRoll; // passthrough drains too
    else if ([c isEqual:@"stabilise"]) { on = gSet.stabilise; enabled = !pass; }
    else if ([c isEqual:@"chromareal"]) { on = gSet.chromaReal; enabled = !pass; }
    else if ([c isEqual:@"chromaluma"]) { on = gSet.chromaLuma; enabled = !pass; }
    else if ([c isEqual:@"grain"]) { on = fabsf(gSet.grain - arg.floatValue) < 0.05f; enabled = !pass; }
    else if ([c isEqual:@"sidefill"]) { on = gSet.sideFill == arg.intValue; enabled = !pass && !(arg.intValue == 3 && (gSet.sideStretch > 0 || gSet.rate != 0)); }
    else if ([c isEqual:@"sidedim"]) { on = fabsf(gSet.sideDim - arg.floatValue) < 0.05f; enabled = !pass && gSet.sideFill; }
    else if ([c isEqual:@"sideblur"]) { on = fabsf(gSet.sideBlur - arg.floatValue) < 0.2f; enabled = !pass && gSet.sideFill >= 2; }
    else if ([c isEqual:@"letterboxcrop"]) { on = gSet.letterboxCrop; enabled = !pass; }
    else if ([c isEqual:@"sidestretch"]) { on = gSet.sideStretch == arg.intValue; enabled = !pass; }
    else if ([c isEqual:@"enhancereal"]) { on = gSet.enhanceReal; enabled = !pass && gSet.enhance; } // both keep what a net added: nothing without one
    else if ([c isEqual:@"enhancehold"]) { on = gSet.enhanceHold; enabled = !pass && gSet.enhance; }
    else if ([c isEqual:@"banding"]) { on = gSet.banding == arg.intValue; enabled = !pass; }
    else if ([c isEqual:@"clarity"]) { on = gSet.clarity == arg.intValue; enabled = !pass; }
    else if ([c isEqual:@"look"]) { on = gSet.look == arg.intValue; enabled = !pass; }
    else if ([c isEqual:@"supersample"]) { on = gSet.superSample; enabled = !pass; }
    else if ([c isEqual:@"genstill"]) { on = gSet.genStill == arg.intValue; enabled = framegen::available() && !pass; }
    else if ([c isEqual:@"refresh"]) { // any rate 2 keeps the screen's own rate, while it can run
        static NSString *const kRefT[] = {@"Off", @"Automatic", @"Source Rate"};
        on = gSet.refresh == arg.intValue; enabled = !(gSet.rate == 2 && rateRuns());
        if (mi.title.length && arg.intValue >= 0 && arg.intValue < 3) mi.title = enabled ? kRefT[arg.intValue] : [kRefT[arg.intValue] stringByAppendingString:@" (every screen refresh keeps the screen's rate)"];
    }
    else if ([c isEqual:@"audio"]) on = gSet.audio;
    // greyed with play audio off: nothing plays that they could act on
    else if ([c isEqual:@"audioout"]) { on = gSet.audioOut == (arg.UTF8String ?: ""); enabled = gSet.audio && mi.tag != 1; }
    else if ([c isEqual:@"volume+"]) enabled = gSet.audio && (gSet.audioVol < 1 || gSet.audioMute);
    else if ([c isEqual:@"volume-"]) enabled = gSet.audio && gSet.audioVol > 0;
    else if ([c isEqual:@"audiomute"]) { on = gSet.audioMute; enabled = gSet.audio; }
    else if ([c isEqual:@"audiofollow"]) { on = gSet.audioFollow; enabled = gSet.audio; }
    else if ([c isEqual:@"audiocushion"]) { on = gSet.audioCushion == arg.intValue; enabled = gSet.audio; }
    else if ([c isEqual:@"trim0"]) {
        mi.title = fabs(gSet.audioTrim) > 0.0005 ? [NSString stringWithFormat:@"Reset Delay (now %+.0f ms)", gSet.audioTrim * 1000] : @"Reset Delay";
        enabled = fabs(gSet.audioTrim) > 0.0005;
    }
    else if ([c isEqual:@"overlay"]) on = gSet.overlay;
    else if ([c isEqual:@"preset"]) {
        on = _preset == arg.intValue;
        int n = arg.intValue; // the title follows what the number holds
        NSString *t = @(presets()[MAX(1, MIN(n, (int)presets().size())) - 1].name);
        bool own = [NSUserDefaults.standardUserDefaults dictionaryForKey:[NSString stringWithFormat:@"customPreset%d", n]] != nil;
        mi.title = [NSString stringWithFormat:@"%d  %@", n % 10, own ? @"Your Own" : [[[t substringToIndex:1] uppercaseString] stringByAppendingString:[t substringFromIndex:1]]];
    }
    else if ([c isEqual:@"presetremove"]) mi.hidden = ![NSUserDefaults.standardUserDefaults dictionaryForKey:[NSString stringWithFormat:@"customPreset%d", arg.intValue]];
    else if ([c isEqual:@"source"]) on = _sourceId == arg.UTF8String;
    else if ([c isEqual:@"format"]) {
        NSString *v = [d dictionaryForKey:@"formats"][ns(_sourceId)];
        if (!v) v = ns(_curDefaultFormat);
        on = [v isEqual:arg];
    }
    else if ([c isEqual:@"layout"]) on = [ns([self curLayout]) isEqual:arg ?: @""];
    else if ([c isEqual:@"ain"]) on = [([d dictionaryForKey:@"audioInputs"][ns(_sourceId)] ?: @"auto") isEqual:arg];
    else if ([c isEqual:@"restart"] || [c isEqual:@"snapshot"] || [c isEqual:@"actual"]) enabled = !_sourceId.empty();
    else if ([c isEqual:@"updates"]) enabled = !_updating;
    else if ([c isEqual:@"updatesAtLaunch"]) on = [d boolForKey:@"checkUpdatesAtLaunch"];
    else if ([c isEqual:@"vsync"]) on = gSet.vsync;
    else if ([c isEqual:@"latedrawable"]) on = gSet.lateDrawable;
    else if ([c isEqual:@"drawables"]) on = gSet.drawables == 2;
    else if ([c isEqual:@"power"]) mi.title = _off ? @"Turn Meyra On" : @"Turn Meyra Off";
    else if ([c isEqual:@"keepres"]) on = gSet.keepRes;
    else if ([c isEqual:@"freeze"]) on = gSet.freeze;
    else if ([c isEqual:@"record"]) { int st = record::state(); on = st == 2; mi.title = st == 1 ? [NSString stringWithFormat:@"Save the Last %d Seconds (Tab)", recSecs()] : st == 2 ? @"Stop Recording (Tab)" : @"Start Recording (Tab)"; }
    else if ([c isEqual:@"reckeep"]) { on = record::state() == 1; mi.title = [NSString stringWithFormat:@"Keep the Last %d Seconds (Shift + Tab)", recSecs()]; }
    else if ([c isEqual:@"recoverlay"]) on = [d boolForKey:@"recOverlay"];
    else if ([c isEqual:@"recsize"]) on = recMaxH() == arg.intValue;
    else if ([c isEqual:@"recrate"]) on = (int)[d integerForKey:@"recMbit"] == arg.intValue;
    else if ([c isEqual:@"compare"]) { on = gSet.compare == arg.intValue; enabled = !pass; }
    else if ([c isEqual:@"gamemode"]) {
        on = gameModeOn();
        enabled = update::gameModeOff(appURL()) >= 0;
        mi.title = enabled ? @"Game Mode in Full Screen" : @"Game Mode in Full Screen (this macOS has no switch for it)";
    }
    else if ([c isEqual:@"revertUpdate"]) {
        std::string v;
        mi.hidden = !update::previousVersion(v);
        mi.title = [NSString stringWithFormat:@"Revert to Meyra %s…", v.empty() ? "" : ("v" + v).c_str()];
        enabled = !_updating;
    }
    mi.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    return enabled;
}


- (void)showPicker {
    if (!_picker) {
        _picker = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 460, 264) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:YES];
        _picker.title = @"Choose a Source";
        NSView *v = _picker.contentView;
        auto label = [&](NSString *t, CGFloat y) {
            NSTextField *l = [NSTextField labelWithString:t];
            l.frame = NSMakeRect(20, y, 110, 20);
            l.alignment = NSTextAlignmentRight;
            [v addSubview:l];
            return l;
        };
        auto popup = [&](CGFloat y) {
            NSPopUpButton *p = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(136, y - 3, 304, 26) pullsDown:NO];
            [v addSubview:p];
            return p;
        };
        label(@"Source:", 220);
        _pickSource = popup(220);
        _pickSource.target = self;
        _pickSource.action = @selector(pickerSourceChanged:);
        _pickFormatLabel = label(@"Format:", 186);
        _pickFormat = popup(186);
        _pickFormat.target = self;
        _pickFormat.action = @selector(pickerFormatChanged:);
        _pickLayoutLabel = label(@"Layout:", 152);
        _pickLayout = popup(152);
        _pickAudioLabel = label(@"Audio input:", 118);
        _pickAudio = popup(118);
        _pickNote = [NSTextField wrappingLabelWithString:@""];
        _pickNote.frame = NSMakeRect(20, 52, 420, 56);
        _pickNote.textColor = NSColor.secondaryLabelColor;
        _pickNote.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        [v addSubview:_pickNote];
        NSButton *replay = [NSButton buttonWithTitle:@"Open Replay Folder…" target:self action:@selector(pickerReplay:)];
        replay.frame = NSMakeRect(14, 12, 170, 32);
        NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(pickerCancel:)];
        cancel.frame = NSMakeRect(270, 12, 86, 32);
        cancel.keyEquivalent = @"\033";
        NSButton *ok = [NSButton buttonWithTitle:@"Start" target:self action:@selector(pickerStart:)];
        ok.frame = NSMakeRect(360, 12, 86, 32);
        ok.keyEquivalent = @"\r";
        for (NSButton *b in @[replay, cancel, ok]) [v addSubview:b];
    }
    [self fillPicker];
    if (!_picker.visible) [_win beginSheet:_picker completionHandler:nil];
}

- (void)fillPicker {
    std::vector<std::string> hints;
    _pickList = listSources(&hints);
    [_pickSource removeAllItems];
    NSInteger sel = -1;
    for (size_t i = 0; i < _pickList.size(); i++) {
        auto &s = _pickList[i];
        NSString *title = [NSString stringWithFormat:@"%@ — %@", ns(s.name), ns(s.kind)];
        [_pickSource addItemWithTitle:title];
        _pickSource.lastItem.tag = (NSInteger)i;
        if (s.id == _sourceId || (sel < 0 && s.captureDevice)) sel = (NSInteger)i;
    }
    if (_pickList.empty()) { [_pickSource addItemWithTitle:@"No devices found"]; _pickSource.enabled = NO; }
    else { _pickSource.enabled = YES; [_pickSource selectItemAtIndex:sel < 0 ? 0 : sel]; }
    NSString *note = @"Devices with their maker's driver installed can use it; every device also works through the system's capture support.";
    if (!hints.empty()) note = [ns(hints[0]) stringByAppendingString:@". USB capture devices need nothing extra."];
    // the window's own message is hidden behind the sheet, so repeat it here
    if (!_view.message.hidden && _view.message.stringValue.length)
        note = [[_view.message.stringValue stringByReplacingOccurrencesOfString:@"\n" withString:@" "] stringByAppendingFormat:@"\n%@", note];
    _pickNote.stringValue = note;
    [self pickerSourceChanged:nil];
}

- (void)pickerSourceChanged:(id)sender {
    [_pickFormat removeAllItems];
    [_pickAudio removeAllItems];
    NSInteger i = _pickSource.selectedItem.tag;
    bool has = !_pickList.empty() && i >= 0 && i < (NSInteger)_pickList.size();
    const SourceInfo *s = has ? &_pickList[i] : nullptr;
    _pickFormatLabel.stringValue = [ns(s ? s->formatLabel : "Format") stringByAppendingString:@":"];
    if (s) {
        NSString *saved = [NSUserDefaults.standardUserDefaults dictionaryForKey:@"formats"][ns(s->id)] ?: ns(s->defaultFormat);
        for (auto &c : s->formats) {
            [_pickFormat addItemWithTitle:s->pickAudio && c.id == s->defaultFormat && s->formats.size() > 1 ? [ns(c.name) stringByAppendingString:@" (default)"] : ns(c.name)];
            _pickFormat.lastItem.representedObject = ns(c.id);
            if ([saved isEqual:ns(c.id)]) [_pickFormat selectItem:_pickFormat.lastItem];
        }
        if (!s->pickAudio && s->formats.size() <= 1) [_pickFormat addItemWithTitle:@"Automatic"];
    }
    _pickFormat.enabled = s && s->formats.size() > 1;
    [self pickerFormatChanged:nil];
    bool avf = s && s->pickAudio;
    [_pickAudio addItemWithTitle:avf ? @"Automatic" : s && !s->audioLabel.empty() ? ns(s->audioLabel) : @"None"];
    _pickAudio.lastItem.representedObject = @"auto";
    if (avf) {
        [_pickAudio addItemWithTitle:@"None"];
        _pickAudio.lastItem.representedObject = @"none";
        NSString *saved = [NSUserDefaults.standardUserDefaults dictionaryForKey:@"audioInputs"][ns(s->id)] ?: @"auto";
        if ([saved isEqual:@"none"]) [_pickAudio selectItem:_pickAudio.lastItem];
        for (auto &c : listAVFAudioInputs()) {
            [_pickAudio addItemWithTitle:ns(c.name)];
            _pickAudio.lastItem.representedObject = ns(c.id);
            if ([saved isEqual:ns(c.id)]) [_pickAudio selectItem:_pickAudio.lastItem];
        }
    }
    _pickAudio.enabled = avf;
}

// the layouts the chosen format offers. none to choose: automatic, greyed
- (void)pickerFormatChanged:(id)sender {
    [_pickLayout removeAllItems];
    NSInteger i = _pickSource.selectedItem.tag;
    const SourceInfo *s = !_pickList.empty() && i >= 0 && i < (NSInteger)_pickList.size() ? &_pickList[i] : nullptr;
    NSString *f = _pickFormat.selectedItem.representedObject;
    auto it = s && f ? s->layouts.find(f.UTF8String) : std::map<std::string, std::vector<Choice>>::const_iterator();
    bool choice = s && f && it != s->layouts.end() && !it->second.empty();
    [_pickLayout addItemWithTitle:choice ? @"Uncompressed (least delay)" : @"Automatic"];
    _pickLayout.lastItem.representedObject = @"";
    if (choice) {
        NSString *saved = [NSUserDefaults.standardUserDefaults dictionaryForKey:@"layouts"][ns(s->id)] ?: @"";
        for (auto &c : it->second) {
            [_pickLayout addItemWithTitle:ns(c.name)];
            _pickLayout.lastItem.representedObject = ns(c.id);
            if ([saved isEqual:ns(c.id)]) [_pickLayout selectItem:_pickLayout.lastItem];
        }
    }
    _pickLayout.enabled = choice;
}

- (void)pickerStart:(id)sender {
    NSInteger i = _pickSource.selectedItem.tag;
    if (_pickList.empty() || i < 0 || i >= (NSInteger)_pickList.size()) return;
    std::string id = _pickList[i].id;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    for (NSString *key in @[@"formats", @"audioInputs", @"layouts"]) {
        NSString *v = ([key isEqual:@"formats"] ? _pickFormat : [key isEqual:@"layouts"] ? _pickLayout : _pickAudio).selectedItem.representedObject;
        if (!v || ([key isEqual:@"layouts"] && !_pickLayout.enabled)) continue; // no layout to choose: a saved one stays for the formats that have it
        NSMutableDictionary *m = [[d dictionaryForKey:key] mutableCopy] ?: [NSMutableDictionary new];
        m[ns(id)] = v;
        [d setObject:m forKey:key];
    }
    [_win endSheet:_picker];
    [self startSource:id persist:YES];
}

// the debug report's parts that only the running app knows
- (NSScreen *)reportScreen { return _win.screen; }
- (std::string)debugReport { return reportText(self); }
- (void)reportLive:(const std::function<void(const char *, const std::string &)> &)section {
    // device names reach the lines raw (messages, macos' error texts, the kept start lines): each known one gets the
    // name rules, also for a source used earlier this run and gone since
    std::vector<std::string> names = _sourceNames;
    names.push_back(_sourceName);
    names.insert(names.end(), _audioNames.begin(), _audioNames.end());
    if (_source) names.push_back(_source->audioInput().name);
    for (auto &d : listSources()) names.push_back(d.name);
    for (auto &c : listAVFAudioInputs()) names.push_back(c.name);
    std::vector<audio::Output> outs = audio::outputs();
    for (auto &o : outs) names.push_back(o.name); // output names reach the sound line and the per-second audio lines
    for (auto &n : audio::outNames()) names.push_back(n); // also one played to earlier and gone since
    std::string t;
    auto add = [&](NSString *l) { t += "  " + debugreport::scrubKnown(l.UTF8String ?: "", names) + "\n"; };
    if (_sourceId.empty()) add(_off ? @"none, meyra is turned off" : @"none chosen");
    else {
        std::string f = [self curFormat], fn = f, ln = "uncompressed";
        for (auto &c : _sourceInfo.formats) if (c.id == f) fn = c.name;
        if (const std::vector<Choice> *l = [self curLayouts]) for (auto &c : *l) { if (c.id == [self curLayout]) ln = c.name; }
        add([NSString stringWithFormat:@"%@ [%@], %@", ns(_sourceName), ns(debugreport::shortId(_sourceId)), ns(_sourceInfo.kind)]);
        add([NSString stringWithFormat:@"format %@%@, layout %@%@", ns(fn), f == _sourceInfo.defaultFormat ? @" (default)" : @"", ns(ln).lowercaseString,
                                       [self curLayouts] && [self curLayout].empty() ? @" (compressed offered)" : @""]);
        NSString *ain = [[NSUserDefaults.standardUserDefaults dictionaryForKey:@"audioInputs"][ns(_sourceId)] description] ?: @"auto";
        bool picked = ![ain isEqual:@"auto"] && ![ain isEqual:@"none"];
        AudioInputInfo ai = _source ? _source->audioInput() : AudioInputInfo();
        std::string chosen; // a hand-picked input's name, also when it is not connected (then: not connected)
        if (picked) for (auto &c : listAVFAudioInputs()) if (c.id == ain.UTF8String) chosen = c.name;
        NSString *line = [NSString stringWithFormat:@"audio input %@", picked ? @"chosen" : ain];
        if (ai.state == 1) {
            NSString *how = [ns(ai.how) hasPrefix:@"auto: "] ? [NSString stringWithFormat:@" (%@)", [ns(ai.how) substringFromIndex:6]] : @"";
            line = [line stringByAppendingFormat:@" -> %@%@, %@, open", ns(ai.name), how, ns(ai.format)];
        } else if (ai.state == 2) {
            NSString *why = [ns(ai.why) hasPrefix:@"auto: "] ? [ns(ai.why) substringFromIndex:6] : ns(ai.why); // the line starts with auto already
            line = [line stringByAppendingFormat:@" -> none%@: %@", picked ? [NSString stringWithFormat:@" (%@)", chosen.empty() ? @"not connected" : ns(chosen)] : @"", why];
        } else if (picked) line = [line stringByAppendingFormat:@" -> %@", chosen.empty() ? @"not connected" : ns(chosen)];
        if (_sourceId.rfind("avf:", 0) == 0 && ai.state == 0) line = [line stringByAppendingString:@", not open yet"];
        add(line);
        add([NSString stringWithFormat:@"state %d \"%@\", %.2f fps asked", (int)_status.state, ns(_status.text), _fps]);
        if (_starved) add([self starveHint]);
    }
    section("source", t);
    t.clear();
    const renderer::Stats &s = _last;
    if (s.in || s.drawn) {
        add([@"order " stringByAppendingString:[[self orderParts:s] componentsJoinedByString:@" -> "]]);
        double vg = renderer::rateInfo().on && s.cNewN ? s.cNewSum / s.cNewN : s.toGlassN ? s.toGlassSum / s.toGlassN : 0;
        double delay = vg > 0 ? vg + (s.lagN ? s.lagSum / s.lagN : 0) : 0, gpu = s.gpuN ? s.gpuSum / s.gpuN : 0, budget = _fps > 0 ? 1000 / _fps : 0;
        add([NSString stringWithFormat:@"%d fps in, %d new, cadence %@, delay %@, gpu %.1f of %.1f ms a frame, rolled %d, late %d", s.in, s.real, [self cadence:s], delay > 0 ? [NSString stringWithFormat:@"%.0f ms", delay] : @"- (nothing new reached the screen)", gpu, budget, s.rolled, s.late]);
        if (gSet.frameGen) { NSString *why = [self genWhy:s]; add(why ? [@"not generating: " stringByAppendingString:why] : [NSString stringWithFormat:@"generating %d /s%@", s.gen, s.genBack ? [NSString stringWithFormat:@", %d handed back", s.genBack] : @""]); }
        NSArray *st = [self stageParts:s];
        if (st.count) add([@"gpu ms per stage " stringByAppendingString:[st componentsJoinedByString:@"  "]]);
    } else add(@"no frames in the last second");
    add([NSString stringWithFormat:@"window %.0f×%.0f px%@, overlay %@", _win.contentView.bounds.size.width * (_win.backingScaleFactor ?: 1), _win.contentView.bounds.size.height * (_win.backingScaleFactor ?: 1),
                                   (_win.styleMask & NSWindowStyleMaskFullScreen) ? @", full screen" : @"", gSet.overlay ? @"on" : @"off"]);
    add([NSString stringWithFormat:@"preset %@", _preset ? [NSString stringWithFormat:@"%d", _preset % 10] : _presetWas ? [NSString stringWithFormat:@"%d, changed by hand", _presetWas % 10] : @"none"]);
    if (waits::on()) add(gSet.presentStats ? @"log where frames wait: on" : @"log where frames wait: on for this run (--log or -frameLog)");
    if (_source) add([@"sound " stringByAppendingString:[self soundText]]);
    { // audio > output: what is chosen and what plays. the uid never, its hash tells two alike apart
        std::string def, chosen;
        for (auto &o : outs) { if (o.isDefault) def = o.name; if (o.uid == gSet.audioOut) chosen = o.name; }
        NSString *h = ns(debugreport::idHash(gSet.audioOut));
        int st = audio::outputState();
        std::string plays = audio::playing();
        names.push_back(plays); // scrubbed like the others
        NSString *what = gSet.audioOut.empty() ? @"automatic" : [NSString stringWithFormat:@"chosen [%@]", h];
        add(st == 4 ? [NSString stringWithFormat:@"audio output %@ -> nothing plays, the output did not start, tried again", what]
            : st == 5 ? [NSString stringWithFormat:@"audio output %@ -> the new output did not start, %@ plays on, tried again", what, ns(plays)]
            : st == 0 ? [NSString stringWithFormat:@"audio output automatic -> %@", ns(def)]
            : st == 1 && !chosen.empty() ? [NSString stringWithFormat:@"audio output %@ -> %@", what, ns(chosen)]
            : st == 3 ? [NSString stringWithFormat:@"audio output %@ -> did not start, tried again, plays on %@", what, ns(def)]
                      : [NSString stringWithFormat:@"audio output %@ -> not connected, plays on %@", what, ns(def)]);
        if (gSet.audioMute || audioout::percent(gSet.audioVol) < 100)
            add([NSString stringWithFormat:@"volume %d %%%@ (meyra's own, recordings keep the full level)", audioout::percent(gSet.audioVol), gSet.audioMute ? @", muted" : @""]);
        if (gSet.audioCushion == audioout::kCushionAuto) add(audio::running() && audio::autoDepth() >= 0 ? [NSString stringWithFormat:@"audio rides out stalls: automatic, now %.0f ms of sound delay held as the least (10 to 150 ms and one output call, as the stalls of the last 5 minutes asked)", audio::autoDepth() * 1000] : @"audio rides out stalls: automatic, not running now (10 to 150 ms and one output call, as the stalls of the last 5 minutes asked)");
        else if (gSet.audioCushion) add([NSString stringWithFormat:@"audio rides out stalls: %@ of sound delay held as the least", soundCushionName()]);
        if (gSet.audioFollow) add(@"audio follows the picture's delay: a change over 10 ms at once (not past 0.5 s, a jump back only once and past 20 ms)");
    }
    if (_lastMessage.length) { // with its age: a "starting…" from minutes ago is not what is on screen now
        NSString *m = [_lastMessage stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        double now = sinceStart();
        add(_lastMessageGone ? [NSString stringWithFormat:@"last message (gone for %.0f s, was up %.0f s): %@", now - _lastMessageGone, _lastMessageGone - _lastMessageAt, m]
                             : [NSString stringWithFormat:@"message on screen (for %.0f s): %@", now - _lastMessageAt, m]);
    }
    if (_status.state == SourceState::Error) add([@"last error: " stringByAppendingString:ns(utf8Valid(_status.text))]);
    if (_hasCap) {
        add([@"capture " stringByAppendingString:[self capText]]);
        const CaptureCounts &a = _capAll;
        add([NSString stringWithFormat:@"capture since the source started: %d frames, dropped late %d, out of buffers %d, discontinuity %d, other %d, no image %d",
                                       a.frames, a.late, a.outOfBuffers, a.discontinuity, a.otherDrop, a.noImage]);
    }
    section("now", t);
    t.clear();
    // start-up facts, kept apart from the ring so a minute of per-second lines does not push them out. written
    // without device ids, but with device names: those get the name rules (an owner after the name goes too)
    for (auto &l : logPinned()) t += "  " + debugreport::scrubKnown(l, names) + "\n";
    section("capture start (kept)", t.empty() ? "  (no system capture device started this run)" : t);
    t.clear();
    // events kept apart (frame generation's state, the window's, a starved card): a minute of per-second lines would
    // push them out
    for (auto &l : logKeptLines()) t += "  " + debugreport::scrubKnown(l, names) + "\n";
    if (!t.empty()) section("log, kept events", t);
    t.clear();
    std::vector<std::string> lines; // only the per-second lines: others carry device ids and paths
    for (auto &l : logTail(64)) if (debugreport::secondLine(l)) lines.push_back(l);
    for (size_t i = lines.size() > 30 ? lines.size() - 30 : 0; i < lines.size(); i++) t += "  " + debugreport::scrubKnown(lines[i], names) + "\n";
    section("log, last lines", t);
}

- (void)pickerCancel:(id)sender { [_win endSheet:_picker]; }
- (void)pickerReplay:(id)sender { [_win endSheet:_picker]; [self openReplay]; }


- (void)windowDidEnterFullScreen:(NSNotification *)n { [NSCursor setHiddenUntilMouseMoves:YES]; [_view fit]; [self applyRefresh]; }
- (void)windowDidExitFullScreen:(NSNotification *)n { _goingFull = false; [_view fit]; [self applyRefresh]; } // variable refresh only works full screen
// on the way in counts as in: a first frame arriving mid-animation must not put a variable refresh screen on a fixed mode
- (void)windowWillEnterFullScreen:(NSNotification *)n { _goingFull = true; [self applyRefresh]; }
- (void)windowDidFailToEnterFullScreen:(NSWindow *)w {
    _goingFull = false;
    [self applyRefresh];
    // happens when another full screen app was just closed and its space is still going away. once more, a bit later
    static bool again;
    if (again) return;
    again = true;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (!(w.styleMask & NSWindowStyleMaskFullScreen)) { self->_goingFull = true; [w toggleFullScreen:nil]; }
    });
}
- (void)windowWillExitFullScreen:(NSNotification *)n { _goingFull = false; }

// automated test: capture our own window the way other apps would (screencapturekit)

- (void)captureTest {
    logLine("window: id %ld title \"%s\" sharing %ld level %ld fullscreen %d", (long)_win.windowNumber, _win.title.UTF8String, (long)_win.sharingType,
            (long)_win.level, (_win.styleMask & NSWindowStyleMaskFullScreen) != 0);
    if (@available(macOS 14.4, *)) {
        CGWindowID wid = (CGWindowID)_win.windowNumber;
        NSString *path = ns(gArgs.captureTest);
        CGFloat scale = _win.backingScaleFactor;
        NSSize sz = _win.frame.size;
        [SCShareableContent getCurrentProcessShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *e) {
            SCWindow *mine = nil;
            for (SCWindow *w in c.windows) if (w.windowID == wid) mine = w;
            if (!mine) { logLine("capture test: window not offered (%s)", e.localizedDescription.UTF8String ?: "no error"); return; }
            SCContentFilter *f = [[SCContentFilter alloc] initWithDesktopIndependentWindow:mine];
            SCStreamConfiguration *cfg = [SCStreamConfiguration new];
            cfg.width = (size_t)(sz.width * scale);
            cfg.height = (size_t)(sz.height * scale);
            cfg.showsCursor = NO;
            [SCScreenshotManager captureImageWithFilter:f configuration:cfg completionHandler:^(CGImageRef img, NSError *err) {
                if (!img) { logLine("capture test failed: %s", err.localizedDescription.UTF8String ?: "?"); return; }
                // mean brightness of the middle, so the log says whether the picture itself came through
                size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
                CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                std::vector<uint8_t> px(w * h * 4);
                CGContextRef ctx = CGBitmapContextCreate(px.data(), w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedLast);
                CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), img);
                double sum = 0; long n = 0;
                for (size_t y = h / 4; y < h * 3 / 4; y += 4) for (size_t x = w / 4; x < w * 3 / 4; x += 4) { uint8_t *p = &px[(y * w + x) * 4]; sum += (p[0] + p[1] + p[2]) / 3.0; n++; }
                CGContextRelease(ctx); CGColorSpaceRelease(cs);
                CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], CFSTR("public.png"), 1, NULL);
                if (dst) { CGImageDestinationAddImage(dst, img, NULL); CGImageDestinationFinalize(dst); CFRelease(dst); }
                logLine("capture test: %zux%zu, mean level in the middle %.1f of 255, saved %s", w, h, n ? sum / n : 0, path.UTF8String);
            }];
        }];
    } else logLine("capture test needs macOS 14.4");
}

@end


// what --list-devices and the debug report print. names scrubbed, ids cut to what may be shown plus a short hash to
// tell two alike apart (debugreport.mm). raw (--list-devices --ids): the ids as they are, for --source
static std::string deviceText(bool raw) {
    std::vector<std::string> hints;
    std::string t;
    auto add = [&](const char *fmt, auto... a) { char b[1024]; snprintf(b, sizeof b, fmt, a...); t += b; };
    std::vector<std::string> names; // device names inside a reason line get their own rule
    for (auto &c : listAVFAudioInputs()) names.push_back(c.name);
    for (AVCaptureDevice *d in [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeExternal, AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeContinuityCamera] mediaType:AVMediaTypeVideo position:AVCaptureDevicePositionUnspecified].devices)
        names.push_back(d.localizedName.UTF8String ?: "");
    auto idText = [&](const std::string &id) { std::string k = debugreport::shortId(id); return raw ? id : (k.empty() ? "" : k + " ") + debugreport::idHash(id); };
    for (auto &s : listSources(&hints)) {
        add("  %s  [%s]  %s, %s:", (raw ? s.name : debugreport::scrubName(s.name)).c_str(), idText(s.id).c_str(), s.kind.c_str(), s.formatLabel.c_str());
        for (auto &c : s.formats) add(" %s%s", c.name.c_str(), c.id == s.defaultFormat ? "*" : "");
        t += "\n";
        if (s.pickAudio) { // what audio input > automatic takes for it, and how it was found
            std::string an, how;
            if (autoAVFAudio(s.id, an, how)) add("    audio on automatic: %s (%s)\n", (raw ? an : debugreport::scrubName(an)).c_str(), how.c_str());
            else add("    audio on automatic: none, %s\n", (raw ? how : debugreport::scrubKnown(how, names)).c_str());
        }
        auto rows = listAVFLayouts(s.id); // every layout the device reports per size and rate
        if (!rows.empty()) t += "    layouts by size and rate (* what the format opens, + offered as compressed):\n";
        for (auto &r : rows) t += "      " + r + "\n";
    }
    for (auto &h : hints) add("note: %s\n", (raw ? h : debugreport::scrub(h)).c_str());
    t += "avfoundation audio inputs:\n";
    for (auto &c : listAVFAudioFacts())
        add("  %s  [%s]  %s%s%s\n", (raw ? c.name : debugreport::scrubName(c.name)).c_str(), (raw ? c.id : debugreport::idHash(c.id)).c_str(), c.transport.c_str(),
            c.usb.empty() ? "" : c.transport == "usb" ? " " : ", usb ", c.usb.c_str());
    t += "audio outputs:\n";
    for (auto &o : audio::outputs())
        add("  %s  [%s]  %s, %d ch, %.0f Hz%s%s\n", (raw ? o.name : debugreport::scrubName(o.name)).c_str(), (raw ? o.uid : debugreport::idHash(o.uid)).c_str(), o.transport.c_str(),
            o.channels, o.rate, o.isDefault ? ", the default" : "", !gSet.audioOut.empty() && o.uid == gSet.audioOut ? ", chosen" : "");
    add("frame generation: %s\n", framegen::available() ? "available" : "not available");
    return t;
}

static void listDevices() { printf("%s", deviceText(gArgs.ids).c_str()); }

// the debug report: plain text to paste into a message. app: the running one, nil from the command line
static std::string reportText(AppDelegate *app) {
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"yyyy-MM-dd HH:mm";
    std::string t = "meyra debug report, " + std::string([df stringFromDate:NSDate.date].UTF8String) + "\n";
    auto section = [&](const char *title, const std::string &body) { t += "\n" + std::string(title) + "\n" + body + (body.empty() || body.back() == '\n' ? "" : "\n"); };
    section("machine", debugreport::machine());
    section("displays", debugreport::displays(app ? [app reportScreen] : nil));
    section("access", debugreport::access(!app));
    if (app) [app reportLive:section];
    else section("running", "  (from the command line: no source running, no window)");
    section("devices", deviceText(false));
    section("changed settings", debugreport::settings());
    return utf8Valid(t); // foundation takes it whole: a bad byte anywhere would make the copy empty
}

// --gamemode-test [on|off|-] [KEPT]: the launch step, then the menu's switch, on this bundle. KEPT: a saved signed
// plist to put back first, instead of the usual one. prints and exits, no window
static int gameModeTest(const std::string &set, const char *kept) {
    NSURL *app = appURL();
    if (kept) printf("restore from %s: %d\n", kept, update::restoreSignedPlist(app, [NSURL fileURLWithPath:@(kept)]));
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    auto show = [&](const char *when) {
        printf("%s: flag %d, on %d, verifies %d, gameMode %s, gameModeOff %s\n", when, update::gameModeOff(app), gameModeOn(), update::verifies(app),
               [[d objectForKey:@"gameMode"] description].UTF8String ?: "-", [[d objectForKey:@"gameModeOff"] description].UTF8String ?: "-");
    };
    show("before");
    gameModeAtLaunch();
    show("launch");
    if (set == "on" || set == "off") {
        printf("switch %s: %s\n", set.c_str(), setGameMode(set == "on") ? "ok" : "failed");
        show("after");
    }
    printf("message: %s\n", permissionText("Meyra is not allowed to use capture devices. Turn it on in System Settings > Privacy & Security > Camera.").UTF8String);
    return 0;
}

// --self-test: the I and M cycles reach every choice, and the debug report's name rules hold. prints, exits 1 on a failure
static int selfTest() {
    int bad = 0;
    auto check = [&](const char *what, bool ok) { printf("%s %s\n", ok ? "ok  " : "FAIL", what); bad += !ok; };
    auto walk = [](auto next, int from, int n) { std::vector<int> v = {from}; for (int i = 0; i < n; i++) v.push_back(next(v.back())); return v; };
    check("I: apple's, 480, 720, block matching, metalfx, apple's", walk([](int g) { return nextGenModel(g, false, true); }, 0, 5) == std::vector<int>({0, 1, 2, 3, 4, 0}));
    check("I without the files: apple's, second, block matching, metalfx, apple's", walk([](int g) { return nextGenModel(g, true, true); }, 0, 4) == std::vector<int>({0, 1, 3, 4, 0}));
    check("I without metalfx: apple's, 480, 720, block matching, apple's", walk([](int g) { return nextGenModel(g, false, false); }, 0, 4) == std::vector<int>({0, 1, 2, 3, 0}));
    check("I without the files from 720: block matching", nextGenModel(2, true, true) == 3);
    check("T: full, 864, 768, 720, full; with metalfx full, 720, full, and from 864 to 720", walk([](int s) { return nextGenSmall(s, false); }, 0, 4) == std::vector<int>({0, 3, 2, 1, 0})
          && walk([](int s) { return nextGenSmall(s, true); }, 0, 2) == std::vector<int>({0, 1, 0}) && nextGenSmall(3, true) == 1);
    check("M: plain, metalfx, apple sr, fsr 1, sgsr 1, hashed, plain", walk([](int u) { return nextUpscale(u, true); }, 0, 6) == std::vector<int>({0, 1, 2, 3, 4, 5, 0}));
    check("M without apple sr: plain, metalfx, fsr 1, sgsr 1, hashed, plain", walk([](int u) { return nextUpscale(u, false); }, 0, 5) == std::vector<int>({0, 1, 3, 4, 5, 0}));
    check("option + T: 1080p, apple's, no picture yet: can go on", !detailKeyWhy(false, true, "", true, 0, 1920, 1080) && !detailKeyWhy(false, true, "", true, 0, 0, 0));
    check("option + T: 4k, 720p, second generator, old macos, passthrough: says why",
          !strcmp(detailKeyWhy(false, true, "", true, 0, 3840, 2160), "1080p sources only") && !strcmp(detailKeyWhy(false, true, "", true, 0, 1280, 720), "1080p sources only")
          && !strcmp(detailKeyWhy(false, true, "", true, 1, 1920, 1080), "apple's generator only (I chooses it)") && !strcmp(detailKeyWhy(false, false, "needs macos 26", false, 0, 1920, 1080), "needs macos 26")
          && !strcmp(detailKeyWhy(true, true, "", true, 0, 1920, 1080), "does nothing while plain passthrough is on"));
    check("option + T on: idle note for frame generation off, then noise filter, else none",
          !strcmp(detailKeyIdle(true, false), ", idle: frame generation off (G)") && !strcmp(detailKeyIdle(true, true), ", idle: noise filter on") && !*detailKeyIdle(false, true));
    cadence::Assumed30 alternating;
    bool follows = true;
    for (int i = 0; i < 120; ++i) {
        follows &= alternating.next(i / 60.0, 1.0 / 60) == (i % 2 != 0);
    }
    check("assume 30 fps: alternates at 60 hz and restarts after a timestamp gap",
          follows && !alternating.next(2.2, 1.0 / 60) && alternating.next(2.2 + 1.0 / 60, 1.0 / 60)
          && !alternating.next(0, 1.0 / 60));
    { // a card that stamps both copies of a repeat alike: still every other one (as given: every frame new)
        cadence::Assumed30 a, b; int ra = 0, rb = 0;
        for (int i = 0; i < 120; i++) { double t = i / 2 * (2 / 60.0); ra += a.next(cadence::assume30Time(t, a.last, 1 / 60.0), 1 / 60.0); rb += b.next(t, 1 / 60.0); }
        char w[160];
        snprintf(w, sizeof w, "assume 30 fps: both copies of a repeat stamped alike: %d of 120 taken for repeats (as given %d)", ra, rb);
        check(w, ra == 60 && rb == 0);
    }
    check("assume 30 fps: opt-in, 59.94/60 hz only, frame generation on and output rate off",
          !cadence::assume30Active(false, 1.0 / 60, true, 0)
          && cadence::assume30Active(true, 1.0 / 59.94, true, 0)
          && !cadence::assume30Active(true, 1.0 / 30, true, 0)
          && !cadence::assume30Active(true, 1.0 / 60, false, 0)
          && !cadence::assume30Active(true, 1.0 / 60, true, 2));
    { // assume 30 fps, the phase from the steps (cadence::phase30). a cadence: per tick the game frame shown and whether the
      // picture moves; a repeat's step 0.6 levels (a card that changes it a little), a new moving frame's 8.7, a cut's 40,
      // a still one's 0.4. wrong: ticks called otherwise than the truth (the second and later copies are repeats), from
      // tick `from` on; lost: game frames none of whose copies is called new (never shown). a tick may be missing (a
      // capture drop): its timestamp is skipped. fix false: the contributor's alternation alone
        struct Cad { std::vector<int> frame, mode, tick; };
        auto add = [](Cad &c, std::initializer_list<int> runs, int m, bool skipFirst = false) { // run lengths of one game frame each
            int id = c.frame.empty() ? 0 : c.frame.back() + 1, t = c.tick.empty() ? 0 : c.tick.back() + 1;
            for (int n : runs) { for (int k = 0; k < n; k++) { if (skipFirst && !k) { t++; continue; } c.frame.push_back(id); c.mode.push_back(m); c.tick.push_back(t++); } id++; }
        };
        auto pairs = [&](Cad &c, int n, int m) { for (int i = 0; i < n; i++) add(c, {2}, m); };
        auto run = [](const Cad &c, int from, bool fix, int *turns, int *lost) {
            cadence::Assumed30 a; float prev = -1; int w = 0; *turns = 0;
            std::vector<int> shown(c.frame.empty() ? 0 : c.frame.back() + 1, 0);
            for (size_t i = 0; i < c.frame.size(); i++) {
                bool same = i && c.frame[i] == c.frame[i - 1];
                float step = !i ? -1 : same ? 0.6f : c.mode[i] == 2 ? 40.0f : c.mode[i] == 0 ? 0.4f : 8.7f;
                bool r = a.next(c.tick[i] / 60.0, 1.0 / 60);
                if (fix) { bool f = cadence::phase30(r, step, prev); if (f != r) { a.repeat = r = f; (*turns)++; } }
                prev = step;
                if ((int)i >= from && r != same) w++;
                if (!r) shown[c.frame[i]]++;
            }
            *lost = 0;
            for (size_t k = 1; k < shown.size(); k++) *lost += !shown[k]; // the first frame always goes up
            return w;
        };
        int t, l, tu, lu;
        Cad c;
        pairs(c, 30, 1);
        bool inPhase = !run(c, 0, true, &t, &l) && !t && !l;
        // out of phase at the start (the first frame is a repeat's second copy): right from the first new picture on
        c = Cad(); add(c, {1}, 1); pairs(c, 30, 1);
        int startFix = run(c, 3, true, &t, &l), startOld = run(c, 3, false, &tu, &lu);
        bool startLost = !l;
        // a dropped game frame (three copies) in the middle: right again from the next game frame
        c = Cad(); pairs(c, 15, 1); add(c, {3}, 1); pairs(c, 15, 1);
        int dropFix = run(c, 34, true, &t, &l), dropOld = run(c, 34, false, &tu, &lu);
        bool dropLost = !l;
        // out of phase at the start, then a still stretch: the phase found before it is kept through it; and a cut
        c = Cad(); add(c, {1}, 1); pairs(c, 5, 1); pairs(c, 20, 0); pairs(c, 5, 1);
        int stillFix = run(c, 3, true, &t, &l), stillTurns = t, stillOld = run(c, 3, false, &tu, &lu);
        c = Cad(); add(c, {1}, 1); pairs(c, 10, 1); add(c, {2}, 2); pairs(c, 10, 1);
        int cutFix = run(c, 3, true, &t, &l), cutTurns = t, cutOld = run(c, 3, false, &tu, &lu);
        // every game frame gets a copy called new: a frame shown once, a 3 then a 1, a capture drop of a new frame's tick
        int lostSingle, lost31, lostCap, w1, w2, w3;
        c = Cad(); pairs(c, 15, 1); add(c, {1}, 1); pairs(c, 15, 1); w1 = run(c, 0, true, &t, &lostSingle);
        c = Cad(); pairs(c, 15, 1); add(c, {3, 1}, 1); pairs(c, 15, 1); w2 = run(c, 0, true, &t, &lost31);
        c = Cad(); pairs(c, 15, 1); add(c, {2}, 1, true); pairs(c, 15, 1); w3 = run(c, 0, true, &t, &lostCap);
        char w[300];
        snprintf(w, sizeof w, "assume 30 fps, the phase from the steps: wrong calls with the fix / without: out of phase at the start %d / %d, after a dropped frame %d / %d",
                 startFix, startOld, dropFix, dropOld);
        check(w, inPhase && !startFix && startOld > 20 && startLost && !dropFix && dropOld > 20 && dropLost);
        snprintf(w, sizeof w, "assume 30 fps, the phase from the steps: kept through a still stretch (%d wrong, %d turns; without the fix %d) and a cut (%d wrong, %d turns; without %d)",
                 stillFix, stillTurns, stillOld, cutFix, cutTurns, cutOld);
        check(w, !stillFix && stillTurns == 1 && stillOld > 20 && !cutFix && cutTurns == 1 && cutOld > 20);
        snprintf(w, sizeof w, "assume 30 fps: every game frame has a copy called new: a frame shown once (%d lost, %d wrong calls), a 3 then a 1 (%d, %d), a capture drop (%d, %d)",
                 lostSingle, w1, lost31, w2, lostCap, w3);
        check(w, !lostSingle && !lost31 && !lostCap);
    }
    { // guess ahead (guess.h): what goes up per tick and between ticks, a dropped game frame, a cut, the gates, the brake
        // a tick: 'N' a new real frame (calm), 'C' one across a cut, 'R' a repeat. per: refreshes a tick. made: the guesses
        // are out in time. out: N up with guesses asked, n without, g a guess on a tick, t one between ticks, - one of
        // those not made (what is up stays), a the real frame again. steps: of the guesses shown
        auto run = [](const char *ticks, int per, bool made, std::string &out, std::vector<float> &steps, bool keep = false) {
            guess::State st;
            int since = 0;
            out.clear(); steps.clear();
            for (const char *t = ticks; *t; t++) {
                if (*t == 'R') {
                    int k = guess::repeatStep(st, ++since);
                    float f = k >= 0 ? st.f[k] : 0;
                    int act = guess::onRepeat(st, since, made && k >= 0, keep);
                    out += act & guess::kShowGuess ? "g" : act & guess::kShowAgain ? "a" : ".";
                    if (act & guess::kShowGuess) steps.push_back(f);
                } else {
                    out += guess::onNew(st, since + 1, per, *t != 'C', false, t != ticks) & guess::kAsk ? "N" : "n";
                    since = 0;
                }
                for (double k; (k = guess::nextTimed(st)) > 0 && k < since + 1;) { // the ones before the next tick
                    float f = st.f[st.at];
                    if (guess::onTimed(st, made) & guess::kShowGuess) { out += "t"; steps.push_back(f); } else out += "-";
                }
            }
        };
        std::string o; std::vector<float> f;
        using V = std::vector<float>;
        run("NNNN", 2, true, o, f);
        check("guess ahead: 60 in 120, each real frame up on its own tick, half a tick later a guess half a step past it", o == "nNtNtNt" && f == V({0.5f, 0.5f, 0.5f}));
        run("NNNRNN", 2, true, o, f);
        check("guess ahead: 60 in 120, a dropped game frame shows the real frame again, the next guess steps a quarter of its pair", o == "nNtNtaNtNt" && f == V({0.5f, 0.5f, 0.25f, 0.5f}));
        run("NNN", 2, false, o, f);
        check("guess ahead: 60 in 120, a guess not made in time leaves the real frame up", o == "nN-N-");
        run("NRNRNR", 2, true, o, f);
        check("guess ahead: 30 in 120, a guess on every refresh between two real frames, a quarter, a half, three quarters", o == "naNtgtNtgt" && f == V({0.25f, 0.5f, 0.75f, 0.25f, 0.5f, 0.75f}));
        run("NRNRNRNR", 1, true, o, f);
        check("guess ahead: 30 in 60, each real frame up on its own tick, its guess on the tick after, before the next real one (none before a pair)", o == "naNgNgNg" && f == V({0.5f, 0.5f, 0.5f}));
        run("NRNRNR", 1, false, o, f);
        bool late = o == "naNaNa";
        run("NRNRRNRNRRNR", 1, true, o, f);
        check("guess ahead: 30 in 60, a frame that comes a tick late counts as any other, half a step after it too", o == "naNgaNgNgaNg" && f == V({0.5f, 0.5f, 0.5f, 0.5f}));
        run("NNNRRN", 2, true, o, f);
        check("guess ahead: 60 in 120, a gap of 3 ticks counts as 3", f.size() == 3 && f == V({0.5f, 0.5f, 1 / 6.0f}));
        run("NRRNRRNRRNRRNRR", 1, true, o, f);
        check("guess ahead: 20 fps, the third 3 ticks in a row count as 3, a third of the pair", f.size() == 4 && f == V({0.5f, 0.5f, 1 / 3.0f, 1 / 3.0f}));
        run("NRNRRRNRNR", 1, true, o, f);
        check("guess ahead: 30 in 60, a dropped game frame shows the real frame again, the next guess steps a quarter of its pair", o == "naNgaaNgNg" && f == V({0.5f, 0.25f, 0.5f}));
        check("guess ahead: 30 in 60, a guess not made in time leaves the real frame up", late);
        run("NNNRNNRRRN", 2, true, o, f, true);
        bool kept = o == "nNtNt.NtNt.aaNt";
        run("NRNRRRNRRRRR", 1, true, o, f, true);
        check("guess ahead: with the guess kept, a dropped frame leaves the last guess up for one more game frame, then the real frame (60 in 120, 30 in 60)", kept && o == "naNg..Ng..aa");
        run("NRNRCRNRNR", 1, true, o, f);
        bool cut60 = o == "naNgnaNgNg";
        run("NNCNN", 2, true, o, f);
        check("guess ahead: across a cut no guess, the real frame stays", cut60 && o == "nNtnNtNt");
        run("NNNNNRNRRRRRNR", 1, true, o, f);
        check("guess ahead: 60 fps content on a 60 hz screen and a gap of 6 ticks ask nothing", o == "nnnnnaNgaaaana");
        { // a guess is up, the tick's one is late: no step back to the real frame
            guess::State s;
            guess::onNew(s, 2, 2, true, false, true);
            guess::onTimed(s, true);
            check("guess ahead: 30 in 120, a late guess after one that went up leaves that one up", guess::onRepeat(s, 1, false) == 0 && guess::nextTimed(s) == 1.5);
        }
        const double t60 = 1001.0 / 60000;
        check("guess ahead: refreshes a tick: 60 hz in 120, 240, 60 and a 30 hz signal in 60", guess::refreshesOf(t60, 1 / 120.0) == 2 && guess::refreshesOf(t60, 1 / 240.0) == 4 && guess::refreshesOf(t60, 1 / 60.0) == 1 && guess::refreshesOf(2 * t60, 1 / 60.0) == 2);
        check("guess ahead: 60 hz in 100, 144 and 75 hz and a screen not known yet: nothing between ticks", guess::refreshesOf(t60, 1 / 100.0) == 1 && guess::refreshesOf(t60, 1 / 144.0) == 1 && guess::refreshesOf(t60, 1 / 75.0) == 1 && guess::refreshesOf(t60, 0) == 1);
        guess::State th, nr;
        check("guess ahead: too much motion asks nothing and says why, 60 fps with nowhere to put a guess too", guess::onNew(th, 2, 1, true, true, true) == guess::kShowReal && th.why == guess::kThrough
              && guess::onNew(nr, 1, 1, true, false, true) == guess::kShowReal && nr.why == guess::kNoRoom);
        using G = guess::Gate;
        check("guess ahead: the gates in order: off, frame generation, passthrough, the output rate, in turns, block matching, the generator running",
              guess::gate(G{false, true, false, false, false, true, true}) == guess::kOff && guess::gate(G{true, false, true, true, true, false, false}) == guess::kGenOff
              && guess::gate(G{true, true, true, true, true, false, false}) == guess::kPassthrough && guess::gate(G{true, true, false, true, true, false, false}) == guess::kRate
              && guess::gate(G{true, true, false, false, true, false, false}) == guess::kInTurns && guess::gate(G{true, true, false, false, false, false, true}) == guess::kNotBlocks
              && guess::gate(G{true, true, false, false, false, true, false}) == guess::kNotRunning && guess::gate(G{true, true, false, false, false, true, true}) == guess::kActs);
        bool words = true;
        for (int w = guess::kActs; w <= guess::kThrough; w++) words &= strlen(guess::words(w)) > 0 && strlen(guess::words(w)) <= 50 && (w <= guess::kOff || !strncmp(guess::words(w), "idle: ", 6));
        check("guess ahead: every reason has its words, idle ones start \"idle: \" and fit the overlay's value column", words);
        check("guess ahead: off unless chosen, holes blended, the guess kept through a late frame, motion as found, the whole step, brake and the other sub-switches off, and not a saved setting", !gSet.genAhead && gSet.aheadField == 0 && gSet.aheadStep == 100 && gSet.aheadBrake == 0 && gSet.aheadHoles == 2 && gSet.aheadKeep && !gSet.aheadAccel && !gSet.aheadTurn
              && ![presetKeys() containsObject:@"genAhead"] && !settingsValue("genAhead") && !settingsValue("aheadField") && !settingsValue("aheadStep"));
        { // the motion and the strength picks
            const int f0 = renderer::aheadHow(); gSet.aheadField = 1; const int f1 = renderer::aheadHow(); gSet.aheadField = 2; const int f2 = renderer::aheadHow(); gSet.aheadField = 0;
            check("guess ahead: motion smoothed and smoothed where sure each set their own bit of a guess and nothing else, as found none", !(f0 & (blocks::kBend | blocks::kBendSure)) && f1 == (f0 | blocks::kBend) && f2 == (f0 | blocks::kBendSure));
            check("guess ahead: 100, 85 and 70 % of the step, any other number is the nearest of them, 100 exactly the step", guess::partOf(100) == 1.0f && fabsf(guess::partOf(85) - 0.85f) < 1e-6f && fabsf(guess::partOf(70) - 0.7f) < 1e-6f
                  && guess::stepPick(0) == 70 && guess::stepPick(75) == 70 && guess::stepPick(80) == 85 && guess::stepPick(90) == 85 && guess::stepPick(95) == 100 && guess::stepPick(1000) == 100);
            const float whole = framegen::aheadStepOf(1.5f, 1), braked = framegen::aheadStepOf(1.5f, 0.5f); gSet.aheadStep = 70; const float less = framegen::aheadStepOf(1.5f, 1), both = framegen::aheadStepOf(1.5f, 0.5f); gSet.aheadStep = 100;
            check("guess ahead: a guess is made at its step times the strength pick, on top of the brake", whole == 0.5f && braked == 0.25f && fabsf(less - 0.35f) < 1e-6f && fabsf(both - 0.175f) < 1e-6f);
            check("guess ahead: with the net on real frames only a line says so when the two come together, not with an output rate, no net or the net on both", guess::netSplit(true, false, true, true) && !guess::netSplit(false, false, true, true)
                  && !guess::netSplit(true, true, true, true) && !guess::netSplit(true, false, false, true) && !guess::netSplit(true, false, true, false) && aheadNetLine(false, true) && !aheadNetLine(true, true) && !aheadNetLine(false, false) && !aheadNetLine(true, false));
        }
        { // one click: whoever is picked block matching guesses, the pick stays; what is for frames in between is left out
            const bool fg = gSet.frameGen, pt = gSet.passthrough, sf = gSet.genSmallFast, ol = gSet.genOutline;
            const int gm = gSet.genModel, rt = gSet.rate;
            gSet.frameGen = true; gSet.passthrough = false; gSet.rate = 0; blocks::retry();
            bool over = true, back = true, kept = true;
            for (int m : {0, 1, 2, 3, 4}) {
                gSet.genModel = m; int before = framegen::model();
                gSet.genAhead = true; over &= framegen::model() == 3 && framegen::picked() == before; kept &= gSet.genModel == m;
                gSet.genAhead = false; back &= framegen::model() == before;
            }
            check("guess ahead: block matching makes the guesses whatever generator is picked, the pick stays and is back with it off", over && back && kept);
            check("guess ahead: with an output rate, super resolution in turns or block matching refused the pick makes the frames", guess::generator(true, true, false, false, 0) == 0 && guess::generator(true, false, true, false, 1) == 1
                  && guess::generator(true, false, false, true, 4) == 4 && guess::generator(false, false, false, false, 2) == 2 && guess::generator(true, false, false, false, 2) == 3);
            gSet.genSmallFast = gSet.genOutline = false; const int none = renderer::aheadHow();
            gSet.genSmallFast = gSet.genOutline = true;
            check("guess ahead: find small fast things and keep the followed character whole are not applied to a guess", renderer::aheadHow() == none && !(none & (blocks::kSmall | blocks::kStill | blocks::kBand | blocks::kBorder))
                  && (none & blocks::kAhead) && gSet.genSmallFast && gSet.genOutline);
            gSet.frameGen = fg; gSet.passthrough = pt; gSet.genSmallFast = sf; gSet.genOutline = ol; gSet.genModel = gm; gSet.rate = rt;
            check("guess ahead: ticked next to an output rate, or an output rate picked next to it, a line says it is idle and why; nothing else says it", [aheadRateLine(@"genahead", false, true) containsString:@"idle: an output rate is on"]
                  && [aheadRateLine(@"rate", false, true) containsString:@"idle now: the output rate decides"] && aheadRateLine(@"rate", true, true) && aheadRateLine(@"preset", false, true) && aheadRateLine(@"framegen", false, true)
                  && !aheadRateLine(@"hudlock", true, true) && !aheadRateLine(@"genahead", false, false) && !aheadRateLine(@"rate", true, false));
        }
        auto inReport = [] { return debugreport::settings().find("genAhead = on (this session only): motion as found, 100 % of the step, brake off, holes blended, keep the guess on") != std::string::npos; };
        bool quiet = !inReport();
        gSet.genAhead = true;
        check("guess ahead: the debug report says it is on, and with which picks", quiet && inReport());
        gSet.genAhead = false;
        // the brake: the gain of the second of two pairs. mode 0 off, 1 soft, 2 strong
        auto brake = [](double x0, double y0, double x1, double y1, int mode, double span0 = 1, double span1 = 1, bool cut = false) {
            guess::Brake b;
            b.gain(x0, y0, span0, mode);
            if (cut) b.clear();
            return b.gain(x1, y1, span1, mode);
        };
        auto is = [](float a, float b) { return fabsf(a - b) < 1e-5f; };
        check("guess ahead, brake: a camera at half its speed: half the step soft, a quarter strong, all of it off", is(brake(12, 0, 6, 0, 1), 0.5f) && is(brake(12, 0, 6, 0, 2), 0.25f) && is(brake(12, 0, 6, 0, 0), 1));
        check("guess ahead, brake: steady or faster is never braked nor lengthened", is(brake(0, -8, 0, -8, 2), 1) && is(brake(8, 0, 20, 0, 2), 1) && is(brake(8, 0, 20, 0, 1), 1));
        check("guess ahead, brake: the other way round or square to it: no step", brake(10, 4, -10, -4, 1) == 0 && brake(10, 4, -1, 0, 2) == 0 && brake(10, 0, 0, 10, 2) == 0);
        check("guess ahead, brake: a last pair under 1.5 px has no direction: not braked", is(brake(1.4, 0, -6, 0, 2), 1) && is(brake(1.0, 1.0, 0, 0, 2), 1) && brake(1.6, 0, -6, 0, 2) == 0);
        check("guess ahead, brake: a cut clears it", is(brake(12, 0, 6, 0, 2, 1, 1, true), 1) && is(brake(12, 0, -12, 0, 2, 1, 1, true), 1));
        { // the pair a tick late moves as far as the others: by its length as the rule has it no brake, by the clock 0.44
            guess::State s; int a = guess::lenOf(s, 2), b = guess::lenOf(s, 3), c = guess::lenOf(s, 2);
            check("guess ahead, brake: a frame a tick late is not taken for a slower camera", is(brake(12, 0, 12, 0, 2, a, b), 1) && is(brake(12, 0, 12, 0, 2, b, c), 1) && is(brake(12, 0, 12, 0, 2, 2, 3), 4 / 9.0f));
        }
        check("guess ahead, brake: a pair twice as long (a dropped frame) at the same speed is not braked, nor the one after it", is(brake(6, 0, 12, 0, 2, 1, 2), 1) && is(brake(12, 0, 6, 0, 2, 2, 1), 1));
    }
    { // repeatAlt: the rhythm of the steps between frames (cadence::AltLock)
        auto run = [](std::initializer_list<float> pat, int n, int *repeats, int *firstAt) {
            cadence::AltLock a;
            std::vector<float> p(pat);
            *repeats = 0; *firstAt = -1;
            for (int i = 0; i < n; i++) if (a.next(p[i % p.size()])) { if (*firstAt < 0) *firstAt = i; (*repeats)++; }
            return a.locked;
        };
        int r, f;
        bool lk = run({8.7f, 0.6f}, 120, &r, &f); // a 30 fps pan through a card that changes its repeats a little
        bool ok = lk && r >= 55 && f <= cadence::kAltLock;
        int r60, f60, rs, fs, rm, fm, rq, fq;
        bool n60 = !run({5.0f}, 120, &r60, &f60), ns = !run({9.0f, 7.0f}, 120, &rs, &fs), nm = !run({8.0f, 3.0f}, 120, &rm, &fm), nq = !run({0.3f}, 120, &rq, &fq);
        check("repeats by rhythm: a 30 fps pan with repeats 0.6 levels off locks within 8 frames and calls every other frame a repeat", ok);
        check("repeats by rhythm: no lock on uniform 60 fps steps, a strobe (9 / 7), 8 / 3 (the small step not small) or a still picture",
              n60 && ns && nm && nq && !r60 && !rs && !rm && !rq);
        cadence::AltLock a; // locked, then the repeat slot moves like a new picture (a dropped game frame): new at once, then taken again
        for (int i = 0; i < 20; i++) a.next(i % 2 ? 0.6f : 8.7f);
        bool was = a.locked;
        if (!a.phase) a.next(8.7f); // a new picture first: the next step is the repeat slot
        bool rep = a.next(8.7f), out = !a.locked;
        int back = -1;
        for (int i = 0; i < 20 && back < 0; i++) if (a.next(i % 2 ? 8.7f : 0.6f)) back = i;
        check("repeats by rhythm: a repeat slot that moves ends the lock, that frame is new, the rhythm is taken again within 9 frames", was && out && !rep && back >= 0 && back <= cadence::kAltLock + 1);
        // pictures through sigStep: a 60 fps game drifting 0.25 px a frame with a block that moves every second frame
        // (half-rate animation) has small and large steps in turn, but the small ones move edges: no lock. the same
        // block at 30 fps, its repeats with card noise (+-2 levels per 8x8 block, as at 1080p): locks
        auto pic = [](cadence::Sig &o, double pan, int blockX, int noiseSeed) {
            o.w = cadence::kSigW; o.h = cadence::kSigH;
            uint32_t r = noiseSeed * 2654435761u;
            for (int y = 0; y < o.h; y++) for (int x = 0; x < o.w; x++) {
                double u = x + pan; int i = (int)u; double f = u - i;
                auto tex = [y](int x) { return 90.0 + ((x / 37 + y / 23) % 2 ? 50 : 0); };
                double v = tex(i) * (1 - f) + tex(i + 1) * f;
                if (x >= blockX && x < blockX + 60 && y >= 100 && y < 160) v = (x - blockX) / 6 % 2 ? 230 : 20;
                if (noiseSeed) { uint32_t h = (r ^ ((y / 4) * 977u + (x / 4) * 131u)) * 2246822519u; v += (int)(h >> 29) % 5 - 2; }
                o.b[y * o.w + x] = (uint8_t)std::min(255.0, std::max(0.0, std::round(v)));
            }
        };
        int blockedN = 0; // the log's "the guard alone kept the rhythm from being taken"
        auto lockOn = [&](bool sixty) {
            cadence::AltLock al; cadence::Sig cur, prev; int reps = 0;
            for (int g = 0; g < 40; g++) {
                if (sixty) pic(cur, g * 0.25, 40 + g / 2 * 8, 0);
                else pic(cur, g / 2 * 2.0, 40 + g / 2 * 8, g % 2 ? g : 0); // the second copy of each game frame with noise
                if (g) { float over; float st = cadence::sigStep(cur, prev, &over); reps += al.next(st, over); if (sixty) blockedN += al.blocked; }
                prev = cur;
            }
            return reps;
        };
        int r60h = lockOn(true), r30n = lockOn(false);
        char w[200];
        snprintf(w, sizeof w, "repeats by rhythm: no lock on a 60 fps drift with half-rate animation (%d repeats; 16 without the guard; the guard reported %d times), a lock at 30 fps with noisy repeats (%d)", r60h, blockedN, r30n);
        check(w, !r60h && blockedN > 0 && r30n >= 12);
        // the guard must not make a rhythm of its own: a 60 fps drift of 0.1 px beside a box that blinks 2 on 2 off,
        // 45x45 +30 (1.6 % of the samples) and 60x60 +20 (2.8 %). a guarded step raised to a large one locked on them
        auto blink = [](int box, int lift) {
            cadence::AltLock al; cadence::Sig cur, prev; int reps = 0;
            for (int g = 0; g < 60; g++) {
                cur.w = cadence::kSigW; cur.h = cadence::kSigH;
                for (int y = 0; y < cur.h; y++) for (int x = 0; x < cur.w; x++) {
                    double u = x + g * 0.1; int i = (int)u; double f = u - i;
                    auto tex = [y](int x) { return 90.0 + ((x / 37 + y / 23) % 2 ? 50 : 0); };
                    double v = tex(i) * (1 - f) + tex(i + 1) * f + (x < box && y < box && (g / 2) % 2 ? lift : 0);
                    cur.b[y * cur.w + x] = (uint8_t)std::min(255.0, std::max(0.0, std::round(v)));
                }
                if (g) { float over; float st = cadence::sigStep(cur, prev, &over); reps += al.next(st, over); }
                prev = cur;
            }
            return reps;
        };
        int b45 = blink(45, 30), b60 = blink(60, 20);
        snprintf(w, sizeof w, "repeats by rhythm: no lock on a 60 fps drift beside a box blinking 2 on 2 off, 1.6 %% (%d repeats) and 2.8 %% of the picture (%d)", b45, b60);
        check(w, !b45 && !b60);
    }
    bad += debugreport::scrubTest();
    { // a line cut inside a character (the log's 2048 bytes, the second generator's 200): the cut goes back to a whole
      // character, and a bad byte that still gets through is replaced, so the report is never nil and never raw
        bool ok = true;
        for (const char *tail : {"ö", "—", "\xF0\x9F\x8E\xAE"}) for (size_t keep = 1; keep < strlen(tail); keep++) {
            std::string full = std::string(20, 'a') + tail;
            char b[64];
            int w = snprintf(b, 21 + keep, "%s", full.c_str()); // cut keep bytes into the character
            if (w >= (int)(21 + keep)) utf8Trim(b);
            ok &= ns(b) != nil && strlen(b) == 20;
        }
        char whole[32];
        snprintf(whole, sizeof whole, "%s", "abc ö — \xF0\x9F\x8E\xAE");
        utf8Trim(whole);
        ok &= !strcmp(whole, "abc ö — \xF0\x9F\x8E\xAE"); // a whole line is left as it is
        std::string cut = std::string("Kopfhörer von Jonas: frame generation \xC3"), bad8 = std::string("x \xE2\x80 y \xF0\x9F z \xC0\xAF \xED\xA0\x80 \xFF");
        for (const std::string &s : {cut, bad8}) {
            std::string a = debugreport::scrub(s), b = debugreport::scrubKnown(s, {"Kopfhörer von Jonas"}), c = debugreport::scrubName(s);
            ok &= ns(a) != nil && ns(b) != nil && ns(c) != nil && a.size() > 3 && b.size() > 3 && a.find("Jonas") == std::string::npos && b.find("Jonas") == std::string::npos && a != s && b != s;
        }
        ok &= utf8Valid(bad8) == "x \xEF\xBF\xBD\xEF\xBF\xBD y \xEF\xBF\xBD\xEF\xBF\xBD z \xEF\xBF\xBD\xEF\xBF\xBD \xEF\xBF\xBD\xEF\xBF\xBD\xEF\xBF\xBD \xEF\xBF\xBD"
              && utf8Valid("abc ö — \xF0\x9F\x8E\xAE") == "abc ö — \xF0\x9F\x8E\xAE" && ns(utf8Valid("report\n  " + cut + "\n")).length > 0;
        check("debug report: a line cut inside a character loses only that character, a bad byte is replaced, scrubbing never hands one back raw, the report text is never empty", ok);
    }
    bad += audiomatch::selfTest();
    bad += audioout::selfTest();
    bad += audio::selfTest(); // capture stalls through the real sound buffer, no unit started
    bad += rtcap::selfTest();  // the pure part; the policy calls themselves are tried in a command-line harness
    bad += phase::selfTest();
    bad += framegen::multiTest();
    check("launch values: 1 yes true on / 0 no false off, a typo or a list (-genEdgeGuard '(1)') keeps the default and does not throw",
          argOn(@"1", false) && argOn(@"ON", false) && argOn(@"true", false) && !argOn(@"0", true) && !argOn(@"no", true) && !argOn(@"Off", true)
          && argOn(nil, true) && !argOn(nil, false) && argOn(@"maybe", true) && !argOn(@"maybe", false) && argOn(@[@1], true) && !argOn(@[@1], false)
          && argOn(@{@"a": @"b"}, true) && argOn(@42, true) && argOn(@1, false) && !argOn(@0, true));
    if (id m = [NSUserDefaults.standardUserDefaults volatileDomainForName:NSArgumentDomain][@"genMulti"]) { settingsLoad(); check("launch argument -genMulti read by the settings load", (bool)gSet.genMulti == [[m description] boolValue]); } // description: a list has no boolValue
    check("short id of a uvc id with its leading zero dropped: avf usb 345f:2131", debugreport::shortId("avf:0x3a9e40c345f2131") == "avf usb 345f:2131");
    check("short id of a full uvc id: avf usb 046d:082d", debugreport::shortId("avf:0x14100000046d082d") == "avf usb 046d:082d");
    check("scrub of a uvc id with its leading zero dropped", debugreport::scrub("id 0x3a9e40c345f2131") == "id usb 345f:2131");
    bad += debugreport::settingsTest();
    { int g = debugreport::bt709MidGrey(); // a note, not a failure: on another macos the colour menu's words would be off, not the code
      printf("note colour: bt.709 mid grey 128 shows as %d on srgb%s\n", g, g >= 119 && g <= 123 ? " (tv curve, gamma 2.4, as on macos 27)" : g < 0 ? " (could not measure)" : " (not macos 27's 121: the colour menu's words may not fit this mac)"); }
    bad += probe::selfTest();
    { mach_timebase_info_data_t tb; mach_timebase_info(&tb); // sck's display times against the clock the renderer's times are on
      double worst = 0;
      for (int i = 0; i < 10000; i++) { double a = nowSec(); double t = probe::ticksToSec(mach_absolute_time(), tb.numer, tb.denom); double b = nowSec(); worst = fmax(worst, fmax(a - t, t - b)); }
      check("probe: mach ticks converted land on CACurrentMediaTime's clock (10000 tries, under 1 us outside)", worst < 1e-6); }
    { NSDictionary *ad = [NSUserDefaults.standardUserDefaults volatileDomainForName:NSArgumentDomain]; // run with -probe: the load takes it
      if (ad[@"probe"]) { settingsLoad(); check("launch argument -probe read by the settings load", (bool)gSet.probe == argOn(ad[@"probe"], false)); } } // the load's rule (probe::flagOn): "on" too
    { NSDictionary *ad = [NSUserDefaults.standardUserDefaults volatileDomainForName:NSArgumentDomain]; // run with -rateCatchUp / -rateYield / -ratePhase: the load takes them
      if (ad[@"rateCatchUp"] || ad[@"rateYield"]) { settingsLoad(); check("launch arguments -rateCatchUp, -rateYield read by the settings load", (bool)gSet.rateCatchUp == [[ad[@"rateCatchUp"] description] boolValue] && (bool)gSet.rateYield == [[ad[@"rateYield"] description] boolValue]); }
      if (ad[@"ratePhase"]) { settingsLoad(); check("launch argument -ratePhase read by the settings load", (bool)gSet.ratePhase == [[ad[@"ratePhase"] description] boolValue]); }
      if (ad[@"audioFollow"]) { settingsLoad(); check("launch argument -audioFollow read by the settings load", (bool)gSet.audioFollow == [[ad[@"audioFollow"] description] boolValue]); }
      if (ad[@"rtCapture"]) { settingsLoad(); check("launch argument -rtCapture read by the settings load", (bool)gSet.rtCapture == [NSUserDefaults.standardUserDefaults boolForKey:@"rtCapture"]); } // as the load reads it: the argument domain comes first
      if (ad[@"chromaCb"] || ad[@"chromaCr"] || ad[@"chromaExact"]) { settingsLoad(); NSUserDefaults *u = NSUserDefaults.standardUserDefaults; // a negative number is a value, not a switch
          printf("note launch arguments: chromaCb %s chromaCr %s chromaExact %s\n", [[ad[@"chromaCb"] description] UTF8String] ?: "-", [[ad[@"chromaCr"] description] UTF8String] ?: "-", [[ad[@"chromaExact"] description] UTF8String] ?: "-");
          bool noPos = !ad[@"chromaCb"] && !ad[@"chromaCr"]; // the position from the argument domain alone, as the load reads it
          check("launch arguments -chromaCb, -chromaCr, -chromaExact read by the settings load", (noPos || (gSet.chromaCb == (float)fmin(2, fmax(-2, [[ad[@"chromaCb"] description] doubleValue]))
                && gSet.chromaCr == (float)fmin(2, fmax(-2, [[ad[@"chromaCr"] description] doubleValue])))) && (bool)gSet.chromaExact == [u boolForKey:@"chromaExact"]); }
      if (ad[@"audioCushion"]) { settingsLoad(); int v = (int)[NSUserDefaults.standardUserDefaults integerForKey:@"audioCushion"]; check("launch argument -audioCushion read by the settings load", gSet.audioCushion == MIN(4, MAX(0, v))); } // integerForKey: a whole number only, as the load
      if ([[ad[@"genModel"] description] intValue] == 4) { settingsLoad(); check("launch argument -genModel 4 kept by the settings load", gSet.genModel == 4); } }
    bad += renderer::chromaSelfTest([NSString stringWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"Shaders" ofType:@"metal"] ?: @"" encoding:NSUTF8StringEncoding error:nil]);
    bad += renderer::siteSelfTest([NSString stringWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"Shaders" ofType:@"metal"] ?: @"" encoding:NSUTF8StringEncoding error:nil]);
    bad += sitemeasure::selfTest();
    { // what a picked position saves
        NSDictionary *was = @{@"avf:one": @"-1 1", @"replay:/clips/a": @"-1 1"};
        check("colour position: a capture device's is saved as two numbers, others kept, the standard as none", [sitesWith(was, "decklink:two", -0.9f, 1)[@"decklink:two"] isEqual:@"-0.9 1"]
              && [sitesWith(was, "decklink:two", -1, 1) count] == 3 && [sitesWith(nil, "avf:one", -1, 1) isEqual:@{@"avf:one": @"-1 1"}] && !sitesWith(was, "avf:one", 0, 0)[@"avf:one"]);
        check("colour position: a replayed clip's is not saved, one saved before goes when picked again", ![sitesWith(nil, "replay:/clips/b", -1, 1) count] && [sitesWith(was, "replay:/clips/a", -1, 1) isEqual:@{@"avf:one": @"-1 1"}]);
    }
    bad += renderer::aheadSelfTest([NSString stringWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"Shaders" ofType:@"metal"] ?: @"" encoding:NSUTF8StringEncoding error:nil]);
    bad += picture::selfTest([NSString stringWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"Shaders" ofType:@"metal"] ?: @"" encoding:NSUTF8StringEncoding error:nil]);
    bad += renderer::comboSelfTest([NSString stringWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"Shaders" ofType:@"metal"] ?: @"" encoding:NSUTF8StringEncoding error:nil]);
    bad += renderer::buildSelfTest([NSString stringWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"Shaders" ofType:@"metal"] ?: @"" encoding:NSUTF8StringEncoding error:nil]);
    bad += mfxgen::selfTest();
    bad += blocks::selfTest();
    bad += waits::selfTest();
    bad += waits::cpuSelfTest();
    { // the debug report: an event line outlives five minutes of per-second lines, and which lines go where
        const char *ev = "frame generation unavailable for 2560x1440 (2 ms): made up for the test";
        logRemember(ev);
        for (int i = 0; i < 100; i++) { logRemember("source: starved, 20 of 60 frames a second, made up for the test"); logRemember("window state: window visible, made up for the test (screen)"); }
        for (int i = 0; i < 300 * 9; i++) logRemember(i % 9 ? "   present 60 calls, made up for the test" : "t 1.0 in 60, made up for the test");
        std::vector<std::string> k = logKeptLines(), tail = logTail(64);
        bool kept = std::find(k.begin(), k.end(), std::string(ev)) != k.end() && std::find(tail.begin(), tail.end(), std::string(ev)) == tail.end();
        bool which = debugreport::secondLine("t 12.0 in 60") && debugreport::secondLine("   cpu 300 ms/s") && debugreport::secondLine("extras: hud lock") && debugreport::secondLine("speed: deadline")
                     && !debugreport::secondLine("frame generation: keeps failing") && !debugreport::secondLine("source: Acme (avf:0x1234)") && !debugreport::secondLine("window state: window visible")
                     && logKept("frame generation: keeps failing, stopped") >= 0 && logKept("window state: window covered all over (occlusion)") >= 0 && logKept("source: starved, 20 of 60") >= 0
                     && logKept("t 1.0") < 0 && logKept("source: Acme (avf:0x1234)") < 0;
        check("debug report: a frame generation line is still there after 100 starved and 100 window lines and five minutes of per-second lines; extras, speed, t and the indented lines are per-second lines, events kept apart", kept && which);
    }
    { // the keys: unshifted as 0.7.0, shift + a cycle key one back, option + t bring back detail, the menu's single keys from the same table
        bool same = true, back = true, rest = true, menu = true;
        for (NSString *k in keyMap()) same &= [keyCommand(k, k, false, false) isEqual:keyMap()[k]];
        for (NSString *k in keyBack()) back &= [keyCommand(k.uppercaseString, k, true, false) isEqual:keyBack()[k]]
                                              && [[keyBack()[k] substringToIndex:keyBack()[k].length - 1] isEqual:[keyMap()[k] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"+"]]];
        for (NSString *k in keyMap()) if (!keyBack()[k]) rest &= !keyCommand(k.uppercaseString, k, true, false) || [keyCommand(k.uppercaseString, k, true, false) isEqual:keyMap()[k.uppercaseString]];
        for (auto &m : kMenuKeys) menu &= m.mods == 0 ? [keyMap()[@(m.key)] isEqual:@(m.cmd)] : m.mods == NSEventModifierFlagShift ? [keyBack()[@(m.key).lowercaseString] isEqual:@(m.cmd)]
                                                                                             : [keyCommand(@(m.key), @(m.key), false, true) hasPrefix:@(m.cmd)];
        check("keys: every single key as in 0.7.0 without shift", same && keyMap().count == 31);
        check("keys: shift + w h r c m n s t i . the same choice one back", back && keyBack().count == 10);
        check("keys: shift + any other key as in 0.7.0 (a switch's key with shift does nothing)", rest && !keyCommand(@"G", @"g", true, false) && !keyCommand(@"F", @"f", true, false));
        check("keys: option + t by t's place on any layout (us, german, a layout typing 廿 there) or by its letter (dvorak), nothing else",
              [keyCommand(@"t", @"t", false, true, 17) isEqual:@"gendetail:key"] && [keyCommand(@"廿", @"廿", false, true, 17) isEqual:@"gendetail:key"]
              && [keyCommand(@"t", @"t", false, true, 40) isEqual:@"gendetail:key"] && !keyCommand(@"y", @"y", false, true, 16) && !keyCommand(@"T", @"t", true, true, 17));
        check("keys: option + the latin letter a layout types at t's place is not option + t (colemak g, dvorak y, turkish f o)",
              !keyCommand(@"g", @"g", false, true, 17) && !keyCommand(@"y", @"y", false, true, 17) && !keyCommand(@"o", @"o", false, true, 17)
              && [keyCommand(@"т", @"т", false, true, 17) isEqual:@"gendetail:key"]);
        check("keys: option + t bring back detail, option + shift + t and option + g nothing", [keyCommand(@"t", @"t", false, true) isEqual:@"gendetail:key"] && !keyCommand(@"T", @"t", true, true) && !keyCommand(@"g", @"g", false, true));
        check("keys: the menu's single keys match the picture's", menu);
    }
    { // each cycle one back is the same stops the other way
        auto inverse = [&](auto next, auto prev, int n) { auto v = walk(next, 0, n); bool ok = v.back() == 0; for (int i = 0; i < n; i++) ok &= prev(v[i + 1]) == v[i]; return ok; };
        bool ok = true;
        for (int mi = 0; mi < 4; mi++) { bool miss = mi & 1, mfx = mi & 2; int n = 5 - miss - !mfx; // the stops: without the files one second generator, without metalfx no metalfx
            ok &= inverse([&](int g) { return nextGenModel(g, miss, mfx); }, [&](int g) { return prevGenModel(g, miss, mfx); }, n); }
        check("shift + I: the I stops backwards, with and without the files and metalfx", ok);
        check("shift + T: 720, 768, 864, full; with metalfx full and 720", inverse([](int s) { return nextGenSmall(s, false); }, [](int s) { return prevGenSmall(s, false); }, 4)
              && inverse([](int s) { return nextGenSmall(s, true); }, [](int s) { return prevGenSmall(s, true); }, 2) && prevGenSmall(3, true) == 0);
        check("shift + M: the M stops backwards, with and without apple sr", inverse([](int u) { return nextUpscale(u, true); }, [](int u) { return prevUpscale(u, true); }, 6)
              && inverse([](int u) { return nextUpscale(u, false); }, [](int u) { return prevUpscale(u, false); }, 5));
        auto slow = [](int i) { return i == 2; };
        check("shift + N: off, the nets backwards, the slow one skipped both ways", walk([&](int n) { return stepEnhance(n, 3, false, slow); }, 0, 3) == std::vector<int>({0, 1, 3, 0})
              && walk([&](int n) { return stepEnhance(n, 3, true, slow); }, 0, 3) == std::vector<int>({0, 3, 1, 0}) && stepEnhance(0, 0, true, slow) == 0);
        check("shift + H: off, every switch, compact, off", walk([](int s) { return stepOverlay(s, true); }, 0, 3) == std::vector<int>({0, 2, 1, 0}));
        static const int sz[] = {720, 900, 1080, 1440, 2160};
        auto fits = [](int z) { return z <= 1440; };
        check("shift + W in a window: 1440, 1080, 900, 720, then the biggest that fits", walk([&](int c) { return stepWindowed(sz, 5, c, true, fits); }, 720, 4) == std::vector<int>({720, 1440, 1080, 900, 720})
              && walk([&](int c) { return stepWindowed(sz, 5, c, false, fits); }, 720, 4) == std::vector<int>({720, 900, 1080, 1440, 720}) && stepWindowed(sz, 5, 1000, true, [](int) { return false; }) == 720);
        auto full = [&](bool b) { return [&, b](int x) { return stepFull(sz, 5, x ? x : 1600, 1600, x > 0, b); }; }; // 0: the screen's own, 1600 lines
        check("shift + W in full screen: the screen's own, 1440 ... 720, the screen's own", walk(full(true), 0, 5) == std::vector<int>({0, 1440, 1080, 900, 720, 0})
              && walk(full(false), 0, 5) == std::vector<int>({0, 720, 900, 1080, 1440, 0}));
    }
    { // the refresh pick as 0.7.0 made it (its results, worked out by the old loop in a harness), and when a variable range takes the source
        static const std::vector<double> scr[] = {{60}, {60, 100}, {100, 60}, {59.94, 60}, {60, 59.94}, {24, 25, 30, 48, 50, 60}, {60, 120}, {59.94, 60, 119.88, 120},
            {50, 60, 100, 120, 144}, {60, 75, 144, 165}, {48, 50, 59.94, 60, 72, 90, 96, 100, 120}, {30}, {}, {240, 120, 60}};
        static const struct { int s; double fps; int mode, want; } t[] = {{1, 59.94, 1, 0}, {1, 59.94, 2, 0}, {1, 60, 1, 0}, {1, 25, 1, 1}, {1, 25, 2, -1}, {3, 59.94, 1, 0}, {3, 60, 1, 1},
            {3, 59.94, 2, 0}, {5, 24, 1, 3}, {5, 25, 2, 1}, {5, 50, 2, 4}, {7, 59.94, 1, 2}, {7, 60, 1, 3}, {7, 24, 1, 3}, {7, 24, 2, -1}, {8, 60, 1, 3}, {8, 50, 1, 2}, {8, 90, 2, -1},
            {9, 24, 1, 2}, {10, 23.976, 1, 8}, {10, 47.952, 2, 0}, {12, 60, 1, -1}, {11, 60, 1, -1}, {13, 24, 1, 0}, {1, 0.5, 1, -1}, {0, 90, 1, -1}};
        bool ok = true;
        for (auto &c : t) ok &= display::pickRefresh(scr[c.s], c.fps, c.mode) == c.want;
        check("refresh: the mode picked for 26 screen and source cases as 0.7.0 picked it", ok);
        check("refresh: a 48-100 hz range takes 59.94 and 60 in full screen, not in a window, not 30 or 120; a fixed screen none",
              display::fitsVariable(true, 59.94, 0.01, 1 / 48.0) && display::fitsVariable(true, 60, 0.01, 1 / 48.0) && !display::fitsVariable(false, 60, 0.01, 1 / 48.0)
              && !display::fitsVariable(true, 30, 0.01, 1 / 48.0) && !display::fitsVariable(true, 120, 0.01, 1 / 48.0) && !display::fitsVariable(true, 60, 1 / 60.0, 1 / 60.0));
    }
    { static Settings fresh; // as the app starts with nothing saved
      check("banding removal, clarity: off unless chosen, and a preset puts them back to off", fresh.banding == 0 && fresh.clarity == 0 && [presetBase()[@"banding"] isEqual:@0] && [presetBase()[@"clarity"] isEqual:@0]); }
    check("presets: the keys saved, read and reset are the same 56", [NSSet setWithArray:presetKeys()].count == 56 && [[NSSet setWithArray:presetKeys()] isEqualToSet:[NSSet setWithArray:presetNow().allKeys]]
          && [[NSSet setWithArray:presetKeys()] isEqualToSet:[NSSet setWithArray:presetBase().allKeys]]);
    { // system capture's read-back: the device's layout alone (an elgato hd60 s+ on macos 26: yuvs asked, 420v run) is
      // logged, not set again by default, and no "macos runs" hint; size or rate are
      const double d5994 = 1001.0 / 60000;
      capcheck::Fmt asked = {1920, 1080, 'yuvs', d5994, d5994}, run = asked;
      run.cc = '420v';
      int dl = capcheck::differs(asked, run);
      bool ok = dl == capcheck::kLayout && capcheck::runsOther(dl) && !capcheck::mismatch(dl);
      run = asked; run.w = 1280; run.h = 720; run.cc = '420v';
      int ds = capcheck::differs(asked, run);
      ok &= capcheck::mismatch(ds) && capcheck::runsOther(ds);
      run = asked; run.minDur = run.maxDur = 1.0 / 30;
      ok &= capcheck::mismatch(capcheck::differs(asked, run));
      run = asked; run.maxDur = 1.0 / 5; // a camera's own lowest rate: only logged
      int dm = capcheck::differs(asked, run);
      ok &= dm == capcheck::kMaxDur && !capcheck::runsOther(dm) && !capcheck::mismatch(dm);
      run = asked; run.minDur = run.maxDur = 1000.0 / 60000; // 59.94 against 60 is a rate
      ok &= capcheck::mismatch(capcheck::differs(asked, run)) && !capcheck::differs(asked, asked) && !capcheck::differs(asked, capcheck::Fmt());
      check("capture read-back: the layout alone differs but is no mismatch, size or rate are, the lowest rate alone neither", ok);
      // what is set again, every combination of size, layout, rate and lowest rate x mode x the format it runs being
      // the asked one x that format taking the asked rate: 0 nothing, 2 always the format, 1 never the format over the
      // device's own layout (the hd60 s+: yuvs asked, 420v run at another rate: the rate alone where 420v takes it)
      ok = true;
      for (int dd = 0; dd < 16; dd++) for (int mode = 0; mode <= 2; mode++) for (int same = 0; same <= 1; same++) for (int takes = 0; takes <= 1; takes++) {
          int r = capcheck::toSet(dd, mode, same, takes);
          bool size = dd & capcheck::kSize, lay = dd & capcheck::kLayout, rate = dd & capcheck::kRate;
          int want = mode == 0 ? capcheck::kSetNone : mode == 2 ? capcheck::kSetFormat : !size && !rate ? capcheck::kSetNone : size ? capcheck::kSetFormat
                   : same ? capcheck::kSetDur : lay ? (takes ? capcheck::kSetDur : capcheck::kSetNone) : capcheck::kSetFormat;
          ok &= r == want;
          if (mode == 1 && lay && !size) ok &= r != capcheck::kSetFormat;
      }
      ok &= capcheck::toSet(capcheck::kLayout | capcheck::kRate, 1, false, true) == capcheck::kSetDur && capcheck::toSet(capcheck::kLayout | capcheck::kRate, 1, false, false) == capcheck::kSetNone
            && capcheck::toSet(capcheck::kLayout, 1, false, true) == capcheck::kSetNone && capcheck::toSet(capcheck::kLayout, 2, false, true) == capcheck::kSetFormat
            && capcheck::toSet(capcheck::kMaxDur, 1, true, true) == capcheck::kSetNone && capcheck::toSet(capcheck::kSize | capcheck::kLayout, 1, false, false) == capcheck::kSetFormat
            && capcheck::toSet(capcheck::kRate, 1, true, true) == capcheck::kSetDur && capcheck::toSet(capcheck::kRate, 1, false, true) == capcheck::kSetFormat;
      check("capture read-back, what is set again (16 differences x 3 modes x same format x takes the rate): the format over the device's own layout never by default, its rate only where it takes it", ok); }
    { // genFit: the fitted size and the gate, with the interpolator's no-padding check stood in for (32 grid, and 1920x1080)
      fit::Limit l = {1920, 1920L * 1080};
      auto ok32 = [](int w, int h) { return (w % 32 == 0 && h % 32 == 0) || (w == 1920 && h == 1080); };
      int fw, fh;
      bool ok = fit::pick(2560, 1440, l, ok32, fw, fh) == fit::kFitted && fw == 1920 && fh == 1080;
      ok &= fit::pick(3840, 2160, l, ok32, fw, fh) == fit::kFitted && fw == 1920 && fh == 1080;
      ok &= fit::pick(2560, 1600, l, ok32, fw, fh) == fit::kFitted && fw == 1792 && fh == 1120;
      ok &= fit::pick(3840, 1080, l, ok32, fw, fh) == fit::kFitted && fw == 1920 && fh == 544; // the row above: none below on the grid
      ok &= fit::pick(3840, 1200, l, ok32, fw, fh) == fit::kFitted && fw == 1920 && fh == 608;
      // the walk down comes first, the row above only when it finds none: these keep their sizes from the walk
      ok &= fit::pick(1920, 1440, l, ok32, fw, fh) == fit::kFitted && fw == 1632 && fh == 1216;
      ok &= fit::pick(2048, 1080, l, ok32, fw, fh) == fit::kFitted && fw == 1888 && fh == 992;
      ok &= fit::pick(3840, 1440, l, ok32, fw, fh) == fit::kNone && fit::pick(3840, 1620, l, ok32, fw, fh) == fit::kNone && fit::pick(3840, 2400, l, ok32, fw, fh) == fit::kNone;
      ok &= fit::pick(1920, 1080, l, ok32, fw, fh) == fit::kWithin && fit::pick(1280, 720, l, ok32, fw, fh) == fit::kWithin;
      ok &= fit::pick(5120, 2880, l, ok32, fw, fh) == fit::kNone && fit::pick(2560, 1440, l, [](int, int) { return false; }, fw, fh) == fit::kNone && !fw;
      auto any = [](int, int) { return true; };
      ok &= fit::pick(4096, 2160, l, any, fw, fh) == fit::kNone && fit::pick(3840, 4, l, any, fw, fh) == fit::kNone && fit::pick(4, 3840, l, any, fw, fh) == fit::kNone && !fw;
      check("fit: 1440p and 4k to 1920x1080, 2560x1600 to 1792x1120, 3840x1080 and 3840x1200 to 1920x544 and 1920x608 (the grid row above), 1080p left alone, 5k and 4096x2160 (over twice), a size never taken and a sliver (3840x4): none", ok);
      { // every in-between's hint: generate at can bring 1440p to 1536x864, not 4k (more than one shrink) nor 21:9 (no size near
        // its shape), nor a size under the limit other than 1080p. as multiWhy asks the gate
          auto anyOk = [](int, int) { return true; };
          bool h = fit::gate(true, 0, 3, true, 2560, 1440, l, anyOk).sm == 3 && fit::gate(true, 0, 3, true, 1920, 1080, l, anyOk).sm == 3
                   && !fit::gate(true, 0, 3, true, 3840, 2160, l, anyOk).sm && !fit::gate(true, 0, 3, true, 2560, 1080, l, anyOk).sm && !fit::gate(true, 0, 3, true, 1600, 900, l, anyOk).sm;
          check("every in-between's hint: generate at reaches 1536x864 from 1080p and 1440p, not from 4k, 21:9 or 1600x900", h);
      }
      ok = true;
      static const int src[][2] = {{1920, 1080}, {2560, 1440}, {3840, 2160}, {1280, 720}, {2560, 1600}, {1918, 1080}, {7680, 4320}};
      for (auto &z : src) for (int gm = 0; gm <= 4; gm++) for (int gs = 0; gs <= 3; gs++) for (int on = 0; on <= 1; on++) {
          int old = on && (!gm || (gm == 4 && gs == 1)) && z[0] == 1920 && z[1] == 1080 ? gs : 0; // the gate before fit larger sources
          fit::Gen a = fit::gate(on, gm, gs, false, z[0], z[1], l, ok32), b = fit::gate(on, gm, gs, true, z[0], z[1], l, ok32);
          ok &= a.sm == old && a.w == (old ? kGenSmallW[old] : 0) && !a.how; // off: as before
          if (gm || !on || (z[0] <= 1920 && z[1] <= 1080)) ok &= b.sm == a.sm && b.w == a.w && b.h == a.h && !b.how; // another generator, or a source within the limit: as before
      }
      fit::Gen g = fit::gate(true, 0, 3, true, 2560, 1440, l, ok32);
      ok &= g.how == 1 && g.sm == 3 && g.w == 1536 && g.h == 864;
      g = fit::gate(true, 0, 0, true, 2560, 1440, l, ok32);
      ok &= g.how == 1 && !g.sm && g.w == 1920 && g.h == 1080;
      g = fit::gate(true, 0, 1, true, 3840, 2160, l, ok32);
      ok &= g.how == 1 && !g.sm && g.w == 1920 && g.h == 1080; // 4k: generate at's sizes are more than one shrink away
      g = fit::gate(true, 0, 0, true, 7680, 4320, l, ok32);
      ok &= g.how == -1 && !g.w;
      g = fit::gate(true, 0, 2, true, 2560, 1440, l, ok32);
      ok &= g.how == 1 && g.sm == 2 && g.w == 1344 && g.h == 768; // 1.6 % off the shape: as at 1080p
      g = fit::gate(true, 0, 3, true, 2560, 1080, l, ok32);
      ok &= g.how == 1 && !g.sm && g.w == 1888 && g.h == 800; // 1536x864 is far off 21:9: the fitted size
      check("fit gate: off and for metalfx or block matching exactly the old 1080p gate; on: 1440p at 1920x1080 or generate at's size, 4k and 21:9 at the fitted size, 8k none", ok);
      // a limit learned from a refusal (an m1 pro on macos 26: 921600 pixels). the size check stood in for both ways:
      // the 32 grid walks 1080p down to 1248x704 and finds nothing for 1440p (half of it is 1280x720, off the grid)
      fit::Limit lL = {1920, 921600};
      ok = fit::pick(1920, 1080, lL, ok32, fw, fh) == fit::kFitted && fw == 1248 && fh == 704;
      ok &= fit::pick(1920, 1080, lL, any, fw, fh) == fit::kFitted && fw == 1280 && fh == 720;
      ok &= fit::pick(2560, 1440, lL, any, fw, fh) == fit::kFitted && fw == 1280 && fh == 720 && fit::pick(2560, 1440, lL, ok32, fw, fh) == fit::kNone;
      ok &= fit::pick(1280, 720, lL, ok32, fw, fh) == fit::kWithin;
      g = fit::gate(true, 0, 0, true, 1920, 1080, lL, ok32);
      ok &= g.how == 1 && !g.sm && g.w == 1248 && g.h == 704;
      g = fit::gate(true, 0, 3, true, 1920, 1080, lL, any); // generate at 1536x864 is over it: the fitted size
      ok &= g.how == 1 && !g.sm && g.w == 1280 && g.h == 720;
      g = fit::gate(true, 0, 1, true, 1920, 1080, lL, ok32);
      ok &= !g.how && g.sm == 1 && g.w == 1280 && g.h == 720;
      g = fit::gate(true, 0, 3, false, 1920, 1080, lL, ok32); // off: the old gate as it was
      ok &= !g.how && g.sm == 3 && g.w == 1536;
      g = fit::gate(true, 4, 1, true, 1920, 1080, lL, ok32); // the metalfx generator: not apple's interpolator
      ok &= !g.how && g.sm == 1;
      check("fit, a limit learned at 921600 pixels: 1080p to 1280x720 (1248x704 on the 32 grid), 1440p to 1280x720, generate at 864 and 768 fitted instead, 720 and off as before", ok);
      const char *said = "Output resolution 1920x1080 is not supported, must not exceed 921600";
      check("refusal: of every \"must not exceed\" the first number under the size asked and over any side; none without a number, for a side or for garbage",
            fit::refusedPx(said, 1920L * 1080) == 921600 && !fit::refusedPx(said, 1280L * 720) && !fit::refusedPx(said, 921600)
            && !fit::refusedPx("Output resolution 1920x1080 is not supported", 1920L * 1080) && !fit::refusedPx("must not exceed 4000000", 1920L * 1080)
            && !fit::refusedPx("Output resolution 3840x2160 is not supported, must not exceed 1920", 3840L * 2160)
            && fit::refusedPx("width must not exceed 1920, pixels must not exceed 921600", 1920L * 1080) == 921600
            && fit::refusedPx("must not exceed 4000000, must not exceed 900000 here", 1920L * 1080) == 900000
            && !fit::refusedPx("", 1920L * 1080) && !fit::refusedPx(nullptr, 1920L * 1080) && !fit::refusedPx("\x01must not exceed -5 }{must not exceed", 1920L * 1080)
            && !fit::refusedPx("The operation couldn't be completed. (com.apple.VideoToolbox error -12902.)", 1920L * 1080)); }
    { // the built-ins: a key outside presetKeys would be written to the settings and never put back by the next preset.
      // and no switch a built-in turns on may sit idle by the settings alone (switches that cancel each other). its net
      // as applyPreset finds it among the shipped ones (loaded here: the self-test starts before the app loads them)
        if (!nets::count()) nets::load([NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"nets"]);
        NSSet *known = [NSSet setWithArray:presetKeys()];
        NSMutableArray<NSString *> *stray = [NSMutableArray new], *idle = [NSMutableArray new], *noNet = [NSMutableArray new];
        for (size_t n = 0; n < presets().size(); n++) {
            const Preset &p = presets()[n];
            for (NSString *k in p.set) if (![known containsObject:k]) [stray addObject:[NSString stringWithFormat:@"%zu %@", (n + 1) % 10, k]];
            NSMutableDictionary *v = [presetBase() mutableCopy];
            [v addEntriesFromDictionary:p.set];
            int found = p.nets ? presetNet(p.nets) : [v[@"enhance"] intValue];
            if (p.nets && !found) [noNet addObject:[NSString stringWithFormat:@"%zu", (n + 1) % 10]];
            for (NSString *w in presetGates(v, found > 0 ? nets::scale(found) : 0)) [idle addObject:[NSString stringWithFormat:@"%zu %@", (n + 1) % 10, w]];
        }
        check([NSString stringWithFormat:@"presets: the built-ins set only keys a preset saves, reads and resets%@", stray.count ? [@", not: " stringByAppendingString:[stray componentsJoinedByString:@", "]] : @""].UTF8String, !stray.count);
        check([NSString stringWithFormat:@"presets: every built-in that names nets finds one among the %d shipped%@", nets::count(), noNet.count ? [@", none for key " stringByAppendingString:[noNet componentsJoinedByString:@", "]] : @""].UTF8String, !noNet.count);
        check([NSString stringWithFormat:@"presets: %zu built-ins, key 0 has one, every name and line set", presets().size()].UTF8String, presets().size() == 10
              && std::all_of(presets().begin(), presets().end(), [](const Preset &p) { return p.name && *p.name && p.what && *p.what && p.set; }));
        check([NSString stringWithFormat:@"presets: no switch a built-in turns on that the idle rule knows sits idle by the settings%@", idle.count ? [@", idle: " stringByAppendingString:[idle componentsJoinedByString:@"; "]] : @""].UTF8String, !idle.count);
        { // key 1 value by value: the base but for its net and six switches. bring back detail is not in it, the rule would
          // name it (it needs generate at 1280x720, key 1 makes frames at full size)
            const Preset &p = presets()[0];
            NSMutableDictionary *want = [presetBase() mutableCopy], *v = [presetBase() mutableCopy];
            [want addEntriesFromDictionary:@{@"deband": @NO, @"enhanceReal": @YES, @"superSample": @YES, @"look": @2, @"genStill": @1, @"hudLock": @YES}];
            [v addEntriesFromDictionary:p.set];
            int net = p.nets ? presetNet(p.nets) : 0;
            NSMutableDictionary *det = [want mutableCopy];
            det[@"genDetail"] = @YES;
            NSArray<NSString *> *w = presetGates(det, 1);
            check("presets: key 1, standard: the net look 6x16 perc on real frames, supersample, look middle, soft still rule, hud lock, no dither removal, all else the base; bring back detail would sit idle in it",
                  !strcmp(p.name, "standard") && [v isEqual:want] && net && !strcmp(nets::name(net), "GTA6 look 6x16 perc") && nets::scale(net) == 1 && w.count == 1 && [w[0] hasPrefix:@"genDetail:"]);
            // the docs' way back to a new install's settings, which are on no key: 3, G and ] three times
            float s = [presets()[2].set[@"sharpen"] floatValue];
            for (int i = 0; i < 3; i++) s = fminf(1, roundf(s * 10 + 1) / 10); // as sharp+
            check("presets: key 3 is the base but for frame generation and three steps of sharpening", [presets()[2].set isEqual:@{@"frameGen": @NO, @"sharpen": @0.3}] && !presets()[2].nets
                  && [presetBase()[@"frameGen"] boolValue] && s == [presetBase()[@"sharpen"] floatValue]);
        }
        // the rule finds what it is for: times 3 with even out and a net (both idle) with every in-between and detail at
        // full size added (idle too); a clean set stays clean; supersample is idle with a 2x net, not with a same size one
        auto has = [](NSArray<NSString *> *a, NSString *k) { for (NSString *w in a) if ([w hasPrefix:k]) return true; return false; };
        NSMutableDictionary *idleSet = [presetBase() mutableCopy];
        [idleSet addEntriesFromDictionary:@{@"rate": @4, @"rateNum": @3, @"rateCushion": @1, @"rateEvenLate": @YES, @"enhance": @1, @"genMulti": @YES, @"genDetail": @YES}];
        NSArray<NSString *> *idleGates = presetGates(idleSet, 2);
        NSMutableDictionary *cleanSet = [presetBase() mutableCopy];
        [cleanSet addEntriesFromDictionary:@{@"rate": @3, @"rateNum": @60, @"rateCushion": @1, @"rateEvenLate": @YES, @"genSmall": @1, @"genMulti": @YES, @"rateEnhanceMade": @YES}];
        check("presets: the idle rule names a net, even out, every in-between and detail that cannot act, and not a set that can", has(idleGates, @"enhance:") && has(idleGates, @"rateEvenLate:")
              && has(idleGates, @"genMulti:") && has(idleGates, @"genDetail:") && idleGates.count == 5 && presetGates(cleanSet, 2).count == 0 && presetGates(presetBase(), 0).count == 0);
        NSMutableDictionary *ss = [presetBase() mutableCopy];
        ss[@"superSample"] = @YES;
        check("presets: the idle rule names supersample with a 2x net, not with a same size net or none", has(presetGates(ss, 2), @"superSample:") && presetGates(ss, 1).count == 0 && presetGates(ss, 0).count == 0);
        NSMutableDictionary *sf = [presetBase() mutableCopy];
        sf[@"genModel"] = @3; sf[@"genShiftFade"] = @YES;
        bool alone = has(presetGates(sf, 0), @"genShiftFade: needs genShift") && presetGates(sf, 0).count == 1;
        sf[@"genShift"] = @YES;
        bool both = presetGates(sf, 0).count == 0;
        sf[@"genModel"] = @0;
        check("presets: the idle rule names shift through fades without shift first or block matching, not with both", alone && both && has(presetGates(sf, 0), @"genShiftFade: block matching only"));
    }
    { const char *why = ""; bool ok = true;
      for (const char *c : {":DUS", ":DSU", "N:US", "n:DE", "DE:US", ":"}) ok &= chainParse(c, &why) >= 0 && chainText(chainParse(c, &why)) == c;
      ok &= chainParse(":EU", &why) < 0 && chainParse("E:E", &why) < 0 && !strcmp(why, "E twice") && chainParse("ND:U", &why) < 0 && chainParse("DUS", &why) < 0 && !strcmp(why, "want PRE:POST");
      check("-chain: the orders it takes come back as written, the others refused with the reason", ok); }
    { // settings: what the save writes comes back through the load, out of range comes back in range. through the launch
      // argument domain, put back after: the saved settings are not written
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        NSDictionary *args = [d volatileDomainForName:NSArgumentDomain] ?: @{};
        NSArray<NSString *> *ks = [presetKeys() arrayByAddingObjectsFromArray:@[@"levels", @"colour", @"keepRes", @"refresh", @"overlay", @"overlayFull", @"compare", @"audio", @"audioVol",
                                                                               @"audioTrimMs", @"audioFollow", @"audioCushion", @"rtCapture", @"gpuAwake", @"lateDrawable", @"drawables", @"sideFill", @"hudShow", @"presentStats",
                                                                               @"chromaReal", @"chromaLuma", @"chromaExact", @"chromaCb", @"chromaCr"]];
        auto load = [&](NSDictionary *v) { NSMutableDictionary *m = [args mutableCopy]; [m addEntriesFromDictionary:v]; [d setVolatileDomain:m forName:NSArgumentDomain]; settingsLoad(); };
        @try {
            load(@{});
            NSMutableDictionary *flip = [NSMutableDictionary dictionary];
            bool known = true;
            for (NSString *k in ks) { id v = settingsValue(k.UTF8String); known &= v != nil; if (v && CFGetTypeID((__bridge CFTypeRef)v) == CFBooleanGetTypeID()) flip[k] = @(![v boolValue]); }
            load(flip);
            NSMutableArray *off = [NSMutableArray array];
            for (NSString *k in flip) if (![settingsValue(k.UTF8String) isEqual:flip[k]]) [off addObject:k];
            check("settings: the save knows every preset key", known);
            check([NSString stringWithFormat:@"settings: %lu switches saved the other way come back so through the load%@", (unsigned long)flip.count,
                                             off.count ? [@", not: " stringByAppendingString:[off componentsJoinedByString:@" "]] : @""].UTF8String, !off.count && flip.count > 40);
            load(@{@"levels": @-1, @"look": @9, @"compare": @-1, @"refresh": @5, @"sharpen": @3, @"audioVol": @-2, @"upscale": @7, @"banding": @7, @"clarity": @-1});
            check("settings: banding removal and clarity load in range (0 off .. 3 high)", gSet.banding == 3 && gSet.clarity == 0);
            check("settings: out of range values load in range (levels, look, compare, refresh, sharpen, volume, upscale)", gSet.levels == 2 && gSet.look == 1 && gSet.compare == 7
                  && gSet.refresh == 2 && gSet.sharpen == 1 && gSet.audioVol == 0 && gSet.upscale == 2);
            load(@{@"chromaCb": @5, @"chromaCr": @-7});
            check("settings: colour position loads in range (-2 .. 2 luma pixels)", gSet.chromaCb == 2 && gSet.chromaCr == -2);
            { // colour position is the source's (applySite): a preset's load keeps it and reads no old global key (one
              // registered here, nothing saved). without the position's launch arguments, as a preset in a normal run
                NSMutableDictionary *m = [args mutableCopy];
                [m removeObjectsForKeys:@[@"chromaCb", @"chromaCr"]];
                [m addEntriesFromDictionary:presetBase()];
                [m addEntriesFromDictionary:presets()[0].set];
                [d registerDefaults:@{@"chromaCb": @0.5, @"chromaCr": @0.5}];
                gSet.chromaCb = -1.375f; gSet.chromaCr = 0.875f; // the running source's (numbers no old key would hold)
                [d setVolatileDomain:m forName:NSArgumentDomain];
                settingsLoad();
                bool kept = gSet.chromaCb == -1.375f && gSet.chromaCr == 0.875f;
                [d registerDefaults:@{@"chromaCb": @0, @"chromaCr": @0}];
                gSet.chromaCb = gSet.chromaCr = 0;
                check("settings: a preset keeps the running source's colour position, an old global value is not read", kept);
            }
            // each built-in as applyPreset writes it (the base, then its set; its net found by name is left at 0 here)
            // comes back through the load as it stands, nothing clamped (applyPreset's "not taken" test, 0.006)
            NSMutableArray<NSString *> *moved = [NSMutableArray new];
            for (size_t n = 0; n < presets().size(); n++) {
                NSMutableDictionary *v = [presetBase() mutableCopy];
                [v addEntriesFromDictionary:presets()[n].set];
                load(v);
                NSDictionary *now = presetNow();
                for (NSString *k in presetKeys()) if (fabs([now[k] doubleValue] - [v[k] doubleValue]) > 0.006) [moved addObject:[NSString stringWithFormat:@"%zu %@ %@ -> %@", (n + 1) % 10, k, v[k], now[k]]];
            }
            check([NSString stringWithFormat:@"presets: every built-in's values load as they stand%@", moved.count ? [@", not: " stringByAppendingString:[moved componentsJoinedByString:@", "]] : @""].UTF8String, !moved.count);
        } @catch (NSException *e) { check([NSString stringWithFormat:@"settings round trip: %@", e.reason].UTF8String, false); }
        @try { [d setVolatileDomain:args forName:NSArgumentDomain]; } @catch (NSException *e) {}
        settingsLoad();
    }
    bad += [[AppDelegate new] siteTest];
    bad += [[AppDelegate new] overlayTest:NULL]; // last: it turns most switches on
    printf("%s\n", bad ? "self-test failed" : "self-test passed");
    return bad ? 1 : 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc > 1 && !strncmp(argv[1], "--update-", 9)) return update::selfTest(std::vector<std::string>(argv + 1, argv + argc));
        if (argc > 1 && !strcmp(argv[1], "--gamemode-test")) return gameModeTest(argc > 2 ? argv[2] : "", argc > 3 ? argv[3] : nullptr);
        if (argc > 1 && !strcmp(argv[1], "--self-test")) return selfTest();
        if (argc > 2 && !strcmp(argv[1], "--overlay-test")) return [[AppDelegate new] overlayTest:argv[2]] ? 1 : 0; // test: the full overlay as pngs in that folder, no window
        if (argc > 1 && !strcmp(argv[1], "--audio-out-test")) { int b = audio::outTest(); printf("%s\n", b ? "audio out test failed" : "audio out test passed"); return b ? 1 : 0; }
        for (int i = 1; i < argc; i++) {
            bool more = i + 1 < argc;
            std::string a = argv[i];
            if (a == "--source" && more) gArgs.source = argv[++i];
            else if (a == "--seconds" && more) gArgs.seconds = atof(argv[++i]);
            else if (a == "--log" && more) gArgs.log = argv[++i];
            else if (a == "--snapshot" && more) gArgs.snapshot = argv[++i];
            else if (a == "--snapshot-at" && more) gArgs.snapshotAt = atof(argv[++i]);
            else if (a == "--capture-test" && more) gArgs.captureTest = argv[++i];
            else if (a == "--capture-at" && more) gArgs.captureAt = atof(argv[++i]);
            else if (a == "--screen" && more) gArgs.screen = argv[++i];
            else if (a == "--window" && more) sscanf(argv[++i], "%dx%d", &gArgs.winW, &gArgs.winH);
            else if (a == "--fullscreen") gArgs.fullscreen = true;
            else if (a == "--list-devices") gArgs.listDevices = true;
            else if (a == "--ids") gArgs.ids = true; // with --list-devices: the raw ids, for --source
            else if (a == "--debug-report") gArgs.debugReport = true;
            else if (a == "--command" && more) gArgs.commands.push_back(argv[++i]);
            else if (a == "--menu-dump") gArgs.menuDump = true;
            else if (a == "--set" && more) {
                std::string kv = argv[++i];
                size_t eq = kv.find('=');
                if (eq != std::string::npos) gArgs.set.push_back({kv.substr(0, eq), kv.substr(eq + 1)});
            }
        }
        // anything automated must never ask for permissions or keep running
        gArgs.test = gArgs.seconds > 0 || gArgs.listDevices || gArgs.debugReport;
        if (!gArgs.log.empty()) logOpen(gArgs.log.c_str());
        // --set key=value: store a setting as if chosen in the menu (for testing that settings persist)
        for (auto &kv : gArgs.set) {
            NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
            NSString *v = ns(kv.second);
            NSScanner *sc = [NSScanner scannerWithString:v];
            double num;
            if ([sc scanDouble:&num] && sc.atEnd) [d setDouble:num forKey:ns(kv.first)];
            else if ([v isEqual:@"YES"] || [v isEqual:@"NO"]) [d setBool:[v isEqual:@"YES"] forKey:ns(kv.first)];
            else [d setObject:v forKey:ns(kv.first)];
        }
        settingsLoad();
        if (gArgs.debugReport) { printf("%s", reportText(nil).c_str()); return 0; } // before the settings line: only the report on stdout
        logLine("settings: levels %d deband %d upscale %d sharpen %.2f framegen %d early %d passthrough %d audio %d trim %+.0f ms refresh %d overlay %d enhance %d at %d gensmall %d genstill %d denoise %d",
                gSet.levels.load(), (int)gSet.deband, gSet.upscale.load(), gSet.sharpen.load(), (int)gSet.frameGen, (int)gSet.early, (int)gSet.passthrough,
                (int)gSet.audio, gSet.audioTrim * 1000, gSet.refresh.load(), (int)gSet.overlay, gSet.enhance.load(), gSet.enhanceAt.load(), gSet.genSmall.load(), gSet.genStill.load(), (int)gSet.denoise);
        if (!gSet.audioOut.empty() || audioout::percent(gSet.audioVol) < 100) // only when set: the line above stays as it was
            logLine("settings: audio output %s, volume %d %%", gSet.audioOut.empty() ? "automatic" : ("chosen " + debugreport::idHash(gSet.audioOut)).c_str(), audioout::percent(gSet.audioVol));
        if (gSet.audioFollow) logLine("settings: audiofollow 1"); // only when on: the lines above stay as they were
        if (gSet.audioCushion) logLine("settings: audiocushion %d (%s)", gSet.audioCushion.load(), gSet.audioCushion == audioout::kCushionAuto ? "automatic" : (std::to_string(lround(audioout::cushion(gSet.audioCushion) * 1000)) + " ms").c_str());
        if (gSet.rtCapture) logLine("settings: rtcapture 1"); // only when on
        if (gSet.netHalf || gSet.genDeadline || gSet.genLateNext || gSet.gpuAwake)
            logLine("settings: nethalf %d gendeadline %d genlatenext %d gpuawake %d", (int)gSet.netHalf, gSet.genDeadline.load(), (int)gSet.genLateNext, (int)gSet.gpuAwake);
        if (gSet.genDetail || gSet.genTrust) logLine("settings: gendetail %d gentrust %d", (int)gSet.genDetail, (int)gSet.genTrust);
        { NSDictionary *ad = [NSUserDefaults.standardUserDefaults volatileDomainForName:NSArgumentDomain];
          // presentStats: on for a run that writes a log (--log, -frameLog), unless -presentStats is given. never saved
          waits::setRun((!gArgs.log.empty() || ad[@"frameLog"]) && !ad[@"presentStats"]);
          if (waits::on()) logLine("settings: presentstats 1%s", gSet.presentStats ? "" : " (this run: --log or -frameLog)");
          if (ad[@"injectStall"]) waits::stallsInit([[ad[@"injectStall"] description] UTF8String]); } // test, command line only
        if (gSet.genMulti) logLine("settings: genmulti 1");
        if (gSet.genShiftFade) logLine("settings: genshiftfade 1");
        if (!gSet.genFit) logLine("settings: genfit 0"); // only when off: on is the default
        if (framegen::available()) framegen::logLimit(); // the interpolator's size limit, once
        if (gSet.genSmallFast || gSet.genFallback || gSet.genSides || gSet.genOutline || gSet.genHudErase || gSet.genCutGuard || gSet.genSharp) logLine("settings: gensmallfast %d genfallback %d gensides %d genoutline %d genhuderase %d gencutguard %d gensharp %d", (int)gSet.genSmallFast, (int)gSet.genFallback, (int)gSet.genSides, (int)gSet.genOutline, (int)gSet.genHudErase, (int)gSet.genCutGuard, (int)gSet.genSharp);
        if (gSet.banding || gSet.clarity) logLine("settings: banding %d clarity %d", gSet.banding.load(), gSet.clarity.load());
        if (gSet.genShift || gSet.genDoubt || gSet.repeatRoll || gSet.grain > 0 || gSet.stabilise || gSet.lateDrawable || gSet.drawables != 3)
            logLine("settings: genshift %d gendoubt %d repeatroll %d grain %.2f stabilise %d latedrawable %d drawables %d", (int)gSet.genShift, (int)gSet.genDoubt,
                    (int)gSet.repeatRoll, gSet.grain.load(), (int)gSet.stabilise, (int)gSet.lateDrawable, gSet.drawables.load());
        if (gSet.chromaReal || gSet.chromaLuma) logLine("settings: chromareal %d chromaluma %d", (int)gSet.chromaReal, (int)gSet.chromaLuma);
        if (gSet.chromaCb != 0 || gSet.chromaCr != 0 || gSet.chromaExact) logLine("settings: chromacb %+.2f chromacr %+.2f chromaexact %d", gSet.chromaCb.load(), gSet.chromaCr.load(), (int)gSet.chromaExact);
        if (gSet.sideFill || gSet.letterboxCrop || gSet.sideStretch)
            logLine("settings: sidefill %d sidedim %.2f sideblur %.2f sidesmooth %.0f letterboxcrop %d sidestretch %d", gSet.sideFill.load(), gSet.sideDim.load(), gSet.sideBlur.load(), gSet.sideSmooth.load(), (int)gSet.letterboxCrop.load(), gSet.sideStretch.load());
        if (gSet.rate || gSet.rateNum > 0 || gSet.rateBlend || gSet.rateEven || fabsf(gSet.rateSnap - 0.1f) > 1e-4f || gSet.rateCushion || gSet.rateEvenLate || gSet.rateEnhanceMade || gSet.rateCatchUp || gSet.rateYield || gSet.ratePhase)
            logLine("settings: rate %d ratenum %.2f rateblend %d ratesnap %.2f rateeven %d ratecushion %d%s%s%s%s%s", gSet.rate.load(), gSet.rateNum.load(), (int)gSet.rateBlend, gSet.rateSnap.load(), (int)gSet.rateEven, gSet.rateCushion.load(),
                    gSet.rateEvenLate ? " rateevenlate 1" : "", gSet.rateEnhanceMade ? " rateenhancemade 1" : "", gSet.rateCatchUp ? " ratecatchup 1" : "", gSet.rateYield ? " rateyield 1" : "", gSet.ratePhase ? " ratephase 1" : "");
        { NSDictionary *ad = [NSUserDefaults.standardUserDefaults volatileDomainForName:NSArgumentDomain]; // the test switches, so a run says what it had
          for (NSString *k in @[@"rateCap", @"rateDrain", @"rateClock", @"rateTestLate", @"rateTestMax", @"ratePhaseLead", @"presentOverlap"]) if (ad[k]) logLine("settings: %s %s (test)", k.UTF8String, [ad[k] description].UTF8String);
          for (NSString *k in @[@"replayJitter", @"replayJitterSeed", @"replayJitterShape", @"replayLate", @"rateFastWin"]) { // these read every domain
              id v = [NSUserDefaults.standardUserDefaults objectForKey:k];
              if (v) logLine("settings: %s %s (test)", k.UTF8String, [v description].UTF8String);
          } }
        if (!gSet.genEdgeGuard) logLine("settings: genedgeguard 0 (command line, this run only)");
        if (gSet.genModel) logLine("settings: frame generator %d%s%s", gSet.genModel.load(), *framegen::modelNote() ? ", " : "", framegen::modelNote());
        if (gArgs.listDevices) { listDevices(); return 0; }
        NSApplication *app = NSApplication.sharedApplication;
        app.activationPolicy = NSApplicationActivationPolicyRegular;
        AppDelegate *d = [AppDelegate new];
        app.delegate = d;
        [app run];
    }
    return 0;
}
