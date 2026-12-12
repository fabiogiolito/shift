#!/bin/zsh
# Takes the App Store screenshots of the iPhone app from its demo (iOS/Demo.json), in dark and light, on its own
# iPhone 17 Pro Max (6.9", 1320 × 2868) and iPad Pro 13" (2064 × 2752) simulators, made on first use.
# Usage: scripts/ios-screenshots.sh <output folder>. Needs a Debug simulator build from scripts/build.sh --ios.
set -euo pipefail
OUT=${1:?output folder}
APP=$PWD/build/Build/Products/Debug-iphonesimulator/ShiftMobile.app
[[ -d $APP ]] || { echo "No simulator build at $APP: run scripts/build.sh --ios first." >&2; exit 1 }
BUNDLE=$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" $APP/Info.plist)
store=$(plutil -extract projects.0.id raw iOS/Demo.json)
schedule=$(plutil -extract schedules.0.id raw iOS/Demo.json)
# What each shot opens (SHIFT_OPEN, read in Debug builds): projects, a project's tasks, a question, ready to test, working, a schedule.
shots=(01-tasks:project=$store 02-needs-input:project=$store,task=107 03-ready-to-test:project=$store,task=101
       04-working:project=$store,task=103 05-schedule:project=$store,schedule=$schedule 06-projects:)
mkdir -p $OUT

for device in "iPhone 17 Pro Max" "iPad Pro 13-inch (M5)"; do
  name="Shift Screenshots $device"
  udid=$(xcrun simctl list devices available | grep -F "$name (" | grep -oE '[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}' | head -1 || true)
  [[ -n $udid ]] || udid=$(xcrun simctl create "$name" "$device")
  xcrun simctl bootstatus $udid -b >/dev/null
  xcrun simctl install $udid $APP
  xcrun simctl status_bar $udid override --time 9:41 --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3
  for theme in dark light; do
    xcrun simctl ui $udid appearance $theme
    for shot in $shots; do
      SIMCTL_CHILD_SHIFT_DEMO=1 SIMCTL_CHILD_SHIFT_OPEN=${shot#*:} xcrun simctl launch --terminate-running-process $udid $BUNDLE >/dev/null
      sleep 6
      xcrun simctl io $udid screenshot --type=png "$OUT/${device%% *}-$theme-${shot%%:*}.png" 2>/dev/null
    done
  done
  xcrun simctl terminate $udid $BUNDLE || true
  xcrun simctl shutdown $udid
done
ls $OUT
