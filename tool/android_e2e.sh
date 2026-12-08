#!/usr/bin/env bash
# The emulator half of .github/workflows/android-e2e.yaml. Serves build 2 of
# the example under Supabase Storage's public paths, installs build 1 (built
# from example/integration_test/update_test.dart) and starts it, then checks
# from outside what Android did: a silent update ends the test's process.
#
#   tool/android_e2e.sh <build 1 apk> <build 2 apk> update|confirmation
#
# update:       Android 12+ replaces the app without asking: versionCode
#               becomes 2 and the "tap to open" notification is posted.
# confirmation: below Android 12 the system installer's screen opens instead.
set -euo pipefail

if [[ $# != 3 || ! $3 =~ ^(update|confirmation)$ ]]; then
  echo "usage: tool/android_e2e.sh <build 1 apk> <build 2 apk> update|confirmation" >&2
  exit 2
fi
build1=$1 build2=$2 expect=$3
app=com.devfrs.supabase_app_distribution_example
# The test reads http://10.0.2.2:8080: this machine's loopback, as the
# emulator sees it.
port=8080
folder=storage/v1/object/public/downloads_app/$app
root=$(mktemp -d)

mkdir -p "$root/$folder/1.0.0/2"
cp "$build2" "$root/$folder/1.0.0/2/app-release.apk"
printf '{"semver": "1.0.0", "build": 2, "url": "http://10.0.2.2:%s/%s/1.0.0/2/app-release.apk", "sha256": "%s", "sizeBytes": %s}\n' \
  "$port" "$folder" "$(sha256sum "$build2" | cut -d' ' -f1)" "$(stat -c %s "$build2")" >"$root/$folder/latest.json"
python3 -m http.server "$port" --bind 127.0.0.1 --directory "$root" 2>"$root/requests.log" &
server=$!
trap 'kill "$server"' EXIT

fail() {
  echo "::error::$1"
  echo "--- requests to the fake Storage"
  cat "$root/requests.log"
  echo "--- logcat"
  adb logcat -d -s flutter SupabaseAppDistribution PackageInstaller ActivityTaskManager AndroidRuntime
  exit 1
}

# grep on captured output: with pipefail, grep -q quitting early can fail the
# pipe it reads from.
has() { grep -qE "$1" <<<"$2"; }
build_is_2() { has 'versionCode=2 ' "$(adb shell dumpsys package "$app")"; }
notice_posted() { has "NotificationRecord.*pkg=$app " "$(adb shell dumpsys notification --noredact)"; }
installer_on_top() { has 'ResumedActivity.*packageinstaller' "$(adb shell dumpsys activity activities)"; }

# Retries the command every 2 seconds for up to $1 seconds.
wait_for() {
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    ((SECONDS < deadline)) || return 1
    sleep 2
  done
}

adb install "$build1"
# "Install unknown apps": only the user, or adb, can allow it.
adb shell appops set "$app" REQUEST_INSTALL_PACKAGES allow
if [[ $expect == update ]]; then
  adb shell pm grant "$app" android.permission.POST_NOTIFICATIONS
fi
adb shell input keyevent 82 # dismisses the lock screen, if any
adb logcat -c
adb shell am start -n "$app/.MainActivity"

if [[ $expect == update ]]; then
  wait_for 300 build_is_2 || fail "versionCode did not become 2: build 2 was not installed."
  echo "Build 2 is installed."
  wait_for 60 notice_posted || fail "The \"tap to open\" notification was not posted."
  echo "The \"tap to open\" notification is posted."
else
  wait_for 300 installer_on_top || fail "The system installer's confirmation did not open."
  echo "The system installer's confirmation is open."
fi
