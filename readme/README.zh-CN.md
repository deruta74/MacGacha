# MacGacha — Apple Silicon 上的 HoYoverse 游戏通用启动器

[![English](https://img.shields.io/badge/English-555555?style=for-the-badge)](../README.md)
[![Русский](https://img.shields.io/badge/%D0%A0%D1%83%D1%81%D1%81%D0%BA%D0%B8%D0%B9-555555?style=for-the-badge)](README.ru.md)
[![Українська](https://img.shields.io/badge/%D0%A3%D0%BA%D1%80%D0%B0%D1%97%D0%BD%D1%81%D1%8C%D0%BA%D0%B0-555555?style=for-the-badge)](README.uk.md)
[![Deutsch](https://img.shields.io/badge/Deutsch-555555?style=for-the-badge)](README.de.md)
[![Français](https://img.shields.io/badge/Fran%C3%A7ais-555555?style=for-the-badge)](README.fr.md)
[![简体中文](https://img.shields.io/badge/%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-0078D4?style=for-the-badge)](README.zh-CN.md)
[![日本語](https://img.shields.io/badge/%E6%97%A5%E6%9C%AC%E8%AA%9E-555555?style=for-the-badge)](README.ja.md)

> ✨ **[MacGacha 0.4.0](https://github.com/deruta74/MacGacha/releases/tag/v0.4.0) 已发布**：支持崩坏3 的五个服务器，新增稍后安装和安静的计划下载，游戏启动失败时启动详情会显示发生了哪些变化，切换游戏也更流畅了。已经在使用 0.3.1？MacGacha 会自行更新。发现问题？欢迎[反馈](#feedback)。

面向 Apple Silicon 的原生 macOS 启动器，支持 **《原神》**、**《崩坏：星穹铁道》**、**《绝区零》** 和 **《崩坏3》**。它从 HoYoverse 官方服务器安装、更新和校验游戏，管理 Wine / DXMT / D3DMetal 运行环境，并可一键启动各款游戏。

- **macOS：** 15.4 或更高版本。
  - macOS 27 或更高版本：使用主版本 `MacGacha-<version>.dmg`。
  - macOS 15.4 至 26：使用实验性的旧系统兼容版（legacy）`MacGacha-<version>-legacy.dmg`。环绕声需要 macOS 26，D3DMetal 4.0b3 在 Sequoia 上的运行情况尚未验证。
- **Mac：** 配备 Apple Silicon 并安装 Rosetta 2。需要时，MacGacha 会提示安装 Rosetta 2。

本仓库的代码和文档可能使用大型语言模型（LLM）和 AI 代理辅助编写或修改。软件依照 [GPL-3.0 许可证](../LICENSE)按“原样”提供，不附带任何担保。

原神和绝区零的国际服与中国大陆服均使用 Wine 的 Windows 11 配置。现有前缀会在启动前自动更新。此启动修复已在国际服原神 7.2（DXMT 和 D3DMetal）及国际服绝区零 3.3（D3DMetal）中验证。已有测试者使用中国大陆账号在 D3DMetal 下实际游玩中国大陆服原神 7.2。中国大陆服绝区零的实际游戏运行尚未验证。

## 安装

1. 从 [Releases](https://github.com/deruta74/MacGacha/releases) 下载 `MacGacha-<version>.dmg`（适用于 macOS 27 及以上版本）或实验版 `MacGacha-<version>-legacy.dmg`（适用于 macOS 15.4 至 26），打开后将 **MacGacha** 拖入**应用程序**。每种版本都通过各自的渠道接收更新。
2. 打开 MacGacha。应用尚未获得 Apple 签名或公证，因此 macOS 会提示无法验证开发者。点击**完成**。
3. 打开**系统设置 → 隐私与安全性**，向下滚动至有关 MacGacha 的提示，点击**仍要打开**，然后确认。

如果没有**仍要打开**按钮，或 macOS 仍然拒绝打开应用，请在“终端”中移除下载隔离标记，然后重新打开 MacGacha：

```bash
xattr -dr com.apple.quarantine /Applications/MacGacha.app
```

此命令只修改 MacGacha 本身，不会更改系统设置。首次启动时，macOS 需要检查应用，因此可能耗时较长。

后续版本通过 MacGacha 菜单中的**检查更新…**获取，因此上述操作只需执行一次。

## 截图

![启动器，显示当前的《原神》背景、版本亮点和活动](../assets/screenshots/launcher.jpg)

| 游戏设置 | 帧率解锁警告 |
|---|---|
| ![《原神》设置中的帧率解锁和环绕声选项](../assets/screenshots/game-settings.jpg) | ![首次启用《原神》帧率解锁前的警告，带有倒计时](../assets/screenshots/fps-warning.jpg) |

| 安装 | 下载中 |
|---|---|
| ![安装窗口中的位置、语音包和磁盘空间估算](../assets/screenshots/install.jpg) | ![正在下载，可暂停](../assets/screenshots/progress.jpg) |

| 一键配置 | 中国大陆 |
|---|---|
| ![配置窗口列出游戏所需的运行环境及其大小](../assets/screenshots/setup.jpg) | ![中国大陆区域，界面语言为简体中文](../assets/screenshots/region-cn.jpg) |

<p align="center"><img src="../assets/screenshots/settings.jpg" width="360" alt="语言、区域、更新和游戏模式设置"></p>

## 开发路线图

**已完成**

- **《崩坏3》全球服。** MacGacha 支持安装、更新、校验、修复和启动 Windows 版，也可以使用已有安装。9.1.0 版本已在全部五个服务器上通过 Wine 11.22 启动，推荐的 D3DMetal 后端和 DXMT 均可使用。实际游玩已在欧美服验证。可通过“开始游戏”上方的服务器菜单切换五个 HoYoPlay 服务器。每个服务器单独安装。
- 全球服目录提供 Petit Planet 和 Honkai: Nexus Anima 的预约入口。
- **启动历史与恢复。** 启动详情为每个游戏版本记录上次正常结束且持续至少两分钟的会话，包括实际游戏版本、运行环境和图形后端。启动失败后，会说明有依据的可能原因和配置变更。如果相同游戏版本及兼容的先前配置仍已安装，可尝试一次该配置，而不更改已保存的设置。未知原因不会被臆测，游戏更新不会回退。
- **一键开始游戏。** 点击“开始游戏”后，启动器会准备 Wine 前缀和兼容性绕过方案，启动游戏，然后最小化到程序坞。游戏关闭后，启动器会重新显示，并还原此前隐藏的游戏文件。《原神》《崩坏：星穹铁道》和《绝区零》均已在 D3DMetal 和 DXMT 下通过验收。
- **游戏安装。** 通过 HoYoverse 官方分发系统安装、更新、校验和修复游戏，管理语音包、使用已有安装以及卸载游戏。暂停和继续下载在应用重启后仍然有效。下载前和下载过程中都会检查可用空间。如果 macOS 仍占用部分空间（Time Machine 快照、缓存），启动器会说明原因，而不只是提示“空间不足”。游戏菜单中的**检查更新**会立即查找新版本。
- **更小的更新与预下载。** 《原神》和《崩坏：星穹铁道》使用 HoYoverse 的补丁文件更新，与 HoYoPlay 相同。《原神》从 7.1 更新到 7.2，包含英语语音时仅需 8.4 GB，而非 22.7 GB。当 HoYoverse 提前提供下一版本时，**预下载**会在版本发布前下载更新内容，已安装的版本仍可游玩。点击“开始游戏”会暂停预下载，你可以在游玩结束后恢复预下载。版本发布当天会使用已下载的文件安装更新。无法应用补丁的文件会按常规方式下载。
- **下载引擎。** 支持断点续传、文件校验以及可在崩溃后恢复的日志。只有哈希匹配的文件才会进入游戏文件夹。文件并行下载和组装，速度接近 2.5 Gbit/s 链路的满速。下载和完整校验会显示剩余时间，耗时较长的步骤会显示已运行时间。
- **游戏下载队列。** 将更新加入队列，或为选定的游戏版本启用自动检查。选择**稍后安装**可指定日期和时间，到点后等 Mac 空闲时开始安装。每日更新时间段和空闲时长决定启动时机。低数据模式或未连接所需的交流电源时，下载可暂停。**静音下载**会减少并行任务，并可设置额外的速度限制。接通交流电源时，MacGacha 可为计划下载阻止空闲睡眠。如果 Mac 已进入睡眠，待处理的任务可在唤醒后启动。关闭窗口后队列可继续运行。退出应用则会停止队列。
- **启动器。** 在一个窗口中管理游戏库，使用 HoYoPlay 的背景，并保留其原始顺序。每次打开 MacGacha 都会显示下一张背景，也可通过顶部圆点切换。动态背景由 MacGacha 自带的视频播放器播放，内存占用比网页视图低约三分之一。每张背景对应的版本亮点和 HoYoPlay 当前活动都会在浏览器中打开。
- **《原神》帧率解锁（可选）。** 《原神》游戏设置中提供开关，默认关闭，目标帧率为 120 FPS，也可自定义至最高 360 FPS。MacGacha 会向游戏加载一个小型辅助模块，仅提高帧率上限，采用 [genshin-fps-unlock](https://github.com/34736384/genshin-fps-unlock) 的方法。我们自行进行可复现构建（[发布页](https://github.com/deruta74/MacGacha/releases/tag/genshin-fps-unlock-2)）。首次开启时会提示封号风险。已在国际服《原神》7.1 中测试：连续在线游玩 3.5 小时，维持 120 FPS。
- **《崩坏：星穹铁道》120 FPS。** 国际服和中国大陆服的游戏设置中均有开关，每次启动前将游戏自身保存的帧率设置为 120。全新安装后，请先在游戏中更改任意一项图形设置，让游戏保存设置，然后重新启动游戏。
- **环绕声。** 《原神》和《绝区零》可通过 D3DMetal 输出环绕声，并混音为空间音频，供 AirPods 及其他受支持的耳机使用。六声道及以上的扬声器保留自身的声道布局。默认关闭，每款游戏可单独开启。
- **游戏模式。** macOS 为游戏开启游戏模式，启动器本身不启用。每款游戏以拥有独立名称和图标的应用运行，便于 macOS 识别。已在 D3DMetal 和 DXMT 下确认有效。可在设置中关闭。
- **各游戏独立设置：** 图形后端、帧率限制（关闭、30、60、90 或 120）、显示器、Retina 模式、《绝区零》的 DirectX 12，以及兼容性绕过开关。
- **Metal HUD。** 每个游戏设置中的开关可在游戏画面上显示帧率、帧时间和 GPU 负载。使用 D3DMetal 时，游戏中按 Shift-F9 可隐藏或显示。可以选择显示的内容、位置和大小。
- **游玩时长。** “开始游戏”上方的胶囊显示每个游戏的游玩时长，游戏菜单中显示上次游玩。只统计游戏运行的时间，数据仅保存在你的 Mac 上，并会从 MacGacha 的日志中补入以前的游玩记录。
- **外置磁盘与移动游戏。** 游戏可以放在外置磁盘上。磁盘断开时，游戏会提示需要连接哪个磁盘，其上的下载或更新会暂停，重新连接后点击继续即可。游戏菜单中的“移动…”可将游戏移到其他文件夹或磁盘：同一磁盘内瞬间完成，否则会复制并校验每个文件后再删除旧文件夹。预下载内容会随游戏一起移动。如果在复制完成前取消或断开磁盘，游戏会留在原位置。
- **下载限速。** 默认不限速，也可在设置中为游戏安装、更新和预下载输入任意限速值，最低 0.1 MB/s。更改立即生效，下载过程中也一样。默认情况下，启动游戏时会暂停另一款游戏的下载，退出后会自动继续。你可以在设置中允许游玩时继续下载并设置限速（默认为 10 MB/s）。如果全局限速更低，则以全局限速为准。
- **通知。** MacGacha 在后台时，会在安装、更新或修复完成、失败或因磁盘空间不足而停止时通知你，也会在出现新游戏版本或预下载时通知你。可在设置中关闭。
- **存储空间。** “存储空间”面板显示每个游戏、其 Wine 前缀和预下载占用的空间，以及 Wine、日志和缓存，并列出可以释放的内容，例如旧的运行环境版本和已删除游戏的前缀。每次删除前都会先确认。
- **导出祈愿记录（可选）。** 在设置中打开开关后，游戏菜单中的 **导出祈愿记录…** 会将你的祈愿记录保存为 UIGF 4.2 文件，供其他记录工具导入。请先在游戏中打开一次祈愿记录。开关关闭时，MacGacha 不会读取记录链接。
- **千星沙箱。** 原神菜单中的 **安装千星沙箱** 会添加千星奇域的编辑器（国际服和国服）。编辑或试玩关卡时，游戏会自动打开它。MacGacha 会让它与游戏版本保持一致，有新版本时在后台更新，并在修复游戏时一并修复。点击开始游戏会先停止后台更新。在 Wine 下，打开编辑器时游戏画面有时会变灰，重启游戏即可。
- **游戏菜单新增。** **打开截图** 会打开游戏的截图文件夹。游戏设置中的 **重置 Wine 前缀…** 会在下次启动时重新创建前缀。右键点击程序坞中的 MacGacha 可直接启动已安装的游戏。
- **游戏快捷方式。** 游戏菜单中的 **创建快捷方式** 会把带图标的游戏添加到“应用程序”。快捷方式通过 MacGacha 启动游戏而不打开启动器窗口，可在程序坞、启动台和聚焦搜索中使用，只有在游戏需要更新、设置或需要你处理时才会打开启动器。由于不打开窗口，游戏时 MacGacha 在后台占用的内存明显更少。游戏关闭后，MacGacha 也会退出。
- **MacGacha Wine 11.22。** 我们自行从源代码构建 Wine 及其包含的所有库，推荐用于 DXMT 和 D3DMetal（[发布页](https://github.com/deruta74/MacGacha/releases/tag/wine-11.22-macgacha-1.0)附有完整源代码）。它包含 Wine 官方的 crypt32 修复，因此中国大陆服原神和绝区零不再需要我们的独立修复。[Wine 11.20](https://github.com/deruta74/MacGacha/releases/tag/wine-11.20-macgacha-1.0) 仍可用于回退。Wine 和图形层分别下载。D3DMetal 需要接受 Apple 条款或从你自己的 Game Porting Toolkit 导入。
- **依赖项窗口。** 每个图形层都有“Wine 版本”列表，包含“自动”和所有兼容构建，可一键回退。MacGacha 下载的依赖项列表使用项目密钥签名。
- **依赖项自动更新。** 默认开启，可在设置中切换。新的推荐版本会在后台安装到当前版本旁，等到没有游戏或下载运行时再切换。手动选择的版本保持不变。游戏使用新版本运行至少两分钟并正常退出后，旧版本才会被移除。如果你自行导入了 D3DMetal，Wine 仍会独立更新，而新版 D3DMetal 则会提供更新选项。切换到新的 Wine 构建会创建全新的 Wine 前缀，因此其中保存的设置（例如《崩坏：星穹铁道》保存的帧率）也会重置。
- **一键配置。** 游戏需要运行环境时，“设置运行环境…”会根据该游戏的设置准确列出所需组件，并一次安装完成。仅当其中包含 D3DMetal 时，才会要求接受 Apple 条款。仍可在依赖项面板中手动选择版本。
- **兼容性组件。** 可在依赖项窗口中安装和移除 jadeite 及 Steam 启动器兼容替身（shim）。该替身由我们使用 Valve 的 Proton 源代码自行进行可复现构建（[发布页](https://github.com/deruta74/MacGacha/releases/tag/steam-shim-proton-10.0-4)）。
- **语言。** 界面支持英语、简体中文、繁体中文、日语、韩语、俄语、乌克兰语、德语、法语、西班牙语、葡萄牙语、印度尼西亚语、泰语和越南语。默认遵循 Mac 的语言优先顺序，也可在设置中自行选择。游戏新闻和美术内容使用界面语言（乌克兰语使用英语，因为 HoYoPlay 不提供乌克兰语）。更改语言会重启 MacGacha，正在进行的下载会自动继续。
- **自动更新**（Sparkle）。MacGacha 菜单中提供**检查更新…**，设置中提供开关。下载更新前会征求同意，且仅在没有游戏、恢复或安装任务运行时安装。更新窗口会显示版本变更。
- **恢复。** 如果启动器在游戏运行时崩溃或退出，重新启动后会再次找到游戏，并在游戏退出后恢复所有状态。在游戏运行期间退出启动器前，会先要求确认。
- **隐私。** 游戏使用各自独立的 Wine 前缀，不链接到桌面、文稿或其他个人文件夹。会话日志保留在你的 Mac 上，可在设置中关闭。用于提交问题的诊断包会移除路径和令牌。

**已手动验证（macOS 27.0.1）**

表中的三款游戏均可通过社区提供的反作弊绕过方案启动和游玩，均无需修改 `/etc/hosts` 或使用管理员权限。测试设备为配备 M5 Pro（48 GB）的 14 英寸 MacBook Pro 和基础款 M5（16 GB）。《绝区零》在两台设备上使用相同的图形预设。

| 游戏 | 默认后端 | M5 Pro，48 GB | M5，16 GB |
|---|---|---|---|
| 崩坏：星穹铁道 4.6 | D3DMetal，限制 60 FPS | 极高画质下 60 FPS。CPU 占用约为 DXMT 的一半，GPU 耗时约 6.5 ms，DXMT 约为 9 ms。 | 尚未测量。 |
| 绝区零 | D3DMetal，DirectX 12 | 高画质下 120 FPS，战斗中的低点仍高于 115。光线追踪设为低时为 70–90 FPS。 | 高画质战斗中为 70–110 FPS，取决于屏幕上的敌人和特效数量。光线追踪设为低时为 50–60 FPS。 |
| 原神 7.1 | D3DMetal，限制 60 FPS | 极高画质、1800×1169、渲染精度 1.2 时稳定 60 FPS，帧时间平稳。解锁帧率后为 120 FPS。 | 1512×982、渲染精度 1.2 时为 60 FPS。 |

DXMT 适用于所有游戏，并作为开源替代方案保留。60 FPS 限制可改善《崩坏：星穹铁道》和《原神》的帧时间不均问题，可按游戏单独调整。

**进行中**

- **中国大陆版本（测试版）。** 设置中的区域切换可显示《原神》《崩坏：星穹铁道》和《绝区零》，并使用各自独立的安装、前缀及设置。《绝区零》可从 miHoYo 服务器安装，并借助我们的 [Wine crypt32 修复](https://github.com/deruta74/MacGacha/releases/tag/crypt32-fix-wine-11.20-1)运行至登录界面之后。已有测试者在 D3DMetal 下登录并游玩《原神》7.2。《崩坏：星穹铁道》仍需进行实际游戏测试，《绝区零》尚未测试账号登录。欢迎拥有中国大陆服账号的用户参与测试。
- **《崩坏：星穹铁道》游戏内热更新后的重启。** 在目前唯一的一次测试中，游戏重启后没有出现登录窗口。从 MacGacha 再次启动后可正常登录。
- **预下载后的版本发布日更新**，仍需等待下一游戏版本进行端到端测试。

**下一步**

1. **空间音频头部跟踪。** 在空间音频播放时跟随耳机的运动。

<a id="feedback"></a>

## 反馈

发现错误或有新想法？请[提交 issue](https://github.com/deruta74/MacGacha/issues)，说明操作步骤、实际结果、Mac 型号、macOS 版本、游戏及其图形后端。如果遇到安装或启动问题，请附上诊断包：侧边栏中的**诊断** → **导出诊断包…**。诊断包会移除路径和令牌。

## 安全吗？

请自行承担使用风险。为了让游戏在 Wine 下运行，MacGacha 使用社区提供的反作弊绕过方案（jadeite、Steam 启动器替身）。这可能违反 HoYoverse 的服务条款；即使可能性较低，也存在封号风险。如果有所顾虑，请先使用新建的免费账号测试。

默认情况下，MacGacha 仅从 HoYoverse 官方服务器下载游戏，并校验每个文件。它不修改游戏进程，从不编辑 `/etc/hosts`，也不会索取密码。各款游戏在独立的 Wine 前缀中运行，无法访问桌面或文稿。会修改游戏进程的可选功能，例如《原神》帧率解锁，**默认关闭**。首次开启前，MacGacha 会提示额外的封号风险。

## 免责声明

MacGacha 是非官方社区项目，与 HoYoverse（COGNOSPHERE）或 Apple Inc. 没有关联，也未获得其认可或支持。所有游戏名称和商标均属于各自的所有者。

- 使用第三方启动器可能违反 HoYoverse 的服务条款。请自行承担使用风险。
- 在 Wine 下，游戏的反作弊机制会阻止游戏启动。为此，MacGacha 使用社区绕过方案：《崩坏：星穹铁道》使用 [jadeite](https://codeberg.org/mkrsym1/jadeite)，并在游戏运行时通过本地代理屏蔽一个游戏服务器；《原神》和《绝区零》使用 Steam 启动器替身。这些方案可能违反服务条款并导致账号被封禁。默认情况下，MacGacha 不修改游戏进程。部分可选功能会修改进程，例如《原神》帧率解锁；它们默认关闭，启用前 MacGacha 会提示封号风险。
- 软件按“原样”提供。作者不对账号封禁、数据丢失或其他任何损害负责。
- D3DMetal 和 Game Porting Toolkit 的版权归 Apple Inc. 所有，并依据 Apple 的条款授权。启动器会在下载组件前要求接受这些条款。

## 相关项目

- [DXMT](https://github.com/3Shain/dxmt)：基于 Metal 的 Direct3D 11 转译层，是 MacGacha 的两个图形后端之一。
- [jadeite](https://codeberg.org/mkrsym1/jadeite)：MacGacha 为《崩坏：星穹铁道》使用的反作弊绕过方案。
- [genshin-fps-unlock](https://github.com/34736384/genshin-fps-unlock)：帧率解锁工具，MacGacha 的《原神》帧率解锁采用其方法。

## 特别感谢

- [Wine](https://www.winehq.org) 项目，以及 CodeWeavers 提供的 CrossOver 开源 Wine。
- 3Shain 开发的 DXMT 和 yaagl，MacGacha 的启动方案以其研究为基础。
- dbc-hbin 提供的 Wine 11.20 分支（MacGacha Wine 基于此构建），以及 Wine 11.20 + D3DMetal 构建。
- 感谢 HouSisong 开发采用 MIT 许可证的补丁解码器 [HDiffPatch](https://github.com/sisong/HDiffPatch)。
- mkrsym1 开发的 jadeite。
- 34736384 开发的 [genshin-fps-unlock](https://github.com/34736384/genshin-fps-unlock)，我们的《原神》帧率解锁采用其方法。
- Valve 开发的 Proton，我们的 Steam 启动器替身源于其代码。
- an-anime-team，其问题跟踪记录帮助定位了中国大陆版本的崩溃问题（[AAGL #572](https://github.com/an-anime-team/an-anime-game-launcher/issues/572)）；以及 Michael Nelson 向 Wine 上游提交的修复（[MR 11824](https://gitlab.winehq.org/wine/wine/-/merge_requests/11824)）。
- Apple 提供的 D3DMetal 和 Game Porting Toolkit。

## 许可证

Copyright (C) 2026 deruta74。MacGacha 是依照 [GNU General Public License v3.0](../LICENSE) 发布的自由软件，并根据 GPL 第 7(b) 节附加一项条款（参见 [NOTICE](../NOTICE)）：每份转交（分发）的副本，以及所有基于 MacGacha 分发的作品，都必须在源代码和“关于”界面中保留原始项目链接 https://github.com/deruta74/MacGacha 。不对外分发的私人修改不受此要求影响。任何分发的版本，无论是否修改或收费，都必须继续采用 GPL-3.0，并提供源代码。

启动器在运行时下载的组件（MacGacha Wine 及其他 Wine 构建、DXMT、D3DMetal、jadeite、Steam 替身、环绕声模块和《原神》帧率辅助模块），以及游戏本身，均遵循各自的许可证和条款。
