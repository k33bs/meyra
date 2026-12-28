# changelog

## v0.9.1

released: 2026-12-28

three new experimental switches, all off: guess ahead, for frame generation without the wait (off at every start), and
banding removal and clarity, two for the picture, further down. with guess ahead off the
picture is v0.9.0's: the same bytes from the block matcher on recorded clips and in finished pictures on both frame
schedules, checked on one mac.
guess ahead was seen on one screen at 60 hz with one 30 fps game: quick, and it flickers a lot. there are picks against that (motion
smoothed, a shorter step), counted on recordings and not seen on a screen yet. the rest is from recorded clips and runs
without a window too.

- motion > frame schedule > guess ahead, no wait: each real frame goes up the moment it comes, and until the next one
  the screen gets guesses at where things are going, made from the last two real frames by block matching. nothing waits
  for the next real frame. **what it buys is delay, not a better picture**: from a frame's arrival to its present call
  under 1 ms, against 33.7 on the tick and 28.8 on the early schedule (30 fps in 60 hz, runs without a window). a guess
  is wrong for a moment when motion stops, starts or turns, and frayed at the edges of moving things. with a still camera
  over textured ground part of a moving thing's front edge is missing from it, all of it with hud lock on. on seven test clips
  guesses are about 6 db further from the real frames than block matching's frames in between.
  - acts with a 30 fps game in a 60 hz signal, a guess halfway to the next frame; the same on a 120 hz screen, guesses at
    1/4, 1/2 and 3/4; and a 60 fps game on a 120 hz screen, a guess halfway. a 60 fps game on a 60, 100 or 144 hz screen
    gets none.
  - needs frame generation on and the output rate off. guesses are made by block matching whatever frame generator is
    picked, the pick is back when guess ahead goes off. the overlay's schedule row says guess ahead while it is on, and
    why when it idles ("needs a screen at twice the frame rate", "the output rate decides" and so on). switched on next
    to an output rate, or the other way round, a line says that it idles.
  - find small fast things and keep the followed character whole are left out of guesses and still areas is always soft
    in them, whatever is set: the others made guesses worse, or no better. the settings themselves stay.
  - for this session: it and its picks are not saved.
  - costs what block matching costs: about 1 ms of gpu a guess at 1080p with the gpu busy, 3.8 to 4.5 where it clocks down
    between frames, and the one cpu core frame generation keeps busy anyway.
- against the flicker, in the same menu. share of the picture that flickers, on seven recordings: 13.6 % as it starts,
  6.0 with block matching's frames in between:
  - motion smoothed: guesses go by a smooth field of motion instead of a vector for every pixel: 10.4 %. half as many torn
    patches again by count, or more. smoothed where sure, only close to what was found: 12.4 %, no more torn patches.
  - 85 or 70 % of the step: 12.3 and 11.6 %, the motion 10 and 29 % less even. smoothed and 85 %: 9.9.
  - enhance real frames only does not go with guess ahead: 11 % of the picture changes its brightness between real frames
    and guesses. a line says so when both are on.
- its other picks, in the same menu, start at the best trade between even steps and stray patches when all 288 combinations were
  run on seven recordings of one 30 fps game, with frames made to come late as often as in a real session (28 real frames
  a second, not 30):
  - keep the guess through a dropped frame, on: with the real frame shown again instead, the picture stepped back at every
    late frame, 4.7 times a second against 0.2.
  - holes blended: ground just uncovered is half stretched from beside it, half the real frame's own pixel. the fewest
    stray patches. or holes stretched, or holes keep the real frame.
  - brake off: soft and strong shorten a guess while the camera slows down. they made the motion less even and nothing
    visibly better. they are nearer the real picture where a camera slows (by up to 1.9 db) and can be worth a try where
    stops overshoot.
  - guess with the change of motion, off: a little more even, more stray patches. real frame again where motion changes,
    off: less even.
- not checked: guess ahead on a 120 hz screen (run without a window: about 1 guess in 100 late with frames dropped, fewer
  without), a hard stop of the camera, other games, sources other than 1080p. no recording of a 60 fps game was at hand.
- the debug report says when guess ahead is on and with which picks.

two new picture switches, experimental and off. **measured only, on made-up pictures and seven recordings of one game; not
seen on a screen.** they run on every frame that goes up, real and made alike. with both off the picture is the same to
the byte (108 finished pictures).

- picture > banding removal, low to high: flat steps of one to about five levels in skies, fog and dark gradients become
  smooth. at most 5 % of a step is left on made-up gradients, up to 17 % with noise on them. one known fault: a step of four
  levels with light noise on it comes out harder on low, and on narrow bands on medium, than with the switch off; high
  does not do it. texture stays (at most 0.03 %
  of the textured pixels changed). that one game covers its skies in fine noise and has no steps to remove: no difference is to be expected there. 1.6 to 2.2 ms of
  gpu a frame, 1080p to 1440p.
- picture > clarity, low to high: 9, 17 or 27 % more contrast between things next to each other, brightness only, held
  back at outlines: a glow of 3 levels beside an edge of 120 at medium, as high as the
  upscaler alone, twice as wide. 0.4 to 0.5 ms. what flickers in guess ahead's frames shows a little more with it: the
  score goes from 13.6 to 14.1 at medium. frame generation's usual frames in between score the same.
- both are saved, and presets save, read and reset them.
- known, left as they are: with banding removal on, compare views 6 and 7 show one strip too many, the finished picture
  a second time under the scaler's name. the new passes are compiled at first use, the picture stands still for a moment
  once a session. the full overlay is two rows taller. `aheadstep` as a command with no number picks 70 %.
- what was added since the last code review (the picks against the flicker and the two picture switches) was reviewed by
  reading, not by running.
- readme: the note for coding agents says who is welcome to read (free and open source work) and who is asked not to
  (closed or commercial work), and asks for an issue where code or ideas are used. the same in short in a new
  `AGENTS.md`. the licence is unchanged.

## v0.9.0

released: 2026-12-23

five experimental switches, all off by default; a sixth experimental thing, a menu item that measures colour position
and does nothing until it is picked; a block matcher that skips work it did twice; and other settings on key 1,
standard (what is set stays as it is until the key is pressed). with all five off, nothing measured and the same
settings as in v0.8.2 the picture is v0.8.2's: the same bytes from every colour conversion pass and from the block
matcher on recorded clips, checked (the block matcher's on one mac, see its entry; the live path by reading). every
figure below is from made-up or recorded frames measured offline.
real frames keep the source's colour detail and colour from brightness have had one look on one screen (an xbox
through a blackmagic recorder), and key 1's settings were picked by eye on that screen; colour read once, colour
position, the fades switch, the measure item and the quicker block matcher have had none.

- motion > frame generator > find the shift through fades and flashes (block matching, with find the whole picture's
  shift first): the shifts are compared with the brightness difference taken out, and no shift is trusted where a
  fade or a flash goes deep in one pair. a made-up 30 % fade a pair: 34.34 db against 17.80 with shift first alone
  (34.36 with it off). made-up fades and level jumps of any speed (a flash here is a jump in brightness, not one
  white frame between two others) within 0.11 db of shift first off;
  ordinary motion the same to 0.01 db; 0.05 to 0.16 ms more a pair. bars round the picture that stay as they are
  are left out, black or any level: with grey or light bars 21 of 72 made-up fades came out worse than shift first
  off, now 4, by 0.10 db at most. still wrong: a cross-fade of more than about half in one pair (4 to 7 db
  under shift first off), and a 30 % fade inside a pillarbox on a picture 640 px wide (20.4 db; the same at 1080p is
  fine).
