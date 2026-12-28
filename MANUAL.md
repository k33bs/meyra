<div align="center">

<h1>meyra manual</h1>

the full reference: every key and switch, what each does and costs, the measured numbers and their caveats.

[README](README.md) · [install](#install) · [presets](#presets) · [keys](#keys) ·
[every switch](#every-switch-by-menu) · [changelog](CHANGELOG.md)

</div>

meyra shows a game console on a mac through an hdmi capture card. little delay, a cleaner and sharper picture, and
generated in-between frames for 30 fps games.

you have a console, a capture card and a mac, and you want to play in a window without the picture trailing
behind your thumbs. that is the whole job. a frame is drawn as soon as it arrives. on the way it loses the game's
dither, gets upscaled and sharpened, and where the game only manages 30, every repeated frame is swapped for one
made in between, so it moves like 60. free, gpl. needs apple silicon and macos 14 or later, macos 26 for the
generated frames.

new here: the readme has the short way in. the same steps in full are here: [install](#install), then
[the first five minutes](#the-first-five-minutes).

## contents

- start here: [what it does](#what-it-does) · [install](#install) · [the first five minutes](#the-first-five-minutes) ·
  [what you need](#what-you-need) · [capture devices and vendor drivers](#capture-devices-and-vendor-drivers)
- day to day: [presets](#presets) · [keys](#keys) · [every switch by menu](#every-switch-by-menu)
- the long read: [what each thing does](#what-each-thing-does) ·
  [the gta6 weights and the others](#the-gta6-weights-and-the-others)
- upkeep: [updates](#updates) · [when something is off](#when-something-is-off) · [debug report](#debug-report) ·
  [known limits](#known-limits)
- under the hood: [building](#building) · [development](#development) · [some numbers](#some-numbers)

## what it does

- **low delay.** every frame is drawn as soon as it arrives. about 25 ms from capture to screen with frame
  generation off.
- **frame generation.** a 30 fps game arrives as 60 hz with every frame sent twice. meyra swaps each repeat for a
  frame generated between the two real ones (apple's low latency frame interpolator), so it moves like 60 fps.
  costs about 30 ms of extra delay.
- **cleaner picture.** removes the fine dither pattern many games add, upscales to the window with metalfx (or
  an edge-aware shader, or apple super resolution) and sharpens brightness only, with a limit so there are no halos.
- **correct levels.** video range and full range are detected on their own.
- **sound in step.** the source's audio is played delayed to match the picture, on the mac's default output or one you
  pick, at meyra's own volume.
- **even motion.** switches the display, while it runs, to a refresh rate the source divides into evenly.
- **a normal window.** discord, obs and screen sharing can pick it as a source, picture and sound.

the way a frame goes through it:

```
console --hdmi--> capture card --> real frames        a 30 fps game sends each one twice
                                       |
                                [noise filter]
                                       |
                               frame generation       each repeat becomes a frame made in between
                                       |
   levels -> dither removal -> [enhance net] -> upscale -> [banding] -> [look] -> [clarity] -> sharpen -> [grain]
                                       |
                                    screen            the sound is held back to land with it
```

steps in brackets are off until you turn them on. the generator works on the frames before levels and the rest
of that row; real and generated frames then both go through it. the status overlay (H) shows the same thing live: what
the frames of the last second really went through, in the order it happened.

## install

1. grab `Meyra-vX.Y.Z.zip` from the [releases page](https://github.com/k33bs/meyra/releases).
2. unzip it and drag `Meyra.app` into applications.
3. open it. macos will refuse the first time, because the app is not signed with an apple developer id. go to
   system settings > privacy & security, scroll down and click "open anyway", then confirm.
4. plug in the capture card with the console on. meyra picks it up, or asks which one if there are several.
5. on the standard capture route macos asks for camera and microphone access. say yes to both, a capture card
   counts as a camera and its sound as a microphone. the blackmagic driver route asks for nothing.

after that it updates itself, see [updates](#updates). or build it yourself, see [building](#building).

the short form, as the release notes have it: unzip, drag `Meyra.app` to applications, then system settings >
privacy & security > "open anyway" on first launch.

## the first five minutes

console on, capture card in, meyra open. on first launch meyra uses the capture device if there is exactly one,
otherwise it asks. it remembers the source and all settings. everything is in the menu bar, and the single keys
work while the picture has focus. you do not have to read any further than this table:

| key | what it does | why you want it |
|---|---|---|
| H | status overlay: compact, with the switches, off | says what is running, how late it is, and which key changes what |
| 1 … 9, 0 | presets | a whole set of picture and motion switches at once. 2 is the picture as it comes in. meyra starts out plainer than 1, see [presets](#presets) |
| / | compare | the original against the finished picture, so you can see whether any of this does something |
| Z | plain passthrough | all processing off, for when you just want the signal |
| G | frame generation | off for games where reaction time matters most. 3 is the preset for that |
| F | full screen | esc leaves it. on a variable refresh screen full screen also means much less delay (match display refresh on automatic). with an output rate, the one variable refresh screen tried did not follow it: a fixed 60 hz mode was smoother |
| W | next window size | 720p up to whatever fits the screen |
| space | freeze | holds the newest real frame while you flip switches on it |
| tab | record | what is on screen goes to a .mov in movies/meyra |
| ; ' | audio 5 ms earlier / later | for when lips and voices are off |
| ↑ ↓ \\ | volume up / down, mute | meyra's own volume, not the mac's |

> [!TIP]
> after every key one line says what is set now and what that does, so pressing things and reading along is a fair
> way to learn the rest. the menu items carry the same texts as tooltips.

then, as the mood takes you:

- 30 fps game, hud shimmers in motion: try preset 4 (smooth), or see [huds and still things](#huds-and-still-things).
- every ms counts: preset 3 (fastest), full screen on a variable refresh screen (match display refresh on automatic), and
  [the screen and the last few ms](#the-screen-and-the-last-few-ms).
- playing gta vi: presets 1, 8, 9 and 0 use a net trained on that game and nothing else.
- blacks look grey, shadows look crushed, or something else is plainly wrong:
  [when something is off](#when-something-is-off).

## what you need

| what | needs |
|---|---|
| meyra | a mac with apple silicon, macos 14 or later |
| frame generation | macos 26 or later. without it the menu item is greyed out, the rest works |
| apple super resolution | macos 26 or later, same as above |
| a capture device | any hdmi capture card macos can see |
| building | xcode command line tools (`xcode-select --install`), nothing else |

## capture devices and vendor drivers

every capture device works through the system's own capture interface, nothing to install. macos asks for
camera and microphone access the first time, because that is what capture devices count as.

a **vendor driver** is an optional second route to one maker's devices, through that maker's own sdk. worth
having when the sdk is quicker, keeps sound in step, or needs no permissions. meyra ships one, for blackmagic
decklink and ultrastudio devices. it is only used for those, and only when blackmagic's desktop video software
is installed. such a device then shows up twice in the source menu:

- `UltraStudio Recorder 3G (Blackmagic driver)`: sound in step with the picture, no permissions.
- `Blackmagic UltraStudio Recorder 3G (standard capture)`: like any other card. its sound arrives late on this
  route and plays about 50 ms behind the picture.

> [!NOTE]
> tested with an ultrastudio recorder 3g over hdmi at 1080p60. usb capture cards use the standard route and have
> not been tested yet.

got a card from another maker with its own sdk? see
[adding a driver for another maker](#adding-a-driver-for-another-maker).

source > format lists what the device offers. meyra opens 1080p by itself even where the device offers more; that
entry says (default) where system capture offers more than one format, the larger ones sit above it.

source > audio input: a card's sound is a separate audio device to macos, often with another name ("usb3 digital
audio" for "usb3 video"). automatic looks for it in this order and takes the first hit: the device macos links to the
card, the same name, the same id up to its last colon (blackmagic), the same usb vendor and product, the card's name
inside the audio device's id. never a microphone by default, never the default input. a camera (built-in, iphone, a
usb webcam with camera or webcam in its name) gets none on automatic: its own microphone out of the speakers feeds
back. a webcam without such a word is taken for a card, see [known limits](#known-limits). two devices that match
under one rule (two alike cards plugged in) go on to the later rules: the one left wins (two alike blackmagic units
told apart by the id). none left gives none, which is which cannot be told; the overlay's audio row then says "no
audio input: choose one in source > audio input". with an input open it names it and how it was found, next to the
output: "in step with the picture (input: usb3 digital audio, auto: same usb vendor:product; output: …)". the start
line in the log and the debug report say the same, or why none. `--list-devices` prints what automatic takes for each
device.

### too few frames from the card

cheap usb cards often cannot push uncompressed 1080p60 through: the format says 60, 20 or 30 arrive. meyra watches
for it on the standard capture route: under 70 % of the format's rate for 3 s, while the gpu keeps up and macos itself
drops next to nothing, means the card sends too few. then the overlay gets an amber line under the numbers, "the card
delivers 20 of 60 frames a second in this format: try ...", with what to try; with the overlay off the same text shows
once as a hint. the motion line says "the card sends only 20 of 60 frames a second" and cadence "(too few frames from
the card)". it clears after 2 s back at the rate.

- cameras are not watched: they lower their rate in low light.
- a card whose own timestamps come evenly at a rate games send (24, 25, 30, 48, 50 and their 1000/1001 kin) is passing
  the signal's own rate through: no hint, one line in the log says so. an even 20 of 60, or 60 with gaps, still counts.
- what macos really runs is read back after the start and again a second later: size, pixel layout and rate. if the
  size or rate is not what was asked, meyra sets it once more (up to three tries; a device that runs what was asked
  gets no second call), and if it still differs the hint says "macos runs the card at ..., not the chosen ...: choose
  the format again, and if it stays send help > copy debug report". the device's pixel layout alone (yuvs asked, 420v
  run) is left as it is and gets no hint: the output converts it to what meyra asks for anyway, and some cards (an
  elgato hd60 s+ on macos 26) send nothing more once the format is set again while they run. so the format is never
  set again over the device's own layout: a rate that differs there is set alone, where that layout takes it, else
  left with the hint. if frames came and then stop for 2 s after the format was set again (a size that differed),
  capture is started once more without it, once a start; no frame at all is no signal and left alone. the log has a
  line for each check, and the report shows what macos runs.
- every second the log gets a `capture` line: frames from the device, the spacing of its own timestamps, what
  avfoundation dropped and why (late, out of buffers, discontinuity, other), buffers without a picture, and the format
  macos runs. the overlay's now column shows "macos runs ..., asked ..." and "dropped ..." only when there is
  something to show.

- **layout** (experimental): where the format in use also comes compressed, source > format gets a layout section:
  **uncompressed (least delay)**, what meyra always used, or **compressed (mjpeg)**: the card sends jpeg pictures and
  the mac unpacks them. a little more delay, and some usb cards only reach their format's full frame rate this way.
  kept per source, also in source > choose source (the layout row, "automatic" and grey where there is nothing to
  choose). choosing one restarts the source. not tried yet on a card that offers it: how much delay the unpacking adds
  is open. if black looks dark grey (the overlay's darkest about 30), the card packs video levels as full range jpeg:
  the levels switch cannot undo that, uncompressed or a lower format can. a repeat can unpack a little differently, so
  with compressed and tolerant repeats off, "source sends no repeated frames" points at tolerant repeats (P).
- then a lower format, or a usb 3 port on the mac itself, no hub or dock.
- `--list-devices` shows every layout the device reports per size and rate, see
  [development](#development). for a bug report the [debug report](#debug-report) is better: it has all of it and
  more, without ids.

## presets

ten sets of picture and motion switches on the number keys. each starts from the same plain base, so a key always
gives the same thing; levels, colour, audio, window, display, gpu awake, the side bars, keep capture on time and
log where frames wait are left alone. vsync is
part of a preset: every built-in one turns it on, one of your own sets it as you saved it. the output
rate goes off, and its own switches (blend, real frames, ride out, even out, catch up, give way, line up, every in-between, enhance made frames) and the seven newer
block matching switches and shift through fades go back to their defaults, as do bring back detail and trust only vectors that come back, and
fit larger sources goes back on; a preset of your own saved
before v0.6.0 does the same, as it did not know them, and one saved before v0.7.0 sets catch up, give way, bring back
detail and trust to off, and one saved with v0.7.0 or before sets line up, every in-between and keep still things out of the search off and
fit larger sources on, and one saved before v0.9.0 sets shift through fades off. shift + a number key of the number row (⇧1 … ⇧0) saves the switches as they are over that slot, and again overwrites what you saved there. presets > remove my preset brings
that slot's built-in one back, restore built-in presets all of them. the overlay shows which one is on, and
"(changed)" once one of its switches is.

a new install starts with that plain base itself: dither removal, metalfx, medium sharpening, apple's frame generation on
the tick, every experiment off. to set it by hand: 3, G, then ] three times (with the built-in 3, not one of
your own saved on it). 2 is the picture as the source sends it.

| key | preset | what it is | delay |
|---|---|---|---|
| <kbd>1</kbd> | standard | a net trained on gta vi ("look 6x16 perc") on real frames, metalfx with supersample, medium sharpening, look middle, apple's frame generation on the tick, soft still rule, hud lock, no dither removal | |
| <kbd>2</kbd> | untouched | plain passthrough | |
| <kbd>3</kbd> | fastest | no generated frames, light sharpening | 0.6 |
| <kbd>4</kbd> | smooth | soft still rule, hud lock, better cut test | 31.5 |
| <kbd>5</kbd> | smooth, less delay | the same, early schedule | 28.9 |
| <kbd>6</kbd> | second generator | the second generator at 480 lines, soft still rule, hud lock, better cut test | 31.5 |
| <kbd>7</kbd> | second generator, less delay | the same, early schedule | 26.8 |
| <kbd>8</kbd> | GTA6 clean | a net trained on gta vi on real frames, light sharpening, soft still rule, hud lock, better cut test | 31.6 |
| <kbd>9</kbd> | GTA6 clean, second generator | the net and the second generator, early schedule | 28.9 |
| <kbd>0</kbd> | GTA6 everything | the net and most experiments at once, on the tick | 31.6 |

> [!NOTE]
> delay: ms from a real frame's arrival to its present call, on an m4 max with a recorded clip in a 2450x1378 window at
> 100 hz, the median of the runs. the capture card and the screen add their own. now and then one of the generating
> presets has a short spell of late generated frames, then the real frame stays up. 6, 7 and 9 need the second
> generator's files. 1, 8, 9 and 0 use a net trained on gta vi, on other games it may well do worse. 1 was not measured
> with what it holds since v0.9.0; the settings of a new install, which it held before, took 31.4.

## keys

work while the picture has focus. the overlay shows them too, next to what each is set to. a key that steps through
choices (W H R C M N S T I .) steps one back with shift.

| key | picture |
|---|---|
| <kbd>Z</kbd> | plain passthrough: all processing off |
| <kbd>R</kbd> | levels: automatic, video range, full range |
| <kbd>C</kbd> | colour: bt.709, srgb, the screen's own |
| <kbd>B</kbd> | dither removal |
| <kbd>D</kbd> | noise filter |
| <kbd>N</kbd> | next enhance net, then off. nets of over 64 passes (the still-picture one) are menu only |
| <kbd>O</kbd> | enhance on real frames only (experimental) |
| <kbd>Y</kbd> | steady enhance (experimental) |
| <kbd>M</kbd> | next upscaler, hashed filters included. apple super resolution only where the mac has it. shift + M the one before |
| <kbd>U</kbd> | supersample (experimental) |
| <kbd>[</kbd> <kbd>]</kbd> | sharpening down / up |
| <kbd>.</kbd> | look: off, mild, middle, strong (experimental). shift + . the other way |

| key | motion |
|---|---|
| <kbd>G</kbd> | frame generation |
| <kbd>I</kbd> | next frame generator: apple's, second at 480 lines, second at 720 lines, block matching, metalfx with motion vectors. without the second generator's files it is one stop, where return downloads them. shift + I the other way |
| <kbd>return</kbd> | download the second generator, only while it is chosen and not installed |
| <kbd>E</kbd> | frame schedule: early or on the tick |
| <kbd>S</kbd> | next rule for still areas in generated frames, shift + S the one before |
| <kbd>T</kbd> | generate at: full size, 864, 768, 720 lines. shift + T the other way: 720, 768, 864, full size |
| <kbd>⌥</kbd> + <kbd>T</kbd> | bring back detail from the real frames on, off. on also sets 1280×720, off leaves the size. a short line says which, or why it cannot (not a 1080p source, not apple's generator, macos too old) |
| <kbd>Q</kbd> | mark a hud area: the next drag on the picture always shows the real frame (esc cancels) |
| <kbd>L</kbd> | hud lock (experimental) |
| <kbd>K</kbd> | cut test (experimental) |
| <kbd>P</kbd> | tolerant repeats (experimental) |
| <kbd>J</kbd> | capture clock (experimental) |
| <kbd>V</kbd> | vsync |

| key | comparing, presets, window, sound |
|---|---|
| <kbd>space</kbd> | freeze the picture on the newest real frame, every switch but the noise filter still acts on it |
| <kbd>tab</kbd> | record what is on screen: start, stop. while the last 30 seconds are kept: save them |
| <kbd>shift</kbd> + <kbd>tab</kbd> | keep the last 30 seconds instead of recording from start to stop, and back |
| <kbd>/</kbd> | compare: original against final cut left / right, above / below, diagonal, side by side, stacked, then every stage, off (shift + / goes back) |
| <kbd>1</kbd> … <kbd>9</kbd>, <kbd>0</kbd> | presets: a whole set of picture and motion switches at once |
| <kbd>⇧</kbd><kbd>1</kbd> … <kbd>⇧</kbd><kbd>0</kbd> | save the switches as they are now over that preset, shift + a number key of the number row (again to overwrite, presets > remove my preset undoes it) |
| <kbd>H</kbd> | status overlay: compact, with the switches, off (shift + H the other way) |
| <kbd>F</kbd> | full screen (esc leaves it) |
| <kbd>W</kbd> | next window size, in full screen the next size the picture is made at |
| <kbd>X</kbd> | full screen keeps the window's resolution |
| <kbd>A</kbd> | audio |
| <kbd>;</kbd> <kbd>'</kbd> | audio 5 ms earlier / later |
| <kbd>↑</kbd> <kbd>↓</kbd> | meyra's volume up / down, 5 % a press (also the number pad's <kbd>+</kbd> <kbd>−</kbd>) |
| <kbd>\\</kbd> | mute meyra's sound, and back (the key next to return, by its place: # on a german keyboard) |
| <kbd>⌘S</kbd> | save a snapshot to pictures |
| <kbd>⌘R</kbd> | restart the source |
| <kbd>⌘0</kbd> | window at actual size |

## every switch by menu

the same switches again, by where they sit in the menu bar, with their defaults. the ones without a key are
menu only.

| menu | setting | key | default |
|---|---|---|---|
| source | device, input or format, audio input, restart source | ⌘R | |
| source | format > layout (experimental, only where the format offers both): uncompressed (least delay), compressed (mjpeg) | | uncompressed |
| source | keep capture on time under load (experimental, a blackmagic device's (blackmagic driver) entry only) | | off |
| source | save snapshot (png, to pictures) | ⌘S | |
| picture | levels: automatic, video range, full range | R | automatic |
| picture | colour: bt.709, srgb, the screen's own | C | bt.709 |
| picture | colour > real frames keep the source's colour detail, colour from brightness (experimental) | | off |
| picture | colour > colour read once (experimental) | | off |
| picture | colour > colour position (experimental): standard, blue left red right, measure this source and what it measured | | standard |
| picture | banding removal (experimental): off, low, medium, high | | off |
| picture | clarity (experimental): off, low, medium, high | | off |
| picture | noise filter (apple's temporal one, real frames only, ~10 ms a frame) | D | off |
| picture | stabilise (experimental): the frame before mixed in along the motion, real frames only | | off |
| picture | dither removal | B | on |
| picture | upscaling: plain, metalfx, edge-aware (fsr 1 or sgsr 1), hashed filters (experimental), apple super resolution | M | metalfx |
| picture | enhance (experimental): off, or a small neural net on every frame at any window size | N | off |
| picture | enhance: half precision (faster) | | off |
| picture | sharpening: off, low, medium, high | ] [ | medium |
| picture | enhance real frames only, steady enhance, supersample (experimental) | O Y U | off |
| picture | look (experimental): off, mild, middle, strong | . | off |
| picture | grain (experimental): off, light, medium, strong, full | | off |
| picture | side bars (experimental): off, grey, glow, glow with past picture | | off |
| picture | side bars: very dark, dark, medium, light (grey and glow); less soft, soft, very soft (glow) | | dark, soft |
| picture | side bars > fill the window with letterboxed pictures (experimental) | | off |
| picture | side bars > no stretch, stretch a third, stretch two thirds, stretch to fill (experimental) | | no stretch |
| picture | plain passthrough (all processing off, every frame shown as it came) | Z | off |
| motion | frame generation | G | on |
| motion | frame schedule: early, on the tick | E | on the tick |
| motion | frame schedule > guess ahead, no wait (experimental, for this session) | | off |
| motion | frame schedule > for guess ahead: brake off, soft, strong; holes stretched, keep the real frame, blended (experimental, for this session) | | brake off, holes blended |
| motion | frame schedule > for guess ahead: motion as found, smoothed, smoothed where sure; the whole step, 85 %, 70 % of it (experimental, for this session) | | as found, the whole step |
| motion | frame schedule > for guess ahead: keep the guess through a dropped frame, guess with the change of motion, real frame again where motion changes (experimental, for this session) | | on, off, off |
| motion | still areas in generated frames: exact match only, soft, by motion against contrast (two kinds) | S | exact match only |
| motion | generate at: full size, 1536×864, 1344×768, 1280×720 (apple's interpolator: smaller is faster and softer; metalfx: full size and 1280×720) | T | full size |
| motion | generate at > fit larger sources (apple's interpolator: a source over its limit gets a copy shrunk to fit) | | on |
| motion | generate at > bring back detail from the real frames, trust only vectors that come back (apple's interpolator at 1280×720 on a 1080p source, macos 26, experimental) | option + T (bring back detail) | off |
| motion | generated frame deadline: by the slowest, by the usual (early schedule) | | by the slowest |
| motion | show late generated frames a refresh later | | off |
| motion | frame generator (experimental): apple's interpolator, a second one from files you install, at 480 or 720 lines, block matching (no files), or metalfx with motion vectors (macos 26) | I | apple's |
| motion | frame generator > find the whole picture's shift first, find the shift through fades and flashes (with it), take one side where the frames disagree (block matching, experimental) | | off |
| motion | frame generator > find small fast things, go soft where the match is bad, take one side, steady, keep the followed character whole, keep still things out of the search, show a real frame across a cut, made frames as sharp as real ones (block matching, experimental) | | off |
| motion | output rate (experimental): off, every signal tick, every screen refresh, fixed 30 / 50 / 60 fps, times 2 / 3 / 4, times 2 following the gap, source rate (real frames only) | | off |
| motion | output rate > blend in-betweens instead of generating (experimental) | | off |
| motion | output rate > real frames: fewest (evenest motion), some, more, all (experimental) | | some |
| motion | output rate > ride out dropped frames: off, one tick (+17 ms), two ticks (+33 ms), three ticks (+50 ms) (experimental) | | off |
| motion | output rate > even out the game's late frames, catch up after a hiccup, made frames give way, line up with the screen's refresh, apple's generator makes every in-between frame, enhance the made frames too (experimental) | | off |
| motion | hud lock (experimental): what has stood still for a second keeps its real pixels in generated frames | L | off |
| motion | mark hud area, clear hud areas, show hud areas: up to 8 rectangles that always show the real frame in generated ones | Q | none |
| motion | cut test (experimental): scene cuts told by a coarse picture and its histogram, flashes let through | K | off |
| motion | tolerant repeats (experimental): a repeated frame may come back a few levels off (noisy usb cards) | P | off |
| motion | capture clock (experimental): presents timed from the capture timestamps, not from arrival | J | off |
| motion | skip only after a lasting backlog (experimental): a frame is skipped to catch up only after half a second behind | | off |
| motion | match display refresh: off, automatic, source rate | | automatic |
| audio | play audio, earlier / later by 5 ms | A, ; ' | on, 0 |
| audio | follow the picture's delay (experimental) | | off |
| audio | ride out sound stalls (experimental): off, small, medium, large, automatic | | off |
| audio | output: automatic or a device | | automatic |
| audio | volume up / down, mute | ↑ ↓ (⌘↑ ⌘↓), \\ (⌘\\) | 100 %, unmuted |
| window | show status overlay | H | on |
| window | enter full screen, actual size | F, ⌘0 | |
| window | window size: next size (720p, 900p, 1080p, 1440p, 2160p, whatever fits the screen) | W | |
| window | full screen keeps the window's resolution (scaled to the screen, the ratio stays) | X | off |
| window | freeze picture | space | off |
| window | compare: off, original against final (left / right, above / below, diagonal, side by side, stacked), every stage | / | off |
| recording | record what is on screen to a .mov, or keep the last 30 seconds and save them when asked | tab, shift + tab | off |
| recording | recording menu: size (as shown, 2160p, 1440p, 1080p, 720p), bitrate (by size, or 10 to 100 mbit), overlay and hint lines in the file, open recordings folder | | at most 1080p, by size, not in the file |
| presets | ten sets of switches, save the current ones over one, remove one of yours, restore the built-in ones | 1 … 9, 0; ⇧1 … ⇧0 saves | |
| meyra | vsync | V | on |
| meyra | take the screen buffer late, two screen buffers instead of three (experimental) | | off |
| meyra | game mode in full screen | | on |
| meyra | keep the gpu awake (uses more power) | | off |
| meyra | log where frames wait (for a log) | | off, on for a run with `--log` or `-frameLog` |
| meyra | turn meyra off: the capture device is let go and nothing is drawn, generated or played. the window and the settings stay, the same item turns it on again | | |
| meyra | check for updates, at launch, revert to previous version | | at launch: on |
| help | keyboard shortcuts, copy debug report, common problems and fixes (the readme's [help](README.md#help) in the browser), discord | | |

## what each thing does

the long read. one entry per switch: what it does, what it costs, and where it was measured, what came out.
grouped by what you are trying to fix, not by menu.

- [picture basics](#picture-basics)
- [upscaling](#upscaling)
- [enhance nets](#enhance-nets)
- [frame generation](#frame-generation)
- [output rate](#output-rate)
- [huds and still things](#huds-and-still-things)
- [cuts, repeats and timing](#cuts-repeats-and-timing)
- [the screen and the last few ms](#the-screen-and-the-last-few-ms)
- [sound](#sound)
- [window, overlay and comparing](#window-overlay-and-comparing)
- [side bars](#side-bars)
- [recording](#recording)

### picture basics

the plain end of the chain: getting levels and colour right, cleaning up before the picture is made bigger, and
what goes on after.

- **levels**: if blacks look grey or shadows look crushed, pick the range by hand. the overlay shows the darkest
  value seen: 16 on a black picture means the source sends video range.
- **colour**: how the picture's colours are handed to macos. bt.709 is the video standard, what the source says
  they are. on macos 27 it is shown the way a reference tv shows it (gamma 2.4): the darkest of the three, deep
  shadows, best in a dim room. srgb is the computer standard: the same numbers with lighter shadows and mid-tones
  (about gamma 2.2), easier in a bright room. the screen's own skips colour management: most saturated, and
  different on each screen. the tv curve for bt.709 was seen on macos 27; macos 15 and later most likely do the
  same, macos 14 is the open question (the colour spaces involved first appear with macos 15) and may show bt.709
  lighter. the debug report says how this mac shows it: `colour: bt.709 shows mid grey 128 as 121 on srgb` is the
  tv curve, about 140 the lighter one.
- **real frames keep the source's colour detail** (experimental, off, picture > colour): with frame generation on, real
  frames are shown from the copy made for the interpolator, which is 4:2:0: the source's 4:2:2 colour with every two
  rows averaged into one. so with frame generation on every frame has half the colour rows, real or made. this shows
  real frames from the source's own 4:2:2 colour instead (kept beside the copy, 0.06 to 0.2 ms of cpu a frame), and made
  frames take their real pixels (still areas, hud lock, hud areas) from it too; their repair rule for green that
  collapsed still decides on 4:2:0 (else it fired on green edges inside a row pair and pasted real pixels into right
  made frames: measured on made-up moving green bars, 0.41 % of the picture taken against 0.04 % without the switch, now
  0.04 %). that part needs shaders of its own, built in the background the first time (about 0.4 s; until then made
  frames take 4:2:0 real pixels) and costs a made frame 0.12 ms more with the gpu busy, 0.4 with it idling (1080p,
  m4 max). made frames stay 4:2:0, so real and
  made frames differ on coloured edges, at half the shown rate: measured on recorded clips, a real frame drawn from 4:2:2 against the
  same frame from 4:2:0 differs by more than 6 of 255 on 63 to 87 % of the pixels along saturated coloured edges (the
  99th percentile 2 to 12 levels over the whole picture), and in still places, where made frames take the real pixel,
  the share of pixels changing by more than 6 levels between a real and a made frame rose on every clip (0.002-0.7 %
  without it, 0.01-1.0 % with it). on recorded clips made 4:4:4 at half size real frames' colour came 1.7 to 3.9 db
  closer to the truth (chroma psnr). idle with the noise filter or a chain before the interpolator (real frames are
  shown filtered then), when no frames are made (real frames go up as they came), when the source sends 4:2:0 itself,
  and with apple super resolution (it makes 4:2:0 tiles of the picture again). it has had one look on one screen, no
  more.
- **colour from brightness** (experimental, off, picture > colour): the source sends colour at half the width (and with
  frame generation at half the height too). it is brought to full size from the four by four colour samples around each
  pixel and the brightness there: where colour and brightness change together, the colour edge is put on the brightness
  edge; where they do not, the plain blend as before. the method of chroma from luma prediction (see the notices). it
  works on every frame, real and made, before anything else, at the source's size, so its cost does not depend on the
  window: at 1080p on an m4 max, per real frame 0.15 to 0.2 ms more with the gpu busy and about 0.7 ms with it idling
  between frames; per made frame 0.31 / 1.44 ms, and 0.44 / 2.0 ms with hud lock and hud areas on. its shaders are built
  the first time it is turned on, in the background (about 0.4 s); until then frames are drawn the plain way and the
  overlay says "setting up". measured on recorded clips made 4:4:4 at half size (chroma psnr): on the test clips 1.6 to
  3.7 db closer to the truth than the plain blend; on the xbox recordings (see colour position) it adds +0.25 / +0.09
  db (cb / cr) over real frames keep the source's colour detail and 0.8 to 1.3 on made frames; on a made-up card of
  coloured text 2 to 12 db, depending on how the source thins its colour. with frame generation off part of its gain
  (about 1.2 db on those recordings) is only that it reads each colour sample as it is, where the plain path blurs it a
  little. where colour sits a pixel off its brightness, as measured in those recordings (blue-difference a pixel left, red-difference a pixel
  right), most of the gain goes unless colour position is set to match (blue left, red right): then the fit is made
  where the samples really sit (see colour position). brightness is untouched. it has had one look on one screen, no
  more.
- **colour read once** (experimental): without frame generation and the noise filter the source's 4:2:2 colour is
  read by the graphics chip's own 4:2:2 format, which already blends each colour sample into its neighbours, and then
  blended again: softer colour edges than the samples carry. this reads the samples as sent and blends them once.
  with colour from brightness on it has nothing to add and is not used: that reads each sample as sent itself (the
  overlay's colour from brightness row says so).
- **colour position** (experimental): where the two colour channels sit against the brightness. the standard puts
  both on the left pixel of each pair. seven recordings from one xbox through one blackmagic recorder (one game, one
  night) have the blue-difference channel 1 pixel left of that and the red-difference 1 pixel right (the same over the
  whole picture and in huds): coloured edges get a fringe, blue one way, red the other. "blue left, red right" reads
  them there. whether the console or the recorder does it is not known, and nothing else was measured: an rgb signal
  (converted to yuv by meyra, as the standard sites it), another card or another console needs standard unless it is
  measured the same. so it is kept for each source on its own (standard for a source never set), and it stays idle,
  with the overlay saying why, on an rgb signal, on a source that sends 4:2:0, and on a replayed clip (a test can apply
  it there with `-chromaReplay YES`). other numbers, sub-pixel, as launch arguments for the session: `-chromaCb ' -1'
  -chromaCr 1` (luma pixels, -2 to 2; a negative number needs the space in front, or macos takes it for a switch and
  drops it). on a source that follows the standard it makes the fringe, so only with a source that has it. made
  frames get it too. measured with a blue and a red impulse, colour steps and the recorder's own offset pattern:
  apple's interpolator moves colour right by 0 to 0.6 pixel and softens it a little, by place in the picture rather
  than by channel (the two channels within 0.2 pixel of each other on the same pattern; swapped, the move follows the
  place); metalfx and the second generator by under 0.05, the noise filter not at all (in a test harness, not in
  meyra's own pipeline: made-up 4:2:0 frames, the noise filter fed a clean picture, the second generator at one
  rung). none moves the two channels apart by anything like the 2 pixels the source has, so the same correction
  stays on for made frames. it works with the other colour
  switches: real frames' 4:2:2 colour is read at the same places, and colour from brightness makes its fit where each
  channel's samples really sit (measured with the offset put into the truth, made 4:4:4 at half size: on the xbox
  recordings, generation off, 46.6 / 49.0 db (cb / cr) with both against 45.1 / 47.7 with position alone and 42.2 / 44.5 with
  colour from brightness alone). the first time on (and after a change of numbers) the conversions are built again
  in the background (about 0.4 s); until then the picture is drawn without it.
- **colour position: measure this source** (experimental): tries to find the two numbers for the source that is
  running, so the preset need not be guessed. pick it and play something colourful that moves. it takes ten seconds or
  more; the overlay's "position, measured" row says how far it is, and the menu entry reads "stop measuring" for as long
  as it runs, also with the overlay off (picked then, it stops). nothing changes by itself.
  - **a sure result** becomes an entry of its own, "measured (blue -1.0, red +0.9)", and only picking that applies it.
    standard, the preset and the measured numbers can then be flipped to compare, without measuring again: they stay on
    offer until meyra quits, also when the source starts again (sound on or off, another format), when a new measurement
    runs and when that one is not sure. a new sure result takes their place, "forget the measured" takes them off the
    menu (that entry is there only while they are not the ones set); what is set stays set either way. a tick means
    these numbers are the ones set, so two entries have one where the measured numbers are the preset's or the
    standard's. what is picked is kept for the source like the preset, to a tenth of a pixel (the measurement is no
    finer; the picture is drawn at any fraction). measured numbers that were set are on offer again at the next start,
    but not where they are the preset's (-1.0, +1.0) or the standard's: only that entry is there then, ticked. with
    `-chromaCb` / `-chromaCr` at launch those are what is set at every start with them. they have a ticked entry of
    their own while they are set; clicking it saves nothing. each new pair of numbers builds the conversions once
    (above).
  - **how**: four times a second it copies 16 rows of the frame as sent and, on a thread of its own, tries both channels
    at 17 places from 2 pixels left to 2 right: in runs of 8 colour samples, how much of the colour does the brightness
    at that place explain. the best place, between the steps by a parabola, is the answer. it is sure when 10 seconds
    have passed, a pixel off the best explains at least 5 % less, the four quarters of the picture's width agree within
    0.25 pixel, four of five pictures lie within 0.25 of the whole, and all that has held for four new pictures in a
    row, the first of them at least the 16th with enough colour: so 19 different pictures at the least.
  - **how far**: it is sure up to about 1.25 pixels either way (made-up bars; 1.4 and 1.5 on two recordings). a source
    further off is "not sure", and told so.
  - **not sure**, with the reason, a minute after the start at the latest: too few different pictures, a picture that
    hardly changes, too little coloured detail, no place clearly best, the best place too far off, not the same across
    the picture (a game's own colour fringe points outward from the middle), pictures that disagree, it did not hold for
    long enough, the signal changed or the picture came late and too little time was left, or no picture came.
  - **another signal** while it runs starts it again, so two signals do not go into one result: a new size, a new format
    or a lost signal on a blackmagic device, a second without frames on any. the minute runs on. a card that scales
    everything to one size and never stops sending hides a change, and then both can go into one result: do not switch
    consoles while it measures. a finished result belongs to the signal it was measured on and stays on offer; measure
    again after changing the console.
  - **idle**, with the reason, on a source that sends 4:2:0, an rgb signal converted here and frames macos converts:
    there is nothing of the source's own to measure. a replayed clip can be measured, but no position changes its
    picture (without `-chromaReplay YES`) and none is saved for it; the line after picking one says so.
  - **what it was tried on**: seven recordings from one xbox, one recorder and one game, the same ones its limits were
    set on, and made-up pictures; a game's colour fringe was made up too. figures: the changelog. soft pictures read up
    to 0.11 pixel off. nothing of it was looked at on a screen or run on a live source.
- **dither removal**: many games add a fine checker or noise pattern to hide banding. upscaled and sharpened it
  turns into grain. this takes it out before anything else touches the picture. leave it on unless a game
  looks smeared in flat areas.
- **banding removal** (experimental, off): smooths the flat steps in skies, fog and dark gradients. **measured only, not
  seen on a screen.** not the same as dither removal: that takes out the noise a game hides its steps under, this takes out
  steps nobody hid. a game that does hide them has none: in seven recordings of one (its skies are full of fine noise) it
  changed little more than the see-through map in the corner, and you should see no difference there. it is for older
  games, films and squeezed video.
  - **low** takes steps of one and two levels of 255, **medium** up to about three, **high** up to about five. on made-up
    gradients at most 5 % of such a step was left, whatever the width of the bands (12 to 300 pixels at 1080p), up to 17 %
    with noise on them. a clean step bigger than that
    is left as it is; with noise on it it can come out a little harder than without the switch, then pick the next strength.
    a higher one is not stronger on small steps: on the
    recordings low changed the most.
  - texture and edges stay: something counts as a band when the picture goes one way in small steps with flat ground
    between them. up to a few pixels around text, wires and the horizon part of the steps can stay.
  - the steps are looked for before dither removal and the upscaler and taken out after them. metalfx
    draws an outline on every step, and a picture smoothed before it can only be kept in eight bits as a dither, which it turns into grain.
  - what is smoothed lies between two levels the screen can show, so it gets a dither of one level, fixed to the
    pixel: a still picture stands still. off below 540 lines.
- **clarity** (experimental, off): more contrast between things that lie next to each other, over some 30 pixels at 1080p.
  **measured only, not seen on a screen.** low, medium and high add about 9, 17 and 27 % of that contrast on seven recordings.
  strongest in the mid tones, nothing at black and white, brightness only, the picture as a whole gets at most 0.6 of a level brighter.
  - sharpening works on neighbouring pixels, this on patches. fine texture gains nearly as much.
  - it is held back at outlines: beside an edge of 120 levels medium leaves a glow of 3, as high as the upscaler
    alone does but twice as wide.
    edges of 20 to 50 levels keep more of it, 4 to 6 at medium and up to 9 at high. metalfx's own bright line along
    an edge gets stronger with it: turn sharpening down a step if edges look hard.
  - it is taste, not repair: no detail is added.
- **noise filter**: apple's temporal noise filter on the real frames. it compares each frame with the ones
  before it and averages out what flickers. costs about 10 ms a frame and is hard to see on a clean signal.
  worth trying on a grainy game, off otherwise.
- **stabilise** (experimental, off): the frame before, moved along the picture's motion and held to what is around
  each pixel now, is mixed in a little (at most 0.3 of each pixel). meant to steady edges, the effect is
  small. at source size after dither removal. it steps aside while frames are generated: only the real ones would
  be steadied. the motion comes from a block search in the shaders on a quarter size copy.
- **sharpening**: brightness only, colour is left alone, and limited so edges get no bright halos. off, low,
  medium, high. with an enhance net on, go lower; with metalfx upscaling medium is the usual pick.
- **look** (experimental, off): a tone curve and one factor on the colours, put on last, before sharpening. fitted on
  before / after videos of gta vi with the dlss 5 look. most of what makes that look is such a curve plus new
  lighting; the lighting cannot be had from a video signal, so only the curve is here. it changes brightness and
  colour, it adds no detail. **mild** is nearly the picture as it came with lower highlights and weaker colours,
  **strong** was fitted on one dark cutscene and makes daylight dull, **middle** is the mean of the two. fitted on
  one game, on uploads of a modded version of it: expect it to be wrong elsewhere.
- **grain** (experimental, off): fine grain added in the last pass, strongest in dark and mid tones, none in black and
  white. meant to cover the plastic look of areas dither removal, a net or a scaler cleaned out. light, medium, strong, full
  (0.25 to 1). off in plain passthrough.
- **plain passthrough**: everything off, every frame shown as it came, repeats included. for comparing, and
  for when you just want the signal. one thing is still done: when the display's queue has backed up (after the
  display changed mode, after a stall), one exact repeat is left out to clear a place, as with frame generation
  off. it used to be exempt and then ran two to three refreshes behind for good.
- **snapshot**: one processed frame as png in pictures, without the overlay. tagged with the colour setting (bt.709,
  or srgb also for the screen's own), as the recording.

### upscaling

several ways from the source's size to the window's. none of them adds detail; they differ in what they do to
edges and to grain.

- **upscaling** is how the picture gets from the source's size to the window's. it only runs when the window is
  larger than the source.
  - **plain**: bilinear. soft, free, changes nothing else.
  - **metalfx**: apple's spatial upscaler. sharpest, but it also sharpens grain and whatever dither is left.
  - **edge-aware**, **hashed filters** and **apple super resolution**: see below.
- **edge-aware (fsr 1)**: the easu pass of amd's fidelityfx super resolution 1 as a shader, then the usual
  sharpening. costs nothing worth measuring and runs with frame generation. sits between plain and metalfx:
  cleaner edges than plain, less grain and crunch than metalfx.
- **edge-aware (sgsr 1)**: snapdragon game super resolution 1, same idea in one pass. it only touches edges and
  leaves flat areas as plain, so grain stays as it came.
- **hashed filters** (experimental): ravu-lite (r3) in a shader. per pixel one small trained filter, picked by the
  edge under it (angle, strength, coherence), makes the picture at twice the size, which is then brought to the
  window like a net's (area filter or lanczos, the enhance menu's choice). cannot ring, can look softer than metalfx. the table is
  `resources/ravu-lite-r3.txt`, made by `tools/ravu2hash.py`; without a usable one it scales plain and says so in the
  log. supersample is idle with it.
- **apple super resolution**: apple's low latency super resolution scaler instead of metalfx. it only takes up to
  about 1280 pixels a side, so a 1080p frame goes through as two overlapping halves, scaled to 2880×1620, then
  down to the window. cleaner than metalfx (does not pick up dither or grain) but softer, and every frame waits
  for it: about 9 ms at 1080p, and one more cpu core busy. it shares the neural engine with frame generation
  and each slows the other, so with both on they take turns: generate, scale the generated frame, scale the
  next real one. that fits, and costs about 9 ms more delay than metalfx (45 against 36 ms measured). "run with
  frame generation" in the upscaling menu turns that off, then metalfx is used while frame generation is on.
  "pad edges" draws 16 mirrored pixels around each tile, because the scaler rings at the outer edge of what it
  is given. it falls back to metalfx while it starts (a few seconds the first time) and for sizes it cannot
  take, e.g. 4k.
- **supersample** (u, experimental, off): metalfx, fsr 1 or sgsr 1 scale to twice the window and every 2x2 block
  is averaged in linear light. softer, fewer scaler artefacts. idle (the stats line and overlay say why) with plain
  scaling, apple super resolution, a 2x enhance net, or a window no larger than the source.

### enhance nets

small nets run as shader passes, and the switches for how they run. which nets there
are, and how to add one, is in [the gta6 weights and the others](#the-gta6-weights-and-the-others).

- **enhance** (experimental, separate from upscaling): a small convolutional net run as shader passes on every
  frame, real and generated, also when the window is no larger than the source. it works on luma and makes the
  picture at twice the size; at a window of 2x or more that is shown as it is, below that it is filtered down to
  the window (area filter or lanczos, in the menu). while it runs it stands in for the upscaler chosen above;
  apple super resolution steps aside. sharpening still comes after it. every `*.net`
  file in `resources/nets` is one entry, see the readme in that folder for the format, and so is every one in
  `~/Library/Application Support/Meyra/nets/` (one with a name that is there already is left out). what ships is in
  "the gta6 weights and the others" below. on a clean 1080p signal the difference is small. "after dither
  removal" is the normal place; "before dither removal" and "after the upscaler" are there to compare.
- **half precision** (enhance menu, off): the net's layers of up to 24 features do their sums in 16-bit floats
  (the last layer stays in 32-bit). one run a frame it measured 1.2 times quicker on the 4x8 nets, 0.8 to 1.3
  on the 6x16 ones (1.04 in the middle: next to nothing), 1.25 on 8x24; 12x32 nets were slower that way (0.9)
  and are left alone.
  the picture differs from the 32-bit one by one level of 255 at most (two on artcnn ds), 0.05 to 0.2 rms.
  the first use of a net in either precision compiles its shaders; they are compiled layer by layer side by side
  (a 12x32 net: 0.7 s instead of 7) and kept in `~/Library/Caches/<bundle id>/nets` for next time.
- **enhance real frames only** (o, experimental, off): the net runs once per new real frame. what it added to
  luma is kept apart from the picture for the two newest real frames; a frame shown again gets it put back, a
  repeat or a generated frame gets it where its picture still matches the frame it was kept from (3x3, full to
  4.5 of 255, none from 9) and nothing where it moved. the newer real frame is run ahead when it arrives, so a
  generated frame takes the newer frame's first and the older one's where that does not match (net after the
  upscaler: older only). a 30 fps game then costs 30 net runs a second, not 60. the catch: on moving parts
  generated frames go without the net, real ones with.
- **steady enhance** (y, experimental, off): only what the net added is filtered over time, never the picture.
  the change kept from the real frame before is mixed in (weight exp(-dt / 80 ms), 0.66 at 30 fps) where the
  picture still matches there, held inside what the fresh change has in the 3x3 around; where the picture changed
  the fresh change goes out as it is. made for nets that invent detail. a net that mostly removes grain gets
  worse with it: its change follows each frame's grain, and a held one no longer cancels it.

### frame generation

the part that makes 30 move like 60, and the part with the most switches, because a generated frame is a guess
and a guess needs watching.

- **frame generation** only acts when the source repeats frames. 60 fps content is shown as it is (but for guess
  ahead on a 120 hz screen, below). one cpu core stays busy while it is on. turn it off for games where reaction
  time matters most.
- **frame generator** (experimental): who makes the frames in between. **apple's** is the interpolator that comes
  with macos 26: it runs on the neural engine, takes about 11 ms a frame whatever the gpu is doing, and softens
  the picture a little. the **second generator** is a small flow net that runs on the gpu: it works out where
  each pixel moves on a shrunk copy (480 or 720 lines) and then moves and mixes the two real frames at full size,
  so what it gets right stays as sharp as the real frames. **block matching** needs no files and no net: blocks are
  matched on the gpu from coarse to fine and the two real frames are moved and mixed along the vectors.
  - the second generator is not part of meyra. its model is published under cc by-nc 4.0: noncommercial use only, with attribution.
    that does not go together with the gpl, so meyra ships none of it. choose it and it says so in one line: return
    (or the entry under motion > frame generator) fetches it, 1.6 mb, after saying what its licence allows (with a link to it), from
    https://github.com/getflyhigh/flyhigh-engine at one fixed commit, checked against checksums. nothing is fetched
    by itself. by hand works too: `graph.json`, `flyhighfg.json` and `flyhighfg.bin` (from the `models` folder there)
    go into `~/Library/Application Support/Meyra/flyhighfg/`. without them the overlay says "frame generator files
    not installed" and apple's stays in use. files that do not fit are refused with a reason, also in the log;
    choosing the generator again looks at the folder again.
  - **480 lines**: holds up best on fast pans, where apple's blurs foliage and thin things. small still things
    over fast motion (hud icons, overlay text) can double; a still-area rule or hud lock takes care of most.
  - **720 lines**: finer on slow and moderate motion, but its reach is shorter and it breaks up on fast pans.
  - it shares the gpu with scaling, enhance nets and whatever else is running, so its time moves with the load
    and late generated frames are far more likely than with apple's. on a free gpu 6 ms a frame at 480 lines
    against apple's 11 (on the tick the delay comes out the same, on the early schedule about 2 ms less); on a gpu another job
    had busy 24 to 31 ms, and four of five of its frames too late to be shown (the real frame then stays up).
    against real 60 fps frames: 34.0 / 35.7 db (480 / 720) to apple's 32.2 on moderate motion, 29.2 / 29.9 to 30.0
    on fast motion.
    starting it takes a few seconds, the picture is shown without generated frames meanwhile.
  - generate at is for apple's interpolator (metalfx takes full size and 1280×720) and is idle while the second
    generator is in use. still areas, hud
    lock, cut test and both schedules work the same with either. it needs what frame generation needs
    (macos 26, apple silicon). hidden, for tests: `-genModelDir DIR` reads the three files from another folder.
  - **block matching** (experimental): quicker than apple's, searches pans up to about
    160 px a frame, edges of moving things can tear. three switches under motion > frame generator, all off and only
    for it: **find the whole picture's shift first** searches the shift of the whole picture first and uses it as the
    start, for faster pans. a fast fade or a flash could send it the wrong way: by plain differences the darker part
    of the picture under a far shift beat the right one, and the whole made frame slid by up to 500 px (made-up, a 30 %
    fade a pair: 17.8 db against 34.4 without it). **find the shift through fades and flashes** (only with it;
    `-genShiftFade YES`) takes the brightness difference out before the shifts are compared, leaves out bars round the
    picture that are flat (one level along the whole line, within 1 % of the range) and stay as they are in both
    frames (black, grey or any level; a textured or decorative border counts as picture),
    and where one frame keeps less than about half the other's contrast or the two are more than 30 % of the range
    apart in brightness trusts no shift, as with it off. measured on made-up fades only (the picture made darker,
    brighter or shifted in level over one pair; a "flash" there is such a jump, never a single white frame between
    two others), nothing looked at on a screen: fades and jumps of any speed, also inside letterbox or pillarbox
    bars, black (16), grey (128) or light (200), came out within 0.11 db of shift first off; one fails: a 30 % fade
    inside a pillarbox on a picture 640 px wide (20.4 db, 20.3 without the bars left out; the same fade at 1080p is
    fine); a whip during a fade to black or white of up to half keeps the whip, during a jump in level of 50 % it does
    not; a cross-fade of more than about half in one pair still goes wrong (4 to 7 db under shift first off). with
    show a real frame across a cut on, a strong fade is taken for a cut either way and this changes nothing there.
    a whip inside bars mostly comes out better than with shift first alone (it no longer sticks to the bars),
    but one made-up case lost 4.4 db. ordinary motion the same to 0.01 db, 0.05 to 0.16 ms more a pair.
    **take one side where the frames disagree**: where the frame before and the one after
    disagree about what moves where, the side that fits its surroundings is taken instead of a double image. the
    method follows macframegen and zerofg (see `THIRD_PARTY_NOTICES.md`), the code is meyra's own. generate at is
    idle with it, like with the second generator.
  - seven more switches for block matching, all experimental and off, all measured on made-up scenes and recorded
    clips with a test tool, not judged by many eyes yet. none of them acts while blend in-betweens is on (see
    [output rate](#output-rate)):
    - **find small fast things**: the coarse levels of the search lose anything narrower than about two of their cells,
      so a character or a ball moving 30 px a pair or more came out as a ghost or in pieces. each finer level also
      starts from the coarser one's vector before it was smoothed, and where nothing fits, a second look about 64 px
      round the best (at 1080p). the search takes 2.0 to 2.6 ms a pair (m4 max).
    - **go soft where the match is bad** (output rate only, grey without one): where the frame before and the one after still disagree
      after both are moved into place, the made frame is a cross-fade of the two there, soft or doubled instead of torn.
      not at the picture's border, and less near the real frames. a made frame takes 0.4 to 0.7 ms (1080p,
      m4 max), the less moves the quicker.
    - **take one side, steady**: where something covers or uncovers what is behind it, the side to show is picked once
      for the pair and smoothed. the older take one side where the frames disagree picks per pixel and per made frame,
      and on moving edges that turned into noise; this one is meant to replace it. 0.4 to 0.5 ms more a pair.
    - **keep the followed character whole**: a still or slow thing in front of moving scenery (the character the camera
      follows) keeps its outline, ground only one of the two frames shows is filled from around it, and the picture's
      border is left alone. about 0.3 ms more a pair.
    - **keep still things out of the search**: what has stood still for about a second (the hud, the minimap, a logo)
      and the hud areas you marked are taken out of both frames before the motion is searched, filled in from the
      picture around them, and put back after the frame is made, as the two real frames have them (a hud that glows
      or flickers by a few levels comes back with its flicker). a fixed hud then no longer drags the
      scenery next to it to a stop, and its edges no longer smear into what passes behind. it keeps its own record of
      what stood still, so it works with hud lock off too (with hud lock on, hud lock still has the last word). a
      pixel that changes between the two frames by more than a few levels is never taken out. the frame generator
      line in the overlay says "nothing still" while nothing has stood still long enough: the first second or so, or a
      scene without a hud. on test clips with a hud over a pan the scenery within 32 px
      of the hud came out 1.2 to 1.4 db closer to the real frame. a character that stands still in front of a pan
      comes out exact, but one that only bobs a little can come out a little softer. about 0.8 ms more a pair.
    - **show a real frame across a cut** (output rate only, grey without one): when most of the picture fits no motion (a cut, a camera
      whip), the slots show the nearer real frame instead of a made one torn between two pictures, until most fits
      again.
    - **made frames as sharp as real ones**: a made frame is moved by fractions of a pixel and loses fine detail on the
      way, about 0.88 of a real frame's on the test clips. this gives it back (0.98), held inside what is around each
      pixel so nothing rings. a slightly wrong match gets sharper too. a made frame takes 0.85 ms, 0.2 to 0.5 ms
      more than without (the more moves, the smaller the gap; 1080p, m4 max). with an output rate
      most frames on screen can be made ones, which is when it matters most.
  - **metalfx with motion vectors** (experimental, macos 26, greyed where the gpu has no metalfx frame interpolation):
    apple's metalfx frame interpolator on the gpu. the media engine measures how each 16×16 block moved between the
    two real frames, the vectors are spread to every pixel and handed to it with a flat depth. against real 60 fps
    frames, moving pixels, nine clips: 32.6 db, apple's 31.2 at full size and 27.4 at 1280×720, block matching 33.6.
    on a second, larger set of clips with real footage the two came out about equal; on fades it was 4 to 8 db worse.
    about 6 to 8 ms a made frame at 1080p (about 5 with a 60 fps game), a chained pair up to about 8.4, a primed
    pair up to about 12, so late frames are likelier than with apple's. gpu figures depend on how busy the gpu
    already is. sources over 2560×1440 are refused (4k took 14 ms, at worst 23) and apple's runs. it keeps a history
    and wants every pair to follow the one before; after a gap (a pair not asked, a new size, the generator chosen
    again) it is primed first, about 2 ms more for that pair (up to 6). at a cut or a very fast turn it usually
    hands back the newer real frame unchanged: no made frame, the real frame stays up, and the
    overlay counts it as handed back, not late. 15 handed back in a
    row reset its history, 30 refuse it. it makes only the middle, like apple's. when it does not start or keeps
    failing, apple's takes over and the motion line says why. generate at 1280×720 works with it (about 4.4 ms,
    level with or a little slower than apple's there, 28.9 db, much softer); the other sizes are idle and T skips
    them. bring back detail is idle with it. seen on still frames: on a whip sharp torn chunks where apple's smears.
    edge guard: where a pan brings new picture in at the left or right edge, a block's match lies outside the older
    frame and the media engine's vector there is about 0 or the wrong way, which tore a band of pieces along that
    edge. those blocks take the motion from further in; a block still between the two real frames (a hud) keeps its
    own. a row whose motion reads under 4 px a pair is left as it is, but the media engine reads in steps of 2 px, so
    a 3 px pan reads 4 on some rows and is touched there (made-up 3 px pan: about 0.3 db lower at that edge). seven
    clips (pans, whips, a moving scene, a spin), 48 px bands: left 22.5 to 23.1 db, right 22.7 to 23.7, pixels off by
    more than 40 from 4.1 to 3.4 %, the inside and top and bottom the same. what stays: a soft smear about half the
    motion wide at that edge, some rows still wrong on very fast pans (about 90 px a pair), top and bottom as before,
    and a hud at a side edge can be pulled along a little (0.2 to 0.5 db in a hud box, by clip). a fast thing near a
    side edge moving inward can hand its motion to the background between it and the edge for a frame or two (seen
    on made-up scenes only). with black bars at the sides (a 4:3 game in 16:9) it does nothing: the tear at the
    picture's own edge stays. about 0.2 ms more a made frame (0 to 0.3 median). `-genEdgeGuard 0` on the command
    line turns it off for a run; a run log then says so. the method follows metalgoose (see
    `THIRD_PARTY_NOTICES.md`), the code is meyra's own.
- **generate at**: apple's interpolator is quicker on a smaller picture. this hands it a smaller copy of each
  real frame and scales the generated frame back up; real frames are not touched. full size takes about 11 ms a
  frame, 1536×864 about 7, 1344×768 about 6, and 1280×720 (its fast path, what "generate at 720p" was) about 3.6.
  generated frames get softer on the way down, seen most on fast pans: against the real 60 fps frames of two
  clips, 30.8 / 30.3 db at full size, 30.5 / 29.6 at 864, 29.9 / 29.1 at 768, 28.1 / 28.0 at 720. the in-between
  sizes are shrunk on the cpu (a plain area filter in six bands, about 0.6 ms). 1080p sources, and with fit larger
  sources (below) also a larger source the one shrink reaches near its shape (1440p: all three sizes; 4k, or a shape
  far from 16:9: none, it runs at the fitted size and generate at says so). it only
  saves delay on the early schedule, and there only with the deadline "by the usual" (below): by the slowest
  never waits less than 12 ms (6 while bring back detail acts). measured, real frame arrival to its present call: 30.6 ms at full size, 26.5 at
  864, 24.9 at 768, 22.6 at 720 (28.8 at 720 by the slowest).
  - **fit larger sources** (on): apple's interpolator has a size limit. macos 27 tells it (on an m4 max: 1920 a side
    and 1920×1080 in pixels; macos 26 has no query, and where macos 27's answers 0 the same is assumed), and the run log and the debug report say
    what it told. a mac can take less: where a session start is refused with a smaller pixel count (one m1 pro on macos
    26: "must not exceed 921600", 1280×720), that count holds for the rest of the run, the log and the report say
    "learned from its refusal", and a 1080p source is fitted too (1280×720, or a size near it the interpolator takes
    without padding; generate at 1344×768 and 1536×864 are over it there and run at the fitted size). with this off
    such a source makes no frames, and the overlay says to turn it on. a larger source (2560×1440, 3840×2160) starts a session and then fails every call ("not working
    for this picture"). with this on, such a source gets a copy shrunk to a size near its shape that the
    interpolator takes without padding (1440p and 4k: 1920×1080; 2560×1600: 1792×1120; 3440×1440: 1920×800;
    3840×1080: 1920×544), by
    the same area filter as generate at, and the made frame is enlarged back by position. real frames are not
    touched. measured on a fast 1080p clip enlarged to 1440p and 4k: the made frame is within 0.1 db of what the
    1080p source itself gets (28.98 against 28.91 db at 1440p) against the true middle frame. cost, each real frame
    on the render thread: the source is converted (which a larger source did not need before) and shrunk. at 1440p
    the two together take about 0.8 ms in the app (0.78 over 145 s of one run; the shrink is split in six bands, so
    other cores share it, and its cpu summed over them is not measured). at 4k about 2.9 ms (convert 1.5 + shrink
    1.4, in a test program, not in the app). the call at 1920×1080: 10.9 ms on average in the app at 1440p (13.7 the
    slowest call after the first second), 12-17 ms paced in a test program. looked at once on a screen: a 1440p clip replayed on one mac,
    full screen, 29.4 made frames a second from 30 fps content. not yet from a card, not at 4k. a source more than
    twice the fitted size either way, or with no size the interpolator takes near its shape (4096×2160, 3840×1440,
    3840×1620, 3840×2400, 5k and up), is not fitted: it fails as before, and the
    idle reason says that no size the interpolator takes is near its shape and at least half its size. apple's interpolator only: block matching and metalfx keep their own sizes.
    the overlay says "at 1920×1080 (fitted)". off: as before.
  - **bring back detail from the real frames** (experimental, off; apple's interpolator at 1280×720 on a 1080p source,
    macos 26, greyed otherwise): while apple's interpolator works on the
    720 copies, the media engine finds how each 16×16 block moved between the two copies. each 8×8 patch of
    the full size frames then gets that vector nudged by up to 2 pixels to where the two real frames match best along
    it, and the made frame is enlarged and given the real frames' fine detail moved along it (each real sample minus
    the 720 copy's at the same place, the two sides averaged), as much as the two matched, held between the made pixel
    and the two real ones. where the patch's motion is about none, no motion fits it as well, and the two real pixels
    agree, the real pixels are used. against real 60 fps frames, eight clips: of the sharpness lost between full size and 720, it
    brings back 59 to 65 % on three game clips with the still rule as it is by default, 53 to 60 % with the soft one
    (1536×864: 47 to 58 %; on a dithered one 89 / 61 %, the default still rule failing on the dither there, against
    41 / 50 %), 85 % on a clip that only one number was checked on (864: 52 %), and nothing on a whip so fast apple's
    own full size frame is no better than its 720 one. on a fast camera turn it is about level with 1536×864 (the
    made frame at 720 is wrong there, and moved detail cannot fix that). on moving things the frame to frame shimmer showed no difference
    to 720 alone that the measure could see; where nothing moves it can shimmer more than 720 alone. the vectors are
    made beside apple's call: about 0.7 ms more a frame than 720 alone, the slow 1 in
    20 about 1 ms more. the gpu part is waited for at most 3 ms, else that frame goes up at 720. once 20 frames in a
    row were made this way, by the slowest waits at least 6 ms instead of 12. idle while the noise filter is on (real frames are shown filtered then, and
    raw detail would be grain in the made ones only). a made frame whose vectors come too late goes up at 720 as before.
    <kbd>⌥</kbd> + <kbd>T</kbd> turns it on and off. on also sets generate at to 1280×720, off leaves the size as it is.
    the menu item only goes on at 1280×720; left on and greyed (another size, another generator, a 4k source) it is
    idle, and option + T or a preset turns it off. the method follows playglide, see `THIRD_PARTY_NOTICES.md`.
  - **trust only vectors that come back** (experimental, off, greyed unless the one above is on): a second set of
    vectors the other way, and a side whose vector does not lead back to where it started gives no detail. measured no
    gain: it changes pixels in every made frame, and the score by 0.01 db at most, down. kept to look at by eye.
- **frame schedule**: on the tick gives the steadiest motion. early shows frames a few ms sooner (about 3).
- **guess ahead, no wait** (experimental, for this session; motion > frame schedule): the schedules above hold each
  real frame back until the frame in between is made, and that one needs the next real frame first. this turns it
  round: a real frame goes up the moment it comes, and until the next one the screen gets a guess at where things are
  going, made from that frame and the one before. what it buys is delay: from a frame's arrival to its present call
  0.3 to 0.5 ms for a 30 fps game, against 33.7 on the tick and 28.8 early (runs without a window). the screen adds
  its own on top, the same for all three.
  - **what it costs in picture**: a frame in between knows both ends, a guess knows one. when motion stops, starts or
    turns the guess runs on for one frame, and where something moves off ground it covered nothing shows what is there.
    on seven test clips guesses were about 6 db further from the real frames than block matching's frames in between
    (27.5 against 33.6). they are sharper than those, being one frame moved and not two mixed. for the best picture
    leave it off.
  - **it flickers**: real frames and guesses take turns, and what is wrong in a guess comes and goes at the game's rate.
    seen on a screen with a 30 fps game at 60 hz, "a lot" of it. counted on seven recordings (small patches whose
    brightness or fine detail is off the real frames around them, and off otherwise from one guess to the next): 13.6 %
    of the picture, 6.0 with block matching's frames in between, 7.7 with frame generation off. dropped frames, hud
    lock, still areas and an enhance net on every frame are not what does it, and the vectors of the guess about a third of
    what it has over a frame in between. two picks below, motion and step, take some of it away.
  - **enhance real frames only: not with it.** the net then changes real frames and not what moves in a guess, and 11 %
    of the picture changes its brightness between the two (2 % with the net on every frame). run the net on both or on
    neither. a line says so when the two are switched on together, the switch itself is left alone. presets that have
    it on: standard and the three gta6 ones.
  - **a still camera** is where it shows most: something walking or sliding over textured ground that does not move keeps
    its back edge moving in the guess, its front edge only in part, so it gets narrower and wider again at the game's
    rate (over plain ground the front stays whole): 67 % of the front strip comes through at 6 px a frame, 17 % at 24
    (made-up scenes, motion as found; smoothed was not measured there). hud lock takes
    the rest where that ground has stood still for over a second. with the camera moving 67 to 99 % come through.
  - **where it acts**: a 30 fps game in a 60 hz signal, on any screen: one guess, halfway to the next frame, on the tick
    between; on a 120 hz screen three, at 1/4, 1/2 and 3/4. a 60 fps game on a 120 hz screen: one guess, halfway,
    between two ticks (three on a 240 hz screen by the same rule, not tried). a 60 fps game on a 60, 100 or 144 hz
    screen, or one with a variable refresh up to 100 hz: none, no refresh of the screen lies at a fixed place
    between two frames. a 20 fps game gets one guess a frame, a gap of more than four ticks none.
  - **it needs** frame generation on, the output rate off, no plain passthrough and no apple super resolution in turns.
    the frame generator does not matter: guesses are always made by block matching, the one picked stays picked and
    makes the frames again once guess ahead is off. with an output rate on as well the output rate decides and guess
    ahead idles; a line says so when either is switched on next to the other. while it is on, the overlay's frame schedule row is its own:
    "on", the brake, how much of the picture was a hole, the picks; or "idle: " and why: needs frame generation,
    passthrough, the output rate decides, super resolution in turns, block matching does not run here (its size, memory), generator not running, no
    steady frames now, needs a screen at twice the frame rate, a cut, fast motion. early, the generated frame deadline
    and late frames a refresh later decide nothing meanwhile. nothing of it is saved: every start has it off and its
    picks as below.
  - **what still works with it**, as each is set: find the whole picture's shift first, keep still things out of the
    search (a hud comes out as the real frame has it), hud lock (but see a still camera, above), hud areas, cut test.
    across a cut there is no guess, with the cut test off the plain one still looks for cuts.
  - **what is left out of a guess** whatever is set, the settings stay: find small fast things (46 % more torn patches in
    guesses, on all seven recordings), keep the followed character whole (more loose pixels), and the other switches
    of block matching, which are for frames in between. still areas is always "soft" in a guess: the other rules took a
    moving thing's front edge away over plain ground.
  - **motion for guesses**: **as found** (chosen for now) is block matching's own, a vector for every pixel. it flips
    between neighbours and from pair to pair, and edges and fine texture crumble. **smoothed** goes by one bent surface
    through the search's coarser field (a point every 16 px): edges bend instead, flicker 10.4 %. small and thin things go
    along with what is around them, there are half as many torn patches again by count (nearly twice as many with no dither removal and
    no sharpening either), and it finds no holes, so those picks do
    nothing. **smoothed where sure** takes the smooth motion only within 4 px of what was found: flicker 12.4 %, torn
    patches as before. both read the picture with a crisper kernel, which alone gives 12.9 %. for guesses only.
  - **the step**: **the whole**, **85 %** or **70 %** of the way to where the guess would go. everything wrong is smaller
    then, and so is the step: flicker 12.3 and 11.6 %, the motion 10 and 29 % less even. with smoothed 9.9 and 9.7 %.
    comes on top of the brake.
  - **keep the guess through a dropped frame** (on): a game frame that comes late, or not at all, leaves the last guess
    up for one more game frame. off: the real frame shows again, which is a step back in the middle of motion. where motion
    really stopped the wrong guess stands that much longer. a late frame that is not quite a repeat (a spinner, a noisy
    card) still shows the real frame. most 30 fps games move their picture a fixed step a frame,
    late or not, so the guess after a frame one tick late goes as far as any other.
  - **holes**, the ground just uncovered: **stretched** from what is beside it (torn edges on moving limbs), **keep the
    real frame** (its own pixel there: the thing that moved away stays behind as a second copy), **blended**, half of
    each (chosen: the fewest stray patches, a faint double edge). what slides in at the picture's edge is always the real
    frame's own pixel.
  - **brake** (off): **soft** shortens the guess by as much as the camera slowed over the last frame, **strong** by the
    square of that, both to nothing when it turned round. they put guesses nearer the real picture where a camera slows
    (1.4 and 1.9 db there, 0.3 and 0.5 db worse in steady motion), and made the motion a little less even (strong on
    all seven recordings, soft on five). try strong where stops overshoot.
  - **guess with the change of motion** (off) goes on with how the motion changed since the pair before: 3 % more even,
    16 % more torn patches. **real frame again where motion changes** (off): no overshoot, a step at the game's rate
    instead; less even.
  - the picks are the best trade between even steps and stray patches among all 288 combinations, on seven recordings of
    one 30 fps game with frames made to come late as often as in a real session (28 real frames a second). judged by numbers: how even the steps
    are on the way to the screen, how much of a guess belongs nowhere, how sharp it is. steps back went from 4.7 a
    second to 0.2, all of it from keeping the guess.
  - with the noise filter a real frame waits for the filter (about 10 ms) and guesses are made from the unfiltered one,
    so grain can pulse. an enhance net runs on every frame that goes up, guesses too (not enhance real frames only,
    see above). that counts most with a 60 fps game on a 120 hz screen, 120 frames a second with 8.3 ms for each. gpu time a frame,
    1080p to 1440p, three runs each without a window: 1.5 to 1.8 ms without a net, 5.4 with fsrcnnx 8-0-4-1, 7 with
    artcnn c4f16. no guess came late with either; a bigger net has no room there.
  - **cost**: a guess takes about 1 ms of gpu at 1080p with the gpu busy, 3.8 to 4.5 ms at a 30 fps game's pace, where the
    gpu clocks down in between; about what a frame in between costs. motion smoothed adds 0.04 and 0.2 ms, smoothed
    where sure 0.07 and 0.3, a shorter step nothing. between ticks at 120 hz it has 8.3 ms.
  - **looked at**: once, one 30 fps game on one screen at 60 hz. the 120 hz cases ran without a window only (about 1 guess
    in 100 late where frames are dropped, fewer without), not on a screen.
  - the method follows published work on frame extrapolation, the brake, keeping the guess, a smooth field and a shorter
    step follow mirage-for-pxplay; see `THIRD_PARTY_NOTICES.md`. the code is meyra's own.
- **generated frame deadline** (early schedule): how long after a real frame arrives its generated frame is
  waited for. **by the slowest** (as it always was): the slowest frame of the last few seconds plus 2.5 ms, and
  never under 12 ms (6 while bring back detail acts, above). safe, but one slow frame holds every frame back, and the second generator on a shared gpu
  nearly always has one. **by the usual**: the time 95 in 100 of the last 120 frames were made in, plus 2 ms, no floor
  (still at most 15 ms). a quick generator then gets its frames up sooner, and about one in twenty comes too late
  and is left out (or shown a refresh on, next switch). with apple's interpolator at full size it changes next
  to nothing: its frames all take about the same.
- **show late generated frames a refresh later**: a generated frame that is not ready when it is due is shown
  when it comes, as long as a whole refresh of the screen still lies between then and its real frame. that needs
  a screen that refreshes faster than the source sends: 100 or 120 hz, or variable refresh in full screen (match
  display refresh on automatic). on a
  60 hz screen with a 60 hz source the next refresh is the real frame's, there is no room, and the frame is left
  out as before (the overlay shows the switch amber, idle).

### output rate

frame generation as above makes one frame between two real ones, and only when the source sends every frame twice.
the output rate (motion menu, experimental, off) plans the screen's frames on its own: each slot shows the game as it
was a fixed delay ago, a real frame where that lands on one, a made frame at that point between two real ones where
it does not, or the newest frame held when the next is not in yet. so a game that dips to 25, runs unlocked at 40 or
sits at 30 on a 100 hz screen still gets even motion. all of it was built and measured on replays and a handful of
runs on one 100 hz screen; read the numbers with that in mind.

it needs frame generation on (so macos 26), and a source the path takes (uncompressed 4:2:2, which every route meyra
has delivers). otherwise the menu items are grey and the overlay row says why. off is always there as the way back.

- **every signal tick**: a frame on every tick of the signal, 60 a second from a 60 hz signal, every gap between two
  real frames filled however long it is: dips under 30, unlocked rates. needs a screen at the signal's rate or variable
  refresh.
- **every screen refresh**: a frame on every refresh at the screen's own rate (100, 120, 144 hz); most of what you see
  is made. the display is left at its rate and match display refresh is grey. on a screen a little off the source
  (60.00 hz for 59.94) nearly every frame is made, at a point that rolls through the gap every 16 s, and the delay is
  about a refresh more. at 100 hz it leaves out a frame now and then (0.4 to 0.8 a second measured). with apple's
  generator (or the second one, or metalfx) it looks uneven on a screen that is not a multiple of the game's rate (100 hz
  with a 30 fps game): it makes only the middle frame, the other refreshes show the nearer real one. pick block matching or
  blend there, or another rate, or with apple's turn on apple's generator makes every in-between frame (below). for a
  30 fps game with apple's a 60 hz mode is better: times 2 or 3 (below), or fixed 60.
- **fixed 30 / 50 / 60 fps**: that many frames a second at even times, whatever the source sends: 25 or 40 fps filled to
  60. needs a screen at a multiple of it or variable refresh; fixed 60 on a 100 hz screen cannot be even (10 and 20 ms
  steps on the glass). 50 is untried on a screen.
- **times 2 / 3 / 4**: that many times the source's frames, evenly spaced in every gap. **times 2 following the gap**:
  twice the usual rate, and as many made in a longer gap as fit it, meant to keep the output steady when the game dips.
  frames never go up faster than the screen refreshes: a times mode the screen cannot take is thinned, down to real
  frames only (60 fps content on a 60 hz screen), and the overlay says "the screen takes n /s".
- **a 30 fps game on a 60 hz screen**: times 3 or times 2. the screen takes two frames a gap, so times 3 is thinned
  to two, as times 2: the real frame and one at the exact middle, which is what apple's generator makes anyway. on one
  30 fps game that gave 30 real and 30 made frames a second in every run, steps even to 0.01 ms, about 30 ms less delay
  than fixed 60 with even out, and it needs neither even out nor every in-between. fixed 60 with even out settles at
  start where its frames land between the game's, and that differs from run to run: in three runs the steps were off by
  0.7, 1.1 and 2.2 ms typically, and the mix went from 30 real + 30 made to 30 made + 30 nearest real. it showed.
- **source rate (real frames only)**: nothing made, each real frame a fixed delay after it came, as even as the
  source sends them. not the source rate under match display refresh, which sets the screen's rate.
- **which generator fills what**: block matching makes a frame at any point. apple's interpolator, the second
  generator and metalfx only make the middle; the other slots then show the nearer real frame, and the overlay says
  "apple's and the second generator make only the middle: pick block matching or blend" (with metalfx: "the metalfx
  generator makes only the middle: ..."). with apple's generator makes every
  in-between frame on, apple's makes the quarters (below) and that line goes, or says why it is idle.
- **blend in-betweens instead of generating**: the frames in between are a cross-fade of the two real frames by time.
  no motion to get wrong, softer, little gpu time. works whichever generator is chosen, but it is the block generator's
  code: if that cannot start, nothing is made and the motion line says why.
- **apple's generator makes every in-between frame** (experimental, off; apple's generator at generate at 1536×864 or
  smaller): apple's makes 1/4, 1/2 and 3/4 of a gap, not only the middle, in one go: the 1/4 and 1/2 come out together,
  the 3/4 a little later, each goes up as soon as it is out. every slot shows the nearest of the three; a slot within an
  eighth of a gap of a real frame shows the real one. what that means per rate:
  - times 2, every signal tick (30 fps game, 60 hz signal), fixed 60 at a steady 30: the middle, as without it.
  - times 4, every screen refresh at 120 hz, fixed 120: all three, each on its time.
  - times 3: 1/4 and 3/4 instead of the thirds. the steps go 1/4, 1/2, 1/4 of a gap, each frame a twelfth of a gap
    (3 ms at 30 fps) off its time. on a 60 hz screen times 3 is thinned to the middle, as times 2.
  - every screen refresh at 100 hz (or 144) from 30 fps: every slot a made frame or a real one, but each up to an
    eighth of a gap off its time (4 ms at 30 fps): a little uneven, far less than the real frames it shows without
    (simulated, 30 fps with a dropped frame a second, 120 s at delays of 1 to 33 ms: 390 to 403 made without it,
    4410 to 4421 with it). on a screen, 30 fps game on 100 hz, it still looked choppy on camera pans. at 100 hz a 30
    fps gap needs tenths and apple's makes quarters: at 1280×720 about 40 of 100 frames a second were still up to 4 ms
    off their time. at 1536×864 a call took about 19 ms, near two 10 ms refreshes, and 29 of 98 landed 9 to 19
    ms off. for a 30 fps game use a 60 hz mode instead: times 2 or 3, or fixed 60 (above).
  - times 2 following the gap: up to three in a long gap, at the quarters.
  - even out the game's late frames, mostly at a fixed rate: this is where it changes the most. even out lets the
    slots sit wherever the capture's delay puts them in the gap, often off the middle, and that moves with the delay.
    without this switch apple's makes a frame only for a slot within 2 % of the middle; the others show the nearer
    real frame, up to half a gap (16 ms at 30 fps) off. on replays of a recorded 30 fps run and of made-up 30 fps
    sources, fixed 60 on a 100 hz screen, over delays of 1 to 17 ms from a frame's arrival to meyra having it
    (simulated): apple's made a median of 0.1 to 6 % of those slots, up to 96 % at a lucky delay; with this switch a
    median of 81 to 99 %, about half at the least lucky (the slots near a real frame show it). with a dropped frame a
    second, 120 s at delays of 1 to 33 ms: 66 to 241 made frames without it, 2245 to 3210 of about 3590 with it.
    the frame shown is then the
    nearest quarter: a median 1 to 4 ms off its slot's time, at most an eighth of the gap (4 ms at a steady 30 fps,
    more in the long gap round a dropped frame). most pairs then ask the middle alone (no extra cost) or 1/4 and 3/4
    (as much as all three).

  which size: generate at 1536×864 (a 30 fps game: as before, nothing changes), or 1344×768 for a 60 fps game
  (below). at 1280×720 the quarters are softer: on one test clip they scored 26.9 db against 27.3 and 27.1 for the
  real frames shown without this switch, so a made frame there is no better than a real one a
  little off its time. 1536×864 softens the middle too: 29.7 db against 33.3 at full size on the same clip. so it is
  worth it only where slots fall off the middle: times 3 and 4, every screen refresh at 100 or 144 hz, even out. at
  times 2 or every signal tick it changes nothing but the size.

  where the quarters are not enough: a slot between two quarters still shows a frame up to an eighth of a gap off its
  time, a small unevenness that can show on a fast steady pan. block matching makes each slot at its own time, and
  blend has no motion to get wrong: pick one of them where the steps must be exactly even, at full size (idle there),
  and for a 60 fps game at 1344×768 or 1536×864, where only some of the quarters fit a 16.7 ms gap (the middle and
  3/4). at 1536×864 that is hit and miss: it sits about 1 ms under the line, and a slow start or a slow spell leaves the
  middle alone for a second or two. for a 60 fps game use 1344×768.

  the cost: apple's makes the middle first, each quarter one step after it, 1/4 and 3/4 one after the other, and hands
  them over in order. at 1280×720: the middle alone 3.6 to 4.7 ms, one quarter (with or without the middle) 6.6,
  1/4 and 3/4 (with or without the middle) 9.8; at 1536×864 7, 13.6, 20.3; 1344×768 about 6, 11, 16.5. the delay
  rises by up to the first frame's extra: about 3 ms at 1280×720, 5 at 1344×768, 7 at 1536×864 (measured offline).
  while pairs with quarters are more than 2 % of all (until under 1 %), the delay is set by theirs, the
  whole time and on every pair, not only on theirs: about 5-6 ms more at 1536×864, 2-3 at 1280×720, held steady
  rather than jumping by that much as a few of them come and go (simulated, 1536×864, a 30 fps game dropping 1 to 3
  frames a second: 16-17 ms where it jumped between 10 and 16). a 30 fps game with even out asks quarters on most
  pairs anyway: its delay is theirs either way, nothing changes there. and
  the neural engine is busy much more: with even out at 1536×864 about half of each second. at full size (1080p) all
  three would take 32 of the 33 ms a pair has: it is idle there and says so. a pair whose frames would not all be out
  2 ms before the next pair is due gets the most of them that are (60 fps content at 1536×864: the middle and 3/4,
  about 1 ms under that line, hit and miss as above), else the middle alone, as without. the time it goes by is the 90th of
  the calls of the last 2 s (up to 16), leaving out a session's first call and one after a pause (slow to wake); one
  pair in 30 that it cuts asks what the size's usual time allows, where that is more (not while detail from the real
  frames acts); its time counts only if it is under the one in force, so it can open the rule but not keep it shut.
  such a pair, and the first with quarters after none fitted, stay out of the times the delay is set by (cold, they
  would raise it for every pair). so one or two slow calls among the last 16 do not keep the quarters out; three do,
  until they are 2 s old. while it cuts,
  the overlay says "middle only now" or "some quarters left out now", and so does the log's line each second. detail
  from the real frames is idle on every pair while it makes quarters (any in the last second), so made frames do not
  go sharp and soft from pair to pair. the first calls after each start are checked (a frame written, not a copy of a
  real one, not flat); a failure turns it off until frame generation is off for a few seconds, with a log line and the
  reason in the overlay. a call not done within twice its usual time and 20 ms (at most 100 ms) is given up and a new
  session takes over (the old one is ended once its call is done). three calls that did not finish in time within 10 s
  turn it off until frame generation is off for a few seconds, as a failure does; two calls given up on that were
  still running 3 s later turn it off until meyra is started again. the overlay and the debug report say which.
  block matching still scores higher on test clips.
- **real frames** (fewest, some, more, all): only where the screen's rate is not a whole multiple of the game's (30 on
  100 hz, 25 on 60). a slot this close to a real frame shows the real frame rather than a made one a little off its
  time: fewest within 5 % of a gap (a step at most 1.6 ms off; 30 fps on 100 hz: 10 of the 30 real), some within 10 %
  (the default, 3 to 4 ms off, 20 of 30), more within 15 % (4 to 6 ms, all 30), all at the nearest slot (up to half a
  refresh off). more real frames: fewer made ones and their faults, a little less even motion. a whole multiple (30 on
  60 or 120) shows them all whatever this says.
- **ride out dropped frames** (off, one, two, three ticks): delay held on purpose. a tick is one frame of the signal,
  17 ms at 60 hz. without it a game frame that comes late holds the picture once, the delay rises, then falls back with
  a short speed-up. with it the late frame is still in time and the longer gap is filled with made frames at even
  steps: no hold, no rise, no catch-up. one tick covers a frame a tick late (a 50 ms gap at 30 fps) and capture jitter;
  two cover a missed frame (66 ms, the one before shown twice); three a game that misses two in a row (100 ms) holds one
  slot, not two. on replays of a 30 fps game dropping a frame a second, at fixed 60: one tick took the 50 ms case from
  60 holds a minute to none; the 66 ms case needed two (119 to none). the price is that delay all the time, and the
  overlay's delay says how much of it is held: "(33 held for drops)". seen on a screen: one tick was enough for one 30
  fps game (16 late frames and 16 uneven gaps in 27,000) and about 21 ms quicker than two.
- **even out the game's late frames** (needs ride out; with every signal tick, every screen refresh or a fixed rate):
  most 30 fps games move their picture a fixed step a frame, late or not (measured on one: a 50 ms frame moved as far
  as a 33 ms one). shown by when it came, such a frame crawls at two thirds speed for three refreshes: a rattle on near
  detail while turning. with this, each frame is shown one step after the one before, the content plays a little slower
  while the game is late (eased over a third of a second) and the delay floats inside the ride out. on replays of three
  traces of that game the speed error fell from about 10 % to 3 to 4 %. what it costs, plainly:
  - more delay: about a tick and a half more at the same ride out. at two ticks and fixed 60 the picture sat 48 to 109
    ms behind arrival, mostly about 84.
  - nearly every frame on screen is a made one (about 58 of 60 a second, against 30 without), so made frames' faults
    show more, and they look softer: made frames as sharp as real ones is worth turning on with it. real frames is
    held to 2 % of a gap under this switch, whatever it says.
  - the sound is not stretched: it stays at the mean while the picture swings around it, up to about 30 ms either way
    for a moment. untested by ear.
  - wrong for a game that catches up after a late frame (moves by the time passed): that one gets the rattle instead.
  - a missed frame (66 ms and more) and a freeze go by arrival as before.
- **catch up after a hiccup** (experimental, off; every screen refresh, or a fixed rate with ride out; not with even
  out. every gain below was measured in simulation only, on replays of recorded timings, not yet on a real screen): a hiccup of ours (a frame
  late in meyra, a short stall) can leave the delay a refresh higher than it needs to be. at a fixed rate it stays
  there for good, the slots stuck on the later of two points; at every screen refresh it stays up to 30 s on a "60"
  screen that runs 59.97. a hiccup is meyra's own: a frame handled late after it came in. a capture that delivers
  late (a usb card's bursts) moves both and does not count. at every screen refresh the hiccup's frame is kept out of
  what the delay follows, so it falls back in seconds as after any other frame. at a fixed rate the delay steps back to
  the earliest that still holds: after two seconds a refresh over it, down over a third of a second, the content that
  long 5 % slower (steps off by at most 7 ms). at most once in 5 s, and only where the most budget of the last minute
  fits; when the delay has to rise again within 30 s of a catch-up, the next waits twice as long, up to 5 minutes, and
  one that holds 30 s halves it again. a hiccup that comes again within a minute is a series: it then stands aside
  until two quiet minutes, as without it. the delay it keeps may sit up to a tenth of a refresh under what ride out
  asks for (1.7 ms at 60 hz), never under the most a frame needed lately. greyed with even out on: there the delay
  floats in the cushion by design. on replays (simulated) a recorded run with a stall at 90 s came back from 95.7 to
  86.6 ms, and the share of stuck runs after a one-off stall went from up to 44 % to none. the delay on the glass is
  still to be measured at the screen. the rule follows zerofg, see `THIRD_PARTY_NOTICES.md`.
- **made frames give way** (experimental, off; times 2 / 3 / 4 and times 2 following the gap, or the output rate off
  on the early schedule with frame generation, not in turns. every gain below was measured in simulation only, not
  yet on a real screen): a made
  frame that would push the game frame after it to a later refresh is left out, so game frames are never shown later
  because of a made one. it trades made frames for delay. the times modes hand a made frame over late after a dropped
  game frame (the screen takes one a refresh, the cap holds it past its due), the real one lands a refresh late and
  the queue keeps it. with this that made frame goes: on a game that drops a frame a second about 3 % (times) to 8 %
  (times following the gap) of the made frames go and the delay to the glass fell from 61-73 to 53-61 ms (simulated), also with the
  hand-over a few ms late. the wait does not vanish: the real frame waits in the screen's queue instead of in meyra,
  one more frame in flight there (not simulated). at 100 or 120 hz with a fixed rate a little off the screen's, about
  5 % of made frames give way, traded for real frames held about 1.3 ms less (simulated on a recorded run). output
  rate off, early schedule, with a game at 55 fps and up (held a second; off again under about 51 fps): the frame after a dropped one goes
  up at once, no in-between, 53 to 36 ms (simulated). from 52 fps down it gained nothing and stays off. a game that swings between 45 and 60 fps gets a refresh's step at each
  swing down. every screen refresh and the fixed rates have one slot a refresh and never push: greyed there, as are
  every signal tick and source rate. not in turns (apple super resolution with generation): its timing is the
  stages', untried. the rule follows zerofg, see `THIRD_PARTY_NOTICES.md`.
- **line up with the screen's refresh** (experimental, off; where every output frame spans a whole two or more
  refreshes of the screen: 60 fps on a 120 hz screen, a fixed 30 on a 60 hz one. every gain below was measured in
  simulation only, not yet on a real screen): a frame handed over just before a refresh lands on that refresh or the
  next by a fraction of a ms of jitter. the output and the screen run at nearly but not exactly the same pace, so every
  few seconds the hand-overs pass through that band and come out uneven, a burst of steps one refresh long and one
  short: 300 to 450 a minute in the simulator. with this a frame due less than 4 ms before a refresh waits until half a
  ms after it, on the refresh grid the glass reports. once a pass through the band that is one step, not a burst:
  about 40 a minute left. four recorded sessions, replayed at 120 hz: 300-330 a minute to 34-61.
  the cost: a frame that waits does not go up 4 ms later, it goes up a whole refresh later (8.3 ms at 120 hz, 16.7 ms
  at a fixed 30 on 60). while the output drifts against the screen that is some frames for part of each pass: about
  2.2 ms more delay on average (median and p90). with even out late frames it was 2 to 7 ms more (median and p90,
  depending on the run). where the screen runs locked to the game (59.94 on 119.88) it is every frame or none, for as
  long as it stays locked: every frame where it would flip without this, but also every frame handed over 3 to 4 ms
  before the refresh, where it would not have (+8.3 ms for nothing there, in the simulator's model of the screen).
  give way and the drain judge a frame by when it would have gone up, not by the wait. idle at one frame a refresh
  (there it gained nothing: the next frame is due right there), at 60 on 100 hz (not a whole ratio), in full screen on
  a screen with a refresh range whatever match display refresh says (it may follow the frames: nothing to line up
  with), and at every screen refresh (it lines up already). the overlay's row says which. the 4 ms band assumes the
  screen takes a frame up to about 2 ms before its refresh; 3 ms holds only to about 1.2 ms, and that is not measured
  (`-ratePhaseLead` tries another). the idea of a delay chosen against the refresh follows metalgoose, see
  `THIRD_PARTY_NOTICES.md`.
- **enhance the made frames too**: without it, the enhance net after the generator steps aside as soon as more than one
  frame in ten is made (with even out, nearly always), on real frames too, so the picture stays alike. with it the net
  runs on every frame that goes up, made or real. a 6x16 net at 1080p costs several ms each, and at 60 a second made and
  real that is a lot: checked once a second, when the gpu time of a frame passes nine tenths of a slot or more than 2 %
  of made frames come late for two seconds running, the net goes off on all frames for 15 s, then tries again, twice as
  long each time up to 4 minutes. with enhance real frames only, made frames get the net itself here, not the real
  frame's kept change. a net in the chain before frame generation needs none of this. not tried on a screen with a net.

what the output rate does to the rest:

- while made frames are more than one in ten of what goes up, the enhance net after generation, apple super resolution
  and stabilise step aside, until made frames are under one in twenty-five for 3 s. source rate and all-real cases keep
  them.
- the frame schedule, the generated frame deadline and late frames a refresh later decide nothing; their overlay rows
  say "by the output rate". the capture clock times the frames whatever its switch says ("used by the rate").
- the delay rises at once when a frame comes later than it covers and gives back slowly (5 % of real time). made content
  never steps back on the glass: a made frame that is late is left out.
- the still rule and hud lock take the nearer real frame of the pair. hud lock can flicker for a moment when the delay
  rises past two gaps.
- the sound follows the picture's delay as it is on the glass.
- glow with past picture (side bars) falls back to the glow, and cannot be picked while an output rate is set.
- built-in presets turn the output rate off and put its switches back to their defaults.

the overlay shows an `out` line while it runs: frames a second and how many were real, made, nearer real (a slot whose
in-between was never asked for), late and held, then left out, the late-evened speed and the screen's rate. the
method follows macframegen and metalgoose, see `THIRD_PARTY_NOTICES.md`.

### huds and still things

the guess is at its worst where nothing should move: a minimap, a health bar, a wall behind a moving
character. three ways to keep those on the real frame, from automatic to "you say where".

- **still areas in generated frames**: a generated frame is a guess, and the guess makes things that do not
  move (a hud, a wall behind a moving character) shimmer. so pixels that did not change between the two real
  frames are taken from the real frames instead. the rules differ in what counts as "did not change":
  - **exact match only**: the two real pixels have to be the same. safe, but game pictures are rarely that
    still, so it does little.
  - **soft**: allows the small differences dither makes. steadier huds and backgrounds, thin moving things
    mostly survive.
  - **by motion against contrast**: compares how much a pixel changed with how much contrast is around it.
    steadiest backgrounds, can fade a thin line moving over a busy area. this and the next are ported from
    metalgoose, see `THIRD_PARTY_NOTICES.md`.
  - **by motion against contrast, allows for dither**: the same, more forgiving. steadiest of all, and can
    erase thin moving things.
- **hud lock** (experimental): the still-area rule looks at one pair of real frames. this one remembers: per
  pixel, how long it has been still and how much edge it has. after about 1.3 s of standing still, edge pixels
  (text, icons, outlines, and the pixels right next to them) are taken from the real frame in every generated
  frame. a pixel that moves lets go at once. works on top of whichever still-area rule is chosen. costs one
  pass over the picture per real frame (nine texture reads a pixel) and up to ten state reads more per pixel of a generated frame. ported
  from pushfps (see `THIRD_PARTY_NOTICES.md`). hidden: `hudStill` (levels of 255, default 5.1), the largest
  change that still counts as still.
- **hud areas**: a minimap, a health bar or subtitles shimmer in generated frames when the picture moves behind
  or inside them, and no rule can know what is hud. so you say it: Q (or motion > mark hud area), then drag a
  rectangle on the picture. inside it every generated frame takes the newer real frame's pixels, with three
  pixels of soft edge. up to 8, kept in the setting `hudRects` as parts of the picture
  (`x,y,w,h;x,y,w,h`, from the top left), so they fit any window size and full screen. clear hud areas forgets
  them all, show hud areas outlines them while the status overlay is on (they are also outlined while marking and for a moment after). works
  with every still-area rule, hud lock, both generators and generate at 720p; the overlay says how many are
  set. what it costs: whatever moves inside a rectangle moves at the game's own 30 there, half a step ahead of
  the picture around it, so mark tight. measured on a 60 fps clip with a burned-in overlay: see the numbers in
  the changelog. they are per source, not per game: clear them when you change game.

### cuts, repeats and timing

four experimental switches about telling frames apart and when to show them. all off unless you or a preset
turn them on.

- **cut test** (experimental): no frame is generated across a scene cut. without the switch a cut is "the mean
  difference of the two frames is over 40 of 255", which misses cuts between similar shots and stops on
  flashes. with it, the two frames are compared as 64x36 coarse pictures plus a histogram: a cut is cells and
  histogram both apart, or cells apart and nothing lining up. a brightness jump with the same picture
  underneath is a flash and gets its frame, and so does the frame after a jump that is back where the picture
  was before. pairs that are neither still go by the old limit, so very fast motion is skipped as before.
- **assume 30 fps in 60 hz input** (experimental, for this session; motion menu): for a 30 fps game through a card whose
  repeated frames come back too different for even tolerant repeats (some usb cards): every frame then looks new and
  frame generation makes nothing. with this on meyra does not ask: every other frame is a repeat, and frame generation
  makes the in-between. which frame of each pair is the repeat it takes from the frames: of two steps (a frame's mean
  difference to the one before) the clearly smaller one marks the repeat, so a game frame the game drops or shows only
  once turns the pairs at once (the log says so once a second); where the steps cannot tell (a still picture, a fade,
  a cut) the pairs stay as they were. needs frame generation, a 59.94 or 60 hz input and no output rate, and acts only
  while frame generation runs (not for a picture format or size it cannot take); while it is on the overlay has a row
  that says on or why idle, and the cadence line says the repeats are taken, not counted. it does what it says on 60 fps
  content too: every other real frame becomes a made one, so turn it off for a 60 fps game, and it is off again when
  another source is picked. a game under 30 fps (20: every frame three times) gets every third frame wrong. the idea
  and the switch are a contributor's (pull request 3); measured offline on a recording of a 30 fps game with its repeats
  made 0.6 to 1.6 levels different: about 28 made frames a second at 59.94 hz in. about one frame in twenty is called
  the wrong way round, at the game's own dropped and single frames; of the game's distinct pictures none is lost by it.
  not yet tried on a card that needs it, nor looked at on a screen.
- **find repeats by their rhythm** (experimental, for this session; motion menu): for the same cards, assuming
  nothing. while the picture moves the steps go small (a repeat that came back a little different), large (a new
  picture), small, large; after 8 frames of that the small-step frames are repeats. the first repeat that changes like
  a new picture (60 fps content, a menu, a game frame dropped or shown once) ends it, that frame is new, and the usual
  tests decide until the rhythm is back. it does not take a still picture, uniform 60 fps motion, a strobe or steps that
  are not clearly small and large, and a small step must be nearly the same picture: of the difference to the frame
  before, under 1 sample in 100 more than 8 levels off. a slow drift under half-rate animation or a blink every second
  frame is not taken. a 60 fps game where every second frame changes only a small part of the picture, or barely moves
  anywhere (a very slow camera, a small sprite that moves every second frame), still can be, so turn it off for a 60
  fps game too. acts only while frame generation runs; with assume 30 fps on as well, assume 30 fps decides. a card
  whose errors go that far never locks. where they sit on every frame, a repeat's difference carries both frames'
  errors, so about 1 sample in 200 of each frame is already enough. while the switch is on the log says once a second
  how much of the small steps was that far off and how often that alone kept the rhythm out; `-repeatAltGuard NO` on
  the command line turns the test off (and lets the 60 fps cases above lock again). measured offline on the same
  footage: about 22 made frames a second at 59.94 hz in (21 with the repeats 1.6 levels off; none for about 8 frames
  after each irregular one), none of the 60 fps recording's frames taken for repeats. not yet tried on a card that needs
  it, nor looked at on a screen.
- which: the rhythm first, it takes only a clear rhythm. assume 30 fps where the rhythm keeps dropping out in a 30 fps
  game. either only while that game runs.
- **tolerant repeats** (experimental): meyra tells a 30 fps game in a 60 hz signal by its repeated frames, and
  a repeat has to match bit for bit (bar 10 of 2048 samples). some usb capture cards hand repeats back with
  a fifth of the pixels one level off: every frame then looks new and frame generation stops. with the switch a
  repeat may be up to 3 levels off per sample (130 thousand samples, against the last new frame), as long as no
  more than half a percent of them are further off and no more than two of 510 blocks have shifted their mean
  by a quarter level. the second test is what keeps a slow pan or a fade from being called a repeat.
- **capture clock** (experimental): on the early schedule, presents are planned from the moment a frame
  arrived. a capture card whose callbacks wobble by a few ms makes every present wobble with them. with the
  switch the plan starts from the frame's capture timestamp plus a tracked offset between that clock and the
  mac's: one late callback is ignored, two in a row on the same side are followed. the plan sits later than the
  mean arrival by twice the mean wobble (8 ms at most), next to nothing on a clean source. changes nothing on
  the tick schedule or without frame generation: frames go up as they arrive there.
- **skip only after a lasting backlog** (experimental, off): while no frames are generated (frame generation off or
  idle, plain passthrough) an exact repeat is left out to catch up as soon as the screen's queue runs two frames
  behind. with the switch only once it has been behind for half a second without a break, so not after
  one slow frame, a backlog that lasts is cleared as before.

### the screen and the last few ms

what meyra does with the display, and what it asks of macos and the gpu.

- **match display refresh** only touches the display when its rate is not a multiple of the source's (a 100 hz
  display with 60 fps content), and only while meyra runs. source rate: the display runs at the source's rate, a
  fixed mode, also on a variable refresh screen in full screen. off: the mode is left alone.
- **variable refresh**: if the screen has adaptive sync (set its refresh rate to "variable" in system settings)
  or promotion, go full screen with match display refresh on automatic. meyra then leaves the mode alone and the
  screen shows each frame as it comes:
  even motion and much less delay than a fixed 60 hz mode (measured on a 48-100 hz screen: about 5 ms without
  frame generation, 36 ms with, against 25 and 85). with an output rate (fixed 60) the one variable refresh screen tried did not follow:
  frames landed on its 100 hz grid, a third of the steps uneven, and a fixed 60 hz mode was smoother. in a window
  macos draws at the screen's top rate, so there the matched mode is used as before. with match display refresh on
  source rate variable refresh is not used: a
  fixed mode is set where the screen offers one at the source rate, else the mode is left alone. with it off meyra leaves the mode alone and times frames as for a fixed rate; whether the
  screen still follows each frame then is not known. the overlay's display line says which of the two holds.
- **vsync**: off shows frames without waiting for the display, a few ms sooner, and can tear. on a variable
  refresh screen it makes next to no difference (measured 1 to 2 ms).
- **take the screen buffer late** (meyra menu, experimental, off): the screen's buffer is asked for after the
  frame's gpu work is written down, not before, so a buffer that is still on screen no longer holds that work up.
  it costs gpu time: on a replay at 1440p on an m4 max the gpu's time a second went from about 110 to about 200 ms
  with it on. measured at 100 hz: no gain in delay; at 60 hz not measured.
- **two screen buffers instead of three** (meyra menu, experimental, off): the layer cycles two buffers, not three:
  one frame less can queue before the screen. can stall when a frame takes long.
- **game mode**: meyra tells macos it is a game, so full screen gets game mode (more cpu and gpu priority,
  quicker bluetooth controllers and headphones). off is macos' own per-app switch, the same one as in the game mode
  item in the menu bar: a per-user flag outside the app, the app itself is not changed. it may count only from the next
  start. where macos has no such switch (it is not public, so older versions may lack it) the item is grey and says so.
  v0.5.0 turned it off by editing the app's `Info.plist`, which broke the signature, and macos then refused the camera
  without asking: see [when something is off](#when-something-is-off).
- **keep the gpu awake** (meyra menu, off): the gpu slows its clock when it has little to do, and one net run or
  one generated frame every 16 ms is little: the same work then takes about twice as long as it would back to
  back. macos has no way to ask for the clock, so this keeps a small job on the gpu (32 threads spinning for
  1.5 ms out of every 2, on a queue of its own). measured in alternating runs on a shared machine: second
  generator 6.6 -> 4.1 ms a frame (95th percentile 10.5 -> 6.8), a 6x16 enhance net 7.3 -> 4.4 ms, both
  together 8.9 -> 5.7 ms for the generator. it costs power and heat for as long as it runs (not measured: that
  needs root), apple calls the trick wasteful and an os update can stop it working. so it only runs while meyra
  is the app in front, a picture is coming in, and gpu work runs for every frame: an enhance net, a generator on the
  gpu (the second one, block matching, metalfx) or bring back detail. when something
  else already has the gpu full it makes things worse (with a training job at 97%: 130 -> 78 of 294 generated
  frames in time): then leave it off.
- **log where frames wait** (meyra menu, off; setting `presentStats`): for a log. it costs about 30 ns a frame and
  half a ms a second on the main thread, measured outside the app; its effect on frame pacing on a screen is not
  measured yet. it is on by itself for a run started with `--log FILE` or `-frameLog FILE`, unless `-presentStats NO` is given
  too; that is never saved. so a `--log` run from this version on carries the lines below and the frame log's three
  more columns: to compare with a log of an older version line by line, add `-presentStats NO`. in a run it is on by
  itself for, the menu item shows on, and choosing it turns it off; choosing it again turns it on for good. two more
  lines a second under the `t` line:
  - `   present`: the present calls, how many reached the glass and how many never did; per frame the time from the
    commit to the gpu starting on it (the gpu was busy with other work, ours or another app's), how long it ran, and
    from the gpu being done to the glass (the compositor's part: about one to two refreshes is normal); how long meyra
    held a drawable before it went up, the most frames handed over and not yet on the glass, drawables asked for and
    got (the wait for one is the `t` line's drawable wait), the gaps between frames on the glass in refreshes (1, 2,
    3, 4 or more; half a second and over is a pause, no signal or a covered window, and counts nowhere, as in the `t`
    line), and holes: a gap of at least 1.75 times the usual spacing (a frame time; with an output rate's times n,
    times n following the gap or source rate, whose presents are not one a refresh, the mean of the middle half of
    the last 16 steps from one call to the next) that is also 0.9 of a refresh or more over it (0.75 where the
    calls show a frame missing: presents a little slower than the screen make the same gaps on time),
    and either a frame is missing before it (the calls since the last frame shown span 1.75 frame times or more: a
    late call, a frame not made or not shown) or it is longer than on-time frames ever make on that screen, or the
    frame, done in time, went up two refreshes or more after the earliest it could have (the compositor held it). on
    a screen faster than the frames that allows one refresh for a frame that just missed its latch: 59.94 fps on 100
    hz shows 20, 20, 10 ms and now and then 10, 30, 10, and that is no hole. a lost frame is a hole at 60, 100 and 120
    hz; at 75 or 144 hz, or 50 fps on 60 hz, some only show in the gaps. at 60 fps on a 60 hz screen a frame that
    misses its refresh is shown twice, and that is a hole. a frame meyra left out on purpose (to drain the display's queue, or a made frame
    giving way) is counted as `left out on purpose` and excuses only its own frame's time (at an output rate whose
    spacing is learnt, one spacing): a real loss next to it is still a hole. on the early schedule a repeat that is not shown again (content under 30 fps, a still picture shown
    again only every 0.1 s) excuses its frame time the same way, without being counted. at an output rate a still
    picture shown again only to keep it up (every 0.25 s, while the source keeps sending) is no hole, nor is the gap
    after it to the next new frame; a rate's first present and a capture stall are judged as any present. nothing is
    judged while the rate's spacing is first learnt (a few presents, and again when the unit the rate is timed by
    changes, a new screen refresh). where that unit is the frame time before it too (a 60 hz screen), the
    steps from before the rate count until 16 new ones have come, so its first presents can be judged by the
    spacing before it. a lost present
    is still one hole on every steady cadence tried offline; where a refresh is nearly as long as the spacing (59.94
    on 75 or 144 hz, three in a 30 fps gap at 120 hz) only some show. presented handlers that come back out of order are put back in screen order first. each hole is put down to the frame that ended it: *late call* (meyra's render thread handed it over late: slow work, no frame to
    show, a drawable wait), *late gpu* (handed over in time, the gpu got to it or finished it late), *held after the
    gpu* (done on the gpu in time and still shown late: the compositor held it or its drawables) or, shown only when
    there are any, *missed its refresh* (handed over on time and done in time, but a hair too late for the screen's
    next refresh, so the frame before it stayed up one refresh longer: what a frame done right as the refresh comes
    does, as a 59.94 fps source against a 60 hz screen does now and then). then the window:
    visible or covered all over, meyra in front or behind, key, windowed or full screen, the screen's refresh as
    macos gives it and as frames land, the backing scale, the drawable's size, the screen's pixels against the panel's
    own (a scaled mode), and other apps' windows over meyra's (how many and how much they cover, and the system's, like
    the dock). that last part is only there when you turned the item on in the menu (or it is saved on, or the run
    was started with `-presentStats YES`), never in a run it is on by itself for: it reads the window list, only the
    windows' places and layers, which macos gives without the screen recording permission (checked in a command-line
    test on macos 27 with the permission not given: places and layers came, names were left out; not yet checked for
    the app itself). `-presentOverlap NO` leaves it out.
  - `   cpu`: meyra's cpu time a second, the share on the performance cores, the time its threads were ready to run and
    had no core (the number that says another program is starving it), the cpu time of the render thread and the frame
    generator, how far apart the capture and sound calls came at most (a stretch of half a second or more with none,
    no signal or a source that stopped, is said apart as a pause), and the system's load average. for capture and the
    sound feed it gives the cpu time of the whole thread the call last came on, from when it came there: on a
    blackmagic card that is the card's thread, which hands over both and runs the card's own software between (one
    figure then); on standard capture a shared system thread that runs other work too, so that figure swings from
    second to second and says little about the calls themselves.
  - a `window state:` line whenever the window's state changes (covered, in front, key, full screen, screen, scale,
    other windows over it or not). the drawable's size is only in the present line, so dragging the window's size
    does not log a line a second.
  - in the frame log, three more columns: `commit`, `gpustart`, `gpuend` (see the frame log below).
  its cost, measured outside the app: about 30 ns a frame for the bookkeeping, and about half a ms a second on the
  main thread (the window list most of it). its effect on frame times on a screen is not measured yet.

### sound

- **play audio**: the source's sound, held back so it lands with the picture. off if the console's sound
  goes somewhere else. once a second the sound is aimed at the picture's measured delay (capture to the glass, the
  same figure the overlay shows), plus earlier / later, less the output device's own delay. that figure moves with
  everything that adds delay: frame generation, the output rate, ride out, even out, a preset, the generate-at size. the
  aim moves halfway to each second's figure; within 5 ms of it the sound is slowed or sped up a little (at most 0.5 %),
  further off it fades out and in again at the new place, a short dip of about 3 ms. a change of 68 ms is in step
  after about 5 s, with four such dips; 8 ms after about 2 s, with none. measured offline, not by ear. the figure
  leaves out the first picture back after meyra's window was hidden or covered (on a still game it is that picture's
  age, up to seconds) and a frame held back over half a second through a pause, and the aim stops at 1.2 s, what the
  sound buffer keeps. before, music could jump back and play late, or go quiet, when the window came back on a still
  game. the log's audio line says "left out N" in a second where that happened.
- **earlier / later**: nudges the sound 5 ms at a time, for when lips and voices are off. what it makes up for is mostly
  the screen's own delay, which meyra cannot measure, so it holds in every mode.
- **follow the picture's delay** (experimental, off): a change of the picture's delay of more than 10 ms is taken at
  once, with one or two dips instead of four (68 ms: in step after about 1.5 s instead of 5); smaller ones still go
  halfway each second. it goes halfway as without it when the new figure is over half a second (no real delay seen is
  that long); when it would jump back the other way within two figures (seconds that had one) of the last jump, unless
  that is more than 20 ms and the first time (a figure taking turns would otherwise cost a dip a second; a rise of one
  second is still jumped up and back); and with even out, since that picture swings on purpose. measured offline, not
  yet heard. greyed while play audio is off; the overlay's sound section has a row for it ("halfway: even
  out" while even out runs).
- **ride out sound stalls** (experimental, off; small, medium, large: 60, 100, 150 ms): the sound comes in with each
  frame from the capture card, and on a busy mac (compiles, an export) that hand-over now and then comes 10 to 280 ms
  late. without this the sound keeps only about 4 ms in reserve, so each late hand-over is a dropout, and one later
  than 70 ms also makes meyra take the sound's clock afresh: about a quarter second silent. this holds the step's
  delay in reserve as the least the sound has: a late hand-over within it is not heard (with standard capture: from
  the 32nd chunk after the source starts, about a third of a second, up to about 0.7 s on a device that sends large
  chunks); a longer one fades out and back in once, in step, silent only for the part past the reserve. the clock is not taken afresh for a late
  hand-over, only once it stays 20 ms late or more, and level, for a third of a second (then it moves, one short dip). the price
  is sound delay, the step's figure and one output call (2.7 ms at the usual 128 frames), and only where the sound would play sooner: where it waits for a later picture anyway (frame
  generation on wired speakers, the picture 80 to 130 ms behind), that wait is the reserve, and earlier / later and
  follow the picture's delay act as before above it. on bluetooth headphones, whose own delay already puts the sound
  behind the picture, every step is that much more behind. replayed offline against two recorded sessions on a loaded
  mac: seconds with a dropout 79 %, 97 % and 99.8 % fewer (the other session 60, 89 and 99 %). heard on one setup, on a
  build before the last sound fixes: medium for 71 minutes on bluetooth earphones, no dropout (few stalls came); the
  fixed steps not yet heard on this release's code. off is
  exactly as before. switching it is one short dip. greyed while play audio is off; the overlay's sound section
  has a row for it, the numbers line says "sound +N ms for stalls" while it is on, and the log's audio line counts
  the late packets (with a blackmagic card; with standard capture only automatic sees them).
  **automatic** holds only as much as the stalls asked for. it starts at 10 ms, over a floor one output call higher
  than off's, as the other steps (2.7 ms at the usual 128 frames, more on an output that asks for bigger calls). a late
  hand-over raises the reserve at once to its lateness + 20 ms, at most 150 ms; while sound plays the reserve grows by
  playing 0.1 % slower (1 ms a second, about 1.7 cents). a hand-over later than the reserve is one short faded pause, at least 10 ms,
  after which the sound goes on where it stopped (nothing left out, nothing played twice; past 150 ms the rest is left
  out), and that pause counts as lateness: the reserve goes to it + 20 ms. a lateness that lasts, or holds of one size
  that keep coming, cost a few pauses while the reserve grows, not a fade at each. after an output switch, a change of the
  output's own delay or of the picture's, or no signal, nothing is played twice either: where the new aim would play
  sound again, it stays silent until it would not, as long as the change (the picture's delay rising 100 ms is 100
  ms of silence; a change of more than half a second plays the difference again, as the fixed steps do). five
  minutes without a stall that large and it falls back, 0.1 % faster, 1 ms a second, to 10 ms. so the first stall
  after a calm spell is heard once and the ones after it, no larger, are ridden out. with standard capture, whose
  sound is stamped with when it was captured, a late hand-over is seen by how much later than usual it comes; more
  than a second with no sound sent at all is taken as no signal, not as a stall. on bluetooth the sound is 13 to 33
  ms more behind the picture while the mac is calm, up to 150 ms more while it stalls, and wanders between them
  slowly. replayed offline: the calm session +21 ms on average and no dropout (medium: +100); the loaded one where
  the load came and went (about an hour) about a dozen seconds with a dropout at +63 ms on average (medium 66 at
  +100); the one loaded throughout 6 seconds at +102 ms (medium 14). heard on one setup: 10 minutes on the mac's
  own speakers on a loaded mac, two dropouts in the first 22 s and none after; the reserve climbed to 90 ms within
  30 s, held it about 5 minutes, then fell back to 13-31 ms. on this release's code 19 minutes, about 17
  on bluetooth earphones and under 2 on the mac's own speakers, with output switches: nothing wrong heard, one dropout
  in the log, the reserve 59 ms on average and 99 at most.
  the numbers line says "sound +N ms for stalls
  (automatic)" with the reserve now, the overlay row "automatic (now +N ms)", and the log's audio line the reserve
  now, the one it moves toward and the pauses picked up.
- **keep capture on time under load** (source menu, experimental, off; a blackmagic device's "(blackmagic driver)"
  entry only, greyed for other entries, the same card's "(standard capture)" too, unless it is on already: then it
  stays clickable so it can be turned off):
  blackmagic's driver hands each picture with its sound to meyra on a thread of its own, an ordinary one. on a busy mac
  it waits its turn for the processor, so the hand-over above comes late. with this on that thread is put in the
  real-time band from inside the hand-over (1 ms of work in a 2 ms window; 4 in 8 with an rgb signal, whose
  conversion takes 2.7 ms at 1080p on an m4 max: an rgb signal above 1080p gives up there, and on a slower mac
  1080p may too, not measured), the way meyra's drawing thread always is.
  the hand-over's own work was about 0.05 ms in a model of it (not the real callback, not with a card); the log's
  capture thread line shows the real figure, and the thread's whole cpu time a second, with whatever blackmagic's
  software does on that thread between hand-overs, which then runs in the real-time band too. every hand-over
  reads it back: taken away it is set again, but if that keeps happening (three times a second, or three thread
  changes a second), if the system throws the thread out of the band (it ran a second or so without a break: priority
  0 for a few seconds) or the hand-over keeps running past its window, it gives up, gives the thread its own policy
  back, logs it once and the overlay says "not holding" until it is switched off and on or the source restarts. off,
  or when the source stops, the thread gets its own policy back too, but not its qos class: macos takes a thread out
  of the qos classes for good once it had a time constraint, so it goes on as a plain thread (the log says at what
  priority, against what it had; whether a source restart brings a fresh thread is not known). measured in a test
  program
  (a stand-in callback under 32 to 48 parallel compiles): today's way 2 to 3 ms late at the 99th percentile and up to
  37 ms, with this 0.01 ms at the 99th percentile and at most 0.02 ms; not yet run with a card. the stalls in recorded sessions were up to 280 ms, longer than cpu load
  made in the test, so part of them may come from further up (blackmagic's own software or driver), which this cannot
  reach. usb devices: avfoundation's queue cannot be held this way (tried: gone by the next frame), and it already
  runs at a higher priority than ordinary work. while on, the log has a line a second: `capture thread: real time,
  set N lost N on N new threads, callback max N ms, N past the slot, priority at start min N, thread cpu N ms/s`
  (97 = held). the give-back is logged when the source stops, also at quit.
- **output**: where the sound plays. automatic follows the output chosen in system settings, as before. a device picked
  here is kept: meyra plays on it whatever the mac's default is, and if it is unplugged the default plays until it is
  back, within a second either way. a device that is listed but will not start yet (headphones still connecting, a
  device another app holds) leaves the default playing and is tried again after 2, 4 and 8 seconds, then every 30
  seconds, beside it, so a try costs no gap, and at once when it comes back as a new connection; the overlay says "did not start" meanwhile. when neither
  the new one nor the default starts, the one that played goes on and the overlay says "the new one did not start, the old one
  plays on", tried again the same way. switching
  keeps the picture running: the new device is started beside the one that plays and takes over once it runs, with a
  short fade-in, no gap, and the delay is aimed again for the new device's own latency (untested by ear). the switch
  holds menus and keys for a moment, not the picture. a device with more than two channels gets the pair set as its stereo speakers in audio midi setup. the
  list is read each time the menu opens; two devices with the same name are told apart by a number after the second
  ("… 2"). greyed while play audio is off. an output whose own delay is more than the picture's (bluetooth, airplay, a
  tv that reports its delay) and that hands out large buffers (about 384 frames and more, 8 ms and up) no longer stays
  silent: up to v0.7.0 the sound never started on such an output; now it starts within about a second and keeps
  playing, also when the output's buffers grow while it plays.
- **volume, mute**: meyra's own volume, the mac's is left alone. ↑ and ↓ (or the number pad's + and −) go 5 % a step,
  each step sounds about as much quieter as the last (the level is the step cubed: 50 % is -18 db). a bar shows the
  level for 1.5 s, with or without the overlay. \\ mutes (⌘\\ in the menu); a volume key unmutes. where the \\ key
  types another of meyra's keys (danish ', japanese ]), there is no mute key, the menu has it. the volume is kept, mute is not:
  every start is unmuted, and a volume under 100 % shows its bar over the first picture of a source, also when the
  picture comes back after no signal, unless another line is up. recordings keep the full level, the volume is for
  what you hear. the overlay's sound line ends with the volume when it is not 100 %, or "muted in meyra"; the compact
  overlay's numbers line ends with "vol 40 %" or "muted" then. greyed while play audio is off; the keys then only show the line "volume: play audio is off (A turns it on)".
- **where it comes from**: source > audio input, not the audio menu. the overlay's audio row says "in step with the
  picture" only while sound comes in; in brackets the input it comes from and how it was found, then the output it
  plays on (", chosen" for a picked output, ", the chosen one is not connected" while it is gone). without an input it
  says "no audio input" and where to pick one.
- with an output rate the sound follows the picture's delay as it lands on the glass, ride out included. with even out
  the game's late frames it stays at the mean while the picture swings around it.
- the sound has one delay a second, the picture's changes a little from frame to frame. in most seconds the frames lie
  within a few ms of each other; when the output rate changes its delay (a mode change, ride out, even out), some
  seconds spread wider and the sound sits at their middle.

### window, overlay and comparing

- **status overlay**: source, frame rate, delay (`-` in a second where nothing new reached the screen), and most
  switches with their key and what they are set to. the
  `order` line at the top is what the frames of the last second really went through, in the order it happened;
  a step that is switched on and did not run is named with the reason (`metalfx idle: window not larger than
  source`). `cadence` is new frames in the signal's frames, `30 in 60` for a 30 fps game. when frame generation
  is on and makes nothing, the motion line says why.
  H steps from off to compact to full. compact: the steps left to right as they ran, each with a dot (green it ran,
  amber it is on but idle) and its key, one line of numbers (with "vol N %" or "muted" at its end while meyra's
  volume is not full) and the presets. full: the switches in three columns,
  picture, motion, and now (source, timing, gpu ms per stage, window and presets); a column's last groups move to
  the shortest one (sound goes beside "now") so the three end near the same height, and the label columns are as wide
  as the longest label. the overlay fits the picture's height: if it is taller, its text gets smaller, down to 8
  points; a window too small even then gets the compact overlay, at its full size, with a line that the switches need a
  taller window.
  laid out offline (`--self-test`) at five window sizes from 1280×720 to 3440×1440 with most switches on, a running
  picture's rows (the gpu stages, capture counts, an output rate's numbers and note) and the longest values of the
  rows that have long ones: the full overlay fits from a 1600×900 window up, in points (at 9.75 points there). a 720p window can get the
  compact overlay with the note (it does with an output rate running and long reasons showing), and a 1920×1080 window
  on a 2x screen (960×540 points) does. not yet looked at on
  a screen.
  the row changed last is lit.
  with an output rate the numbers line gets the delay held for drops and an `out` line (see
  [output rate](#output-rate)); a card that sends too few frames gets an amber line of its own (see
  [too few frames from the card](#too-few-frames-from-the-card)). the full overlay has rows for the side bars, the
  letterbox crop, the side stretch, the seven newer block matching switches and shift through fades, the four colour
  switches under picture > colour, bring back detail and trust vectors, every output rate switch, and meyra's volume, mute, audio output, follow the picture's delay and ride out sound stalls, each with its
  reason when it is on and idle ("needs ride out drops", "the source's picture format is not one it takes", "canvas,
  glow only"); a long reason goes on over the next rows. not in it, menu only: match display refresh, super
  resolution's pad edges and run with frame generation, where enhance runs and its smaller windows, side bar
  softness and game mode.
- **hints**: after a key or a menu command one line says what is set now and what that does. it stays until the
  next key while the overlay is up, 6 seconds otherwise. the menu items carry the same texts as tooltips.
- **compare** (/, shift + / goes back): the original against the finished picture, with a caption on each. the original
  is what the source sent, and while a generated frame is up it still shows the real frame before it, so its half moves
  at the game's own rate. five ways: cut **left / right**, **above / below** or **diagonal** (left and below the line is the
  original), and **side by side** or **stacked**, which show the same middle half of the picture twice. then every stage of
  the chain (as it came, dither removal, enhance, upscaler, look, the result) as strips, each its own part or the same part
  of the picture, named at the bottom. it draws over the finished frame, so snapshots never have it.
- **freeze** (space): the newest real frame stays up, and every switch but the noise filter (as it was then) still acts on it: for comparing strips, nets
  or the look without the game moving. generated frames are not frozen, only real ones. sound and source run on, a
  new source lets go of it. not saved.
- **window size**: steps through 720p, 900p, 1080p, 1440p, 2160p and the largest that fits.
- **full screen keeps the window's resolution**: renders at the window's size and scales that to the screen,
  instead of rendering at the screen's size. lighter on the gpu. the picture keeps its ratio, also on an
  ultrawide. in full screen W steps through the size it renders at (720, 900, 1080, 1440, 2160 lines, those under the screen's, then the screen's own).
- **streaming**: the window is titled "Meyra". keep it visible while another app captures it, macos stops
  updating covered or minimised windows.

### side bars

a 16:9 game on a wider window or screen leaves bars beside the picture, or above and below it on a taller one. picture
> side bars (experimental, all off) decides what goes there. the picture's own pixels are never touched, snapshots and
recordings leave the bars out, plain passthrough turns them off, and none of it is in presets. the looks were checked on
pictures from a test tool, with little play on a screen yet.

- **grey**: one flat dark grey instead of black, easier on the eyes next to a bright picture. next to no gpu. with the
  brightness steps: very dark, dark (default), medium, light (10, 19, 29, 38 of 255).
- **glow**: each bar glows in the colours of the picture's edge next to it, softer and darker further out, carried
  straight out (not mirrored, else a pan would run the other way in the bar), with a dither of one level so dark
  gradients do not band. it follows the picture a little late (200 ms; `sidesmooth:MS` or the `sideSmooth` setting, 30 to
  1000) so a flash does not strobe there: flashes up to 125 ms barely reach the bars, a longer one comes in and goes
  out a step each. a cut reaches them about an eighth of a second later. brightness steps as for grey, kept well below
  the picture by default so a screen that dims on bright frames does not darken the game; softness: less soft, soft
  (default), very soft. the frame's own gpu work is the bars alone (about 0.02 to 0.04 ms); the rest runs after the
  frame has gone to the screen.
- **glow with past picture** (an experiment on top of the glow): what the picture showed beside its edge a moment ago is
  carried out into the bar as the picture moves, so a pan fills the bar on the side the picture moves away from, darker
  and fading into the glow over about 1.5 s. where it is unsure (the side the camera turns towards, cuts, zoom or forward
  motion, flat areas, things at different depths) it is the glow; marked hud areas and parts that do not move with the
  picture are kept out. on gameplay footage it mostly shows the glow with a faint copy in the first ~70 px. not with
  the side stretch, not with an output rate (the menu item is greyed with either), not while the letterbox crop fills
  the window: the glow then, and the overlay says "canvas, glow only". costs about 0.4 ms of cpu a new frame (about twice that from a 4k source), after
  the frame has gone to the screen.
- **fill the window with letterboxed pictures**: a game showing a wide picture with black bands above and below (a
  2.39:1 cutscene) gets the band made larger until it fills the window. it takes bands of 4 % of the height or more each,
  the picture between them 1.9 to 2.8 wide, its edges lit, steady for a second; a dark scene or a fade never counts. it
  lets go in the same frame anything shows in the bands (subtitles in the band too). a game that boxes only some shots
  gets a longer hold each time inside 10 s (1, 3, 6, 8 s), so it does not pump. eased in over 200 ms, out at once. a
  little softer than without: the finished picture is scaled once more (about 85 to 90 % of the fine detail of making it
  at that size). not with a compare view. snapshots stay the whole picture; recording while it fills the window keeps
  only the middle, the outer parts of the wide picture are not in the file. hud areas cannot be marked while it fills
  the window.
- **stretch a third, two thirds, to fill**: the picture grows into that much of the side bars. the middle stays at its
  true shape (0.3 of each half, about the middle fifth of a 3440 wide screen at full), past it each column gets wider
  towards the edge, smoothly: faces in the middle keep their shape, huds and minimaps at the edges get wider, and things
  speed up as a turn carries them out. at full on a 3440x1440 screen from 16:9 the very edge is about 2.5 times as wide
  as the middle. grey or glow fill what it leaves. the letterbox crop wins while it fills the window. not with a compare
  view. snapshots stay unstretched; recording while stretched keeps only the middle of the screen, bent, not the outer
  parts of the picture. hud areas cannot be marked while stretched. hidden: `stretchCentre` (0 to 0.6, 0.3), the middle
  that stays true, 0 for the plain curve.

### recording

- **recording** (tab): what is on screen, generated frames, compare view and all, goes to a .mov in movies/meyra: hevc from
  the mac's video encoder, with the sound as it is played, at full level (meyra's volume and mute are only for what you
  hear). at most 1080p high unless the recording menu says otherwise
  (as shown, 2160p, 1440p, 720p): a bigger picture is scaled down on the gpu first. bitrate by size (37 mbit at 1080p,
  66 at 1440p) or one picked in the menu. the file is tagged with the colour setting (bt.709 or srgb). apple's
  players show a bt.709 file lighter than the window was, as they show every bt.709 video. a red
  dot sits in the corner meanwhile, which is never in the file, and neither are the overlay and the hint lines unless
  the recording menu says so. the screen never waits for it: each frame is copied on the gpu and handed on, and when
  the encoder or the disk fall behind the file loses a frame, the screen does not. measured on an m4 max, windowed
  and full screen, a new install's settings and the heaviest preset: generated frames, late frames and generation time the same with
  it as without, within what runs differ by anyway. starting and stopping hitches for a few frames. a change of the
  picture's size (window size, full screen), of the size, bitrate or colour setting ends the file and goes on in a new one. it stops itself under 2 gb of
  free disk, and a quit closes the file.
- **keep the last 30 seconds** (shift + tab): the same, but encoded into memory all the time (about 140 mb at 1080p)
  and written only when tab is pressed: for what just happened. an amber dot in the corner shows it is on, it turns
  white for a moment at a save. the choice is remembered. `-recKeepSeconds N` for another length, `-recMbit N` for
  another bitrate, `-recDir PATH` for another folder.

## the gta6 weights and the others

the nets whose name starts with **GTA6** are our own, trained on footage of gta vi and nothing else. on other games
they may well do worse, and nothing was tested there. most work at the source's size (the `own` ones
without `1x` make 2x), on luma, one frame at a time. sizes are layers x features: 4x8 is the light one, 12x32 the heavy one. presets 8, 9 and 0
use "teach general 6x16", preset 1 "look 6x16 perc".

| family | trained to | what it does |
|---|---|---|
| `teach general`, `teach x2plus` | copy what realesrgan (general-x4v3 or x2plus) makes of a frame | removes grain, cleans jagged edges. general 6x16 reproduces 67% of the big net's change, 12x32 75%. the x2plus ones are milder (39%, 47%). `edges` only touches strong edges |
| `detail` | rebuild 4k console footage from a lower copy of it (`pix` pixel loss, `perc` with vgg features, `gan` with a small gan term) | +2 to +3 db on made-up test pairs, on real frames a grain remover and edge cleaner: no detail that was not there. steadier picture |
| `look` | copy before / after videos with the dlss 5 look, `detail` for its local part only | takes in little of it, the curve switch (look, key .) does more |
| `own applelike` | copy apple's 2x super resolution scaler (`1x`: its picture brought back to the source's size) | first tries, from 92 captured frames: a feasibility test, not tuned |
| `own rebuild` | rebuild the picture from its own half size copy | the same |
| `own 1x restore` | undo a little blur and the game's dither, `raw` before dither removal | the same |

what they were trained on: our own series s captures, and public videos of gta vi (ps5 pro footage and dlss 5
comparisons). no frame of those videos is in meyra. the numbers are held-out frames of the same shots, not of other ones.

not ours, general, and under their own licences (see `THIRD_PARTY_NOTICES.md`): fsrcnnx, artcnn, and
`realesr-general-x4v3`, unchanged weights of real-esrgan. that last one is far too slow to run live (a still
picture, picked from the menu, the n key passes it by). the second frame generator's weights are not included, they
are noncommercial.

### add your own weights

1. put your `name.net` file into `~/Library/Application Support/Meyra/nets/` (make the folder if it is not there).
2. restart meyra.
3. press N, or pick it under picture > enhance.

a file is plain text: the layers of a small net and their numbers. the format is in `resources/nets/README.md`, and
the files in that folder are examples. `python3 tools/mpv2net.py shader.glsl "name" out.net` makes one from an mpv shader. the `name` line is what the
menu shows; if it was trained on one game, put the game first, like GTA6. a file that cannot be read stays in the
list and says why in the log.

## updates

meyra checks this project's github releases once at each launch and only speaks up when there is something
newer. turn that off in the meyra menu, "check for updates at launch".

- **what is sent**: one request to `api.github.com` with the app's name and version. no identifiers.
- **installing**: the download must match the sha-256 in the release notes, then it is checked to be meyra,
  newer than what is running, and correctly signed. only then is the app swapped and restarted. if anything
  fails, the app stays as it was. no checksum in the notes, no install.
- **reverting**: the replaced version is kept in `~/Library/Application Support/Meyra/Previous Version/`.
- **limits**: the checksum guards against a broken download, not against a compromised account. builds are
  signed ad hoc for now, so macos asks for camera and microphone access again after an update, or refuses capture
  while the switch in system settings still looks on (see [when something is off](#when-something-is-off)). meyra cannot
  update itself from a disk image or straight out of downloads, move it to applications first.

## when something is off

moved to one place: [help](README.md#help) in the readme, symptom by symptom, each with the menu item or key that
fixes it. also in the app under help > common problems and fixes. what cannot be fixed is under
[known limits](#known-limits); questions go to the [discord](https://discord.gg/UpgbaZEUj4), with a
[debug report](#debug-report).

## debug report

help > copy debug report puts a plain text on the clipboard, to paste into an issue: what is needed to see what runs,
without asking ten questions first.

- **machine**: meyra's version and build, macos, the mac's model, chip, memory, cores, gpu, thermal state, low power mode,
  and, when bring back detail is on but this mac refuses it, why; the same for every in-between; the size apple's
  interpolator takes (asked of macos, assumed, or learned from its refusal) and whether fit larger sources is on.
- **displays**: each screen's size in points and pixels, scale, refresh, its top rate and variable refresh range, which
  one is built in, main, and has the window.
- **access**: camera and microphone permission as macos has it (read only, never asks; from terminal they are the
  terminal's), whether the app's signature holds, and whether it is signed ad hoc.
- **source**: name, kind, format and layout, whether compressed is offered, audio input as automatic, none or chosen
  with the input's name, how automatic found it and what it runs (`audio input auto -> USB3 Digital Audio (same usb
  vendor:product), 48000 Hz 2 ch, open`), or why there is none, its state, the too-few-frames line.
- **now**: the order line, frames in, new, cadence, delay, gpu, why frame generation makes nothing if it does not, gpu
  ms per stage, window size, overlay, preset, log where frames wait when it is on, the sound line, the audio output (automatic or chosen, with the output's
  short hash, and what plays), meyra's volume when it is not 100 %, ride out sound stalls and follow the picture's delay when on, the message on screen or the last one and how long it
  has been gone, the last error, the capture line (frames from the device,
  timestamp spacing, drops by reason, what macos runs) and the same counts since the source started.
- **capture start (kept)**: kept apart from the log so they are still there after minutes of play: each source start
  with its format and layout, what was asked and what macos ran after the start and a second later, whether meyra had
  to set it again, the first frame's size and layout, the audio input and how it was found or why there is none, the
  first too-few-frames line and test switches in use.
- **log, kept events**: the lines that say something changed, the last 8 of each kind: frame generation (its limit,
  ready, unavailable, failing), the window's state (log where frames wait), a source sending too few frames, and
  getting them back. kept apart so minutes of once-a-second lines, or one kind repeating, do not push them out.
- **log, last lines**: the last 30 of the once-a-second lines: the `t` line, the lines under it (with keep
  capture on time on, its `capture thread` line too), `extras:` and `speed:`; the others carry device ids and folders, so they stay out.
- **devices**: what `--list-devices` prints: per device what audio input > automatic takes and how, or why none; per
  audio input how it is connected (usb, built-in, virtual, continuity, bluetooth) and its usb vendor:product; every
  audio output with its short hash, how it is connected, channels and rate, which is the default and which is chosen.
- **changed settings**: every saved setting that differs from what meyra uses when it is not set, and test switches
  given on the command line. per-source entries carry the short hash, so two sources can be told apart.

what is taken out: your home folder (as ~), the mac's name, your full name, an owner's name in front of or behind a device
("someone's iphone camera" becomes "iphone camera", "iphone von …", "iphone de …", "iphone d’…", "iphone di …",
"ipad van …", "アレックスのiphone" become "iphone", "ipad": a name with an apple device in it, a plain mac too, keeps only the
device, camera and microphone words, in any case or script; other names lose an owner behind von, de, di, van, d’ and
the like, or in front of 's, 的, の, 의, and keep the rest, so a card or screen stays recognisable; every line of the
report gets the same for the device names in it, the last message too), usb serials, mac addresses and other long
ids (usb ids become vendor:product), audio input and output ids (a chosen output shows only as its short hash), and folders in values (only the last part stays). not caught: a
name in front of another make's device with nothing between ("alex bose"), a device named only after its owner ("alex
camera"), an owner of three or more words inside a sentence (all but the last two words stay: "cannot open mary ann
lee’s airpods" keeps "mary"), an owner inside a sentence in front of another make's device ("cannot open jane’s desk
speakers"), a lower-case owner of two or more words ("jane smith’s airpods" keeps "jane"), a network name without the s
and without .local ("jane-macbook-pro"), with another ending ("janes-ipad.lan", ".LOCAL"), or a latin one when a full stop
follows the name ("seen janes-ipad.", "toms-ipad.)": "cases-iphone." would read the same), and inside a sentence an
owner's first word that can start a sentence ("cannot open in ho’s airpods" keeps "in"). read it before you paste it
anyway.

`Meyra.app/Contents/MacOS/Meyra --debug-report` prints the same and quits, with no window, so without the source, now,
capture start and log sections.

## known limits

- bluetooth headphones have more delay than the picture, their sound cannot be brought in step.
- frame generation can smear backgrounds on very fast pans.
- some consoles at 1440p are reported by the ultrastudio recorder 3g as 1080i and give no picture. set the
  console to 1080p.
- surround sound is folded down to stereo. dolby and dts bitstreams are not decoded, set the console to pcm.
- a usb webcam without camera or webcam in its name ("logitech brio") is taken for a card: on automatic it can get its
  own microphone, by the same name as before 0.6.2, and since 0.6.2 also when the microphone shares its usb maker and
  model or carries its name in its id. the overlay's audio row names the input; if it echoes, choose none in source >
  audio input.
- an audio input picked by hand is kept per source id, and macos likely gives a usb card a new id on another port: moved,
  it starts on automatic again (which finds a card's own sound by itself since 0.6.2). pick it again if needed.
- interlaced formats are shown without deinterlacing.
- guess ahead (new in v0.9.1): flickers, see there. how much each pick helps is counted, not seen yet. at 60 hz only. untried on a screen: 120 hz, whether a real frame and its
  guess land on one refresh each there (59.94 against 120 drifts), a hard stop of the camera, sources other than 1080p.
  every number is from one mac, and the picks from recordings of one game with late frames put in (one has a few of its
  own). a game that moves its picture by the clock and not by the frame gets a guess half as far again as it should
  after a late frame.
- capture cards that deliver compressed video may defeat repeated-frame detection, which frame generation needs. the
  compressed layout has not been tried on a card that offers it. 4k60 from a usb card likely comes this way on a 5
  gbit/s link (it does not fit uncompressed): open, no log of it yet.
- the output rate needs macos 26 even for source rate and blend, and takes uncompressed 4:2:2 frames only (what every
  route meyra has delivers). 24 / 25 fps content and the 50 fps rate are untried on a screen.
- ride out dropped frames on 60 fps content: a picture that comes a few ms late on an otherwise usual gap is in time,
  but the delay then rises a whole refresh on the next picture for a fraction of a second and comes back with a short
  speed-up (on a replay of the recorder's timing, 59.94 on fixed 59.94 at one tick: 25 to 42 ms for 0.15 to 0.8 s, 9
  times in 10 minutes). 30 fps games, what the switch is for, do not show it. a fix that netted the late picture took
  more holds on a mixed 30 / 40 / 60 replay, so it is not in.
- the output rate as a whole is experimental. seen in a log of a real run:
  - every screen refresh on a clean 60 fps source, ride out off: the planner still holds a slot now and then (about 10 a
    minute) and the delay saws between about 16 and 45 ms. short slow-downs in presenting can add a few missed refreshes.
  - times 2 on 60 fps content on a 100 hz screen makes no frames and still adds a frame (about 16 ms) of delay. with
    variable refresh the overlay's uneven gaps count is wrong in that mode (it measures against the rate, the screen
    shows 60).
  - while a rate runs, the overlay's top line can say "frame generation idle: waiting for a pair of frames" or "the
    picture is still" though the rate is working.
  - leaving or entering full screen with a rate running costs a visible hitch, about half a second.
  - very uneven sources (4 to 20 new frames a second) swing the delay by tens of ms with ride out off.
- catch up after a hiccup and made frames give way (new in v0.7.0): every gain in this manual is from simulation on
  recorded timings, not yet seen on a screen.
- line up with the screen's refresh: simulated only. where the screen takes a frame before its refresh at 120 hz in a
  window is not measured; the 4 ms wait band rests on a model of it. whether the built-in 120 hz screen in a window
  keeps a fixed grid or follows the frames is not known either: if it follows, the switch only adds delay. a game
  frame that comes in while a frame waits is taken in first (1.5 to 3 ms), so a held frame can go up that much past
  half a ms after the refresh; at 120 hz that still lands where meant.
- bring back detail from the real frames (new in v0.7.0) was measured offline on test clips through the built code,
  and looked at live on one setup only. still areas can shimmer more than plain 720, a fast camera turn gains nothing over
  1536×864, a whip faster than apple's own full size frame gains nothing at all.
- audio output (new in v0.7.0): a device with more than two channels is untested (none at hand), a bluetooth device
  that stays listed out of range plays silence until macos drops it, and automatic asks for the small buffer only of
  the device that was the default when the sound started. a switch is untested by ear.
- capture clock drift on 30 fps content: the output rate follows a card clock that drifts against the screen on its
  own slots, but not while a gap between two real frames is handed out, which is most of the time with a 30 fps game.
  over many minutes at a fixed 60 the delay could walk up by a tick. not measured, open.
- on a fixed 120 hz screen in a window, with frame generation and no output rate, frames can land a refresh
  early or late, and the motion looks uneven (a user report: 1440p, block matching). line up with the screen's
  refresh is meant for this, but acts only with an output rate and is simulated only. not fixed; a run with
  `--log` helps.
- on a heavily loaded mac (many parallel compiles) the picture can still stall and its delay climb. ride out
  sound stalls helps only the sound, keep capture on time under load only a blackmagic card's hand-over, not yet
  tried under load. the cause of the picture's stalls is not proven.
- not new, there since v0.5.0: on a still picture with frame generation on, the sound can jump about 0.2 s late for a
  couple of seconds after a long-held frame.
- log where frames wait at an output rate (times n, times n following the gap, source rate): a loss that goes on for
  seconds (every other present not made) counts as holes for about the first five, then is taken as the new spacing;
  and at source rate a game slower than the signal (50 fps in a 60 hz signal) can read about 10 late calls a second
  where nothing is lost. both found offline, not yet seen on a screen.
- recording while the letterbox crop or the side stretch fills the window keeps only the middle of the screen. side bars
  are never in snapshots or recordings.

## building

```sh
make            # builds build/Meyra.app
make run        # builds and opens it
make clean      # removes build/
make DECKLINK=0 # builds without the blackmagic driver
```

the build signs the app ad hoc, good enough to run on the mac that built it. `VERSION` in the `Makefile` is the
only place the version lives. `OUT`, `BUNDLE_ID` and `SIGN` can be overridden, e.g.
`make SIGN="Developer ID Application: NAME (TEAMID)"`.

## development

| path | contents |
|---|---|
| `src/app.mm` | application, window, menus, source picker, overlay, command line |
| `src/common.mm` | settings, log, clock |
| `src/renderer.mm` | metal pipeline, frame analysis, presentation schedules, the output rate's path, render thread |
| `src/guess.h` | guess ahead's rule: when a guess goes up and how far it goes, late frames, the brake, why it idles. plain c++, no app in it |
| `src/slots.h` | the output rate's planner: which picture goes up on which slot, the delay, ride out, even out. plain c++, no app in it |
| `src/sidefill.mm` | side bars: grey, glow, the stretch's last pass, the letterbox crop's zoom |
| `src/canvas.mm` | side bars: glow with past picture |
| `src/letterbox.mm` | finding the black bands of a letterboxed picture |
| `src/sitemeasure.mm` | colour position, measured from the source's own 4:2:2 frames. no settings, no gpu, its own thread and self-test |
| `src/debugreport.mm` | the debug report's machine, displays and settings parts, and what it takes out |
| `src/waits.h`, `src/waits.mm` | log where frames wait: the present book and its hole verdicts (plain c++), the cpu and thread readers, the window's state, `-injectStall` |
| `src/cadence.h` | comparing frames and timing them: tolerant repeats, scene cuts, the capture clock |
| `src/picture.mm` | banding removal and clarity, their shaders, built the first time one of them is used, and their self-test |
| `src/hashstab.mm` | shaders of hashed filters and stabilise, built the first time one of them is used |
| `src/framegen.mm` | frame generation thread |
| `src/detail.mm` | bring back detail from the real frames: media engine vectors and its shaders |
| `src/flyhigh.mm` | second frame generator |
| `src/blocks.mm` | block matching frame generator |
| `src/mfxgen.mm` | metalfx with motion vectors frame generator |
| `src/nets.mm` | enhance nets: files in, metal shaders out |
| `src/noise.mm` | noise filter |
| `src/awake.mm` | keeps the gpu's clock up |
| `src/superres.mm` | apple super resolution thread |
| `src/audio.mm` | audio ring buffer, delay matching, output |
| `src/audioout.h` | audio output list and choice, retry steps, the volume's steps. plain c++, its own self-test |
| `src/record.mm` | recording: what is on screen to the hardware hevc encoder, a .mov in movies/meyra |
| `src/source*.mm` | capture: system route, vendor drivers, replay |
| `src/rtcap.h`, `src/rtcap.mm` | keep capture on time under load: the callback thread's real-time policy, read back, given up rather than fought for |
| `src/display.mm` | display refresh matching |
| `src/update.mm` | updates from github releases |
| `resources/Shaders.metal` | shaders, compiled when the app starts |
| `vendor/decklink/` | blackmagic desktop video sdk headers |

> [!TIP]
> **testing without a device.** source > open replay folder, or `--source replay:PATH`, loops raw frames named
> `NAME_f000.uyvy`, `NAME_f001.uyvy`, … (one 1920×1080 frame of 8-bit 4:2:2 uyvy each, no header) at 59.94 fps.

<details>
<summary>command line arguments</summary>

**command line**, e.g. `build/Meyra.app/Contents/MacOS/Meyra --source replay:frames/b1 --seconds 10 --log run.log`:

| argument | effect |
|---|---|
| `--list-devices` | print the devices meyra can see and exit. under each system capture device, every pixel layout it reports per size and rate (`*` what the format opens, `+` offered as compressed), the rate ranges, and the sizes the menus leave out with the reason. names are cleaned as in the debug report, ids shortened to a short id and a hash (`[avf usb 534d:2130 #1a2b]`) |
| `--list-devices --ids` | the same with the raw ids, as `--source avf:UNIQUEID` needs them |
| `--debug-report` | print the [debug report](#debug-report) and exit, no window |
| `--source ID` | `replay:PATH`, `avf:UNIQUEID` or `decklink:ID`, for this run only |
| `--seconds N` | quit after n seconds, never asks for permissions |
| `--log FILE` | write the once-a-second statistics to a file. turns log where frames wait on for the run, without the other windows (`-presentStats NO`: not; to compare with an older version's log) |
| `--snapshot FILE` | save one processed frame as png |
| `--capture-test FILE` | capture the window as other apps would, save as png |
| `--window WxH`, `--screen NAME`, `--fullscreen` | where and how to open |
| `--command NAME[@SECONDS]` | run a menu command after launch or that many seconds in, e.g. `sharp:0.3`, `upscale+@5`, `rate:3:60` (`rate:MODE:NUM`: fixed 10 to 240 fps, times 2 to 8) |
| `--menu-dump` | log every menu item with its state, and its tooltip on a `tip` line |
| `--set KEY=VALUE` | store a setting as if chosen in the menu |
| `-KEY VALUE` | override a setting for this run, e.g. `-frameGen NO` |
| `--update-check [URL]` | run one update check and print the result |
| `--update-test JSON ZIP APP KEPTDIR` | run the install path on local files, against a copy of the app |
| `--update-revert-test APP KEPTDIR` | put a copy of the app back from the kept bundle (test) |
| `--snapshot-at S`, `--capture-at S` | when `--snapshot` and `--capture-test` happen, in seconds (test) |
| `--gamemode-test [on\|off\|-] [KEPT]` | the game mode launch step and switch on this bundle, prints and exits (test: it changes macos' per-app game mode flag) |
| `--self-test` | checks that the I and M keys reach every choice and shift steps them back, the key table and the menu's keys, the debug report's name rules, audio input > automatic's rules, the audio output list, retries and volume steps, capture stalls through the sound buffer with ride out sound stalls off, on and automatic (made up, nothing plays), keep capture on time's rules (its numbers, set again when lost, giving up instead of fighting the system, the thread given back when off), option + T's reasons, the refresh pick, the settings' save and load, the probe's counting (`-probe`), log where frames wait's hole verdicts on made up frames (a late command buffer, a held one, a late call, none) and `-injectStall`'s reading, colour from brightness on made-up planes and the 4:2:2 copy real frames keep, the colour position measurement on made-up pictures and its menu entries in every state, guess ahead's rule on made up ticks (30 fps at 60 and 120 hz, 60 at 120, late and dropped frames, cuts), its brake and its frames on made-up pans, and that the debug report keeps its event lines, prints and exits. never writes the saved settings. `make check` runs it |
| `--audio-out-test` | sets up an output unit on every audio output the way a choice does, reads it back and takes it down, never started, so nothing plays. prints and exits (test) |

</details>

<details>
<summary>setting keys, for <code>--set KEY=VALUE</code> and <code>-KEY VALUE</code></summary>

setting keys: `levels`, `deband`, `upscale`, `sharpen`, `frameGen`, `early`, `passthrough`, `audio`,
`audioTrimMs`, `refresh`, `overlay`, `overlayFull`, `checkUpdatesAtLaunch`, `srWithGen`, `srPad`, `vsync`, `colour`, `keepRes`, `gameModeOff` (since v0.6.0; v0.5.0's `gameMode` is read once and removed), `enhance`, `enhanceAt`, `enhanceDown`, `enhanceReal`, `enhanceHold`, `superSample`, `look` (0 to 3), `banding` (0 to 3), `clarity` (0 to 3), `compare` (0 to 7), `netHalf`, `genSmall` (0 off, 1 1280×720, 2 1344×768, 3 1536×864; a saved yes still means 1), `genDeadline` (0, 1), `genLateNext`, `gpuAwake`, `genStill`, `genModel`, `denoise`, `hudLock`, `cutTest`, `repeatTol`, `ptsTime`, `hudStill`, `hudRects`, `hudShow`, and the experimental `genShift`, `genDoubt`, `repeatRoll`, `grain` (0 to 1), `stabilise`, `lateDrawable`, `drawables` (2 or 3), and for recording `recMaxHeight` (the file at most this high, 0 as
shown, 1080), `recMbit` (bitrate in mbit, 0 by size), `recOverlay` (overlay and hint lines in the file), `recKeep`
(keep the last 30 seconds). new in v0.6.0, all experimental: for block matching `genSmallFast`, `genFallback`,
`genSides`, `genOutline`, `genCutGuard`, `genSharp`; for the output rate `rate` (0 off, 1 every signal tick, 2 every
screen refresh, 3 fixed, 4 times, 5 times following the gap, 6 source rate), `rateNum` (the fps for 3, 10 to 240, 60
when unset; the times for 4 and 5, 2 to 8, 2 when unset), `rateBlend`, `rateSnap` (real frames, 0 to 0.45, 0.1),
`rateCushion` (ride out, 0 to 3 ticks), `rateEvenLate`, `rateEnhanceMade`, and `rateEven` (no menu: 24 or 25 fps in a
60 hz signal timed by an even clock, untried on a screen); for the side bars `sideFill` (0 black, 1 grey, 2 glow, 3 glow
with past picture), `sideDim` (0.3 to 0.95, 0.7), `sideBlur` (0.25 to 2, 1), `sideSmooth` (ms, 30 to 1000, 200),
`letterboxCrop`, `sideStretch` (0 to 3), `stretchCentre` (0 to 0.6, 0.3); and per source `layouts` (like `formats`).
new in v0.7.0: `audioOut` (an output's uid, empty or missing is automatic), `audioVol` (0 to 1, the volume's place in 5 %
steps, 1 untouched; the level is its cube), and, experimental and off, `genDetail`, `genTrust` (apple's generator at
1280×720), `rateCatchUp`, `rateYield` (output rate). new in v0.8.0: `genFit` (fit larger sources, on unless set to 0), and,
experimental and off, `genHudErase` (block matching > keep still things out of the search), `audioFollow` (follow the
picture's delay), `ratePhase` (output rate > line up with the screen's refresh), `genMulti` (output rate > apple's
generator makes every in-between frame), `genModel` 4 (metalfx with motion vectors, macos 26), `audioCushion` (ride
out sound stalls, 0 to 3, 4 automatic), `rtCapture` (keep capture on time under load), and `-probe` (command line only, below); and, for a log, `presentStats` (log where frames
wait, off; on for a run with `--log` or `-frameLog` unless `-presentStats NO`). new in v0.9.0, experimental and off:
`genShiftFade` (block matching > find the shift through fades and flashes), `chromaReal` (picture > colour > real frames keep
the source's colour detail), `chromaLuma` (colour from brightness), `chromaExact` (colour read once), `chromaSites` (colour
position per source: its id and "cb cr" in luma pixels, -2 to 2; set from the menu, a `--set` of it is not read).
`-chromaCb` / `-chromaCr` (command line only, for the session and every source, a negative one as `-chromaCb ' -1'`; a
`--set` or saved `chromaCb` / `chromaCr` is not read). mute is not saved: every start is unmuted.
`defaults delete io.github.k33bs.meyra` resets them.

</details>

<details>
<summary>hidden switches, for tests</summary>

hidden, for tests, on the command line only (a `--set` or `defaults write` of them is ignored): `-muteOutput YES`
(mutes the output, the sound path still runs and is measured), `-frameLog FILE` (one row per drawn frame, kept in
memory and written as csv at quit; also turns on the block generator's pair figures. optional columns at the end,
in this order, each only when its switch was on in the run: with catch up or give way, `catch`, the delay in ms a
catch-up under way steps back from, else 0, and `yield`, y on a row of kind `yield`: a made frame left out, or with
the output rate off an in-between not asked for. with line up with the screen's refresh, `held`, the ms a frame
waited to go up just after a refresh, else 0. with apple's generator making every in-between asked for a pair,
`made`, the quarter a made frame was made at, empty for the others. with guess ahead, `ahead`, 1 and how far past the
real frame the guess is, in parts of the pair (1.5: half), and `brake`, what the brake left of that (1: all), both empty
for the others. with log where frames wait, `commit`, `gpustart`,
`gpuend`: the present's commit and the presenting command buffer's gpu start and end, seconds since launch, 0 where not
known. with `-probe`, `probe` and `psame`, last, below).

`-injectStall KIND:MS:EVERY` (test, command line only, a list with commas): puts a known stall in, to check that log
where frames wait blames the right place. a line `inject: ...` in the log at each one. kinds: `render` (the render
thread sleeps before it asks for a drawable: the `t` line's tick and *late call*), `drawable` (it sleeps holding the
drawable before it goes up: *drawable held* and *late call*), `glass` (the frame goes up no sooner than MS after the
call, `presentDrawable:atTime:`: done on the gpu in time and shown late, as when the compositor holds it: *held after
the gpu*), `gpu` (a command buffer that waits MS goes on meyra's queue just before the frame's, so the gpu starts the
frame that late: *commit->gpu start* and *late gpu*), `capture` (the capture callback sleeps: `calls up to` in the `cpu` line's capture part, `a pause of` from 500 ms on), `audio` (the thread that
feeds sound sleeps: `audio feed ... calls up to`, and underruns in the audio line). EVERY: every nth time the place is
passed, or `Ns` every n seconds (the first n seconds after launch). e.g. `-injectStall render:40:3s,glass:50:3s`. nothing is suspended or slowed but the place named.

`-probe 1`, also command line only (test): meyra films its own window through screencapturekit at 160x90, at the
screen's refresh, and counts what the window server put together. a line a second in the log: updates (the window
was put together again), how many showed a new picture and how many the same one, uneven gaps by the same rule as the
main line's "on screen" (once over updates, once over new pictures, each gap by the rule in force for its frame), the
longest gap, the spacing's average and spread, the spacing in screen refreshes (1, 2, 3, 4 or more, off the grid),
idle / blank / paused samples, and how late the probe's own handler ran at most. with `-frameLog`, two more columns,
the last: `probe`, when the window server showed that frame (seconds since start, empty: no update matched), and
`psame`, s when it was the same picture as the update before. at quit one line gives how far the window server's time
is from metal's `presented`. that offset is only certain to a whole refresh when the run had something to line up: a
refresh with nothing presented, or repeated frames in a moving scene. it is worked out per stretch of about 2000
frames, and the line says which case it was: settled in so many stretches, all agreeing (the columns are each frame's
own); settled over the whole run only (too little per stretch to check that it held throughout); "moved during the
run" when stretches disagree, e.g. after a full screen toggle (no pick, the columns stay empty); or "known only
modulo" one refresh (or the update spacing) when nothing lined up, and then the two columns may belong to a
neighbouring frame. what it cannot see: the panel itself, tearing (it gets whole frames), whether a variable refresh
screen really followed. a sample the capture itself drops (its queue full, a busy mac) looks the same as a refresh the
window server skipped: a large "handler late" (near 8 refreshes) points to the capture. a still scene, and slow or
faint change, reads as "same" (it compares a small grey picture with the one before).
macos 14.4 or newer (older: one line, off). macos offers an app its own window without the screen recording
permission, and the probe never asks for it, but whether macos shows a prompt the first time is not written down:
declining is safe, it gives one line and the probe stays off for the run, and it never asks again by itself. on the
one mac tried no dialog came, and macos showed its recording mark on meyra's window (top left) while it ran. it also
runs in `--seconds` test runs when given, since it is asked for by name. **the probe itself may change pacing** (the
window server composes a captured window differently): compare a run at `-probe 0` with one at `-probe 1`, same
source, and look at the main line's real->glass and uneven gaps.

more hidden switches, for tests: `-netHalfMax N` (half precision up to layers of N features, 24), `-genSpinWait YES` (the
second generator's thread watches its command buffer instead of sleeping on it; measured no quicker, off),
`-enhanceAhead 2` (with the second generator, enhance real frames only runs the net once the generated frame is
made instead of next to it; 1 as it is, 0 not ahead at all), `-gpuAwakeBack YES` (keep the gpu awake also behind
other apps), `-drain NO` (plain passthrough never leaves a repeat out, as it used to), `-genDrain YES`
(frame generation leaves one generated frame out when the display's queue has been behind for half a second;
tried, did not bring the delay down, off), `--command huddrag:x0,y0,x1,y1` after `hudmark` (a drag in parts of
the view, through the view's own mouse handling), `-genFloor N` (early schedule: the least time a generated frame is
waited for, in ms, 4 to 15, 12; lower is sooner with a quick generator, more late frames), `-noise N` (the noise
filter's strength, 0 to 1, 0.5), `-chain PRE:POST` (which stages run before the interpolator on real frames and which
after, on every frame; none set is `:DUS`, the usual order. the letters are in `src/common.h`).

guess ahead, on the command line only: `-aheadRefreshes N` (as if the screen had n refreshes a signal tick, 1 to 4, for
runs without a 120 hz screen). its switches are not setting keys: `--command genahead:1`, `aheadbrake:0` to `2`,
`aheadholes:0` to `2`, `aheadkeep:0`, `aheadaccel:1`, `aheadturn:1`, `aheadfield:0` to `2` (motion as found, smoothed, smoothed where sure),
`aheadstep:100`, `85` or `70` set them for the run.

a few more sit with the switch they belong to: `-genModelDir DIR` (frame generator), `-genEdgeGuard 0` (metalfx
with motion vectors), `-repeatAltGuard NO` (find repeats by their rhythm: a small step counts however much of the
picture moved, for a card whose repeats come back more than 8 levels off at edges), `hudStill` (hud lock), `-recKeepSeconds N`, `-recMbit N` and `-recDir PATH` (recording),
`stretchCentre` (side stretch).

for the output rate, on the command line only: `-rateCap NO` (presents no longer held to the screen's refresh, for
testing the backed-up queue), `-rateDrain NO` (a backed-up queue is not shed), `-rateClock NO` (frames timed by
arrival on the path instead of the capture clock), `-rateTestLate N` (every nth made frame counts as late),
`-rateTestMax K` (a request holds at most k positions), `-ratePhaseLead MS` (line up with the screen's refresh: the
wait band in ms instead of 4, more than 0 and under 8). on the command line or with `defaults write`: `rateFastWin N`
(how many gaps the quick fall of the delay looks at, 8), and for the replay source `replayJitter MS` (every frame
handed over up to that many ms off its tick, either way), `replayJitterSeed N` (12345), `replayJitterShape YES` (off
the tick the way a real capture measured). all of these are logged as `settings: KEY VALUE (test)` when set.
`autoCompressed YES`: a source that sends too few frames is switched to its compressed layout by itself, once per
source and run, only while no layout was ever chosen for it; off, because it restarts capture and adds delay without
asking.

for system capture, as launch arguments or with `defaults write` (none set: the usual start plus the read-back; they
show under changed settings and on a "test switches" line in the report): `-avfEarly YES` (format and rate set right
after the input is added, before the output), `-avfKeepLock YES` (the device stays locked from the format set until
after the start, as ffmpeg does; apple documents lock, set, unlock), `-avfReapply always` (format and rate set again
after the start even when they match or only the layout differs, also over the device's own layout, never started
again over it) or `-avfReapply NO` (only
look, nothing set after the start), `-avfOut 420v|420f|native` (what the output
asks for; 420v also prefers the device's own 420v format at that size and rate; native only where it is 2vuy, 420v or
420f, else 2vuy and the log says so), `-avfAll YES` (early, keep lock, reapply always and 420v together). with 420v or
420f the picture runs, but frame generation, the output rate and the noise filter take 2vuy only and stay idle.
compiled, not yet run on a card.

</details>

gpu milliseconds per step are in the overlay and on a `stages` line in the log (`-stageTimes NO` turns that off): convert, dither, enhance, upscale, shrink, sharpen, overlay, stabilise, banding, clarity, against the frame time. it
reads gpu timestamps at the start and end of every pass. the net and metalfx are not passes of meyra's own, their
time is what lies between two that are, so a net at the source's size followed by metalfx shows as one figure,
`net+scale`. the numbers are time on the gpu's clock, other apps' gpu work that got in between included.

**making a release.** set `VERSION` in the `Makefile`, update `CHANGELOG.md`, run `make release`. it runs `make
check` first (the self-test and the signature; a failure stops it), then builds
`build/Meyra-vVERSION.zip` and `build/release-notes.md` with the checksum in it, and uploads nothing. on github,
create a release tagged `vVERSION`, paste the notes (the updater reads the checksum from them) and attach the
zip.

### adding a driver for another maker

got an elgato or something else with its own sdk? drivers are welcome. the blackmagic one in
`src/source_decklink.mm` is the one to copy:

1. write `src/source_<name>.mm` with a `Source` subclass (see `src/source.h`): `start`, `stop`, frames to
   `renderer::submit`, sound to `audio::push*`, status through `report`.
2. define one `Driver` in it: an id prefix, the vendor's name, a hint for when their software is missing, and
   the `list`, `make` and `watch` functions.
3. add it to the table in `src/source.mm` behind a build switch like `MEYRA_DECKLINK`. sdk headers go in
   `vendor/<name>/`, their licence in `THIRD_PARTY_NOTICES.md`.

> [!IMPORTANT]
> menus, the source picker and settings pick a new driver up from that table. load the vendor's library at run
> time, so the app still starts where it is not installed.

## some numbers

counted on 2026-11-22, for v0.3.0. the runs are the ones that left a log behind, so they are a lower bound.
the counts of upscalers and frame generators are newer: recounted from the source for this version.

| | |
|---|---|
| 1,270 | test runs of meyra, 5 hours of playback |
| 790,000 | frames drawn in them |
| 260,000 | of those made up by a frame generator |
| 9,687 | lines of source and shaders, comments and all |
| 25 | shader functions |
| 38 | nets in the box, 34 of them our own |
| 665,185 | weights in our own nets. the smallest has 1,321, the largest 93,089 |
| 10 | presets. 6 upscalers (hashed filters experimental), 4 frame generators (the second one, block matching and metalfx with motion vectors experimental), 7 ways to compare before and after |
| 0.6 ms | from a frame's arrival to its present call, frame generation off |
| 11x | faster building of a big net's shaders (7.3 s to 0.66 s) |
| 88 of 88 | test pictures unchanged, bit for bit, with every new switch off |

tried and thrown out along the way: guessing the next frame instead of making one in between (jittery, fuzzy,
tree trunks waved; since v0.9.1 there is another go at it, made another way: guess ahead), smoothing the motion
field (no difference), a cleanup filter that made the picture mushy, and nets that learned from ps5 pro pictures and only blurred.

licence and copyright: see [README.md](README.md#licence) and `LICENSE`.
