# MacGacha — universal launcher for HoYoverse games on Apple Silicon

[![English](https://img.shields.io/badge/English-0078D4?style=for-the-badge)](README.md)
[![Русский](https://img.shields.io/badge/%D0%A0%D1%83%D1%81%D1%81%D0%BA%D0%B8%D0%B9-555555?style=for-the-badge)](readme/README.ru.md)
[![Українська](https://img.shields.io/badge/%D0%A3%D0%BA%D1%80%D0%B0%D1%97%D0%BD%D1%81%D1%8C%D0%BA%D0%B0-555555?style=for-the-badge)](readme/README.uk.md)
[![Deutsch](https://img.shields.io/badge/Deutsch-555555?style=for-the-badge)](readme/README.de.md)
[![Français](https://img.shields.io/badge/Fran%C3%A7ais-555555?style=for-the-badge)](readme/README.fr.md)
[![简体中文](https://img.shields.io/badge/%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-555555?style=for-the-badge)](readme/README.zh-CN.md)
[![日本語](https://img.shields.io/badge/%E6%97%A5%E6%9C%AC%E8%AA%9E-555555?style=for-the-badge)](readme/README.ja.md)

> ✨ **[MacGacha 0.5.0](https://github.com/deruta74/MacGacha/releases/tag/v0.5.0) is out**: the install window finds games you already have in CrossOver, Whisky, Yaagl and Games folders or in any folder you choose, frame limits that don't divide the display refresh rate are left to the game so it runs at the limit you set, and Settings are grouped into pages. Already on 0.3.1 or later? MacGacha updates itself. Found something? Please [report it](#feedback).

A native macOS launcher for **Genshin Impact**, **Honkai: Star Rail**, **Zenless Zone Zero**, **Honkai Impact 3rd** and **Petit Planet** on Apple Silicon. It installs, updates and verifies the games from HoYoverse's official servers, manages Wine / DXMT / D3DMetal runtimes, and starts each game with one click.

- **macOS:** 15.4 or later.
  - macOS 27 or later: the main build, `MacGacha-<version>.dmg`.
  - macOS 15.4 through 26: the experimental legacy build, `MacGacha-<version>-legacy.dmg`. Surround sound needs macOS 26. Genshin Impact works on macOS 15.8 with D3DMetal, including the frame rate unlock.
- **Mac:** Apple Silicon with Rosetta 2. MacGacha offers to install Rosetta 2 if needed.

Code and documentation in this repository may be written or modified with assistance from large language models (LLMs) and AI agents. The software is provided under the [GPL-3.0 license](LICENSE), as is, without warranty.

## Install

1. Download `MacGacha-<version>.dmg` for macOS 27 or later, or the experimental `MacGacha-<version>-legacy.dmg` for macOS 15.4 through 26 from [Releases](https://github.com/deruta74/MacGacha/releases), open it and drag **MacGacha** to **Applications**. Each download receives updates for its own build.
2. Open MacGacha. MacGacha isn't signed or notarized by Apple, so macOS says it can't verify the developer. Click **Done**.
3. Open **System Settings → Privacy & Security**, scroll down to the MacGacha message and click **Open Anyway**, then confirm.

If there's no **Open Anyway** button, or macOS still refuses to open the app, remove the download quarantine flag in Terminal and open MacGacha again:

```bash
xattr -dr com.apple.quarantine /Applications/MacGacha.app
```

This only changes MacGacha itself, not any system setting. The first launch can take a while as macOS checks the app.

Later versions arrive through **Check for Updates…** in the MacGacha menu, so you only do this once.

## Screenshots

![Launcher with the current Genshin Impact background, Version Highlights and events](assets/screenshots/launcher.jpg)

| Game settings | Frame-rate unlock warning |
|---|---|
| ![Genshin Impact settings with the frame-rate unlock and surround sound](assets/screenshots/game-settings.jpg) | ![One-time warning before the Genshin Impact frame-rate unlock, with a countdown](assets/screenshots/fps-warning.jpg) |

| Install After Current | Next in line |
|---|---|
| ![Install sheet choosing After Current while another game downloads, with voice packs and a disk-space estimate](assets/screenshots/install.jpg) | ![Petit Planet queued second, starting by itself when the downloads ahead of it finish](assets/screenshots/queued.jpg) |

| Downloading | One-click setup |
|---|---|
| ![Zenless Zone Zero download in progress, with speed, time left and pause](assets/screenshots/progress.jpg) | ![Set Up sheet listing the runtime a game needs, with its size](assets/screenshots/setup.jpg) |

| Mainland China |
|---|
| ![Mainland China region with the interface in Simplified Chinese](assets/screenshots/region-cn.jpg) |

<p align="center"><img src="assets/screenshots/settings.jpg" width="360" alt="Settings with language, region, updates and Game Mode"></p>

## Features

- **Five games, official servers.** Install, update, verify and repair Genshin Impact, Honkai: Star Rail, Zenless Zone Zero, Honkai Impact 3rd (five Global servers and Mainland China) and Petit Planet from HoYoverse's servers, with voice packs, pre-download and smaller patch updates where the game offers them. Mainland China editions are in beta. Petit Planet launches are unverified.
- **Account profiles.** In the game menu, choose **Account for Next Launch** before pressing Play. Account 1 uses the existing Wine prefix. Sign in once in each additional slot (2–8) and check the in-game account before playing. Each slot uses extra disk space for separate Wine settings. Game files and any login data stored there remain shared. Sessions can expire. Reset Wine Prefix affects all slots for that edition.
- **One-click Play.** MacGacha sets up Wine with DXMT or D3DMetal for each game, starts it and puts everything back when it closes. macOS Game Mode is on by default for full-screen play. Runtimes update in the background and roll back in one click.
- **Downloads on your terms.** Pause and resume, a speed limit, **Install After Current** to line up several games, **Install Later**, an update queue with quiet night downloads, and optional downloads while you play.
- **Per-game settings.** Frame limit, display, Metal HUD, surround sound with Spatial Audio, Star Rail at 120 FPS and an opt-in Genshin Impact frame-rate unlock.
- **Library tools.** Move games between drives, play from an external drive, free up space, create shortcuts, track play time, export wish history (opt-in) and install Miliastra Sandbox.
- **HoYoPlay's look.** Animated backgrounds, Version Highlights and events, in 14 interface languages.
- **Recovery built in.** Crash-safe downloads, restored game files after a crash, and Launch Details when a game fails to start.

<a id="roadmap"></a>
Every feature in detail, what was tested by hand and what comes next: [Roadmap](ROADMAP.md).

## Feedback

Found a bug or have an idea? [Open an issue](https://github.com/deruta74/MacGacha/issues) and say what you did and what happened, with your Mac model, macOS version, the game and its graphics backend. For problems with installing or launching, attach a diagnostics bundle: **Diagnostics** in the sidebar → **Export Diagnostic Bundle…**. It removes paths and tokens.

## Is it safe?

Use at your own risk. Using a third-party launcher may conflict with HoYoverse's Terms of Service. Under Wine, the games' anti-cheat stops them from starting, so MacGacha uses community workarounds: [jadeite](https://codeberg.org/mkrsym1/jadeite) for Star Rail, which also blocks one game server through a local proxy while the game runs, and a Steam launcher shim for the other games. These workarounds may also conflict with the Terms of Service, and a ban is possible, even if unlikely. If you're worried, try it first with a new free-to-play account.

By default MacGacha downloads games only from HoYoverse's official servers and verifies every file. It doesn't change the game process, never edits `/etc/hosts` and never asks for your password. Each game runs in its own Wine prefix with no access to your Desktop or Documents.

Optional features that do change the game process, such as the Genshin Impact frame-rate unlock, are **off by default**. Before you turn one on for the first time, MacGacha warns you about the extra ban risk.

## Disclaimer

MacGacha is an unofficial, community project. It is not affiliated with, endorsed by, or supported by HoYoverse (COGNOSPHERE) or Apple Inc. All game names and trademarks belong to their respective owners.

- The software is provided as is. The authors aren't responsible for account bans, data loss or any other damage.
- D3DMetal and the Game Porting Toolkit are © Apple Inc. and licensed under Apple's terms. The launcher will ask you to accept those terms before it downloads the component.

## Related projects

- [DXMT](https://github.com/3Shain/dxmt): a Metal-based Direct3D 11 translation layer, one of MacGacha's two graphics backends.
- [jadeite](https://codeberg.org/mkrsym1/jadeite): the anti-cheat workaround MacGacha uses for Star Rail.
- [genshin-fps-unlock](https://github.com/34736384/genshin-fps-unlock): the frame-rate unlocker whose method MacGacha's Genshin Impact unlock uses.

## Special thanks

- The [Wine](https://www.winehq.org) project, and CodeWeavers for CrossOver's open-source Wine.
- 3Shain for DXMT and yaagl, whose launch research MacGacha builds on.
- dbc-hbin for the Wine 11.20 fork that MacGacha Wine is built from, and for the Wine 11.20 + D3DMetal builds.
- HouSisong for [HDiffPatch](https://github.com/sisong/HDiffPatch), the MIT-licensed patch decoder.
- mkrsym1 for jadeite.
- 34736384 for [genshin-fps-unlock](https://github.com/34736384/genshin-fps-unlock), whose method our Genshin Impact frame-rate unlock uses.
- Valve for Proton, the source of our Steam launcher shim.
- an-anime-team, whose bug tracker traced the Mainland China crash ([AAGL #572](https://github.com/an-anime-team/an-anime-game-launcher/issues/572)), and Michael Nelson for the upstream Wine fix ([MR 11824](https://gitlab.winehq.org/wine/wine/-/merge_requests/11824)).
- Apple for D3DMetal and the Game Porting Toolkit.

## License

Copyright (C) 2026 deruta74. MacGacha is free software under the [GNU General Public License v3.0](LICENSE), with one additional term under GPL section 7(b) (see [NOTICE](NOTICE)): the link to the original project, https://github.com/deruta74/MacGacha, must be kept by every conveyed (distributed) copy and every distributed work based on MacGacha, both in its source and in its About screen. Private modifications that aren't distributed aren't affected. Any distributed version, modified or paid, must stay under GPL-3.0 with its source available.

Components the launcher downloads at runtime (MacGacha Wine and other Wine builds, DXMT, D3DMetal, jadeite, the Steam shim, the surround-audio module and the Genshin frame-rate helper) and the games themselves are under their own licenses and terms.