- picture > colour > real frames keep the source's colour detail: with frame generation on, real frames are drawn from
  the source's 4:2:2 colour instead of the 4:2:0 copy made for the interpolator. on recorded clips made 4:4:4 at half
  size, real frames' colour 1.7 to 3.9 db closer to the truth. made frames stay 4:2:0, so coloured edges change
  between real and made frames, at half the shown rate (more than 6 of 255 on 63 to 87 % of the pixels along saturated
  coloured edges). 0.06 to 0.2 ms of cpu a frame, made frames 0.12 ms more on the gpu.
- picture > colour > colour from brightness: colour brought to full size guided by the brightness (chroma from luma
  prediction), on every frame. test clips 1.6 to 3.7 db closer in colour, the xbox recordings +0.25 / +0.09 db over
  real frames keep the source's colour detail, made frames 0.8 to 1.3, a made-up card of coloured text 2 to 12 db.
  0.15 to 0.2 ms a real frame at 1080p with the gpu busy, 0.7 with it idling; about twice that with colour position.
  its shaders are built in the background the first time (about 0.4 s).
- picture > colour > colour read once (sharper): without frame generation and the noise filter, the source's 4:2:2
  colour is blended once instead of twice: a colour impulse comes out 0 0.5 1 0.5 0 instead of 0.125 0.5 0.75 0.5
  0.125, 0.8 to 1.2 db closer in colour on recorded clips. with colour from brightness on it is not used (that reads
  each sample as sent itself).
- picture > colour > colour position: blue left, red right: on seven recordings from one xbox through one
  blackmagic recorder (one game) the blue-difference channel sits 1 pixel left of where the standard puts it and the
  red-difference 1 pixel right. read there, colour edges land on their brightness edges (measured lag 1.00 -> 0.00
  pixels, the fringe beside sharp edges down 25 to 30 %; +3.4 db in colour without frame generation, +2.2 to 2.6
  with it, on frames with that offset put in). on a source that follows the standard it costs 2.5 to 3.5 db, so it is
  kept per source, standard unless set, and idle (the overlay says why) on an rgb signal converted by meyra, a 4:2:0
  source and a replayed clip. other numbers as launch arguments for the session: `-chromaCb ' -1' -chromaCr 1` (a
  negative number needs the space in front, or macos takes it for a switch). with colour from brightness each
  channel is fitted where its samples sit: 46.6 / 49.0 db on the xbox recordings against 45.1 / 47.7 with the position
  alone. apple's interpolator, metalfx, the second generator and the noise filter were checked with colour impulses
  and the offset pattern: apple's moves colour right by 0 to 0.6 pixel by place (the two channels within 0.2 of each
  other on the offset pattern, 0.21 apart on a still colour step), the others by under 0.05 (in a test harness, not
  in meyra's own pipeline); none moves the channels apart as the source does, so made frames keep the correction.
- the overlay has a row for each of the colour switches while it is on, saying on, or why it is idle (setting up,
  could not be set up, the source, frame generation). a colour position build that failed unticks its menu item; the
  other switches stay ticked, their row says it could not be set up.
- picture > colour > colour position: measure this source: finds where the source's two colour channels sit against its
  brightness from its own 4:2:2 frames, instead of the fixed preset, or says that it is not sure. it takes ten seconds
  or more, up to a minute, shows its progress in the overlay and changes nothing. a sure result becomes an entry of its
  own in the menu, to flip against the standard and the preset; picked, it is kept for that source, to a tenth of a
  pixel. another signal while it runs starts it again where it can be seen (not on a card that sends one size without a
  break), but does not put off the end: without a sure result a minute after the start it ends as not sure.
  measured offline: six of seven xbox recordings (10 s each) come out at blue -1.0, red +0.9 to +1.0 after 10 s, the
  same six with the colour moved to where the standard has it at blue 0.0, red -0.1 to 0.0; the seventh has too few
  different pictures with colour and stays not sure, with the same numbers as the others. its limits were set on these
  same recordings, all from one xbox, one recorder and one game, so this is no test on new material. made-up cards with
  known places: within 0.01 pixel, soft half size frames within 0.11, before the rounding to a tenth. it is sure up to
  about 1.25 pixels either way (1.4 and 1.5 on two recordings).
  not sure: a made-up outward shift of the colour, as some games draw it, of 0.5 to 4 pixels at the sides, an almost
  grey picture, a still one, colour that has nothing to do with the brightness, fewer than 19 different pictures. a
  made-up shift of 0.25 pixel, or of 6 and more, can pass on sharp made-up cards, with numbers at most 0.1 off. no real
  game with such a shift was tried. idle, with the reason: a 4:2:0 source, an rgb signal, frames macos converts. about
  0.3 to 2 ms of cpu a second while it runs, none otherwise. it never ran on a live source.
- a colour position picked while a replayed clip plays is not saved. the line after picking one says what is set, and on
  a replay that the clip is not changed.
- key 1, standard, holds other settings: a net trained on gta vi (enhance > gta6 look 6x16 perc) on real frames only,
  supersample, look middle, the soft still rule and hud lock, and no dither removal; metalfx, medium sharpening and
  apple's frame generation on the tick as before. it held dither removal, metalfx, medium sharpening and apple's frame
  generation with every experiment off. a new install still starts with those (by hand: 3, G, then ] three times, with the
  built-in 3 and not one of your own saved on it), and key 2 is still the picture as the source sends it. on games
  other than gta vi the net may do worse. the delay with the new settings was not measured.
- block matching does less work for the same made frames: a pixel that is offered the same vector twice tests it once,
  and a side that sits a whole pixel off is read once, not 16 times. the same bytes as before in all 270,000 made frames
  and 76,000 vector fields compared (recorded and made-up clips, every switch, 640x360 to 2560x1440). that was measured
  on one mac (m4 max, macos 27.3): another gpu, or another macos' shader compiler, could round a pixel by one level (the
  self-test allows that and says so). gpu time for a pair and its middle frame there, at a 30 fps game's pace and the
  gpu otherwise idle, so at a low clock: 1080p almost still 2.99 -> 2.41 ms, a slow pan 3.11 -> 2.75, fast motion
  3.34 -> 3.20 (one job after the other 1.25 -> 0.93, 0.68 -> 0.61, 0.72 -> 0.70); scaled up to 1440p, at the game's pace,
  4.91 -> 3.91, 5.14 -> 4.52, 5.46 -> 5.24. a middle frame alone at 1080p 0.66 -> 0.28 to 0.61 ms, less gained away from
  the middle in fast motion. with made frames as sharp as real ones only the search gains.
- the app carries the licence texts it has to: `LICENSE`, `THIRD_PARTY_NOTICES.md` and flyhigh engine's licence and
  notice are in its resources folder (the zip had none of them), and about meyra shows the copyright and licence line.
  the readme and the tooltip no longer say the debug report has no names: it leaves out serial numbers, folders and the
  owner names it recognises, and the manual lists what it misses.
- small fixes from a read through the whole code. an update that needs a newer macos than this one is refused before
  anything is replaced, no entry of its zip may point outside the folder it is unpacked to, and only one install runs at
  a time. copy debug report no longer fails on very long device names. a replay folder with letters like ö in its path
  plays. a late message of the source before no longer lands on the new one, and a capture device that goes away in the
  same instant as a source change no longer touches freed memory (tried with a made-up device, not a real one). a
  blackmagic frame that could not be read is counted in the log. a colour position measurement whose picture came late
  gives that as the reason instead of blaming the picture. three references in the notices point at the right place
  again.

## v0.8.2

released: 2026-12-18

two fixes from one report (elgato hd60 s+, m1 pro, macos 26.5). nothing else changed.

- system capture: where macos runs the chosen size and rate in another pixel layout of the device (yuvs asked, 420v
  run), the format is no longer set again after the start. the hd60 s+ showed a picture for a split second and then
  stayed black over that second call. the output converts the layout anyway; the log says "left as it is", no
  "macos runs" hint comes up, and the report still shows what macos runs. over the device's own layout the format is
  never set again: a rate that differs there is set alone where that layout takes it, else left with the hint. a
  size that differs is set again as before, and if frames came and then stop for 2 s after that, capture starts once
  more without it (once a start, logged). `-avfReapply always` still sets it every time.
