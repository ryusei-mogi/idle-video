# PA32QCV Idle Video

操作をやめて 5 分たつと、外部ディスプレイ（既定は ASUS ProArt Display 6K PA32QCV）に macOS 純正の空撮（風景・街並み・水中）を次々に流す常駐アプリ。マウスやキーに触れた瞬間に元の画面に戻る。macOS のスクリーンセーバーではないので、映像が流れてもロックされない。手動のロック（`Control + Command + Q`）はそのまま使える。

2 台の Mac で作った版のいいとこ取り（2026-12-02）。MacBook Air（M2・macOS 27.0.1）の版から「次々に切り替える」「セルフテスト」、Mac Studio（macOS 27.2.1）の版から「手動再生」「解除・復帰後の数え直し」「ログを残さない」「入れ方」を取り、「次の映像の先読み」「異常終了時の再起動」を足した。

## 仕様

| 項目 | 動き |
| --- | --- |
| 自動再生 | 最後の操作から 300 秒で始める。5 秒前から最初の映像を読み込み、用意できたら表示する。 |
| 手動再生 | メニューバーの **PA32QCV → 今すぐ再生**、`Option + S`、`launchctl kill SIGUSR1 "gui/$(id -u)/local.workos.pa32qcv-idle-video"`。`Option + S` はグローバルショートカットです。ABC 配列で `ß` の入力より優先されるかは、「確かめたこと」を参照してください。 |
| 対象と音声 | 画面名に `PA32QCV` を含む画面 1 台だけを、無音の全画面映像で覆う（`--screen 名前` で変えられる）。対象の画面がなければ何もしない。映像の再生はディスプレイのスリープを妨げない。 |
| 映像 | `~/Library/Application Support/com.apple.wallpaper/aerials/manifest/entries.json` から、シャッフル対象の風景・街並み・水中を読む（2026-12 時点で 74・11・14 本の計 99 本）。1 本終わるごとに次の映像へ切り替え、再生中に次の映像を先読みする。全部を一巡するまで同じ映像を出さず、一巡の境目でも続けない。 |
| 読み込み | Mac に取得済みの映像（`aerials/videos/<id>.mov`）はファイルから、未取得は Apple の配信元から読む。読めない・最初の 1 本が 20 秒で読めないときは、取得済みの「ゴールデンゲートの日没」に切り替える。 |
| 復帰とロック | 表示後の入力で閉じる（手動再生はキーを離す分の 1 秒を待つ）。画面ロック中とディスプレイのスリープ中は出さず、解除・復帰の時点から 300 秒を数え直す。 |
| 自動起動 | LaunchAgent `local.workos.pa32qcv-idle-video` がログインごとに起動する。異常終了で再起動し、連続した起動を抑える `ThrottleInterval` は 30 秒。メニューの「終了」は正常終了として扱う。 |
| ログ | ディスクに残さない。ターミナルから直接起動したときだけ、その場に出す。 |

## 前提の OS 設定

- 「壁紙」→「スクリーンセーバ」の自動開始は「しない」。
- 映像を流し続けたい電源状態では、「ロック画面」のディスプレイの自動消灯を「しない」にする。消灯するとその時点で macOS がロックする（パスワード要求のタイミングに従う）。
- パスワードを要求するタイミングは変えなくてよい。スクリーンセーバーと消灯が起きなければ、自動ではロックされない。
- 「壁紙」の空撮で「ゴールデンゲートの日没」をダウンロードしておく（ネットにつながらないときの予備）。

## 入れる・更新する

Xcode Command Line Tools（`xcrun --find swiftc`）が要る。

```zsh
./install.sh
```

一時フォルダでビルド（`-warnings-as-errors`）→ セルフテスト（一覧の件数・シャッフル 20 巡・Apple の配信元から読めるか）→ `~/Library/Application Support/PA32QCV Idle Video/` と `~/Library/LaunchAgents/` に配置 → 古い常駐が外れるのを待って LaunchAgent を入れ直す。新しいジョブが `running` になり、PID が付いたところで完了する。

## 確かめる

```zsh
./install.sh                                   # 最後に state = running と pid が出る
"$HOME/Library/Application Support/PA32QCV Idle Video/pa32qcv-idle-video" --selftest
# 動きをログで見る（常駐を止めてから。20 秒で再生、12 秒ごとに次の映像へ）
launchctl bootout "gui/$(id -u)/local.workos.pa32qcv-idle-video"
"$HOME/Library/Application Support/PA32QCV Idle Video/pa32qcv-idle-video" --idle 20 --advance-after 12
```

## 止める・再開する

```zsh
label=local.workos.pa32qcv-idle-video; domain="gui/$(id -u)"
launchctl disable "$domain/$label"; launchctl bootout "$domain/$label"      # 止める（次のログインでも起動しない）
launchctl enable "$domain/$label"; launchctl bootstrap "$domain" "$HOME/Library/LaunchAgents/$label.plist"   # 再開
```

## ソース

- `Sources/main.swift`：入力からの時間の見張り、表示・切り替え・解除、手動再生（メニュー・ホットキー・シグナル）。
- `Sources/AerialLibrary.swift`：空撮の一覧の読み込みとシャッフル。
- `install.sh`：ビルド・セルフテスト・配置・LaunchAgent。

## 確かめたこと

| 日付 | 環境 | 内容 |
| --- | --- | --- |
| 2026-12-02 | Mac Studio・macOS 27.2.1 | （ループ版）無操作から 300.014 秒で表示、キー操作で解除。ターミナルからの手動再生と入力での解除。 |
| 2026-12-02 | MacBook Air M2・macOS 27.0.1 | セルフテスト（99 本・20 巡で抜けと連続なし・配信元から読み込み）。（切り替え版の前身）表示 → 映像の切り替え 2 回 → 入力で解除。 |
| 2026-12-02 | Mac Studio・macOS 27.2.1（統合版） | セルフテスト（99 本、シャッフル 20 巡、Apple 配信元からの読み込み）に合格。再導入後の `state = running` と PID を確認。稼働用 plist の `RunAtLoad`、`KeepAlive.SuccessfulExit = false`、`ThrottleInterval = 30` を照合。 |
| 2026-12-02 | Mac Studio・macOS 27.2.1（統合版） | 常駐を外し、`--idle 20 --advance-after 12` で自動表示 → 別の映像へ切り替え → Escape で解除。試験後に通常の常駐へ復帰。 |
| 2026-12-02 | Mac Studio・macOS 27.2.1（統合版） | AppKit の統合テストで、構築された「今すぐ再生」のアクションから実際の手動表示まで確認。`Option + S` の登録も確認。 |

未確認：Mac Studio の物理キーボードで `Option + S` を押したときの再生と `ß` の抑止、メニューバーの直接クリック、映像切り替え時の連続フレーム。MacBook Air の実測は統合前の記録です。
