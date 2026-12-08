#!/usr/bin/env bash
# The emulator half of .github/workflows/android-e2e.yaml. Serves build 2 of
# the example under Supabase Storage's public paths, installs build 1 (built
# from example/integration_test/update_test.dart) and starts it, then checks
# from outside what Android did: a silent update ends the test's process.
#
#   tool/android_e2e.sh <build 1 apk> <build 2 apk> update|reopen|confirmation
#
# update:       Android 12+ replaces the app without asking: versionCode
#               becomes 2 and the "tap to open" notification is posted.
# reopen:       the same, with "Display over other apps" allowed: build 2
#               opens by itself (and cancels the notification, so it is a
#               leg of its own).
# confirmation: below Android 12 the system installer's screen opens instead,
#               for an app sent to the background only once it is back.
#               Left unanswered, its session is dropped by the next run's
#               install instead of keeping a second copy of the APK.
set -euo pipefail

if [[ $# != 3 || ! $3 =~ ^(update|reopen|confirmation)$ ]]; then
  echo "usage: tool/android_e2e.sh <build 1 apk> <build 2 apk> update|reopen|confirmation" >&2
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
app_on_top() { has "ResumedActivity.*$app" "$(adb shell dumpsys activity activities)"; }
installer_on_top() { has 'ResumedActivity.*packageinstaller' "$(adb shell dumpsys activity activities)"; }
manifest_read() { has latest.json "$(cat "$root/requests.log")"; }
# The app's active installer sessions, one "<id> committed|open" per line.
sessions() {
  adb shell dumpsys package installs | awk -v app="$app" '
    /install sessions:/ { active = /Active/; next }
    active && /Session [0-9]+:/ { id = $2 + 0 }
    active && index($0, app) { mine[id] = 1 }
    active && /mCommitted=true|mSealed=true/ { committed[id] = 1 }
    END { for (s in mine) print s, ((s in committed) ? "committed" : "open") }'
}
committed() { has committed "$(sessions)"; }
# Only one session, committed, and not the first run's.
second_alone() { [[ $(sessions) =~ ^([0-9]+)\ committed$ && ${BASH_REMATCH[1]} != "$first" ]]; }

# Retries the command every $poll seconds (2 by default) for up to $1 seconds.
wait_for() {
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    ((SECONDS < deadline)) || return 1
    sleep "${poll:-2}"
  done
}

adb install "$build1"
# "Install unknown apps": only the user, or adb, can allow it.
adb shell appops set "$app" REQUEST_INSTALL_PACKAGES allow || true # no such op on Android 7
if [[ $expect != confirmation ]]; then
  adb shell pm grant "$app" android.permission.POST_NOTIFICATIONS
fi
if [[ $expect == reopen ]]; then
  # "Display over other apps": what lets Android 10+ reopen the app.
  adb shell appops set "$app" SYSTEM_ALERT_WINDOW allow
fi
adb shell input keyevent 82 # dismisses the lock screen, if any
adb logcat -c
adb shell am start -n "$app/.MainActivity"

if [[ $expect == update ]]; then
  wait_for 300 build_is_2 || fail "versionCode did not become 2: build 2 was not installed."
  echo "Build 2 is installed."
  # Without "Display over other apps" Android 10+ blocks the reopen: what
  # keeps the reopen leg's check honest, right after the update and once the
  # receiver has tried.
  if app_on_top; then fail "The app is on top right after its update, with no reopen allowed."; fi
  wait_for 60 notice_posted || fail "The \"tap to open\" notification was not posted."
  echo "The \"tap to open\" notification is posted."
  sleep 5
  if app_on_top; then fail "The app opened again without \"Display over other apps\"."; fi
  echo "The app stayed closed, as Android 10+ requires."
elif [[ $expect == reopen ]]; then
  wait_for 300 build_is_2 || fail "versionCode did not become 2: build 2 was not installed."
  echo "Build 2 is installed."
  # The update ended build 1's process, so a resumed activity is build 2's.
  wait_for 60 app_on_top || fail "The app did not open again after its update."
  echo "The app opened again by itself."
else
  # Sent home as soon as it checks, so the confirmation arrives in the
  # background, where Android 10+ blocks it without a word: the plugin keeps
  # it until the app is back instead of answering that it opened.
  poll=0.2 wait_for 120 manifest_read || fail "The app did not check for the update."
  adb shell input keyevent 3 # HOME
  wait_for 300 committed || fail "The app did not commit its installer session."
  sleep 5
  if installer_on_top; then fail "The confirmation opened over another app."; fi
  adb shell am start -n "$app/.MainActivity"
  wait_for 60 installer_on_top || fail "The system installer's confirmation did not open when the app came back."
  echo "The system installer's confirmation opened once the app was back."
  # Unanswered, then the app killed: its committed session stays behind,
  # holding a copy of the APK, until the next install drops it.
  adb shell am force-stop "$app"
  first=$(sessions)
  [[ $first =~ ^([0-9]+)\ committed$ ]] || fail "Expected one committed session, found: ${first:-none}."
  first=${BASH_REMATCH[1]}
  adb shell am start -n "$app/.MainActivity"
  wait_for 300 second_alone || fail "The second install did not replace session $first: $(sessions | tr '\n' ' ')"
  echo "The second install replaced session $first instead of adding one."
fi
