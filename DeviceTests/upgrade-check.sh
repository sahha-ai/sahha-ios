#!/usr/bin/env bash
# The upgrade check (MANUAL_CHECKLIST.md, item 3) on a connected iPhone, with nobody at the
# phone: put this checkout's SDK over an older release and see that the session, the
# enabled sensors and the sync state carry over.
#
#   DeviceTests/upgrade-check.sh <old-tag> [udid]      for example: upgrade-check.sh 1.4.0
#
# It builds Wake Check twice from this checkout's DeviceTests/WakeCheck: against the SDK at
# <old-tag>, extracted with git archive into DeviceTests/build/upgrade-check/, and against
# this checkout. Then, on the phone:
#   1. the old build goes over the installed Wake Check and is launched once, told to wipe
#      the app's storage to a fresh install's, sign in, and enable steps and heart rate;
#   2. the script waits for its first sync and its uploads to finish;
#   3. this checkout's build goes over it and is launched with no credentials at all, so
#      if it is signed in, the session is the one the old build left;
#   4. the timeline comes back to DeviceTests/results/ and is judged: PASS or FAIL.
#
# Before the first run on a phone: DeviceTests/wake-check.sh install, then allow steps and
# heart rate on the Health sheet. The permission lasts while the app stays installed, and
# this script never removes the app. Keep the phone unlocked during a run.
#
# Settings come from DeviceTests/.env.local, as for wake-check.sh (production is refused).
# Each run signs the profile sahha-ios-wake-check in afresh and sends it the phone's last
# 30 days of steps and heart rate again, as any first sync does.
# UPGRADE_CHECK_TIMEOUT: seconds to wait for each build to finish its work (default 300).
# UPGRADE_CHECK_BUILD_ONLY=1: stop once both apps are built, leaving the phone alone. Use
# it after changing DeviceTests/WakeCheck, which has to compile against the old tags too.
# It needs a phone to build for, but no credentials.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
bundle_id="ai.sahha.sdk.wakecheck"
timeout="${UPGRADE_CHECK_TIMEOUT:-300}"
build_only="${UPGRADE_CHECK_BUILD_ONLY:-}"

usage() { sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; }

tag="${1:-}"
udid="${2:-}"
[[ -n "$tag" && "$tag" != -* ]] || { usage >&2; exit 2; }
git -C "$repo" rev-parse --verify --quiet "refs/tags/$tag^{commit}" >/dev/null || {
  echo "This repository has no tag \"$tag\". Fetch tags with git fetch --tags, or list them with git tag --list." >&2
  exit 2
}

