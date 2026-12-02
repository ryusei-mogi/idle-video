# Idle Video

操作をやめて 5 分たつと、すべての画面（外部ディスプレイ ASUS ProArt Display 6K PA32QCV の焼き付き防止が出発点）に macOS 純正の空撮（風景・街並み・水中）を次々に流す常駐アプリ。マウスやキーに触れた瞬間に元の画面に戻る。macOS のスクリーンセーバーではないので、映像が流れてもロックされない。手動のロック（`Control + Command + Q`）はそのまま使える。

2 台の Mac で作った版のいいとこ取り（2026-12-02）。MacBook Air（M2・macOS 27.0.1）の版から「次々に切り替える」「セルフテスト」、Mac Studio（macOS 27.2.1）の版から「手動再生」「解除・復帰後の数え直し」「ログを残さない」「入れ方」を取り、「次の映像の先読み」「異常終了時の再起動」を足した。

## 仕様

| 項目 | 動き |
| --- | --- |
| 自動再生 | 最後の操作から 300 秒で始める。5 秒前から最初の映像を読み込み、用意できたら表示する。 |
| 手動再生 | メニューバーの山のアイコン（SF Symbols `mountain.2.fill`）→ **今すぐ再生**、`Option + S`、`launchctl kill SIGUSR1 "gui/$(id -u)/local.workos.pa32qcv-idle-video"`。すぐに画面を覆い、事前に読み込んだ最初の映像を再生する。先に溜めた1本は30分ごとに読み直す。`Option + S` はグローバル登録を優先するため、ABC配列の `ß` 入力と競合する。キーはこの組み合わせを使う。 |
| 対象と音声 | 既定ではつながっているすべての画面を、無音の全画面映像で覆う（1 つのプレーヤーを共有し、どの画面にも同じ映像）。`--screen 名前` を付けると、画面名にその文字を含む画面だけを覆う（例：`--screen PA32QCV`）。画面がつながったり外れたりしたら閉じる。映像の再生はディスプレイのスリープを妨げない。 |
| 映像 | `~/Library/Application Support/com.apple.wallpaper/aerials/manifest/entries.json` から、シャッフル対象の風景・街並み・水中を読む（2026-12 時点で 74・11・14 本の計 99 本。中身を調べると 97 本が 3840×2160、1 本が 4096×2160、1 本は時間切れで未確認）。再生の直前に 4K（3840×2160）以上かつ 30 秒以上かを確かめ、満たさないものは外して以後選ばない。1 本終わるごとに次の映像へ切り替え、再生中に次の映像を先読みする。全部を一巡するまで同じ映像を出さず、一巡の境目でも続けない。 |
| 読み込み | Mac に取得済みの映像（`aerials/videos/<id>.mov`）はファイルから、未取得は Apple の配信元から読む。読めない・最初の 1 本が 20 秒で読めないときは、取得済みの「ゴールデンゲートの日没」に切り替える。表示中に読み込み待ちで 3 秒以上止まったら（1 コマ目で止まって静止画のように見える状態）、次の映像が用意できていれば次へ、なければ予備へ切り替える。 |
| 復帰とロック | 表示後の入力で閉じる（手動再生はキーを離す分の 1 秒を待つ）。画面ロック中とディスプレイのスリープ中は出さず、解除・復帰の時点から 300 秒を数え直す。 |
| 節電 | 空撮の表示から30分で映像を止め、画面を黒くする。`--dark-after 秒` で変更でき、0で自動節電を無効にする。同時に、明るさを読み取って控えを保存できた外部ディスプレイ（DDC/CI の VCP 0x10）と MacBook の内蔵ディスプレイ（DisplayServices）の明るさを0にする。外部画面の識別にはEDIDの製造元・製品・シリアル情報を使う。識別できない画面やDDCで明るさを読み取れない画面では、黒い表示で節電に入る。 |
| 明るさの復元 | 入力やメニューからの終了で元の明るさに戻す。元の値は `~/Library/Application Support/PA32QCV Idle Video/saved-brightness.json` に控え、途中で落ちた場合は次の起動で戻す。復元に失敗した場合、通常表示に戻ってから10秒ごとに再試行する。すべて復元すると控えを消す。モニターへの操作は明るさに限る。MacBook Airの試験では、VCP 0xD6 でPA32QCVをスタンバイにすると、DDCからの復帰とUSB-C給電ができなくなった。 |
| 今すぐ節電 | 山のアイコンの **今すぐ節電**、`Option + E`（Eco の E）、または `launchctl kill SIGUSR2 "gui/$(id -u)/local.workos.pa32qcv-idle-video"` で暗転する。入力すると元の明るさに戻る。グローバルショートカットの `Option + E` は、ABC配列でアクセント記号 `´` を入力するキーと共通。 |
| 自動起動 | LaunchAgent `local.workos.pa32qcv-idle-video` がログインごとに起動する。異常終了時は再起動し、連続起動を抑える `ThrottleInterval` は30秒。メニューの「終了」は正常終了として扱う。 |
| ログ | ディスクに残さない。ターミナルから直接起動したとき・`--verbose` を付けたときだけ、標準エラーに出す。 |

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

