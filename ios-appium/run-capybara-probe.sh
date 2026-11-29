#!/usr/bin/env bash
set -euo pipefail

output="$RUNNER_TEMP/ios-appium-recording"
mkdir -p "$output"
driver_mode="${IOS_DRIVER_MODE:-safari-driver}"

cleanup() {
  if [[ -n "${record_pid:-}" ]]; then
    kill -INT "$record_pid" 2>/dev/null || true
    wait "$record_pid" 2>/dev/null || true
  fi
  if [[ -n "${appium_pid:-}" ]]; then
    kill "$appium_pid" 2>/dev/null || true
    wait "$appium_pid" 2>/dev/null || true
  fi
  if [[ -n "${wda_pid:-}" ]]; then
    kill "$wda_pid" 2>/dev/null || true
    wait "$wda_pid" 2>/dev/null || true
  fi
}
trap cleanup EXIT

echo "Booting simulator $SIMULATOR_UDID ($SIMULATOR_NAME / iOS $SIMULATOR_IOS_VERSION)"
xcrun simctl boot "$SIMULATOR_UDID" 2>/dev/null || true
xcrun simctl bootstatus "$SIMULATOR_UDID" -b

if [[ "$driver_mode" == "safari-driver" ]]; then
  sudo -n /usr/bin/safaridriver --enable
  # Attempt to suppress iOS 26 Safari TipKit / toolbar onboarding popovers via defaults
  xcrun simctl spawn "$SIMULATOR_UDID" defaults write -g com.apple.TipKit.HideAllTips -bool true || true
  xcrun simctl spawn "$SIMULATOR_UDID" defaults write com.apple.mobilesafari com.apple.TipKit.HideAllTips -bool true || true
  # Inspect Safari preference bundle keys for TabBar/Tip settings in case HideAllTips is not sufficient
  {
    echo "=== Safari defaults before launch ==="
    xcrun simctl spawn "$SIMULATOR_UDID" defaults read com.apple.mobilesafari 2>&1 || true
    echo "=== Safari Settings plist keys (Tab/Tip/Bar/Compact) ==="
    runtime_root=$(xcrun simctl list runtimes -j | python3 -c '
import json, os, sys
v = os.environ.get("SIMULATOR_IOS_VERSION", "")
for r in json.load(sys.stdin).get("runtimes", []):
    if r.get("version") == v and r.get("isAvailable", True):
        print(r.get("runtimeRoot", ""))
        break
')
    if [[ -n "$runtime_root" ]]; then
      find "$runtime_root/System/Library/PreferenceBundles" "$runtime_root/Applications/MobileSafari.app" \
        -name '*Safari*.plist' -o -name '*Tab*.plist' 2>/dev/null | head -n 20 | while read -r plist; do
        echo "--- $plist ---"
        plutil -p "$plist" 2>/dev/null | grep -iE 'key|tab|bar|compact|tip|layout|bottom' | head -n 40 || true
      done
    fi
  } > "$output/safari-prefs-probe.log" 2>&1 || true
  open -a "$(xcode-select -p)/Applications/Simulator.app" --args -CurrentDeviceUDID "$SIMULATOR_UDID"
  sleep 3
  osascript -e 'tell application "Simulator" to activate' 2>/dev/null || true
  xcrun simctl launch "$SIMULATOR_UDID" com.apple.mobilesafari >/dev/null 2>&1 || true
  sleep 2
elif [[ "$driver_mode" == "xcuitest" ]]; then
  wda_file=$(find "$APPIUM_HOME/node_modules" -path '*/WebDriverAgent.xcodeproj/project.pbxproj' -print -quit)
  : "${wda_file:?WebDriverAgent Xcode project missing}"
  wda_project=$(dirname "$wda_file")
  wda_build="$RUNNER_TEMP/wda"
  echo "Building WebDriverAgent..."
  if ! xcodebuild build-for-testing -project "$wda_project" -scheme WebDriverAgentRunner \
      -destination 'generic/platform=iOS Simulator' -derivedDataPath "$wda_build" \
      CODE_SIGNING_ALLOWED=NO -quiet > "$output/wda-build.log" 2>&1; then
    tail -60 "$output/wda-build.log"
    exit 1
  fi
  echo "WebDriverAgent build complete; launching WDA runner..."
  TEST_RUNNER_USE_PORT=8100 xcodebuild test-without-building \
    -project "$wda_project" -scheme WebDriverAgentRunner \
    -destination "platform=iOS Simulator,id=$SIMULATOR_UDID" \
    -derivedDataPath "$wda_build" -parallel-testing-enabled NO > "$output/wda.log" 2>&1 &
  wda_pid=$!

  deadline=$((SECONDS + 300))
  until curl --silent --fail --max-time 3 http://127.0.0.1:8100/status > /dev/null; do
    if ! kill -0 "$wda_pid" 2>/dev/null || (( SECONDS >= deadline )); then
      echo "WebDriverAgent did not become ready"
      tail -60 "$output/wda.log"
      exit 1
    fi
    sleep 2
  done
  echo "WebDriverAgent is ready"
fi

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
export SCREENSHOT_PATH="$output/final.png"
status=0
bundle exec ruby ios-appium/capybara_safari_smoke.rb 2>&1 | tee "$output/test.log" || status=$?

if [[ ! -s "$output/final.png" ]]; then
  xcrun simctl io "$SIMULATOR_UDID" screenshot "$output/final.png" || true
fi

if [[ "$driver_mode" == "safari-driver" ]]; then
  {
    echo "=== Safari defaults after test ==="
    xcrun simctl spawn "$SIMULATOR_UDID" defaults read com.apple.mobilesafari 2>&1 || true
  } >> "$output/safari-prefs-probe.log" 2>&1 || true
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