- frame generation on a mac whose interpolator takes less than the 1920×1080 assumed on macos 26: a refused size
  ("must not exceed 921600") is no longer asked for again and again. the count it names becomes the limit for the
  run, and fit larger sources makes a 1080p source 1280×720 (or a size near it) there, so apple's generator runs.
  the log, the debug report and the overlay say the limit was learned from the refusal; with fit larger sources off
  the overlay says to turn it on. generate at 1344×768 and 1536×864, over that limit, run at the fitted size. a mac
  that takes 1080p is not affected.
- neither was run on such a card or mac: tested by the self-test's rows only.

## v0.8.1

released: 2026-12-14

two switches for usb capture cards that hand a 30 fps game's repeated frames back a little different: every frame then
looks new and frame generation makes nothing. both experimental, off by default and for this session only (not saved,
not in the presets). nothing else changed; with both off meyra runs as v0.8.0.

- motion > assume 30 fps in 60 hz input: for a 30 fps game at 59.94 or 60 hz. every other frame is taken for a repeat
  without asking, and frame generation makes the in-between. which frame of a pair is the repeat is read from the
  frames, so a frame the game drops or shows only once turns the pairs. turn it off for a 60 fps game: every other real
  frame would become a made one. off again when another source is picked. by bartholomeas, pull request 3, with a
  phase fix.
- motion > find repeats by their rhythm: assumes nothing. while the picture moves it takes the small, large, small,
  large rhythm of the steps between frames, and lets go at the first frame that breaks it. a small step has to be
  nearly the same picture, so a 60 fps game with half-rate animation or a blink is not taken; one where every second
  frame changes only a small part of the picture, or barely moves anywhere, can be, so turn it off for a 60 fps game
  too.
- both act only while frame generation runs. while one is on, the full overlay has a row for it that says on or why
  idle.
- measured offline only, on a recording of a 30 fps game whose repeats were made 0.6 to 1.6 levels different (the
  contributor measured about 0.6 on their usb capture card; 1.6 is the heaviest we tried): about 28 made frames a
  second at 59.94 hz in with assume 30 fps (about one frame in twenty called the wrong way round, at the game's own
  dropped and single frames; none of its distinct pictures lost), about 21 to 22 with the rhythm. of a 60 fps
  recording the rhythm took no frame for a repeat. neither switch was tried on a card that needs it, and neither was
  looked at on a screen. with the rhythm on, the log says once a second whether its test of a repeat would keep a
  card's repeats out.

## v0.8.0

released: 2026-12-14

a fourth frame generator, made frames for 1440p and 4k sources with apple's, a switch that rides out sound stalls on
a busy mac, and a log of where frames wait. fit larger sources is on by default; every other new switch is
experimental and off unless you turn it on. the built-in presets are the same as in v0.7.0.

- fixed: an output whose own delay is more than the picture's (bluetooth, airplay, a tv that reports its delay) and that
  hands out large buffers (about 384 frames and more) never started the sound. it now starts within about a second and
  keeps playing, also when the buffers grow while it plays; an output picked after one that stayed silent aims at its
  own floor at once, not the old one's. checked in a test harness, not yet heard on such a device.
- fixed: when the window came back after it was hidden or covered, the first picture's age (seconds, on a still game)
  counted as the picture's delay and the sound aimed at it: music could jump back and play late, or go quiet. that
  picture is left out now, as is a frame held back over half a second through a pause, and the aim stops at 1.2 s.
- fixed: the debug report could come out empty when a long line was cut inside a character, and the clipboard was
  then emptied while it said copied. lines are cut on a whole character now, and it says copied only when it was. an
  owner's name in front of a device name the report lists ("jane’s airpods pro"; up to four words where a name starts,
  two inside a sentence in front of an apple or beats name), with a look-alike apostrophe, a latin name before 的, の or
  의, or in a network-style name ("janes-macbook-pro.local") is taken out now too. not: a lower-case owner of two
  words, an owner's first word inside a sentence when it is one that starts sentences ("in", "this"), a network name
  whose owner part is a product word ("airpods-iphone" stays whole), a latin s-name with a full stop right after it
  ("seen mary-anns-ipad.").
- motion > generate at > fit larger sources, **on by default**: apple's interpolator has a size limit (macos 27 tells
  it, an m4 max says 1920×1080; macos 26 has no query and the same is assumed). a 1440p or 4k source started it and then
  failed every call: no made frames, "not working for this picture". now it gets a copy shrunk to fit and the made frame
  is enlarged back; real frames are not touched. on a fast 1080p clip enlarged to 1440p and 4k the made frame came
  within 0.1 db of what the 1080p source itself gets. the cost per real frame: the convert and the shrink together
  about 0.8 ms at 1440p (the app's own log, one run) and about 2.9 ms at 4k (convert 1.5 + shrink 1.4, in a test
  program); apple's call at 1920×1080, 10.9 ms on average in the app at 1440p (12-17 ms in a test program). a source
  over twice the fitted size either way, or with no size the interpolator takes near its shape (4096×2160, 3840×1440,
  3840×1620, 3840×2400, 5k and up), fails as before and says why; 3840×1080 gets 1920×544. looked at once on a screen at 1440p, from a replayed clip on one mac; not yet from a card, not at 4k. off:
  as before. the built-in presets turn it back on.
- motion > frame generator > metalfx with motion vectors (experimental, macos 26; I steps to it where the gpu has it):
  apple's metalfx interpolator led by motion the media engine measures. 32.6 db against apple's 31.2 at full size on
  nine clips, about equal on a second, larger set with real footage, 4 to 8 db worse on fades; about 6 to 8 ms a frame
  at 1080p against apple's 11, the middle only, up to 2560×1440. at the side edges of a fast pan an edge guard takes the
  motion from further in. method from metalgoose.
- frame generator > keep still things out of the search (experimental, block matching): the hud, a minimap or a logo
  that stands still is taken out before the motion is searched, so the scenery behind it no longer sticks or smears.
  1.2 to 1.4 db closer next to the hud on test clips, about 0.8 ms more a pair. looked at on one 30 fps game, one
  setup.
- output rate > apple's generator makes every in-between frame (experimental, generate at 1536×864 or smaller): the
  quarters of a gap, not only the middle, for times 3 / 4, every refresh at 100 / 144 hz and even out. a few ms more
  delay. gains simulated; on a screen at 100 hz with a 30 fps game it still looked choppy on pans.
- output rate > line up with the screen's refresh (experimental): where a frame spans two or more refreshes (60 fps on
  120 hz, fixed 30 on 60), fewer bursts of uneven steps (300-330 a minute to 34-61 on recorded material replayed at
  120 hz) for about 2 ms more delay. simulated only, not yet on a screen.
- audio > follow the picture's delay (experimental): a change of the picture's delay over 10 ms is taken at once, with
  one or two short dips instead of four (68 ms: in step after about 1.5 s, not 5). measured offline, not yet heard.
- audio > ride out sound stalls (experimental): small, medium, large (60, 100, 150 ms) or automatic (about 13 ms on a
  calm mac, up to 150 while it stalls). sound delay held in reserve so a busy mac does not break the sound up; it costs
  that delay where the sound would play sooner (bluetooth). replayed on recorded material from a loaded mac: 60 to 99.8
  % fewer seconds with a dropout, by step. heard on one setup: automatic on this release's code for 19 minutes,
  about 17 on bluetooth earphones and under 2 on the mac's own speakers, with output switches, nothing wrong heard (one
  dropout in the log, the reserve 59 ms on average, 99 at most); medium on bluetooth earphones on a build before the
  last sound fixes, with few stalls; the fixed steps not yet on this release's code. small, medium and large hold one
  output call more than their figure (2.7 ms at the usual 128 frames), as automatic does, so each rides out its full
  figure at any call size and none fades with no stall. automatic's pause is at least 10 ms and its
  reserve never under its least of 10 ms: a lateness that lasts, or holds of one size that keep coming, cost a few
  pauses while it grows, not a fade at each. with standard capture (usb cards) a stall the reserve rode out is not
  followed by re-seeks, from the 32nd chunk after the source starts (about a third of a second, up to about 0.7 s on a
  device that sends large chunks); a hand-over that becomes later for good is followed, also when it jitters. these
  checked in a test harness, not yet heard.
