# How it works

Technical notes for contributors. For installing and using it, see the [README](../README.md).

## Getting into the game

Path of Exile 2 is a hardened-runtime app, so its code pages can't be written, but macOS lets a library listed in
`DYLD_INSERT_LIBRARIES` load into it. Steam's launch option for the game is `"<launcher>" %command%`, and on macOS
`%command%` is the game's `.app` bundle. `scripts/launch.zsh` starts that bundle the normal macOS way (`open -W -n -a
<app> --env DYLD_INSERT_LIBRARIES=… --args …`), so the game comes up as the active app and its fullscreen setting
applies. It also passes on Steam's own variables (`Steam*`, `STEAM*`) and `SDL_*`, and waits until the game quits, so
Steam sees it running. Only the one config height described under Notch fullscreen size changes, and only when that
switch is on.

Steam starts a launch option's command preferring Intel code (it asks for x86_64 first, then arm64). A script there
would run its shell under Rosetta, which macOS 27 doesn't install by default, and Steam then says "Failed to start
process for this game: OS Error 0". So the file on the launch option, `launch.sh`, is `scripts/launch.c`: a small
program built for Apple Silicon only, which runs natively and runs the launcher script, `launch.zsh`, beside it. It
keeps the name `launch.sh` so the launch option and older versions of either app see the same launcher as before.
Installing either app takes the launch option over from the other app's older script launcher.

The library's constructor (`src/main.m`) does nothing unless the host's bundle id is `com.GGG.PathOfExile2`. If the
library gets loaded twice, the first copy works and the second returns. The first copy removes its own entry from
`DYLD_INSERT_LIBRARIES` (and only that entry, so Steam's overlay stays), so processes the game starts don't inherit
it.

The standalone client restarts itself after an update: it opens the new copy through `NSWorkspace`, and that copy
replaces the installed app and opens it. The library swaps that `NSWorkspace` method and, only when the app being opened
has the game's bundle id, adds itself back to `DYLD_INSERT_LIBRARIES`. This has not been seen working across a real game
update yet.

### Sharing the launch option with PoE2 Mac Controller

Steam allows one launch option per game, but both projects need it. So the launcher is the same file in both projects
(and the module that edits the launch option, `app/SharedLaunch.*`, is copied byte for byte; `make shared-check` fails if
the copies drift). Each project has a folder under `~/Library/Application Support/`:

| Project | Folder | Files |
|---|---|---|
| Controller | `poe2-mac-controller/` | `launch.sh`, `launch.zsh`, `libpoe2controller.dylib`, `peer`, `settings.json` |
| Boost | `poe2-mac-boost/` | `launch.sh`, `launch.zsh`, `libpoe2boost.dylib`, `peer`, `settings.json` |

The folder a launcher sits in is the **host**: its library is always loaded. The other project is the **peer**: its
library is added when its folder has a library and a `peer` file. The `peer` file holds one integer, the shared-launch
protocol version, and its presence means "this install follows these rules". So whichever launcher is on Steam's line
loads both libraries. Each launcher builds the list itself from the files on disk, because macOS strips `DYLD_*`
variables when one script starts another, so a list passed between launchers wouldn't arrive. Settings never travel on
the launch line: each library reads its own `settings.json` when it starts.

The host rules decide what the installers do with the line. *X* is the project being installed or removed, *Y* the other:

| Steam line now | Install or reinstall X | Uninstall X |
|---|---|---|
| Launcher of neither project | X becomes host; the original line is saved | (nothing to do) |
| X is host | Update X's files only | Y installed: hand over (swap in Y's launcher, move the saved original line to Y). Y not installed: restore the original line |
| Y is host | Update X's files only (Y's launcher loads X at the next start) | Remove X's files only |

Anything the user had on the line before either project (other tools' options) is kept around the launcher. The original
line is saved once, in the host's folder (`launch-previous.json`), and the last project out puts it back. Before
installing, if the other project's library is there without a `peer` file (Controller 0.1.2 or older), the installer
refuses: "Update PoE2 Mac Controller to 0.1.3 or later first, then install PoE2 Mac Boost." A launcher on the line whose
folder or script has been deleted by hand is reported; Install repairs it by making X host, and Uninstall X hands the
line to Y (if Y can host) or puts the line back without it, never leaving a launcher that doesn't exist. Steam's
`localconfig.vdf` is only edited while Steam is closed, after a backup, and the edit is checked to change nothing but the
launch option.

## Hooks

Boost hooks Metal and one CoreGraphics call. It never patches code.

- **Method swaps** (`src/hooks.m`). A Metal object's class is found at run time (from a throwaway device, queue and
  command buffer), and `method_setImplementation` replaces the method. The original is stored first, with a release
  store, before the replacement can be called, and the replacements load it with an acquire load. Metal's `new…`
  methods return +1 objects, so each hook and the type of its original is marked as returning retained: otherwise ARC
  would autorelease every result on the game's render threads, whose pools never drain.
- **GOT rebinding** (notch only, `src/notch.m`). `CGDisplayModeGetPixelHeight` is a C function, so the game's imported-symbol
  pointers (`__got`, `__la_symbol_ptr`) holding its address are rewritten to point at boost's version.
- **When they go in.** The notch fix runs at load, before the game reads its config. The small-passes device hooks
  (`newTextureWithDescriptor:` and the shader and pipeline creation methods) also go in at load, before the game makes its
  first textures and pipelines, because they have to see every one. The command-buffer, encoder and render-pass hooks
  (concurrent compute, small passes, pass merging) go in from the main queue a moment later, once the library can learn the classes from a Metal device.
  So do the diagnostics' hooks, among them ones that only count the calls the game makes a pipeline or a texture with.

## The boosts

**Concurrent compute** (`src/compute.m`). The game opens its compute encoders serial: each dispatch waits for the one
before. Its renderer already emits a memory barrier wherever a dispatch depends on an earlier one (the D3D12 UAV barrier
rule), so dispatches without a barrier between them can safely overlap. `computeCommandEncoder` and
`computeCommandEncoderWithDispatchType:` are swapped to ask for a concurrent encoder. Only encoders requested by the
game's own executable are changed: MetalFX and other frameworks rely on serial order inside theirs.

**Notch fullscreen size** (`src/notch.m`). macOS shows a fullscreen window only below the camera notch (2992×1878 on a
16" MacBook Pro), but the game's fullscreen size defaults to the whole panel (2992×1934). The game then renders,
upscales and post-processes rows nobody can see, and squeezes the result into the visible area with an extra resample
pass. At launch, if the config asks for fullscreen at a display's width and a height a little off (within 1/12 of the
panel height) what a fullscreen window gets there, boost rewrites the `resolution_height` line to the visible height, recording the original per display size
(`notch.json`) so that turning the switch off or uninstalling can put it back, but only where the config still holds
boost's value. The game also asks `CGDisplayModeGetPixelHeight` for the height whenever it re-enters fullscreen; for a
mode of a notched display that call returns the height a fullscreen window really gets at that mode (the notch is a fixed share of the panel), so every size in the game's resolution list renders at exactly the shape the screen shows. Game 1.0.1 added a size cap: it
asks `+[NSWindow contentRectForFrameRect:[screen visibleFrame] styleMask:]` with the fullscreen bit cleared, which takes
off a title bar (28 pt), the menu bar and a visible Dock, so a 2992×1878 config became 2992×1822, stretched and saved on
exit. For calls from the game's own code with a rect covering most of a screen, while the config asks for fullscreen,
boost answers with that screen's fullscreen area (all of it below the notch). The unmodified 1.0.1 game also drops to
the windowed size after leaving and re-entering fullscreen and saves it; that session keeps it, and the launch-time
correction puts it right at the next start.
About 20 seconds after launch (and every 15 seconds after that, up to 20 times, until the game is fullscreen), a check
compares the configured size with the window the game really got and, if the height is a row or two off, learns the
real height for the next launch. Displays without a notch get only the size-cap fix. Switching to fullscreen during a session: while windowed the game keeps its resolution setting at the window's size (1822 rows on a 16" MacBook Pro, because of the title bar) and keeps it when it goes fullscreen, so the picture is stretched and about 4% slower. The game switches modes through one entry of a table of function pointers in its data; boost takes over that entry, remembers the fullscreen resolution when the game leaves fullscreen, and puts it back (or, if the game started windowed, the whole screen below the notch) before the game applies the new mode. The addresses belong to one game build and boost checks each of them first; on any other build this part stays off. Tested on a 16" MacBook Pro
only.

**Small passes as compute** (`src/shaderid.m`, `src/passes.m`, `src/p2c_kernels.metal`). On Apple GPUs a render pass
costs tens of microseconds however little it draws, a compute dispatch a few. The game spends about a hundred one-draw
fullscreen passes per frame on blur and mip chains with a handful of pixel shaders. Boost recognises 7 of them by a hash
of the shader library (taken as the game builds its libraries and pipelines), and has its own compute versions of
them. The kernels are independent reimplementations of standard post-processing math (blur, resample, depth-aware
upsample); they recognise the game's shaders by hash and contain none of the game's code. A pass whose pipeline runs one
of them is given a proxy encoder. If the pass turns out to be the usual fullscreen quad, the draw becomes a dispatch
(consecutive passes share one compute encoder); anything else makes the proxy open the real render pass and replay what it
recorded. A mip level or array slice is written through a texture view, which keeps its texture alive, so boost lets go of
views it hasn't used for 2 seconds, those of at most two textures at a time. Six kernels match the game's output bit for
bit; one is within 0.009.

**Pass merging** (`src/passes.m`). A render pass that loads every attachment the previous pass stored continues that
pass's encoder, so the two become one; `endEncoding` is deferred until it is clear whether the next pass continues it.
The same switch turns on command-buffer splitting: on the measured GPU, the 81st render pass of a command buffer
stalls it for about 0.7–0.9 ms, and the game puts about 120 passes in one. When a command buffer reaches 64 render passes
(small passes run as compute don't count, because compute encoders don't bring the stall on), its remaining work goes
into a fresh buffer on the same queue, and all the parts are committed back to back when the game commits, so the order
is kept.

Splitting has known limits, all of them only for a command buffer that is split:

- The game's own buffer is the first part, so its `status`, `error` and `GPUEndTime` describe only that part.
  `waitUntilCompleted` and the handlers do wait for the last one.
- A buffer reserved with `enqueue` can deadlock, because its later parts are queued behind buffers enqueued after it.
- A queue made for only a few command buffers can block when boost asks it for the next part.
- A residency set added after the second split does not reach the parts in the middle.

Of the calls behind these limits, a scan of one game build's binary (SHA-256 starting `69f7f335c0ba`) found only `status`
and `GPUEndTime` in use.

**Uploads** (`src/passes.m`, with small passes or pass merging on). Metal leaves each command buffer and encoder it returns
to the caller's autorelease pool. The game makes a command buffer for uploads, and a blit encoder in it, at the start of
almost every frame, before its renderer makes the frame's pool. Nothing drained them, so about 50 of each a second stayed in
memory until the game quit. Boost now makes the command buffers of the game's queue and their blit encoders in a pool of its
own and holds the last 16 of the two together. A new one takes the place of one the GPU has finished, or else of a committed
one, which Metal itself keeps until the GPU has finished it. If none is committed, the new one is left to the caller's
pool, as it would be without boost. Boost holds so few because a queue takes only 64 unfinished command buffers and then makes the game
wait for the next, and ones the game drops without committing count too. This relies on two things read in the game's code: at each of
the three places where it makes a command buffer it retains it at once, and it uses a blit encoder only until it ends it. The
label the game makes for each upload is a string of its own and still stays, some tens of bytes a frame.

## Game builds

The library hashes the game's executable (SHA-256, off the main thread) and compares it with a list compiled into it
(`src/builds.c`; the app uses the same list). The list only drives a warning: on any build every switch works as set. An
unlisted build gets "This game version might be supported (Untested)" in the app (a listed one: "This game version is supported"), and the log says
`game build <12 hex digits> hasn't been tested with boost yet; boosts run as set`. A build is added after checking it:
fps, an image comparison, and GPU memory across fullscreen toggles.

