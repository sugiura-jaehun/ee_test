#!/usr/bin/env bash
set -euo pipefail

output="$RUNNER_TEMP/ios-webview-recording"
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
  if [[ -n "${wda_pid:-}" ]]; then
    kill "$wda_pid" 2>/dev/null || true
    wait "$wda_pid" 2>/dev/null || true
  fi
}
trap cleanup EXIT

echo "Building WebViewSmokeApp for iOS Simulator..."
app_build="$RUNNER_TEMP/webview-app-build"
if ! xcodebuild build -project webview-app/WebViewSmoke.xcodeproj -scheme WebViewSmokeApp \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$app_build" \
    CODE_SIGNING_ALLOWED=NO -quiet > "$output/app-build.log" 2>&1; then
  tail -60 "$output/app-build.log"
  exit 1
fi
app_bundle=$(find "$app_build/Build/Products" -name 'WebViewSmokeApp.app' -print -quit)
: "${app_bundle:?Built WebViewSmokeApp.app not found}"
echo "Built test app: $app_bundle"

echo "Booting simulator $SIMULATOR_UDID ($SIMULATOR_NAME / iOS $SIMULATOR_IOS_VERSION)"
xcrun simctl boot "$SIMULATOR_UDID" 2>/dev/null || true
xcrun simctl bootstatus "$SIMULATOR_UDID" -b

echo "Installing WebViewSmokeApp onto simulator..."
xcrun simctl install "$SIMULATOR_UDID" "$app_bundle"

wda_file=$(find "$APPIUM_HOME/node_modules" -path '*/WebDriverAgent.xcodeproj/project.pbxproj' -print -quit)
: "${wda_file:?WebDriverAgent Xcode project missing}"
wda_project=$(dirname "$wda_file")
wda_build="$RUNNER_TEMP/wda"

if [[ ! -d "$wda_build/Build/Products" ]] || ! find "$wda_build/Build/Products" -name 'WebDriverAgentRunner-Runner.app' -print -quit | grep -q .; then
  echo "Building WebDriverAgent..."
  if ! xcodebuild build-for-testing -project "$wda_project" -scheme WebDriverAgentRunner \
      -destination 'generic/platform=iOS Simulator' -derivedDataPath "$wda_build" \
      CODE_SIGNING_ALLOWED=NO -quiet > "$output/wda-build.log" 2>&1; then
    tail -60 "$output/wda-build.log"
    exit 1
  fi
  echo "WebDriverAgent build complete"
else
  echo "Using cached WebDriverAgent build"
fi

echo "Launching WebDriverAgent on port 8100..."
TEST_RUNNER_USE_PORT=8100 xcodebuild test-without-building \
  -project "$wda_project" -scheme WebDriverAgentRunner \
  -destination "platform=iOS Simulator,id=$SIMULATOR_UDID" \
  -derivedDataPath "$wda_build" -parallel-testing-enabled NO > "$output/wda.log" 2>&1 &
wda_pid=$!

deadline=$((SECONDS + 360))
until curl --silent --fail --max-time 3 http://127.0.0.1:8100/status > /dev/null; do
  if ! kill -0 "$wda_pid" 2>/dev/null || (( SECONDS >= deadline )); then
    echo "WebDriverAgent did not become ready"
    tail -60 "$output/wda.log"
    exit 1
  fi
  sleep 2
done
echo "WebDriverAgent is ready"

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

xcrun simctl io "$SIMULATOR_UDID" recordVideo --codec h264 "$RUNNER_TEMP/ios-webview-original.mp4" \
  > "$output/record.log" 2>&1 &
record_pid=$!
sleep 1

export BUNDLE_GEMFILE="$PWD/android-appium/Gemfile"
export SCREENSHOT_PATH="$output/final.png"
status=0
bundle exec ruby webview-app/webview_smoke.rb 2>&1 | tee "$output/test.log" || status=$?

if [[ ! -s "$output/final.png" ]]; then
  xcrun simctl io "$SIMULATOR_UDID" screenshot "$output/final.png" || true
fi

if [[ -n "${record_pid:-}" ]]; then
  kill -INT "$record_pid" 2>/dev/null || true
  wait "$record_pid" 2>/dev/null || true
  record_pid=""
fi

if [[ "$status" -ne 0 ]]; then
  tail -80 "$output/appium.log"
  tail -40 "$output/wda.log" || true
  exit "$status"
fi
