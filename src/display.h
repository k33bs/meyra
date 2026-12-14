// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 k33bs
// additional terms under section 7 of the licence: see "licence" in README.md
#pragma once
#import <Cocoa/Cocoa.h>
#include <string>
#include <vector>

// matched display refresh: put the window's screen on a rate the source divides into evenly, for as long as the app
// runs. app-only display configuration, so macos restores the old mode when the app quits or crashes.
namespace display {

// mode: 0 leave alone, 1 auto (nothing while full screen on a variable refresh screen whose range holds the source rate, else only when the current rate is not a whole multiple of the source rate, then the
// fastest mode that is), 2 match the source rate itself
void apply(NSScreen *screen, double sourceFps, int mode, bool fullScreen);
void restore();
std::string status(); // for the overlay
bool variable();      // the screen follows the source by itself (variable refresh), nothing was switched
bool mayVary();       // full screen on a screen with a refresh range: it may follow the presents, whatever the refresh setting and the source's rate
void modeChanged(NSScreen *screen); // the mode was changed by someone: read its rate again, touch nothing
double period();      // seconds between two refreshes of the screen as it runs now (variable: the shortest it can do), 0 = not known yet
bool couldVary();     // full screen on a screen whose range holds the source's rate: automatic would leave it variable, whatever is set
bool noMatch();       // source rate, and the screen offers no mode at it: its mode was left alone
// pure, for apply and --self-test: whether a variable range lo..hi (refresh intervals, s) takes fps in full screen, and
// which of the rates a screen offers at its size apply switches to for fps (mode 1 automatic, 2 source rate), -1 none
bool fitsVariable(bool fullScreen, double fps, double lo, double hi);
int pickRefresh(const std::vector<double> &rates, double fps, int mode);

}
