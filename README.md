<p align="center"><img src="assets/logo.png" width="180" alt="PoE2 Mac Boost"></p>

<h1 align="center">PoE2 Mac Boost</h1>

<p align="center">
  <b>Boost FPS for Path of Exile 2 on macOS</b><br>
  About +90% FPS in town and +55% in maps on an M3 Max, with smoother lows and less stutter.
</p>

<p align="center">
  <a href="https://github.com/Hoipang/poe2-mac-boost/releases/latest"><img alt="Download" src="https://img.shields.io/github/v/release/Hoipang/poe2-mac-boost?label=download&color=66b5f4"></a>
  <img alt="macOS 13+" src="https://img.shields.io/badge/macOS-13%2B-282829">
  <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-arm64-282829">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-282829"></a>
</p>

<p align="center">
  <a href="#english">English</a> ·
  <a href="#简体中文">简体中文</a> ·
  <a href="#繁體中文">繁體中文</a> ·
  <a href="#日本語">日本語</a> ·
  <a href="#한국어">한국어</a> ·
  <a href="#русский">Русский</a> ·
  <a href="#español">Español</a> ·
  <a href="#português">Português</a> ·
  <a href="#deutsch">Deutsch</a> ·
  <a href="#français">Français</a>
</p>

---

Path of Exile 2 on Mac runs slower than it should. The game keeps your Mac's GPU waiting between jobs, and on a
MacBook with a notch it renders a bigger picture than your screen shows. **PoE2 Mac Boost** fixes that from inside
the game: same game, same graphics settings, same picture, more frames.