一時フォルダでビルド（`-warnings-as-errors`）→ セルフテスト（一覧の件数・シャッフル 20 巡・Apple の配信元から読めるか）→ `~/Library/Application Support/PA32QCV Idle Video/` と `~/Library/LaunchAgents/` に配置 → 古い常駐が外れるのを待って LaunchAgent を入れ直す。

## 確かめる

```zsh
./install.sh                                   # 最後に state = running と pid が出る
"$HOME/Library/Application Support/PA32QCV Idle Video/pa32qcv-idle-video" --selftest
# 動きをログで見る（常駐を止めてから。20 秒で再生、12 秒ごとに次の映像へ）
launchctl bootout "gui/$(id -u)/local.workos.pa32qcv-idle-video"
"$HOME/Library/Application Support/PA32QCV Idle Video/pa32qcv-idle-video" --verbose --idle 20 --advance-after 12
```

節電の試験では、常駐を止めた状態で `--verbose --dark-after 15` を指定して起動する。 `Option + S` で再生し、約15秒後の `dark:` と `dim:`、操作後の `restore:` を確認する。 `Option + E` ではすぐに `dark:` が出る。試験後は端末での実行を終え、下の手順で常駐を再開する。

## 止める・再開する

```zsh
label=local.workos.pa32qcv-idle-video; domain="gui/$(id -u)"
launchctl disable "$domain/$label"; launchctl bootout "$domain/$label"      # 止める（次のログインでも起動しない）
launchctl enable "$domain/$label"; launchctl bootstrap "$domain" "$HOME/Library/LaunchAgents/$label.plist"   # 再開
```

## ソース

- `Sources/main.swift`：入力からの時間の計測、表示・切り替え・解除、手動再生と節電（メニュー・ホットキー・シグナル）。
- `Sources/Backlight.swift`：外部ディスプレイ（DDC/CI、IOAVService）と内蔵ディスプレイ（DisplayServices）の明るさの読み書きと、節電中の控え。
- `Sources/AerialLibrary.swift`：空撮の一覧の読み込みとシャッフル。
- `install.sh`：ビルド・セルフテスト・配置・LaunchAgent。

## 確かめたこと