- source > keep capture on time under load (experimental, a blackmagic device's "(blackmagic driver)" entry only): the
  driver's hand-over thread runs in the real-time band, as meyra's drawing thread does, and is given back if the system
  keeps taking it away. at most 0.02 ms late instead of up to 37 ms (p99 0.01 against 2-3 ms) in a test program under
  heavy load; not yet tried with a card under load.
- meyra > log where frames wait: for a log. two more lines a second (where each frame waited on its way to the glass,
  holes and what each is put down to: late call, late gpu, held after the gpu, missed its refresh; meyra's threads and
  the load) and a line when the window's state changes. about 30 ns a frame and half a ms a second, measured outside the
  app. of 32 stalls put in on purpose on one screen (100 hz, a window), 31 were put down to the right place; one late
  call read as held after the gpu. capture and sound stalls show as a late call. the window lines are not yet checked on
  a screen. at an output rate's times n and source rate a hole is judged by the presents' own spacing, and a still
  picture shown again only to keep it up, or a repeat the early schedule does not show again, is no hole: 0 on 24
  steady cadences tried offline, a lost present still one. the cpu line gives the whole thread's cpu for capture and
  the sound feed (one figure when one thread does both, as on a blackmagic card) and says a pause of half a second
  or more apart from the calls' spacing.
- changed: the full overlay fits the window: its columns are evened out by whole groups, the label columns are as
  wide as the longest label (none ran into its value), an output rate's numbers and note go on lines of their own,
  and when it is taller than the picture its text gets smaller, down to 8 points; below that the compact overlay (at
  its full size) says the switches need a taller window. laid out offline at five
  window sizes with most switches on, a running picture's rows and the longest values of the rows that have long ones:
  the full overlay fits from a 1600×900 window up (in points: a 1920×1080 window on a 2x screen is 960×540 and
  gets the compact one); a 720p window can get the compact overlay with the note. not yet looked at on a
  screen.
- changed: shift + T steps generate at back; bring back detail moved to option + T (⌥T). shift steps one back on every
  key that steps through choices: W H R C M N S T I `.`. I has a fifth stop, metalfx, where the gpu has it. window >
  window size > previous size. saving a preset is still shift + a number key of the number row, now written ⇧1 … ⇧0.
- changed: picture > colour reads "bt.709 (the video standard)" and "srgb (the computer standard)". the picture is the
  same; the old words were backwards: on macos 27 bt.709 is shown as a reference tv shows it, the darker of the two.
  macos 14 may show it lighter, not checked; the debug report says how this mac shows it. snapshots in srgb or the
  screen's own are tagged srgb now, so they open as the window looked; bt.709 ones are unchanged.
- changed: menu items that cannot act are greyed, and the overlay says why: frame schedule and show late generated
  frames with frame generation off or an output rate running; generated frame deadline also on the tick schedule (the
  default); even out outside its modes; enhance real frames only and steady enhance without an enhance net; super
  resolution's pad edges and run with frame generation unless it is the upscaler; the output rate where the source's
  picture format is not one it takes.
- changed: a run with `--log` or `-frameLog` turns log where frames wait on by itself: the two lines a second, and
  `commit`, `gpustart`, `gpuend` in the frame log after any of `catch`, `yield`, `held`, `made`. a script that reads
  the frame log by column position sees them; `-presentStats NO` leaves them out, to compare with an older log. the
  log also says once at launch what size apple's interpolator takes.
- changed: the overlay's delay reads `-` in a second where nothing new reached the screen; the display line says when
  match display refresh keeps a variable refresh screen fixed (only automatic leaves it variable in full screen); the
  full overlay's fit larger row reads "idle: the source fits as it is" on a 1080p source.
- changed: debug report: a "log, kept events" part keeps the last 8 of each kind of event line, the last lines are the
  last 30 instead of 20, and the machine part has the interpolator's size and fit larger sources.
- eight new setting keys: `genFit` (on unless set to 0), `genHudErase`, `genMulti`, `ratePhase`, `audioFollow`,
  `audioCushion` (0 to 3, 4 automatic), `rtCapture`, `presentStats`; and `genModel` 4. your own preset saved with
  v0.7.0 or before sets the three new motion ones off and fit larger sources on.
- hidden, for tests: `-probe 1` counts what the window server showed of meyra's window (macos shows its recording
  mark meanwhile), `-injectStall`, `-genEdgeGuard 0`, `-ratePhaseLead MS`, `-presentOverlap NO`. `make release` runs
  `--self-test` and the signature check first.
- manual: bring back detail costs about 0.7 ms more a frame, not half a ms. a 30 fps game with apple's on a 60 hz
  screen: times 3 or times 2 (the real frame and the exact middle) was steadier and about 30 ms quicker than fixed 60
  with even out, on one game. variable refresh in full screen wants match display refresh on automatic, and with an
  output rate the one variable refresh screen tried did not follow: a fixed 60 hz mode was smoother.
- licence: the notices credit metalgoose (metalfx with motion vectors, line up's idea, every in-between), macframegen
  by kylecurtisbiz and omerdikyol's fork (every in-between, the probe), veyra nrvideo and pushfps (keep still things
  out), protium (log where frames wait, keep capture on time). methods only: none of these features includes code of
  any, with one exception: keep still things out takes its still rule from hud lock, which is a port of pushfps's
  shaders (gpl-3.0 or later, see the notices), restated in src/blocks.mm.
- going back to v0.7.0: if you picked metalfx with motion vectors, or saved a preset with it, pick another generator
  first: v0.7.0 reads that choice as the second generator at 480 lines (with its files installed it runs, else apple's
  runs and the overlay offers the download). everything else is safe: v0.7.0 ignores the new keys and keeps them for
  when you come back, and a 1440p or 4k source makes no frames there again. meyra > revert to previous version puts
  back the version the in-app update replaced; after a fresh download take Meyra-v0.7.0.zip from the releases page.
- known limits: on some fixed 120 hz screens, in a window with frame generation, frames land unevenly; line up acts
  only with an output rate and is simulated only. on a heavily loaded mac the picture can still stall; ride out sound
  stalls helps the sound only. 4k60 from a usb card that compresses on the way: open, no log of it yet. metalfx with
  motion vectors can tear on a whip, and a soft smear stays at the side edges of fast pans. the limits of the earlier
  releases still hold. to help: run with `--log ~/meyra.log` (log where frames wait comes on by itself),
  play the case for a minute, attach the file and help > copy debug report.

## v0.7.0

released: 2026-12-01

pick where the sound plays, meyra's own volume and mute, sharper made frames at 720, and two experiments for the
output rate's delay. the new motion switches are experimental and off unless you turn them on.

