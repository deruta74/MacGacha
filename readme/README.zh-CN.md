# MacGacha — Apple Silicon 上的 HoYoverse 游戏通用启动器

[![English](https://img.shields.io/badge/English-555555?style=for-the-badge)](../README.md)
[![Русский](https://img.shields.io/badge/%D0%A0%D1%83%D1%81%D1%81%D0%BA%D0%B8%D0%B9-555555?style=for-the-badge)](README.ru.md)
[![Українська](https://img.shields.io/badge/%D0%A3%D0%BA%D1%80%D0%B0%D1%97%D0%BD%D1%81%D1%8C%D0%BA%D0%B0-555555?style=for-the-badge)](README.uk.md)
[![Deutsch](https://img.shields.io/badge/Deutsch-555555?style=for-the-badge)](README.de.md)
[![Français](https://img.shields.io/badge/Fran%C3%A7ais-555555?style=for-the-badge)](README.fr.md)
[![简体中文](https://img.shields.io/badge/%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-0078D4?style=for-the-badge)](README.zh-CN.md)
[![日本語](https://img.shields.io/badge/%E6%97%A5%E6%9C%AC%E8%AA%9E-555555?style=for-the-badge)](README.ja.md)

> ✨ **[MacGacha 0.5.2](https://github.com/deruta74/MacGacha/releases/tag/v0.5.2) 已发布**。游戏可以在更新完成后自动启动，Wine 档案可以命名并在“开始游戏”旁切换，“报告问题…”会为你填好 GitHub 表单，Wine、DXMT 和 D3DMetal 的新版本也无需更新 MacGacha 即可获取。已在使用 0.3.1 或更高版本？MacGacha 会自动更新。发现问题？欢迎[反馈](#feedback)。

面向 Apple Silicon 的原生 macOS 启动器，支持 **《原神》**、**《崩坏：星穹铁道》**、**《绝区零》**、**《崩坏3》** 和 **《星布谷地》**。它从 HoYoverse 官方服务器安装、更新和校验游戏，管理 Wine / DXMT / D3DMetal 运行环境，并可一键启动各款游戏。

- **macOS：** 15.4 或更高版本。
  - macOS 27 或更高版本：使用主版本 `MacGacha-<version>.dmg`。
  - macOS 15.4 至 26：使用实验性的旧系统兼容版（legacy）`MacGacha-<version>-legacy.dmg`。环绕声需要 macOS 26。原神可在 macOS 15.8 上通过 D3DMetal 正常运行，帧率解锁同样可用。
- **Mac：** 配备 Apple Silicon 并安装 Rosetta 2。需要时，MacGacha 会提示安装 Rosetta 2。

本仓库的代码和文档可能使用大型语言模型（LLM）和 AI 代理辅助编写或修改。软件依照 [GPL-3.0 许可证](../LICENSE)按“原样”提供，不附带任何担保。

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

| 当前完成后安装 | 排队中 |
|---|---|
| ![其他游戏下载时选择“当前完成后”的安装窗口，含语音包和磁盘空间估算](../assets/screenshots/install.jpg) | ![排在第 2 位的 Petit Planet，前面的下载完成后将自动开始](../assets/screenshots/queued.jpg) |

| 下载中 | 一键配置 |
|---|---|
| ![正在下载《绝区零》，显示速度、剩余时间并可暂停](../assets/screenshots/progress.jpg) | ![配置窗口列出游戏所需的运行环境及其大小](../assets/screenshots/setup.jpg) |

| 中国大陆 |
|---|
| ![中国大陆区域，界面语言为简体中文](../assets/screenshots/region-cn.jpg) |

<p align="center"><img src="../assets/screenshots/settings.jpg" width="360" alt="语言、区域、更新和游戏模式设置"></p>

## 功能

- **五款游戏，官方服务器。** 从 HoYoverse 官方服务器安装、更新、校验和修复《原神》《崩坏：星穹铁道》《绝区零》《崩坏3》（全球服五个服务器及中国大陆服）和《星布谷地》。视游戏而定，还可下载语音包、使用预下载及获取体积更小的更新补丁。中国大陆版本仍处于测试阶段。《星布谷地》的启动尚未验证。
- **一键开始游戏。** MacGacha 为每款游戏配置搭配 DXMT 或 D3DMetal 的 Wine 环境，启动游戏，并在游戏退出后恢复原状。全屏游玩时，macOS 游戏模式默认开启。运行环境可在后台更新，也可一键回退。
- **灵活管理下载。** 支持暂停和继续下载、限制下载速度、通过 **当前完成后安装** 将多款游戏加入队列、**稍后安装**，以及通过更新队列在夜间静音下载。可在设置中允许游玩时继续下载。
- **按游戏设置。** 可调整帧率上限、显示器、Metal HUD 和支持空间音频的环绕声，也可为《崩坏：星穹铁道》设置 120 FPS，或按需开启《原神》帧率解锁。
- **调试模式。** 记录游戏启动过程，在问题出现时标记时间，并在分享前检查已脱敏的副本。还可以为每款游戏单独测试启动选项和 Surround 3。
- **游戏库管理。** 在磁盘间移动游戏、从外置磁盘游玩、释放空间、创建快捷方式、记录游玩时长、按需导出祈愿记录，以及安装千星沙箱。
- **HoYoPlay 界面风格。** 提供动态背景、版本亮点和活动，界面支持 14 种语言。
- **内置恢复功能。** 崩溃后可继续下载并恢复游戏文件。游戏启动失败时可查看启动详情。

<a id="roadmap"></a>
<a id="开发路线图"></a>
完整功能说明、手动验证结果和后续计划见[开发路线图](ROADMAP.zh-CN.md)。

<a id="feedback"></a>

## 反馈

发现错误或有新想法？请[提交 issue](https://github.com/deruta74/MacGacha/issues/new/choose)并填写表单。表单会询问操作步骤、实际结果、Mac 型号、macOS 版本、游戏及其图形后端，可以用中文填写。如果遇到安装或启动问题，请附上诊断包：侧边栏中的**诊断** → **导出诊断包…**。诊断包会移除路径和令牌。

在「启动详情」或「诊断」中点击「报告问题…」，即可检查并复制草稿，或打开预填的 GitHub 表单。打开表单时，所显示的文本字段内容会发送至 GitHub。请在下拉菜单中选择建议的选项，补充复现步骤，然后自行提交。

## 安全吗？

请自行承担使用风险。使用第三方启动器可能违反 HoYoverse 的服务条款。在 Wine 下，游戏的反作弊机制会阻止游戏启动，因此 MacGacha 使用社区提供的绕过方案。《崩坏：星穹铁道》使用 [jadeite](https://codeberg.org/mkrsym1/jadeite)，并在游戏运行时通过本地代理屏蔽一个游戏服务器。其他游戏使用 Steam 启动器替身。这些绕过方案也可能违反服务条款。封号的可能性较低，但风险仍然存在。如果有所顾虑，请先使用新建的免费账号测试。

默认情况下，MacGacha 仅从 HoYoverse 官方服务器下载游戏，并校验每个文件。它不修改游戏进程，从不编辑 `/etc/hosts`，也不会索取密码。各款游戏在独立的 Wine 前缀中运行，无法访问桌面或文稿。

会修改游戏进程的可选功能，例如《原神》帧率解锁，**默认关闭**。首次开启前，MacGacha 会提示额外的封号风险。

## 免责声明

MacGacha 是非官方社区项目，与 HoYoverse（COGNOSPHERE）或 Apple Inc. 没有关联，也未获得其认可或支持。所有游戏名称和商标均属于各自的所有者。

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
- an-anime-team，其问题跟踪记录帮助定位了中国大陆版本的崩溃问题（[AAGL #572](https://github.com/an-anime-team/an-anime-game-launcher/issues/572)），以及 Michael Nelson 向 Wine 上游提交的修复（[MR 11824](https://gitlab.winehq.org/wine/wine/-/merge_requests/11824)）。
- Apple 提供的 D3DMetal 和 Game Porting Toolkit。

## 许可证

Copyright (C) 2026 deruta74。MacGacha 是依照 [GNU General Public License v3.0](../LICENSE) 发布的自由软件，并根据 GPL 第 7(b) 节附加一项条款（参见 [NOTICE](../NOTICE)）：每份转交（分发）的副本，以及所有基于 MacGacha 分发的作品，都必须在源代码和“关于”界面中保留原始项目链接 https://github.com/deruta74/MacGacha 。不对外分发的私人修改不受此要求影响。任何分发的版本，无论是否修改或收费，都必须继续采用 GPL-3.0，并提供源代码。

启动器在运行时下载的组件（MacGacha Wine 及其他 Wine 构建、DXMT、D3DMetal、jadeite、Steam 替身、环绕声模块和《原神》帧率辅助模块），以及游戏本身，均遵循各自的许可证和条款。
