# MacGacha — Apple Silicon 向け HoYoverse ゲーム共通ランチャー

[![English](https://img.shields.io/badge/English-555555?style=for-the-badge)](../README.md)
[![Русский](https://img.shields.io/badge/%D0%A0%D1%83%D1%81%D1%81%D0%BA%D0%B8%D0%B9-555555?style=for-the-badge)](README.ru.md)
[![Українська](https://img.shields.io/badge/%D0%A3%D0%BA%D1%80%D0%B0%D1%97%D0%BD%D1%81%D1%8C%D0%BA%D0%B0-555555?style=for-the-badge)](README.uk.md)
[![Deutsch](https://img.shields.io/badge/Deutsch-555555?style=for-the-badge)](README.de.md)
[![Français](https://img.shields.io/badge/Fran%C3%A7ais-555555?style=for-the-badge)](README.fr.md)
[![简体中文](https://img.shields.io/badge/%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-555555?style=for-the-badge)](README.zh-CN.md)
[![日本語](https://img.shields.io/badge/%E6%97%A5%E6%9C%AC%E8%AA%9E-0078D4?style=for-the-badge)](README.ja.md)

> ✨ **[MacGacha 0.5.2](https://github.com/deruta74/MacGacha/releases/tag/v0.5.2) を公開しました**。アップデートの完了後にゲームを自動で起動できるようになりました。Wine プロファイルに名前を付け、プレイボタンの横で切り替えられます。「不具合を報告…」は GitHub のフォームを自動で入力します。Wine、DXMT、D3DMetal の新しいバージョンは、MacGacha のアップデートなしで届くようになりました。すでに 0.3.1 以降をお使いの場合は、MacGacha が自動更新します。気になる点があれば[ご報告ください](#feedback)。

Apple Silicon で **『原神』**、**『崩壊：スターレイル』**、**『ゼンレスゾーンゼロ』**、**『崩壊3rd』**、**『プチプラネット』** を利用するための、macOS ネイティブのランチャーです。HoYoverse の公式サーバーからゲームをインストール、更新、検証し、Wine / DXMT / D3DMetal の実行環境を管理して、各ゲームをワンクリックで起動します。

- **macOS：** 15.4 以降。
  - macOS 27 以降：メインビルド `MacGacha-<version>.dmg`。
  - macOS 15.4〜26：試験版のレガシービルド `MacGacha-<version>-legacy.dmg`。サラウンドサウンドには macOS 26 が必要です。原神は macOS 15.8 の D3DMetal で動作し、フレームレート制限の解除も使用できます。
- **Mac：** Apple Silicon 搭載 Mac と Rosetta 2。必要に応じて、MacGacha が Rosetta 2 のインストールを案内します。

このリポジトリのコードやドキュメントは、大規模言語モデル（LLM）や AI エージェントの支援を受けて作成・変更される場合があります。本ソフトウェアは [GPL-3.0 ライセンス](../LICENSE)の下、無保証の現状有姿で提供されます。

## インストール

1. [Releases](https://github.com/deruta74/MacGacha/releases) から `MacGacha-<version>.dmg`（macOS 27 以降）または試験版の `MacGacha-<version>-legacy.dmg`（macOS 15.4〜26） をダウンロードして開き、**MacGacha** を**アプリケーション**にドラッグします。各ビルドには専用の更新が配信されます。
2. MacGacha を開きます。アプリは Apple による署名・公証を受けていないため、macOS に開発元を確認できない旨が表示されます。**完了**をクリックします。
3. **システム設定 → プライバシーとセキュリティ**を開き、MacGacha に関するメッセージまでスクロールして、**このまま開く**をクリックし、確認します。

**このまま開く**ボタンがない場合や、macOS が引き続きアプリの起動を拒否する場合は、ターミナルでダウンロードの隔離属性を削除してから、MacGacha を再度開いてください。

```bash
xattr -dr com.apple.quarantine /Applications/MacGacha.app
```

この操作で変更されるのは MacGacha 自体だけで、システム設定は変更されません。初回起動は macOS によるアプリの確認のため、時間がかかる場合があります。

以降のバージョンは MacGacha メニューの**アップデートを確認…**から入手できるため、この手順は一度だけ必要です。

## スクリーンショット

![『原神』の現在の背景、バージョンの見どころ、イベントを表示したランチャー](../assets/screenshots/launcher.jpg)

| ゲーム設定 | フレームレート上限解除の警告 |
|---|---|
| ![フレームレート上限解除とサラウンドの項目がある『原神』の設定](../assets/screenshots/game-settings.jpg) | ![『原神』のフレームレート上限解除前に一度だけ表示される、カウントダウン付きの警告](../assets/screenshots/fps-warning.jpg) |

| 現在の処理の後にインストール | 待機中 |
|---|---|
| ![別のゲームのダウンロード中に「現在の処理の後」を選んだインストール画面。音声パックと必要なディスク容量の目安も表示](../assets/screenshots/install.jpg) | ![2 番目に待機中の Petit Planet。前のダウンロードが終わると自動で開始](../assets/screenshots/queued.jpg) |

| ダウンロード中 | ワンクリック設定 |
|---|---|
| ![速度、残り時間、一時停止を表示した『ゼンレスゾーンゼロ』のダウンロード画面](../assets/screenshots/progress.jpg) | ![ゲームに必要な実行環境と容量を一覧表示した設定画面](../assets/screenshots/setup.jpg) |

| 中国本土 |
|---|
| ![中国本土の地域を選択した簡体字中国語のインターフェース](../assets/screenshots/region-cn.jpg) |

<p align="center"><img src="../assets/screenshots/settings.jpg" width="360" alt="言語、地域、アップデート、ゲームモードの設定"></p>

## 機能

- **5 作品を公式サーバーから。** HoYoverse の公式サーバーから『原神』『崩壊：スターレイル』『ゼンレスゾーンゼロ』『崩壊3rd』（グローバル版 5 サーバーと中国本土版）、『プチプラネット』をインストール、更新、検証、修復できます。ゲームによっては、音声パック、事前ダウンロード、容量の小さいパッチ更新も利用できます。中国本土版はベータ版です。『プチプラネット』の起動は未検証です。
- **ワンクリックでゲーム開始。** MacGacha はゲームごとに DXMT または D3DMetal を使う Wine 環境を設定し、ゲームを起動します。ゲームが終了すると元の状態に戻します。フルスクリーンでプレイする場合、macOS のゲームモードはデフォルトでオンです。実行環境はバックグラウンドで更新され、ワンクリックで以前のバージョンに戻せます。
- **ダウンロードの管理。** 一時停止と再開、速度制限、更新キューによる夜間の静音ダウンロードに対応しています。ダウンロード中は **現在の処理の後にインストール** で複数のゲームをキューに追加できます。日時を指定する場合も **後でインストール** を使えます。設定でプレイ中もダウンロードを続けられます。
- **ゲームごとの設定。** フレームレート上限、ディスプレイ、Metal HUD、空間オーディオ対応のサラウンドサウンドを設定できます。『崩壊：スターレイル』は 120 FPS に設定できます。『原神』では必要に応じてフレームレートの上限を解除できます。
- **デバッグモード。** ゲームの起動を記録し、問題が起きた時点に印を付けられます。共有前に個人情報を除去したコピーを確認してください。起動オプションとSurround 3はゲームごとに試せます。
- **ゲームライブラリの管理。** ゲームを別のドライブに移動したり、外付けドライブからプレイしたりできます。空き容量の確保、ショートカットの作成、プレイ時間の記録、必要に応じた祈願履歴のエクスポート、Miliastra Sandbox のインストールにも対応しています。
- **HoYoPlay の表示。** 動画背景、バージョンの見どころ、イベントを表示します。インターフェースは 14 言語に対応しています。
- **クラッシュからの復旧。** クラッシュ後もダウンロードを再開でき、ゲームファイルを復元します。ゲームが起動しない場合は、起動の詳細を確認できます。

<a id="roadmap"></a>
<a id="ロードマップ"></a>
各機能の詳細、手動での動作確認結果、今後の予定は[ロードマップ](ROADMAP.ja.md)をご覧ください。

<a id="feedback"></a>

## フィードバック

不具合やアイデアがあれば、[Issue を作成](https://github.com/deruta74/MacGacha/issues/new/choose)し、フォームに記入してください。行った操作と結果、Mac の機種、macOS のバージョン、ゲーム名、使用したグラフィックバックエンドを尋ねます。インストールや起動に関する問題には、診断バンドルを添付してください。サイドバーの**診断** → **診断バンドルをエクスポート…**から作成できます。パスとトークンは除去されます。

「起動の詳細」または「診断」で「不具合を報告…」を選ぶと、下書きを確認してコピーするか、入力済みの GitHub フォームを開けます。フォームを開くと、表示されたテキスト欄の内容が GitHub に送られます。候補を選び、再現手順を追記してから自分で送信してください。

## 安全性について

自己責任でご利用ください。サードパーティー製ランチャーの使用は、HoYoverse の利用規約に抵触する可能性があります。Wine 上では、ゲームのアンチチート機構が起動を阻止するため、MacGacha はコミュニティ製の回避策を使用します。『崩壊：スターレイル』には [jadeite](https://codeberg.org/mkrsym1/jadeite) を使用し、プレイ中はローカルプロキシでゲームサーバーの 1 つもブロックします。その他のゲームには Steam ランチャーの shim を使用します。これらの回避策も利用規約に抵触する可能性があります。アカウントが停止される可能性は低いものの、リスクはあります。心配な場合は、まず新しい無料アカウントで試してください。

標準の動作では、MacGacha は HoYoverse の公式サーバーからのみゲームをダウンロードし、すべてのファイルを検証します。ゲームプロセスを変更せず、`/etc/hosts` を編集したり、パスワードを求めたりすることもありません。各ゲームは独立した Wine プレフィックスで動作し、デスクトップや書類にはアクセスできません。

『原神』のフレームレート上限解除など、ゲームプロセスを変更する任意の機能は**初期状態ではオフ**です。初めて有効にする前に、MacGacha は追加のアカウント停止リスクを警告します。

## 免責事項

MacGacha は非公式のコミュニティプロジェクトです。HoYoverse（COGNOSPHERE）および Apple Inc. とは関係がなく、承認やサポートも受けていません。ゲーム名および商標は、それぞれの権利者に帰属します。

- 本ソフトウェアは現状有姿で提供されます。アカウント停止、データ損失、その他の損害について、作者は責任を負いません。
- D3DMetal と Game Porting Toolkit は © Apple Inc. であり、Apple の規約に従ってライセンスされます。コンポーネントのダウンロード前に、ランチャーが規約への同意を求めます。

## 関連プロジェクト

- [DXMT](https://github.com/3Shain/dxmt)：Metal ベースの Direct3D 11 変換レイヤー。MacGacha の 2 つのグラフィックバックエンドの 1 つです。
- [jadeite](https://codeberg.org/mkrsym1/jadeite)：MacGacha が『崩壊：スターレイル』に使用するアンチチート回避策。
- [genshin-fps-unlock](https://github.com/34736384/genshin-fps-unlock)：MacGacha の『原神』フレームレート上限解除で、その方式を利用しているツール。

## 謝辞

- [Wine](https://www.winehq.org) プロジェクト、および CrossOver のオープンソース Wine を提供する CodeWeavers。
- DXMT と yaagl を開発した 3Shain。MacGacha は、その起動方法に関する研究を基にしています。
- MacGacha Wine の基となる Wine 11.20 フォークと、Wine 11.20 + D3DMetal のビルドを提供する dbc-hbin。
- MIT ライセンスのパッチデコーダー [HDiffPatch](https://github.com/sisong/HDiffPatch) を開発した HouSisong。
- jadeite を開発した mkrsym1。
- [genshin-fps-unlock](https://github.com/34736384/genshin-fps-unlock) を開発した 34736384。『原神』のフレームレート上限解除ではその方式を利用しています。
- Steam ランチャーの shim の元となる Proton を開発した Valve。
- 中国本土版のクラッシュ原因の特定につながったバグトラッカーを提供する an-anime-team（[AAGL #572](https://github.com/an-anime-team/an-anime-game-launcher/issues/572)）と、Wine 本体への修正を行った Michael Nelson（[MR 11824](https://gitlab.winehq.org/wine/wine/-/merge_requests/11824)）。
- D3DMetal と Game Porting Toolkit を提供する Apple。

## ライセンス

Copyright (C) 2026 deruta74. MacGacha は [GNU General Public License v3.0](../LICENSE) に基づく自由ソフトウェアです。GPL 第 7(b) 項に基づく追加条件が 1 つあります（[NOTICE](../NOTICE) を参照）。移転（配布）されるすべてのコピー、および MacGacha に基づいて配布されるすべての著作物では、元のプロジェクトへのリンク https://github.com/deruta74/MacGacha を、ソースコードと「このアプリについて」画面の両方に残す必要があります。配布しない私的な変更は対象外です。変更の有無や有料・無料を問わず、配布するバージョンは GPL-3.0 を維持し、ソースコードを入手可能にしなければなりません。

実行時にランチャーがダウンロードするコンポーネント（MacGacha Wine とその他の Wine ビルド、DXMT、D3DMetal、jadeite、Steam の shim、サラウンドオーディオモジュール、『原神』のフレームレート補助モジュール）とゲーム自体には、それぞれ独自のライセンスと規約が適用されます。