- audio > output: automatic (the mac's default output, exactly as before) or a device you pick. the choice is kept by
  the device's uid: while it is unplugged the default plays, and it plays on the device again within a second of it
  coming back. a device that is listed but will not start (still connecting, held by another app) leaves the default
  playing and is tried again after 2, 4 and 8 s, then every 30 s, and at once when it comes back as a new connection.
  a switch or a retry starts the new output beside the one that plays and hands over with a short fade-in, no gap;
  when neither the new one nor the default starts, the old one plays on and it is tried again. a device with more than
  two channels gets the speaker pair set in audio midi setup (untested, none at hand). two devices with the same name
  are told apart by a number. greyed while play audio is off. the overlay's output row and the sound line say chosen,
  not connected or did not start; the debug report lists the outputs by a short hash, never the uid.
- meyra's own volume and mute, the mac's volume is left alone. ↑ ↓ and the number pad's + − go in 21 steps of 5 %, the
  level is the step cubed so the steps sound about even (50 % is -18 db), and 100 % leaves the samples exactly as
  before. `\` mutes. in the audio menu as volume up ⌘↑, volume down ⌘↓ and mute ⌘`\`. a bar shows the level for
  1.5 s, also over a source's first picture while the volume is under 100 %. the volume is saved, mute is not: every
  start is unmuted. recordings keep the full level. where the `\` key types another of meyra's keys (danish,
  japanese) only the menu mutes. with play audio off the keys say so.
- motion > generate at > bring back detail from the real frames (experimental): with apple's generator at 1280×720 on a
  1080p source, macos 26. while apple's works on the small copies, the media engine finds the motion between them,
  and the enlarged made frame gets the real frames' fine detail moved along it, as far as the two real frames agree.
  on game clips it wins back roughly half of what 720 loses against full size (59 to 65 % with the default still
  rule), for about half a ms more a frame, the slowest about 1 ms more. still areas shimmer a little more than plain
  720, a fast camera turn gains nothing over 1536×864. the gpu part is waited for at most 3 ms, else that frame goes up
  at 720 as before; once it runs, the deadline by the slowest waits at least 6 ms instead of 12. idle while the noise
  filter is on. shift + T turns it on and off, on also sets generate at to 1280×720. the method
  follows playglide.
- generate at > trust only vectors that come back (experimental): a second set of vectors the other way, a side whose
  vector does not come back gives no detail. measured no gain, kept to look at by eye.
- output rate > catch up after a hiccup (experimental, off): every screen refresh, or a fixed rate with ride out, not
  with even out. a hiccup of meyra's own (a frame handled late, a short stall) can leave the delay a refresh higher,
  for good at a fixed rate. this keeps the hiccup out of what the delay follows (every screen refresh), or steps back
  to the earliest delay that still holds over a third of a second (fixed rate), at most once in 5 s, and stands aside
  while hiccups come in a series. the gains were measured in simulation only, on replays of recorded timings (stuck
  runs after a one-off stall: up to 44 % to none), not yet on a real screen. the rule follows zerofg.
- output rate > made frames give way (experimental, off): times 2 / 3 / 4 and times 2 following the gap, or the output
  rate off on the early schedule (not in turns) with a game at 55 fps and up. a made frame that would push the game
  frame after it a refresh later is left out: fewer made frames, less delay. on a game that drops a frame a second about
  3 to 8 % of the made frames go and the delay to the glass fell from 61-73 to 53-61 ms, in simulation only, not yet on
  a real screen. the rule follows zerofg.
- six new setting keys: `audioOut`, `audioVol`, `genDetail`, `genTrust`, `rateCatchUp`, `rateYield` (mute is not
  saved). the built-in presets set the four motion ones off; your own preset saved before v0.7.0 takes them as off.
- the full overlay has rows for detail, trust vectors, catch up, made give way, volume, mute and output; the log's
  settings lines name them when they are not at their defaults, and while either output rate switch is on a line a
  second says what it did. `-frameLog` adds `catch` and `yield` columns only when one of those two is on in the run,
  else the file is as before.
- help > keyboard shortcuts lists ↑ ↓, `\` and shift + T. hidden
  `--audio-out-test` sets up a unit on every output and takes it down, never started. `--self-test` walks the output
  list, retries and volume steps, and shift + T's reasons.
- manual: every screen refresh with apple's generator looks uneven on a screen that is not a multiple of the game's
  rate (100 hz with 30 fps), as apple's makes only the middle frame. pick block matching or blend there.
- licence: the notices credit playglide (gpl-3.0) for bring back detail's method and zerofg for the two output rate
  rules. methods only, written fresh, no code of either is included.

## v0.6.2

released: 2026-11-28

no sound from a usb capture card whose audio has another name.

- fixed: audio input > automatic found a card's sound only by the same name or a shared id prefix, so a usb card like
  "usb3 video" with its audio as "usb3 digital audio" got none, and nothing said so. automatic now tries, first hit
  wins: the device macos links to the card, the same name, the id prefix, the same usb vendor and product, the card's
  name inside the audio id. never a microphone by default, never the default input. a camera (built-in, iphone, a usb
  webcam with camera or webcam in its name) gets none on automatic, it would feed back on speakers. a webcam without
  such a word whose microphone shares its usb maker and model can get its microphone on automatic: choose none in
  source > audio input if it echoes. two devices alike under one rule go on to the later rules (two blackmagic units
  told apart by the id); none left gives none and says why. `--self-test` walks the rules over cards, cameras and
  headsets.
- fixed: without an audio input the overlay said "no sound coming in (headset)", the name being the output. it now
  says "no audio input: choose one in source > audio input". with an input open the sound line names it and how it
  was found, next to the output: "in step with the picture (input: usb3 digital audio, auto: same usb vendor:product;
  output: …)", so a webcam microphone picked on automatic shows at once. "in step with the picture" shows only while
  sound comes in, it no longer stays after the packets stop.
- the log says at every source start which audio input it took and how (also in the start line), and what the device
  runs, or why there is none: none found, set to none, not connected, no microphone access, could not be opened, not accepted by the
  session. these were silent before.
- debug report: the audio input's name, how automatic found it, its format and state, or why there is none; the
  sound line; per audio input how it is connected and its usb vendor:product; per device what automatic takes.
  changed settings lists only values that differ from what meyra uses when they are not set (a preset writing its
  switches off is no change), and per-source entries carry the short hash: two "formats[avf]" are now two labels.
  the window's message comes with its age, so a "starting…" from minutes ago reads as gone. a usb card id with its
  leading zero dropped is shown as usb vendor:product too.
- help: the sound entries say where the audio input is (source > audio input; the audio menu only has play and the
  delay).

## v0.6.1

released: 2026-11-27

fixes from a read of every setting against its menu, keys, overlay and docs.

- fixed: the i key now steps apple's, second generator at 480, at 720, block matching. without the second
  generator's files it is apple's, second generator (return downloads it there), block matching. m now reaches hashed
  filters and plain; apple super resolution is skipped where the menu greys it. help > keyboard shortcuts and the
  manual say so.
- fixed: the debug report and `--list-devices` kept an owner's name behind a device ("iphone von …", "iphone de …",
  "iphone d’…", "iphone di …", "ipad van …") and in front of it ("alexs ipad", "alexin iphone", "アレックスのiphone"),
  also in the report's last message and last error. a name with an apple device in it (a plain mac too) is now
  rebuilt from the device words (model, pro, max, 15) and camera or microphone words, in any case or script; other
  names lose the owner after von, van, de, di, da, do, d’ and before 的, の, 의, while "câmera do studio display" and
  the like stay whole. every line of the report gets the name rule for the device names it carries, also those of a
  source used earlier in the run. `--self-test` checks the rules on names and report lines, and that i and m reach
  every choice.
- fixed: the full overlay cut values at 18 characters, so most idle reasons could not be read. a long value goes on
  over the next rows. three row names were shortened to fit: even late frames, real frame at cut, enhance made too;
  rows the output rate overrides say "by the output rate", the capture clock "used by the rate".
- fixed: stabilise showed as on while it stepped aside for frame generation. overlay and order line now go by whether
  it ran: amber "idle: steps aside while frames are made" otherwise.
- the compact order line gives every step a dot, not only the ones with a key (grain, stabilise, side bars, letterbox
  crop, side stretch, frozen). "side bars canvas, glow only" where the canvas cannot run.
- `muteOutput` and `frameLog` count on the command line only (`-muteOutput YES`, `-frameLog FILE`); a `--set` or
  `defaults write` of them is ignored, so the speakers can no longer stay silent behind a ticked play audio. one
  saved by 0.6.0 is left out of the report's changed settings.
- `--command ratesnap` without a number keeps the value instead of setting 0.
- tooltips: save current switches as says what a preset keeps (and has a tooltip of its own); "take one side, steady"
  names the switch it is compared with; real frames > some says it is the default; blend says it needs block
  matching to start; glow with past picture loses "(any rate)"; apple super resolution's title on the output rate
  says it steps aside while made frames go up; the layout tip says experimental; the status overlay's tip and its
  h line no longer promise every switch.
- manual: presets set vsync (built-ins turn it on), as they always did; the full overlay has most switches, not all,
  and names the ones it leaves out; the still-area rules credit metalgoose; known limits: capture clock drift on
  30 fps content, not measured; the debug report's name rules; test arguments listed. readme: ride out has three
  ticks. smaller corrections to w in full screen, n and source > format.

## v0.6.0

released: 2026-11-27

frames at any rate, side bars that are not black, a way round usb cards that send too few frames, and a debug
report to paste. the new switches are all experimental and off unless you turn them on.

- fixed: v0.5.0 with game mode in full screen switched off edited its own bundle (it took the game mode keys out of
  its `Info.plist`). that broke the app's signature, and macos then refused it the camera without asking, while the
  switch in system settings still showed on. every start put the edit back, so even a fresh copy broke itself again.
  game mode off is now macos' own per-app switch (the one in the game mode item in the menu bar), a flag outside the
  app, and the app is never edited. updating heals it: the update is a fresh, signed bundle, the old setting carries
  over as the new flag, and a copy edited by v0.5.0 is put back when the original was kept. if the signature is
  broken anyway, the camera message says so and what to do.

- motion > output rate: how many frames a second go to the screen and when, instead of one made frame between two
  real ones. every signal tick, every screen refresh, fixed 30 / 50 / 60 fps, times 2 / 3 / 4, times 2 following the
  gap, source rate. block matching makes a frame at any point between two real ones; apple's and the second generator
  only the middle, the other slots then show the nearer real frame (the overlay says so). needs frame generation on,
  so macos 26. the frames go up no faster than the screen refreshes: a times mode the screen cannot take is thinned,
  down to real frames only. every screen refresh leaves the display at its own rate and greys match display refresh.
  while more than one frame in ten is made, the enhance net after generation, apple super resolution and stabilise
  step aside, and the schedule, deadline and late frame switches decide nothing.
- output rate > blend in-betweens instead of generating: a cross-fade of the two real frames by time. no motion to get
  wrong, softer, little gpu.
- output rate > real frames (fewest, some, more, all): where the screen's rate is not a whole multiple of the game's
  (30 on 100 hz, 25 on 60), how many pictures go up as themselves rather than as a made frame a little off their time.
  default some.
- output rate > ride out dropped frames (one, two, three ticks: +17, +33, +50 ms at 60 hz): delay held on purpose, so a
  game frame that comes late is still in time and the gap is filled with made frames at even steps. no hold, no
  catch-up. the price is that delay all the time. a frame a tick late (50 ms at 30 fps) needs one tick, a missed one
  (66 ms) two.
- output rate > even out the game's late frames: with ride out on, a late game frame is shown one frame's step after the
  one before, not by when it came, because most 30 fps games move a fixed step a frame, late or not. takes out a
  rattle on near detail while turning. the costs are real: about a tick and a half more delay at the same ride out,
  nearly every frame on screen is a made one, the sound is not stretched so lips can drift up to about 30 ms either way
  for a moment, and a game that moves by the time passed gets the rattle instead. tried on one game so far.
- output rate > enhance the made frames too: the enhance net keeps running while made frames go up, on every frame.
  steps aside for 15 s (longer each time) when the gpu cannot keep up.
- motion > frame generator, six more switches for block matching: find small fast things, go soft where the match is
  bad, take one side, steady, keep the followed character whole, show a real frame across a cut, made frames as sharp as
  real ones. go soft and the real frame across a cut only act with an output rate and are grey without one. block
  matching with all six off makes the same bytes as in v0.5.0 at the same gpu time; their kernels and memory are set
  up only once one is on (what stays: about 1 mb at 1080p, 4 at 4k).
- picture > side bars: what the window leaves around the picture can be grey, a dim glow from the picture's edge, or
  the glow with what the picture showed there a moment ago. brightness and softness steps. the picture itself is not
  touched, snapshots and recordings leave the bars out.
- side bars > fill the window with letterboxed pictures: a wide cutscene with black bands, steady for a second, is made
  larger so the band fills the window. lets go at once when anything shows in the bands.
- side bars > stretch a third, two thirds, to fill: the picture grows into the side bars, true in the middle, wider
  towards the edges.
- source > format > layout: where the device offers its format compressed as well, uncompressed (least delay, as
  before) or compressed (mjpeg). some usb cards only reach 60 fps compressed. per source, also in choose source. the
  format meyra opens by itself is marked (default).
- when a capture card delivers well under its format's rate while the mac keeps up, the overlay says so and what to try
  (compressed, a lower format, a usb 3 port without a hub). the motion line and cadence say it too. cameras are not
  watched, and a card that evenly passes a 24 to 50 fps signal through gets no hint.
- system capture reads back what macos really runs after the start and a second later (size, pixel layout, rate) and
  sets it once more if it differs; if it still differs, the hint says so instead of blaming the card. every second the
  log gets a capture line: frames from the device, their timestamp spacing, avfoundation's drops by reason, buffers
  without a picture. the overlay shows a mismatch or drops only when there are some.
- help > copy debug report: the mac, its screens, the capture devices and their formats, what runs now with the
  capture counts, the capture start lines kept apart (asked, what macos ran, set again, first frame), camera and
  microphone permission and whether the signature holds, and the changed settings, as text on the clipboard. no
  names, serial numbers, mac addresses or folders. `--debug-report` prints the same and quits.
- help in one place: the readme's new help section goes symptom by symptom (tearing, stutter, too slow, delay, no
  picture, colours, sound, …) with the menu item or key for each; the manual's table points there. help > common
  problems and fixes opens it, help > discord opens the discord, and the no-picture message names the first.
- `--list-devices` lists, under each system capture device, every pixel layout it reports per size and rate. names are
  cleaned and ids shortened to a short id and a hash; `--list-devices --ids` prints the raw ids for `--source`.
- hidden test switches for system capture, for a card that stays short of its rate: `-avfEarly`, `-avfKeepLock`,
  `-avfReapply always|NO`, `-avfOut 420v|420f|native`, `-avfAll` (see the manual). none set: the usual start.
- the status overlay has rows for all of the above, an `out` line with what went up each second (real, made, nearer
  real, late, held, left out), the delay held for drops, and "the output rate decides" on the rows it overrides. the
  order line names side bars, letterbox crop and side stretch.
- presets: the built-in ones turn the output rate off and put its switches (blend, real frames, ride out, even out,
  enhance made frames) and the six block switches back to their defaults, so a key always gives the same thing. your
  own presets keep what they saved; one saved before v0.6.0 gives these their defaults. side bars are left as they are.
- output rate > source rate is now "source rate (real frames only)", apart from match display refresh's source rate.
- known limit: ride out on 60 fps content raises the delay a refresh for a moment after a picture comes a few ms late
  (see the manual's known limits). 30 fps games are not affected.
- known limits of the output rate, all in the manual: every screen refresh on clean 60 fps still holds a slot now and
  then and its delay saws between about 16 and 45 ms; times 2 on 60 fps on a 100 hz screen makes no frames but adds
  about 16 ms, and with variable refresh its uneven gaps count is wrong; the overlay can say frame generation is idle
  while a rate works; full screen in or out costs a hitch of about half a second; very uneven sources swing the delay
  by tens of ms. not new: on a still picture with frame generation on, the sound can jump about 0.2 s late for a moment.
- licence: the notices name macframegen and metalgoose for the output rate's methods. the still rules "by motion against
  contrast" (since v0.3.0) are now credited as what they are: a port of metalgoose's stability blend, gpl-3.0 version 3
  only, with a comment in the shader. side bars and the newer block switches have their lines too.

## v0.5.0

a third frame generator, a sixth upscaler and a few more switches to try. all experimental and off unless you turn
them on.

- motion > frame generator > block matching: a third generator, no files to install, picked in the menu (the I key
  still goes round apple's and the second one). blocks are matched on the gpu from coarse to fine and the two real
  frames are moved and mixed along the vectors. edges of moving things can tear. when it cannot start, apple's takes
  over.
- two switches for it, under motion > frame generator: find the whole picture's shift first, for faster pans, and take
  one side where the frames disagree, instead of a double image.
- picture > upscaling > hashed filters: a sixth upscaler, menu only. per pixel one small trained filter from
  ravu-lite's table, picked by the edge under it, makes the picture at twice the size, which is then brought to the
  window. can look softer than metalfx. without a usable table it scales plain and says so in the log.
- picture > stabilise: the frame before, moved along the picture's motion, is mixed in a little. meant to steady
  edges, the effect is small. it steps aside while frames are generated.
- picture > grain: fine grain in the last pass, strongest in dark and mid tones, light to full. meant to cover the
  plastic look of areas that were cleaned out.
- motion > skip only after a lasting backlog: without generated frames, a repeat is left out to catch up only once the
  screen has been behind for half a second, not after one slow frame.
- meyra menu > take the screen buffer late: the screen's buffer is asked for after the frame's gpu work is written
  down. costs gpu time (about twice the work in one test), whether it buys delay is not measured yet.
- meyra menu > two screen buffers instead of three: one frame less can queue before the screen. can stall when a frame
  takes long.
- the status overlay lists the new switches with the others, and stabilise has its own gpu time on the stages line.
  presets turn the new picture and motion switches off.
- the readme is a short one now, to get going. the full reference, every switch with its numbers and caveats, moved to
  MANUAL.md.

## v0.4.1

- show hud areas: the outlines are only on the picture while the status overlay is on, compact or with every switch.
  with the overlay off the picture is clean. they still show while marking and for a moment after.

## v0.4.0

recording, and a switch that turns meyra off without closing it.

- recording (tab): what is on screen goes to a .mov in movies/meyra, hevc from the mac's video encoder, with the sound
  as it is played. the screen never waits for it: when the encoder or the disk fall behind, the file loses a frame, the
  screen does not. a red dot and a counter sit in the corner meanwhile and are never in the file.
- keep the last 30 seconds (shift + tab): held in memory all the time, already encoded, and tab writes them to a file:
  for what just happened. an amber dot in the corner, white for a moment after a save.
- recording menu: size (at most 1080p unless set otherwise, a bigger picture is scaled down on the gpu first), bitrate
  (by size, or 10 to 100 mbit), overlay and hint lines in the file or not, open recordings folder.
- the file carries the tone curve of the colour setting, so a player shows it the way the window did.
- meyra menu > turn meyra off: the capture device is let go and nothing is drawn, generated or played. the window and
  the settings stay, the same item turns it on again.

## v0.3.1

fixes: two picture faults in generated frames, and what a review of v0.3.0 found.

- generated frames: the green line along the bottom (and top) edge is gone. the interpolator's colour collapses only
  part of the way in the outermost rows, above the limit of the repair that was there; those rows now take the real
  frame's colour where both channels are clearly under it. last two rows green: 7.6% of pixels before, 0 after.
- generated frames with the still rule "by motion against contrast, allows for dither" (the gta6 everything preset):
  no more specks. single pixels of moving things passed for still and took the real frame's pixel. 336 a frame
  before, 10 after.
- the audio trim key also works by its place, for keyboards whose apostrophe sits on a number.
- keys: the letter a key types comes before the slash's place, so z is passthrough again on dvorak and the full stop is look
  on turkish and russian keyboards. / also works by the character.
- a stored setting below zero (upscale -1) no longer crashes the app a second after the first frame. every numbered
  setting wraps the same way, sharpen is kept between 0 and 1.
- the second generator: a download that ends after something else was chosen no longer switches to it. a bad offset in
  its json is refused instead of read. frames that keep failing stop it after three new sessions (it restarted for ever).
  a start that failed is tried again after the next gap, not only when it is chosen again.
- presets also hold the shrink method, apple sr with frame generation and its edge padding: a preset gives the same
  picture every time, and changing one of the three shows as (changed). presets saved before get the defaults for them.
- hud areas cannot be marked while the compare view shows the picture twice or in strips: the area landed elsewhere.
- tolerant repeats does nothing in passthrough, as the menu says.
- with the noise filter and real frames only, the net no longer runs on the raw frame ahead of a filter that is not
  through. the interpolator is not handed a noise filter buffer that is still being written.
- no dither removal pass on the run ahead with the net first, no shrink for the generator while frame generation is off.
- chain E:SU with a 2x net: the upscaler runs when sharpen-first has brought the picture back to the source size.
- a net file with a weight below 1.2e-38 loads.
- window > show status overlay hides the overlay again (h still goes off, compact, every switch).
- a frozen frame under a chain goes through the chain as it is now. the order line names the shrink with a look on, the
  compare strips call it shrink. the generator's peak time starts over with another generator or size.
- net names with umlauts read right in the menu and the log. --set enhance=N holds. restore built-in presets clears the
  (changed) mark. compare and presets have their own tooltips. the passthrough texts say that one repeat is left out
  when the screen's queue has backed up.
- under a chain the overlay and order line follow the chain for the noise filter. a new source starts the capture clock
  over. the hud area count does not drop to zero while a preset loads. the render thread no longer looks at the disk.
- tools/mpv2net.py reads e+ and E exponents and checks how many numbers a constructor holds.

## v0.3.0 (dev release)

- the gta6 enhance nets ship with meyra (24 more), and realesr-general-x4v3 for still pictures. the readme says what each was
  trained on. a net in the nets folder with the name of a shipped one is left out, n passes the slow one by.
- the second generator's files can be downloaded on request (return while it is chosen, or the menu), after saying what their licence allows.
- the readme says how to add your own weights.
- an app icon.
- presets 8, 9 and 0 use a net trained on gta vi and say so in their name. presets > remove my preset removes one you saved.
- the readme says at the top what meyra is for and what it is not.
- compare (/) has five ways to show the original against the result: cut left / right, above / below or diagonal, side by side, stacked. shift + / goes back. the original's half keeps the game's own frame rate.
- space freezes the picture on the newest real frame, every switch but the noise filter still acts on it: for comparing without motion.
- look (., picture menu, off, experimental): a tone curve and colour factor fitted on before / after videos of gta vi
  with the dlss 5 look, in three strengths. brightness and colour only. daylight gets duller with the strong one.
- compare stages (/, window menu): the picture after every stage of the chain as strips, or the same strip from each.
- enhance nets trained on gta vi footage have gta6 in front of their name.
- licence: modified versions must be marked as such, the name "meyra" is not licensed (gpl section 7), and the readme
  says what closed source products and code agents may not do with the code and the weights.
- weights of your own in `~/Library/Application Support/Meyra/nets/` are listed after the ones that ship.
- full screen with the window's resolution keeps the picture's ratio (an ultrawide got it stretched), and w steps
  the size it renders at there.
- second code review: a 1x enhance net, apple super resolution and frame generation together made the net flicker
  (it ran on 44 of 60 frames), super resolution now steps aside there. compare view: no blinking in turns, right names,
  whole pixels, on the slash key's place (it overwrote preset 7 on german and other layouts), off in passthrough.
  the chosen net is kept by name, so new files in the nets folder do not change it. the deadline row, w on tall
  screens, a screen whose rate is changed while meyra runs, and a half precision net that will not build.
- code review: the pipeline is not rebuilt on every call without a drawable, apple super resolution only steps aside
  for a 2x net that is ready, the number row works on azerty, net files sort by number, the noise filter's status
  is per size, negative stored values no longer index out of range.
- enhance nets build faster: every layer is its own shader library and they compile side by side, pipelines too.
  a cold build of a 6x16 net 0.76 -> 0.19 s, of a 12x32 net 7.3 -> 0.66 s. the pipelines are also kept in
  `~/Library/Caches/<bundle id>/nets` (named by a hash of the generated source, the gpu and the os build); a
  missing, broken or stale file just means a normal build. the picture is the same bit for bit.
- half precision for enhance nets (enhance menu, off): layers of up to 24 features do their sums in half. one run
  a frame: 1.2x on 4x8 nets, next to nothing on 6x16 (1.04x), 1.25x on 8x24, 12x32 left in float (slower in half). within one
  level of 255 of the float picture.
- generate at (t, motion menu) has two sizes between full and 1280×720: 1536×864 and 1344×768, for apple's
  interpolator. a saved "generate at 720p: on" still means 1280×720.
- generated frame deadline (motion menu, default by the slowest = as before): by the usual waits for a generated
  frame as long as 95 of the last 100 took plus 2 ms, with no 12 ms floor. early schedule only.
- show late generated frames a refresh later (motion menu, off): on screens faster than the source (100, 120 hz,
  variable refresh) a generated frame that misses its moment goes up when it is done, a refresh before its real
  frame, instead of being left out. no room for that at 60 hz.
- keep the gpu awake (meyra menu, off, uses more power): a tiny job stops the gpu clocking down between frames.
  second generator 6.6 -> 4.1 ms a frame, a 6x16 enhance net 7.3 -> 4.4 ms. only while meyra is in front with a
  picture and a net or the second generator is on.
- hud areas (q, motion menu): mark up to 8 rectangles on the picture that always show the real frame in
  generated ones: a minimap, a health bar, subtitles. kept as parts of the picture (`hudRects`), so they fit any
  window size. clear hud areas forgets them, show hud areas outlines them. with every still rule, hud lock,
  both generators and generate at 720p. on a 60 fps clip with a still, opaque overlay: the overlay's own pixels
  come out exact under every rule (without: exact under three rules, 61 db soft, 29 db with no rule), its
  edges 28.8 db (24.6 to 31.3 without), and the game picture inside the rectangles drops from 32.6 to 24.5 db,
  because it moves at 30 there. so mark tight.
- plain passthrough sheds a backlog in the display's queue like frame generation off does (one exact repeat
  left out). it was exempt and stayed two to three refreshes behind after the display changed mode at start.
  hidden `-drain NO`: as before.
- frame generation on and a picture that was already still when generation came up (or when a switch
  restarted the schedule): nothing was drawn until it moved, so the overlay and the hint line stood still.
- below 30 fps on the tick: a frame held three signal frames was counted twice for the delay, which read up
  to 8 ms long at 20 fps (the audio follows that number). the frames shown are the same.
- presets: the preset's number stays up until one of its own switches changes, a saved preset keeps its
  enhance net by name, the hint says when the second generator's files or the net are not there, restore
  built-in presets says so in the log, the number row works by where the keys are, and the log has a
  `preset N applied:` line with every switch.
- presets on the number keys (standard, untouched, fastest, smooth, ...), shift + number saves your own over one.
- overlay in two sizes (h): the steps as they ran and one line of numbers, or every switch in three columns. hints
  stay until the next key.
- frame generator (i, motion menu, experimental): a second generator can make the frames in between instead of
  apple's interpolator. it is a small flow net on the gpu, working at 480 or 720 lines, and it is not part of
  meyra: it runs only when its three files are in `~/Library/Application Support/Meyra/flyhighfg/`. without them
  the switch says so and apple's stays in use. default: apple's, unchanged.
- three experimental picture switches, all off by default: enhance real frames only (o), steady enhance (y),
  supersample (u). see the readme. the stats line and the overlay say for each whether it acts or why not
- enhance (n, picture menu, off by default, experimental): a small neural net as shader passes on every frame,
  at any window size. fsrcnnx 8-0-4-1 and artcnn c4f16 (plain and denoise + sharpen) included; a weights file
  dropped into `resources/nets` is one more.
- still areas in generated frames (motion menu): three more rules for taking unmoved pixels from the real
  frames, so huds and still backgrounds stop shimmering. default is the old exact match.
- generate at 720p (motion menu, off): apple's interpolator on its fast path, about 4 ms instead of 11, softer.
- four experimental switches (l k p j, all off): hud lock (what stands still for a second keeps its real pixels
  in generated frames, ported from pushfps), cut test (coarse picture + histogram, flashes let through),
  tolerant repeats (noisy usb cards), capture clock (presents planned from capture timestamps).
- noise filter (picture menu, off): apple's temporal filter on real frames. about 10 ms a frame, subtle.
- full screen can keep the window's resolution and scale it to the screen (x), instead of rendering at the
  screen's size.
- overlay says which upscaler is chosen when it is idle (window no larger than the source, passthrough).

## v0.2.1 (dev release)

- frame generation off: repeated frames are shown, so each frame of a 30 fps game stays up two refreshes.
  skipped they came out uneven and looked choppy. one repeat is left out only when the display's queue has
  backed up.
- passthrough leaves nothing out: repeats and rolled frames are shown as they came.

## v0.2.0 (dev release)

- picture: apple super resolution as a third upscaler (macos 26), next to plain and metalfx. off by default.
  runs with frame generation too: the two take turns on the neural engine, which costs about 9 ms of delay.
- variable refresh: full screen on a screen with adaptive sync or promotion, meyra leaves the mode alone and lets
  the screen follow the source. about half the delay of the matched 60 hz mode, and passthrough shows every
  frame again there.
- apple super resolution: mirrored padding around the tiles against ringing at the picture's edges (on, in the
  upscaling menu).
- colour switch (c): bt.709, srgb or the screen's own colours. levels detection starts over when the signal
  changes format (an xbox going to 720p stuck on full range and looked washed out).
- window size key (w: 720p, 900p, 1080p, ...), vsync switch (v), game mode switch, and the overlay names the key
  next to each setting.
- fixes from a code audit: a generated frame from an older pair could be shown (motion stepping back), a game
  frame was lost when drawing fell a tick behind, small changes on a still picture did not show with frame
  generation on, fast vertical pans were dropped as broken frames, the screen could sleep mid-game, colour sat
  half a pixel to the right.
- blackmagic: an rgb signal (an xbox at 720p) gave a black picture. it is now captured as rgb and converted.
- more from the audit: a capture format change that fails is retried and then shown as an error (was only
  logged), frame generation and super resolution that fail every frame get a new session instead of sitting
  there "ready", sd sources use bt.601 colour, a loud surround mix is turned down instead of clipped, the
  generated-frame green repair leaves real greens (grass) alone, the microphone question no longer freezes the app.
- updater: no links in the download, a limit on what it unpacks to, checks off the main thread, and the game
  mode switch keeps the signed Info.plist so a kept previous version still verifies.
- picture: two edge-aware shader upscalers, amd fsr 1 (the easu pass) and snapdragon gsr 1. both work with frame
  generation and pick up less grain than metalfx.

## v0.1.0 (dev release)

first version.

- capture from any device macos can see, an optional vendor driver for blackmagic decklink and ultrastudio
  devices, and a replay source of raw frames.
- picture: automatic levels (video or full range), dither removal, metalfx upscaling, luma-only sharpening.
- frame generation for 30 fps games on a 60 hz signal (macos 26), on the tick or early.
- the source's audio played in step with the picture.
- display refresh matching, rolled-frame drop, status overlay, snapshots.
- updates from the project's github releases, checked at launch, with revert to the previous version.
