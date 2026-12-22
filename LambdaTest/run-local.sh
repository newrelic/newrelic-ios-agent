#!/usr/bin/env bash
# Runs a LambdaTest suite on a local simulator with the same driver LambdaTest's virtual devices use, so a
# change can be checked before it is pushed and the scheduled workflow picks it up.
#
#   LambdaTest/run-local.sh nrtestapp|expensestracker|homesearch [--spec LambdaTest/tests/<file>.test.js ...]
#
# What it matches: Appium 2.16.2 with appium-xcuitest-driver 8.3.3 (the newest LambdaTest offers on virtual
# devices) on an iOS 26.0 iPhone simulator, and the app built the way uploadApp-*.yml builds it.
# What it can't match: LambdaTest runs every spec file in parallel on its own hosts, where per-command
# latency is higher, so a spec that is close to its timeout here will be over it there.
#
# Environment:
#   LT_LOCAL_UDID   simulator to use (default: the first iOS 26.0 iPhone 17 / 17 Pro)
#   LT_LOCAL_BUILD  where the app is built (default: /tmp/lt-local-build)
#   LT_SKIP_BUILD=1 reuse the last build
#   APPIUM_HOME     where Appium and the driver are installed (default: ~/.appium-lt, outside the repo, so
#                   installing the driver does not rewrite package.json)
set -euo pipefail

app="${1:-}"
shift || true
repo="$(cd "$(dirname "$0")/.." && pwd)"
build_root="${LT_LOCAL_BUILD:-/tmp/lt-local-build}"
export APPIUM_HOME="${APPIUM_HOME:-$HOME/.appium-lt}"

case "$app" in
  nrtestapp)
    build=(-workspace Agent.xcworkspace -scheme NRTestApp)
    product="NRTestApp.app"; config="LambdaTest/wdio-config-ios.js"; env_prefix="NT" ;;
  expensestracker)
    build=(-project "Test Harness/ExpensesTracker/ExpensesTracker.xcodeproj" -scheme ExpensesTracker)
    product="ExpensesTracker.app"; config="LambdaTest/wdio-config-expensestracker.js"; env_prefix="ET" ;;
  homesearch)
    build=(-project "Test Harness/HomeSearch/HomeSearch.xcodeproj" -scheme HomeSearch)
    product="HomeSearch.app"; config="LambdaTest/wdio-config-homesearch.js"; env_prefix="HS" ;;
  *)
    echo "usage: $0 nrtestapp|expensestracker|homesearch [wdio args, e.g. --spec <file>]" >&2
    exit 2 ;;
esac

cd "$repo"

if [[ ! -d "$APPIUM_HOME/node_modules/appium-xcuitest-driver" ]]; then
  echo "Installing appium-xcuitest-driver 8.3.3 into $APPIUM_HOME"
  mkdir -p "$APPIUM_HOME"
  (cd "$APPIUM_HOME" && npx -y appium@2.16.2 driver install xcuitest@8.3.3)
fi

app_path="$build_root/$app/Build/Products/Release-iphonesimulator/$product"
if [[ "${LT_SKIP_BUILD:-}" != "1" || ! -d "$app_path" ]]; then
  echo "Building $product (log: $build_root/$app.log)"
  mkdir -p "$build_root"
  xcodebuild build "${build[@]}" -configuration Release -sdk iphonesimulator \
    -derivedDataPath "$build_root/$app" > "$build_root/$app.log" 2>&1 \
    || { tail -30 "$build_root/$app.log"; exit 1; }
fi

udid="${LT_LOCAL_UDID:-}"
if [[ -z "$udid" ]]; then
  udid="$(xcrun simctl list devices "iOS 26.0" | grep -E "iPhone 17( Pro)? \(" | head -1 | grep -oE "[0-9A-F-]{36}" || true)"
fi
if [[ -z "$udid" ]]; then
  echo "No iOS 26.0 iPhone 17 simulator found; install the iOS 26.0 runtime or set LT_LOCAL_UDID." >&2
  exit 1
fi

port="${APPIUM_PORT:-4723}"
started_appium=""
if ! curl -s "http://127.0.0.1:$port/status" > /dev/null; then
  echo "Starting Appium 2.16.2 on 127.0.0.1:$port (log: $build_root/appium.log)"
  (cd "$APPIUM_HOME" && npx -y appium@2.16.2 --address 127.0.0.1 --port "$port" > "$build_root/appium.log" 2>&1) &
  started_appium=$!
  trap '[[ -n "$started_appium" ]] && kill "$started_appium" 2> /dev/null || true' EXIT
  for _ in $(seq 1 60); do
    curl -s "http://127.0.0.1:$port/status" > /dev/null && break
    sleep 1
  done
fi

echo "Running $config on $udid"
env "${env_prefix}_LOCAL_APP=$app_path" "${env_prefix}_LOCAL_UDID=$udid" APPIUM_PORT="$port" \
  ./node_modules/.bin/wdio "$config" "$@"