| 日付 | 環境 | 内容 |
| --- | --- | --- |
| 2026-12-02 | Mac Studio・macOS 27.2.1 | （ループ版）無操作から 300.014 秒で表示、キー操作で解除。ターミナルからの手動再生と入力での解除。 |
| 2026-12-02 | MacBook Air M2・macOS 27.0.1 | セルフテスト（99 本・20 巡で抜けと連続なし・配信元から読み込み）。（切り替え版の前身）表示 → 映像の切り替え 2 回 → 入力で解除。 |
| 2026-12-02 | MacBook Air M2・macOS 27.0.1（22:20版、利用者報告） | `Option + S` と `SIGUSR1` で2画面に表示。画面を覆うまで約0.01秒、再生開始まで0.04〜0.2秒。短縮試験で Dubai → Humpback Whale → London → Tahoe Night に切り替え、キー入力で解除。映像の調査では97本が3840×2160、1本が4096×2160、Sequoia Morningは時間切れ。 |
| 2026-12-02 | Mac Studio・macOS 27.2.1（22:13版以前） | セルフテスト（99 本、シャッフル 20 巡、Apple 配信元からの読み込み）に合格。再導入後の `state = running` と PID を確認。稼働用 plist の `RunAtLoad`、`KeepAlive.SuccessfulExit = false`、`ThrottleInterval = 30` を照合。 |
| 2026-12-02 | Mac Studio・macOS 27.2.1（22:13版以前） | 常駐を外し、`--idle 20 --advance-after 12` で自動表示 → 別の映像へ切り替え → Escape で解除。試験後に通常の常駐へ復帰。 |
| 2026-12-02 | Mac Studio・macOS 27.2.1（22:13版以前） | AppKit の統合テストで、構築された「今すぐ再生」のアクションから実際の手動表示まで確認。`Option + S` の登録も確認。 |
| 2026-12-02 | Mac Studio M5 Max・macOS 27.2.1（26B131）、PA32QCV 1台 | 統合版を導入。セルフテストで99本（風景74・街並み11・水中14）、シャッフル20巡、Appleの配信元からの読み込みを確認。LaunchAgentの `state = running` とPID、異常終了時の再起動設定、再起動の最小間隔30秒、ログの出力先ファイルを指定していないことを確認。 |
| 2026-12-02 | 同上、山のアイコン版 | AppKitの試験で、正方形のテンプレートアイコン `mountain.2.fill`、ツールチップ「空撮」、「今すぐ再生」と「終了（次のログインで再び起動）」を確認。「今すぐ再生」のアクション実行から約0.005秒で1画面を覆い、表示から0.437秒で Tahiti Waves（3840×2160、84秒）の再生を開始。アイコンの目視クリックは未確認。 |
| 2026-12-02 | 同上、統合版 | 手動再生後、入力で閉じることを `hide: input` で確認。 `ready:` に出た映像は3840×2160で、長さはすべて30秒以上。通常試験では `skip:` と `stall:` の出力なし。 |
| 2026-12-02 | 同上、統合版・試験用ビルド | 無操作時間を模擬し、299.9秒で表示待ち、300秒で自動表示になることを確認。 `--advance-after 12` で California Wildflowers から Himalayan Peaks へ切り替わり、 `next:` を確認。別の試験で Yosemite の再生停止を模擬し、 `stall:` の後にローカルの Golden Gate Sunset（3840×2160、300秒）へ切り替わった。 |
| 2026-12-02 | MacBook Air M2・macOS 27.0.1、PA32QCVファームウェア102（節電v2パッチ、利用者報告） | 15秒設定で外部の明るさが200 → 0、入力から約0.16秒で200へ復元。起動時の控えからも200へ復元。 `SIGUSR2` では内蔵が0.907 → 0（0.02秒）、外部が200 → 0（0.36秒）となり、入力で両方とも元に戻った。 |
| 2026-12-02 | Mac Studio M5 Max・macOS 27.2.1（26B131）、PA32QCV 1台（節電版） | 警告をエラーにするビルドとセルフテストを通過。 `--verbose --dark-after 15` で `SIGUSR1` から手動再生を始め、表示から約15.18秒後に `dark:`、その約0.25秒後に `dim:` を確認。PA32QCVの明るさをDDCで読み直して200 → 0、電源状態は `D6=1` と確認。 |
| 2026-12-02 | 同上、節電版 | `SIGUSR2` の受信から約0.005秒で暗転し、約0.25秒でPA32QCVの明るさが0。暗転中に試験プロセスを強制終了して起動し直すと、明るさが200に戻り、控えが消えた。Studioには内蔵画面がなく、内蔵画面への変更は発生しなかった。 |
| 2026-12-02 | 同上、節電版・AppKit試験用ビルド | 再生中にメニューの「今すぐ節電」を呼び出すと、映像レイヤーが外れてPA32QCVの明るさが0になった。入力検出を模擬すると `hide: input` に続いて約0.18秒で `restore:` が出て200へ戻り、控えが消えた。 |
| 未確認 | Mac Studio・節電版 | 物理キーでの `Option + S`、`Option + E` と `´` の抑止、実際のキー・マウス入力による節電解除、既定の30分、消費電力の差、DDC非対応画面での挙動。 |
| 未確認 | Mac Studio | 実際に5分間連続で無操作にした場合、複数台での表示、 `Option + S` の物理キーによる再生と `ß` の抑止、キーとマウスそれぞれによる解除、自然発生した読み込み停止からの復帰。 |