if [[ -f "$here/.env.local" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$here/.env.local"
  set +a
fi
environment="${TEST_RUNNER_SAHHA_ENVIRONMENT:-sandbox}"
if [[ "$build_only" != "1" ]]; then
  [[ "$environment" != "production" ]] || { echo "Refusing to run against production." >&2; exit 1; }
  : "${TEST_RUNNER_SAHHA_APP_ID:?Set TEST_RUNNER_SAHHA_APP_ID in DeviceTests/.env.local}"
  : "${TEST_RUNNER_SAHHA_APP_SECRET:?Set TEST_RUNNER_SAHHA_APP_SECRET in DeviceTests/.env.local}"
fi

# The run wipes an app's storage, so it never guesses which phone: a UDID, or the one
# iPhone attached by cable. A phone that is only paired, or on the network, isn't chosen.
if [[ -z "$udid" ]]; then
  json="$(mktemp)"
  xcrun devicectl list devices --json-output "$json" >/dev/null
  found="$(python3 -c '
import json, sys
phones = []
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    hw, conn = d.get("hardwareProperties", {}), d.get("connectionProperties", {})
    if hw.get("reality") != "physical" or hw.get("platform") != "iOS":
        continue
    # An attached phone with no tunnel open yet reports "disconnected"; devicectl opens
    # one when asked. "unavailable" is a phone that is out of reach.
    attached = conn.get("transportType") == "wired" and conn.get("tunnelState") in ("connected", "disconnected")
    phones.append((attached, hw.get("udid", "?"), hw.get("marketingName", "iPhone")))
attached = [p for p in phones if p[0]]
if len(attached) == 1:
    print(attached[0][1])
else:
    print("More than one iPhone is attached." if attached else "No iPhone is attached by cable.", file=sys.stderr)
    for _, udid, name in phones:
        print(f"  {udid}  {name}", file=sys.stderr)
' "$json")" || true
  rm -f "$json"
  [[ -n "$found" ]] || { echo "Give the phone to use: DeviceTests/upgrade-check.sh $tag <udid>" >&2; exit 1; }
  udid="$found"
fi
echo "Device: $udid"

require_unlocked() {
  local json
  json="$(mktemp)"
  # Only a clear "locked" stops the run; a state that can't be read doesn't.
  if xcrun devicectl device info lockState --device "$udid" --json-output "$json" >/dev/null 2>&1 \
    && python3 -c 'import json, sys; sys.exit(0 if json.load(open(sys.argv[1]))["result"].get("passcodeRequired") else 1)' "$json" 2>/dev/null; then
    rm -f "$json"
    echo "The phone is locked. Unlock it, keep it unlocked, and run this again." >&2
    exit 1
  fi
  rm -f "$json"
}
[[ "$build_only" == "1" ]] || require_unlocked

# --- Build both apps before touching the phone ---------------------------------------

work="$here/build/upgrade-check/$tag"
sdk="$work/sdk"
echo "Building Wake Check against the SDK at tag ${tag}…"
rm -rf "$sdk"
mkdir -p "$sdk"
git -C "$repo" archive "refs/tags/$tag" | tar -x -C "$sdk"
# The tag's own DeviceTests, if it has one, is replaced by this checkout's Wake Check and
# manifest: the same app on both sides of the upgrade, with only the SDK differing.
rm -rf "$sdk/DeviceTests"
mkdir "$sdk/DeviceTests"
cp -R "$here/WakeCheck" "$sdk/DeviceTests/WakeCheck"
cp "$here/Project.swift" "$sdk/DeviceTests/Project.swift"
# Makes the extracted tag a Tuist root of its own. Without this Tuist takes the checkout
# around the folder as the root, and with no checkout around it, it finds none.
printf 'import ProjectDescription\n\nlet tuist = Tuist()\n' > "$sdk/Tuist.swift"

TUIST_WAKE_CHECK_ONLY=1 TUIST_WAKE_CHECK_BUILD="sdk tag $tag" \
  tuist generate --no-open --path "$sdk/DeviceTests" >/dev/null
xcodebuild build \
  -workspace "$sdk/DeviceTests/SahhaDeviceTests.xcworkspace" \
  -scheme SahhaWakeCheck \
  -configuration Debug \
  -destination "id=$udid" \
  -derivedDataPath "$work/derived" \
  -allowProvisioningUpdates \
  -quiet >"$work/build.log" 2>&1 || {
    # Kept out of the way otherwise: it is mostly the old release's compiler warnings.
    tail -n 40 "$work/build.log" >&2
    echo "Wake Check didn't build against tag $tag. Full log: $work/build.log" >&2
    exit 1
  }
old_app="$work/derived/Build/Products/Debug-iphoneos/SahhaWakeCheck.app"

echo "Building Wake Check against this checkout…"
"$here/wake-check.sh" build "$udid" >/dev/null
new_app="$here/build/Build/Products/Debug-iphoneos/SahhaWakeCheck.app"

# Each build's name as the app itself will record it, read from what was built.
build_name() { /usr/libexec/PlistBuddy -c "Print :SahhaWakeCheckBuild" "$1/Info.plist"; }
old_name="$(build_name "$old_app")"
new_name="$(build_name "$new_app")"
[[ "$old_name" == "sdk tag $tag" && "$new_name" != "$old_name" ]] \
  || { echo "The builds are named \"$old_name\" and \"$new_name\", which can't be told apart in the timeline." >&2; exit 1; }

if [[ "$build_only" == "1" ]]; then
  echo "Built \"$old_name\": $old_app"
  echo "Built \"$new_name\": $new_app"
  exit 0
fi

# --- On the phone ---------------------------------------------------------------------

results="$here/results/upgrade-check-$tag-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$results"
log="$results/wake-check.log"

copy_timeline() {
  rm -f "$log"
  # A single file's destination is the file itself, not a folder.
  xcrun devicectl device copy from --device "$udid" \
    --domain-type appDataContainer --domain-identifier "$bundle_id" \
    --source Documents/wake-check.log --destination "$log" >/dev/null 2>&1 && [[ -f "$log" ]]
}

timeline() { python3 "$here/upgrade-check-timeline.py" "$1" "$log" --old "$old_name" --new "$new_name" --skip "$skip"; }

# Copies the timeline every few seconds until it shows the stage is done, twice in a row
# so that work started in between isn't cut off. Returns 1 if it can't be, or isn't in time.
wait_for() {
  local stage="$1" deadline=$((SECONDS + timeout)) done_count=0 state="" shown="" code
  while :; do
    sleep 5
    if copy_timeline; then
      if state="$(timeline "$stage")"; then code=0; else code=$?; fi
    else
      state="the timeline can't be copied from the phone (is it unlocked?)"
      code=1
    fi
    [[ "$state" == "$shown" ]] || { echo "  $state"; shown="$state"; }
    case "$code" in
      0) done_count=$((done_count + 1)); [[ "$done_count" -lt 2 ]] || return 0 ;;
      1) done_count=0 ;;
      *) return 1 ;;
    esac
    if (( SECONDS >= deadline )); then
      echo "  gave up after ${timeout}s" >&2
      return 1
    fi
  done
}