- ⚡ **More FPS:** about +90% in town and +55% in maps on an M3 Max ([benchmarks](#benchmarks)).
- 📉 **Better lows, less stutter:** 1% lows roughly double, and drops below 30 fps in town are about a third as common.
- 🖥️ **Fullscreen fixed on notched MacBooks:** no more black bars, and no slightly squashed picture.
- 🖱️ **One-click install:** an app with Install and Uninstall, and an on/off switch for each part.
- 🧹 **Clean install:** No game file is changed, apart from one fullscreen-height number in the game's config when
  Notch fullscreen size is on; turning it off or uninstalling puts it back if the config still holds the value boost
  wrote.
- 🤝 **Works with [PoE2 Mac Controller](https://github.com/Hoipang/poe2-mac-controller)**, in either install order.

> [!WARNING]
> **Unofficial, and against the game's rules.** Grinding Gear Games' Terms of Use forbid modifying the game client,
> and this tool runs code inside it. It doesn't automate anything, read game data for an advantage, or touch network
> traffic. It only changes how the game's GPU work is submitted. Still, **use it at your own risk**.
> This project isn't affiliated with or endorsed by Grinding Gear Games.

## Benchmarks

- **Mac:** MacBook Pro 16" (Mac15,9), Apple M3 Max with a 40-core GPU, macOS 27
- **Game:** 1.0.1 (Steam build 27643583), fullscreen, MetalFX Balanced, V-sync Locked

| | Average fps | 1% low | 0.1% low |
|---|---|---|---|
| Town, without boost | 46.8 | 29.8 | 22.6 |
| **Town, with boost** | **88.3** (+89%) | **58.8** (+97%) | **28.6** (+27%) |
| Maps, without boost | 65.1 | 34.3 | 30.6 |
| **Maps, with boost** | **101.0** (+55%) | **69.7** (+103%) | **39.1** (+28%) |

**Less stutter.** In town, drops below 30 fps went from about 22 a minute to 7.

**More efficient GPU work.** Boost gets about 40% more frames per watt. More frames still draw more power (in town,
the whole laptop about 88 W against 65 W), so on battery, set a frame-rate limit in *Options → Graphics*.

<details>
<summary>Each part on its own</summary>

Measured standing in town on the earlier game build 27491293, MetalFX Quality:

| Part | Measured effect |
|---|---|
| Concurrent compute | **+47% fps** (41 → 60 fps; GPU time 24 → 16 ms per frame) |
| Notch fullscreen size | **+8%** (72.0 → 77.8 fps). It also removes a resample pass and stops the picture being squashed about 3% vertically |
| Small passes as compute | About **1.55 ms less GPU time per frame** (paired A/B, ±0.22 ms). 7 of the game's tiny post-processing shaders; 6 reproduce the game's output bit for bit and one is within 0.009 |
| Pass merging | Small; included in the totals above |

</details>

## Requirements

- A Mac with Apple Silicon (M1 or newer), macOS 13 or newer
- Path of Exile 2 from **Steam** (for the client from the game's website, see
  [Standalone client](#standalone-client-not-steam))
- Tested so far on one Mac, a 16" MacBook Pro with M3 Max. Every part uses only Metal features all Apple Silicon
  GPUs have, but the gain on other chips is unmeasured; see [Help test other Macs](#help-test-other-macs).

## Install

1. **[Download the latest release](https://github.com/Hoipang/poe2-mac-boost/releases/latest)**
   (`PoE2-Mac-Boost-x.y.z.dmg`), open it, and drag **PoE2 Mac Boost** to **Applications**.
2. **Open it.** The app isn't notarized by Apple, so macOS refuses the first time. Click **Done**, then go to
   **System Settings → Privacy & Security**, scroll down, click **Open Anyway** and confirm.
3. **Click Install.** If Steam is open, the app asks to quit it once, because Steam only reads its settings at start.
4. **Start Path of Exile 2 from Steam.**

When the game updates, open the app: it shows "This game version might be supported (Untested)" if boost hasn't been checked on that version yet.

<details>
<summary>What does Install change?</summary>

It copies the library and a launcher script to `~/Library/Application Support/poe2-mac-boost` and sets one Steam
setting for Path of Exile 2 only: its launch option. It edits nothing else in Steam (it checks before writing) and keeps
a backup. No game file is changed, apart from that one fullscreen-height number when Notch fullscreen size is on (see Using it), so Steam's *Verify integrity of game files* never undoes it.

To set it up by hand instead: *Steam → Path of Exile 2 → Properties → General → Launch Options:*
`"/Users/<you>/Library/Application Support/poe2-mac-boost/launch.sh" %command%`
(or PoE2 Mac Controller's launcher, if it's already there)

</details>

## Using it

Nothing to do while playing. Open the app to see its status, **Show Log** to see what the last game start did, or
**Settings** (or press ⌘,) to switch parts off; the ⓘ next to each says what it does:

- **Boost:** the master switch. Off, and nothing below runs.
- **Concurrent compute:** the biggest gain. The game's compute work runs side by side on the GPU instead of one job at
  a time.
- **Notch fullscreen size:** on a MacBook with a notch, the game renders at the size your screen actually shows.
- **Small passes as compute:** 7 of the game's tiny post-processing effects run as faster compute work, with the
  same result.
- **Pass merging:** back-to-back render steps that continue each other are done as one.

Changes apply the next time the game starts. The app saves them in
`~/Library/Application Support/poe2-mac-boost/settings.json`; use the window rather than editing that file.

**Notch fullscreen size** only acts in fullscreen or borderless fullscreen. On a MacBook with a notch, it makes the
game render at the size your screen actually shows below the notch:

- at launch, if the saved fullscreen size includes the notch;
- for every size in the game's resolution list;
- when you switch from windowed to fullscreen mid-session (on game builds boost has been tested with).

Turning it off or uninstalling puts your old resolution back.

**Untested game builds.** Boost keeps a list of game builds it has been checked on. On any other build every switch still
works as you set it; the app shows "This game version might be supported (Untested)" with an orange tick, and the log names the build by
the start of its hash. A game update can change the rendering in ways boost doesn't expect, so if something looks
wrong, switch the parts off one at a time to find it.

## Works with PoE2 Mac Controller

Steam allows one launch option per game, so the two projects share it. With
[PoE2 Mac Controller](https://github.com/Hoipang/poe2-mac-controller) **0.1.3 or later**, either app's launcher on
Steam's launch line loads both libraries, so install them in any order. Boost refuses to install next to Controller 0.1.2
or older: "Update PoE2 Mac Controller to 0.1.3 or later first, then install PoE2 Mac Boost." Neither app touches the
other's settings.

## Uninstall

Open the app and click **Uninstall** (quit the game first; if Steam is open, the app offers **Quit Steam and Uninstall**). It removes the library, puts the
game's fullscreen height back if boost changed it, and puts the launch option back exactly as it was. If PoE2 Mac
Controller is still installed, the launch option goes to its launcher instead, so it keeps working. Then delete the app.

## Troubleshooting

| Problem | Fix |
|---|---|
| "This game version might be supported (Untested)" | The game was updated since this release. Boost still runs as set. If the picture looks wrong, switch parts off in Settings, and open an issue with the log. |
| The app says "Steam is open: quit it to set the launch option", or the Steam launch option is "not set" or "points to a launcher that no longer exists" | Quit Steam completely (*Steam → Quit Steam*), then click Install (or Reinstall) again. |
| Steam says "Failed to start process for this game: OS Error 0" | Update both apps: open the app and click **Update** (PoE2 Mac Controller too, if you have it). On macOS 27, Boost 0.1.0 (and Controller 0.1.4 and older) start the game through a script that Steam runs under Rosetta, which macOS 27 doesn't install by default. Boost 0.1.1 and Controller 0.1.5 start it natively, no Rosetta needed. Can't update right now? Run `softwareupdate --install-rosetta --agree-to-license` in Terminal. |
| No gain | Start the game from Steam, not by opening it directly, and check that the app shows everything checked. Settings changes need a game restart. |
| Anything else | Click **Show Log** in the app and attach the log to an [issue](https://github.com/Hoipang/poe2-mac-boost/issues). It lists your Mac model, chip, displays, macOS and game version, the game's graphics settings, and how the game ran (fps, GPU time, GPU errors): what's needed to diagnose a problem on a Mac boost wasn't tested on. It contains no account details, but your Mac username can appear in file paths. The log is `~/Library/Logs/poe2-mac-boost.log` (and `poe2-mac-boost.old.log`, the one before it). |

## Help test other Macs

Boost has only been measured on one Mac. If you run it on another (an M1, M2, M4 or M5, a MacBook Air, a Mac mini or
an external monitor), an [issue](https://github.com/Hoipang/poe2-mac-boost/issues) with your log helps, even when
everything works. The log lists the Mac, chip, displays, game settings and how the game ran, so it says how boost does
there. Play for 10 minutes or more first, so the log has a few health lines.

## How it works

Boost is a library the game loads at start, through Steam's launch option. It swaps a few Metal methods for versions that
open compute encoders concurrent, replace small passes with compute dispatches and merge passes, and it makes the game
read the visible height of a notched screen. The kernels are independent reimplementations of standard post-processing
math (blur, resample, depth-aware upsample); they recognise the game's shaders by hash and contain none of the game's
code. Details: **[docs/how-it-works.md](docs/how-it-works.md)**.

## Standalone client (not Steam)

This is for the Path of Exile 2 client you download from the game's website. It needs its own small app, which you build
yourself. The app starts the game with boost and then closes. It doesn't use Steam.

1. Start the game once the normal way, so it can download and update. Then quit it.
2. Run `make standalone`. It needs Apple's command line tools (`xcode-select --install`).
3. Move `build/PoE2 Boost (Standalone).app` to **Applications**. Open it each time you want to play with boost.

**After a game update,** the game restarts itself, and boost should load again in the restarted game. This has not been
seen working across a real game update yet. To check, look in `~/Library/Logs/poe2-mac-boost.log`.
The restart should add two new "loaded" lines. If they aren't there, quit the game and open the app again.

**To turn parts off,** create or edit `~/Library/Application Support/poe2-mac-boost/settings.json`, then restart the game
through the app. Without this file, every part is on. A part you leave out of the file is also on. This example turns off
only the notch fix:

```json
{
  "enabled": true,
  "concurrent_compute": true,
  "notch": false,
  "small_passes": true,
  "merge_passes": true
}
```

`enabled` is the master switch. [Using it](#using-it) says what the other parts do.

**To remove it:**

1. If the notch fix was on, set `"enabled": false` and start the game once through the app. This puts your original
   resolution back.
2. Quit the game and delete the app.

## Building from source

```sh
make test    # the tests
make app     # build/PoE2 Mac Boost.app
make standalone  # build/PoE2 Boost (Standalone).app
make dmg     # build/PoE2-Mac-Boost-<VERSION>.dmg  (VERSION is set in the Makefile)
```

## Languages

### English
**PoE2 Mac Boost**: more FPS for **Path of Exile 2 on Mac** (macOS, Apple Silicon, Steam). About +90% frame rate in
town and +55% in maps on an M3 Max, with better 1% lows and less stutter, and the fullscreen black bars fixed on
MacBooks with a notch. Same game, same graphics settings.

### 简体中文
**PoE2 Mac Boost**：提升 **流放之路2（Path of Exile 2）Mac 版** 的帧数（FPS）。适用于 macOS（Apple Silicon）Steam 版。
在 M3 Max 上城镇帧数约提升 90%，地图约提升 55%，1% 低帧更高、卡顿更少，并修复刘海屏 MacBook 全屏时的黑边。
游戏和画质设置都不变。

### 繁體中文
**PoE2 Mac Boost**：提升 **流亡黯道2（Path of Exile 2）Mac 版** 的幀數（FPS）。適用於 macOS（Apple Silicon）Steam 版。
在 M3 Max 上城鎮幀數約提升 90%，地圖約提升 55%，1% 低幀更高、卡頓更少，並修正瀏海螢幕 MacBook 全螢幕時的黑邊。
遊戲與畫質設定都不變。

### 日本語
**PoE2 Mac Boost**：**Path of Exile 2（パス・オブ・エグザイル2）Mac 版** の FPS を上げるツールです。macOS（Apple
Silicon）の Steam 版に対応。M3 Max で街では約 +90%、マップでは約 +55% のフレームレート向上、1% low の改善とカクつきの
軽減に加え、ノッチ付き MacBook のフルスクリーン時の黒帯も直します。ゲーム内容もグラフィック設定もそのままです。

### 한국어
**PoE2 Mac Boost**: **패스 오브 엑자일 2(Path of Exile 2) Mac 버전**의 FPS를 높여 주는 도구입니다. macOS(Apple
Silicon) Steam 버전용입니다. M3 Max 기준 마을에서 약 +90%, 맵에서 약 +55% 프레임이 오르고, 1% low가 좋아지고 끊김이
줄며, 노치가 있는 MacBook의 전체 화면 검은 여백도 고칩니다. 게임과 그래픽 설정은 그대로입니다.

### Русский
**PoE2 Mac Boost**: больше FPS в **Path of Exile 2 на Mac** (macOS, Apple Silicon, Steam). На M3 Max около +90% кадров
в городе и +55% на картах, выше 1% low и меньше фризов, а на MacBook с вырезом исчезают чёрные полосы в полноэкранном
режиме. Та же игра, те же настройки графики.

### Español
**PoE2 Mac Boost**: más FPS para **Path of Exile 2 en Mac** (macOS, Apple Silicon, Steam). En un M3 Max, alrededor de
un +90% de fotogramas en la ciudad y un +55% en los mapas, mejores 1% low y menos tirones, y sin franjas negras en
pantalla completa en los MacBook con notch. El mismo juego, los mismos ajustes gráficos.

### Português
**PoE2 Mac Boost**: mais FPS para **Path of Exile 2 no Mac** (macOS, Apple Silicon, Steam). Num M3 Max, cerca de +90%
de quadros na cidade e +55% nos mapas, 1% low melhores e menos travadas, e sem faixas pretas em tela cheia nos
MacBooks com notch. O mesmo jogo, as mesmas configurações gráficas.

### Deutsch
**PoE2 Mac Boost**: mehr FPS für **Path of Exile 2 auf dem Mac** (macOS, Apple Silicon, Steam). Auf einem M3 Max etwa
+90 % Bildrate in der Stadt und +55 % in Maps, bessere 1%-Lows und weniger Ruckler, und keine schwarzen Ränder im
Vollbild auf MacBooks mit Notch. Dasselbe Spiel, dieselben Grafikeinstellungen.

### Français
**PoE2 Mac Boost** : plus de FPS pour **Path of Exile 2 sur Mac** (macOS, Apple Silicon, Steam). Sur un M3 Max,
environ +90 % d'images par seconde en ville et +55 % sur les cartes, de meilleurs 1 % low et moins de saccades, et
plus de bandes noires en plein écran sur les MacBook à encoche. Le même jeu, les mêmes réglages graphiques.

## License

[MIT](LICENSE). Path of Exile is a trademark of Grinding Gear Games; Steam of Valve; Mac, macOS, Metal and MetalFX of
Apple. They're named only to describe compatibility.
