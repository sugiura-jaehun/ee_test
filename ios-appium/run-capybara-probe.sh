#!/usr/bin/env bash
set -euo pipefail

output="$RUNNER_TEMP/ios-appium-recording"
mkdir -p "$output"

cleanup() {
  if [[ -n "${record_pid:-}" ]]; then
    kill -INT "$record_pid" 2>/dev/null || true
    wait "$record_pid" 2>/dev/null || true
  fi
  if [[ -n "${appium_pid:-}" ]]; then
    kill "$appium_pid" 2>/dev/null || true
    wait "$appium_pid" 2>/dev/null || true
  fi
}
trap cleanup EXIT

echo "Booting simulator $SIMULATOR_UDID ($SIMULATOR_NAME / iOS $SIMULATOR_IOS_VERSION)"
xcrun simctl boot "$SIMULATOR_UDID" 2>/dev/null || true
xcrun simctl bootstatus "$SIMULATOR_UDID" -b

sudo -n /usr/bin/safaridriver --enable
# Suppress iOS 26 Safari TipKit / toolbar onboarding popovers
xcrun simctl spawn "$SIMULATOR_UDID" defaults write -g com.apple.TipKit.HideAllTips -bool true
xcrun simctl spawn "$SIMULATOR_UDID" defaults write com.apple.mobilesafari com.apple.TipKit.HideAllTips -bool true

open -a "$(xcode-select -p)/Applications/Simulator.app" --args -CurrentDeviceUDID "$SIMULATOR_UDID"
sleep 3
osascript -e 'tell application "Simulator" to activate' 2>/dev/null || true
xcrun simctl launch "$SIMULATOR_UDID" com.apple.mobilesafari >/dev/null 2>&1 || true
sleep 2

ios-appium/node_modules/.bin/appium --address 127.0.0.1 --log-no-colors \
  > "$output/appium.log" 2>&1 &
appium_pid=$!

for attempt in {1..30}; do
  if curl --silent --fail http://127.0.0.1:4723/status > /dev/null; then
    break
  fi
  sleep 1
done
curl --silent --fail http://127.0.0.1:4723/status > /dev/null
echo "Appium is ready; starting screen recording right before test execution"

xcrun simctl io "$SIMULATOR_UDID" recordVideo --codec h264 "$RUNNER_TEMP/iphone-safari-original.mp4" \
  > "$output/record.log" 2>&1 &
record_pid=$!
sleep 1

export BUNDLE_GEMFILE="$PWD/android-appium/Gemfile"
export SMOKE_BROWSER="safari"
export SCREENSHOT_PATH="$output/final.png"
status=0
bundle exec ruby android-appium/mobile_smoke.rb 2>&1 | tee "$output/test.log" || status=$?

if [[ ! -s "$output/final.png" ]]; then
  xcrun simctl io "$SIMULATOR_UDID" screenshot "$output/final.png" || true
fi

# Stop recording cleanly before exiting so the MP4 moov atom is finalized
if [[ -n "${record_pid:-}" ]]; then
  kill -INT "$record_pid" 2>/dev/null || true
  wait "$record_pid" 2>/dev/null || true
  record_pid=""
fi

if [[ "$status" -ne 0 ]]; then
  tail -80 "$output/appium.log"
  exit "$status"
fi
