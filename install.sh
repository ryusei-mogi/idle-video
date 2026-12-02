#!/bin/zsh
# ビルドして ~/Library/Application Support/PA32QCV Idle Video/ に置き、LaunchAgent を入れ直す。
# 初回導入にも更新にも使える。入れる前にセルフテストを流す。
set -euo pipefail
cd "${0:A:h}"
label=local.workos.pa32qcv-idle-video
domain="gui/$(id -u)"
job="$domain/$label"
app_dir="$HOME/Library/Application Support/PA32QCV Idle Video"
app="$app_dir/pa32qcv-idle-video"
launch_dir="$HOME/Library/LaunchAgents"
plist="$launch_dir/$label.plist"
stage="$(mktemp -d "${TMPDIR:-/tmp}/pa32qcv-install.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

xcrun swiftc -O -warnings-as-errors -module-cache-path "$stage/module-cache" \
  Sources/AerialLibrary.swift Sources/Backlight.swift Sources/BrightnessMenu.swift Sources/BrightnessKeys.swift Sources/main.swift -o "$stage/pa32qcv-idle-video"
"$stage/pa32qcv-idle-video" --selftest

/usr/bin/plutil -create xml1 "$stage/agent.plist"
/usr/bin/plutil -insert Label -string "$label" "$stage/agent.plist"
/usr/bin/plutil -insert ProgramArguments -array "$stage/agent.plist"
/usr/bin/plutil -insert ProgramArguments.0 -string "$app" "$stage/agent.plist"
/usr/bin/plutil -insert RunAtLoad -bool YES "$stage/agent.plist"
/usr/bin/plutil -insert LimitLoadToSessionType -string Aqua "$stage/agent.plist"
# 異常で落ちたときだけ起こし直す（メニューの「終了」は正常終了なので起こさない）
/usr/bin/plutil -insert KeepAlive -dictionary "$stage/agent.plist"
/usr/bin/plutil -insert KeepAlive.SuccessfulExit -bool NO "$stage/agent.plist"
/usr/bin/plutil -insert ThrottleInterval -integer 30 "$stage/agent.plist"
/usr/bin/plutil -lint "$stage/agent.plist"

mkdir -p "$app_dir" "$launch_dir"
install -m 755 "$stage/pa32qcv-idle-video" "$app.new"
install -m 644 "$stage/agent.plist" "$plist.new"
mv "$app.new" "$app"
mv "$plist.new" "$plist"

if launchctl print "$job" >/dev/null 2>&1; then
  launchctl bootout "$job"
  # bootout は非同期なので、外れるまで待つ
  for i in {1..20}; do launchctl print "$job" >/dev/null 2>&1 || break; sleep 0.5; done
  if launchctl print "$job" >/dev/null 2>&1; then
    print -u2 -- "古いLaunchAgentが10秒以内に外れませんでした。"
    exit 1
  fi
fi
launchctl enable "$job"
launchctl bootstrap "$domain" "$plist"
for i in {1..40}; do
  status_output=$(launchctl print "$job" 2>/dev/null || true)
  if grep -Eq '^[[:space:]]*state = running$' <<< "$status_output" &&
     grep -Eq '^[[:space:]]*pid = [0-9]+$' <<< "$status_output"; then
    awk '/^[[:space:]]*(state = running|pid = [0-9]+)$/ && ++count <= 2' <<< "$status_output"
    exit 0
  fi
  sleep 0.25
done
print -u2 -- "LaunchAgentを登録しましたが、10秒以内にrunningのPIDを確認できませんでした。"
exit 1