Validated so far:

| Steam build | Executable SHA-256 |
|---|---|
| 27491293 | `8fff9c9d857fdc6e8cf6221573c3f411ee5e28da15ddb700c1ea7076b57fb63d` |
| 27643583 (1.0.1) | `070c9433a14afdf6a26d4a66e3aa7f586052edf7414ce86cb1faa53cf3a673c3` |

## Diagnostics

Boost logs enough to diagnose a report from a Mac it was never tested on (`src/diag.m`), all into
`~/Library/Logs/poe2-mac-boost.log`. Nothing is sent anywhere.

- **At launch:** the Mac model, chip and core counts, memory and macOS version; Low Power Mode and thermal state; the GPU
  (name, core count, Apple GPU family, working-set size); every display (size in points and pixels, scale, notch height,
  maximum refresh rate); the game's version and build; boost's switches; which of these projects' libraries are loaded;
  and the game's graphics settings (the config's `[DISPLAY]` section only: `[LOGIN]` holds account details and is never read).
- **While the game runs:** each GPU error (the first 10, then every 100th), graphics-setting changes (checked every
  30 seconds), thermal-state and Low Power Mode changes, and display changes.
- **Every 5 minutes, and once 20 seconds after launch:** a health line: fps, frame times, GPU busy time and GPU time per
  frame, command buffers per frame, how often each part acted per frame (small passes, merged passes, concurrent compute
  encoders, command buffer splits), GPU errors, the game's memory footprint, thermal state; then the game window's size, mode and display, and
  the drawable's size. A session line with the same figures is logged when the game quits.