# The lines already in the timeline belong to earlier runs.
skip=0
if copy_timeline; then
  skip="$(wc -l < "$log" | tr -d ' ')"
else
  echo "No timeline could be read from the phone, so Wake Check may not be installed there."
  echo "If the phone shows the Health sheet during this run, allow steps and heart rate."
fi

on_phone="what was there before"
leave_note() {
  if [[ "$on_phone" == "old" ]]; then
    echo "Wake Check on the phone is now the $tag build. Put this checkout's back with: DeviceTests/wake-check.sh install $udid" >&2
  fi
}
trap leave_note EXIT

require_unlocked
echo "Installing the $tag build over Wake Check and launching it with a wiped store…"
xcrun devicectl device install app --device "$udid" "$old_app" >/dev/null
on_phone="old"
# devicectl passes DEVICECTL_CHILD_* variables to the app without the prefix. This is the
# old build's only launch by this script: a second one with the wipe switch would throw
# away the state the upgrade is meant to carry over.
DEVICECTL_CHILD_SAHHA_ENVIRONMENT="$environment" \
DEVICECTL_CHILD_SAHHA_APP_ID="$TEST_RUNNER_SAHHA_APP_ID" \
DEVICECTL_CHILD_SAHHA_APP_SECRET="$TEST_RUNNER_SAHHA_APP_SECRET" \
DEVICECTL_CHILD_SAHHA_WAKECHECK_WIPE=1 \
DEVICECTL_CHILD_SAHHA_WAKECHECK_AUTO_ENABLE=1 \
  xcrun devicectl device process launch --device "$udid" --terminate-existing "$bundle_id" >/dev/null

wait_for old || {
  echo "The $tag build didn't reach a synced state, so the upgrade wasn't tried. Timeline: $log" >&2
  exit 1
}

echo "Installing this checkout's build over it and launching it with no credentials…"
xcrun devicectl device install app --device "$udid" "$new_app" >/dev/null
on_phone="new"
# An empty environment, so that nothing set above or in the caller's shell reaches the
# app: no credentials and no switches.
env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin" HOME="$HOME" \
  xcrun devicectl device process launch --device "$udid" --terminate-existing "$bundle_id" >/dev/null

# Timed out or not, the verdict says what the timeline shows.
wait_for new || true

echo
copy_timeline || { echo "The timeline can't be copied from the phone. Is it unlocked?" >&2; exit 1; }
status=0
timeline verdict || status=$?
echo "Timeline: $log"
exit "$status"