**Frame times.** A frame time is the time between two presents, taken when the frame is handed to the display system,
not when it appears on screen. Each health line has the median, the 99th percentile (1 frame in 100 took longer) and the
worst since the line before, to within 1%, and the number of hitches: frames that took over twice the median and over
25 ms. Times over 1 s are left out, because the game wasn't presenting then. For example `frame time median 14.4 / 99%
17.6 / worst 48.0 ms, 5 hitches`.

While another app is in front the game limits itself to 30 fps, so frames presented then are left out of these figures and
counted apart: `5 hitches (without 812 frames in the background)`. The fps figure covers all frames.

**The lines after the health line.** The render sizes, merges and command buffers on the GPU come from the 10 seconds in
which GPU time is measured.

- `24 frames over 50 ms: 10 made pipelines (35), 8 made textures (120), 5 read from disk (2300 pages), 3 decompressed
  memory (8000 pages), 6 none of these`: what else happened during the slow frames since the line before, on any thread
  of the game. A frame can count under several. Pages (16 KB) count from 64 in a frame, because a few are normal. The line
  is left out when no frame was that slow. Pipelines point to shader compiling, textures to reallocation, and pages to
  too little memory or to loading.
- `render passes per frame: 4112x2580 x3.0, 1728x1084 x9.2, ...; drawable 4112x2580; merges prevented by a debug group
  1.0, by a residency set 0.0`: the sizes of the colour targets of real render passes, largest first, at most 8, after
  merging and without small passes run as compute. Then how often a debug group's push or pop, or a `useResidencySet`,
  came between two passes that would have become one without it.
- `memory: footprint 14.90 GB, compressed 2.10 GB, Metal 9.80 GB; boost keeps 76 textures (61.0 MB) for 76 views, command
  buffers: 26 alive, 26 with boost's state, 2 not committed, 3 on the GPU, small passes: 0 alive`: Metal is
  `currentAllocatedSize`. The rest is what boost keeps. Alive counts the game's command buffers that still exist, up to 16
  of them kept by boost (see Uploads in [The boosts](#the-boosts)). With boost's state counts the state that boost
  puts on each: more of those than command buffers would be boost's own leak. Not committed are those of them being
  encoded or dropped by the game, on the GPU are those committed in a sample and not completed. Numbers that grow from
  line to line are a leak.
- `footprint by use: graphics 4.73 GB; dirty and compressed by tag: IOAccelerator 4.70 GB, malloc 4.60 GB, no tag
  0.90 GB, ... (9120 regions in 70.0 ms)`: the graphics memory macOS charges the game for, then the 6 largest kinds of memory by the tag of their
  region, as `vmmap` shows them. No tag is memory the game maps itself. Memory shared with the GPU can count in more than one
  region, so the tags need not add up to the footprint. A background thread measures this, and the line says how long it took.
- `46400 command buffers still there 10 s or more after use, made on thread main (259) at Path of Exile 2+0x3605f44 < Path of
  Exile 2+0x361c4b4 < ...; references to one: 1`: the game's command buffers, blit encoders and drawables that stay long
  after they were committed or made, by thread and by the calls that made them, newest call first, as offsets in the file.
  Only for 10 or more from one place, and at most 8 lines. One reference and no owner in the game means an autorelease pool
  that never drains.
- `Metal layer (fullscreen): opaque yes, framebufferOnly yes, ...`: the settings of the layer the game presents on. Checked every
  30 seconds, logged once the game is fullscreen and when one changes.

**Splits.** `splits 3 (0.0 per frame), at most 43 render passes in a command buffer` in the health and session lines: how
often a command buffer was split, and the most real render passes in one of the game's command buffers, all its parts
together, after merging and without small passes run as compute.

**Cost.** Frames are counted and timed on every present (one lock, no allocation, and two calls to the kernel for the page counts, about 1 µs a frame together). GPU time and errors need a completion handler on each
command buffer, which costs the game's render thread about 0.5 µs per command buffer, so they are only measured for 10 seconds
before each health line, about 3% of the time: on average well under 0.01% of a frame. Nothing is allocated on the GPU.
The log adds about 5 KB at launch and about 2 KB per 5 minutes; past 512 KB it is renamed to `poe2-mac-boost.old.log` at
the next launch and starts over, so the two never take more than about 1 MB.

## What it never touches

- **Game files.** Nothing under the game's folder is written, except the one `resolution_height` number in its config
  when Notch fullscreen size is on (and its undo). Steam's *Verify integrity of game files* never undoes boost.
- **The network.** Boost doesn't use the network or touch game traffic.
- **Gameplay.** Boost doesn't read game state such as characters, items or network data, and doesn't send input. It only
  changes how the game calls Metal and one display-mode function (in memory; nothing on disk except the config height above).
- **PoE2 Mac Controller's files and settings.** The only shared thing is the Steam launch option, edited by the rules above.

## Tests

`make test` runs the shared-launch module against fake `localconfig.vdf` files (every cell of the table above, both
install orders), the settings and notch-record readers, the build list, the figures of the health lines, a launcher test (the environment it builds for each
combination of installed libraries), a load test with a hardened host that uses the game's bundle id, tests of the
concurrent-compute and pass hooks and kernels on a stand-in host, and the app's command line against a temporary home and
a stand-in Steam folder. Nothing in the tests touches the real Steam or the real game.
