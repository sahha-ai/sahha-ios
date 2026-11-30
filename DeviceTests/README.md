# Device regression tests

Tests that only a real iPhone can answer: real HealthKit with a large history, the
device keychain, and the live API on a phone's network. The simulator suite in
`Tests/SahhaTests` stays the fast, everyday check; this one runs before a release, or
when a change touches HealthKit queries, the keychain or token refresh.

## Run it

```bash
DeviceTests/run.sh
```

That generates the Xcode project with Tuist, builds, signs, installs and runs every suite
on the iPhone attached by cable, then copies each test's measurements into
`DeviceTests/results/<timestamp>/`. Pass a UDID and a suite name to narrow it:
`DeviceTests/run.sh <udid> FirstSyncDeviceTests`.

Without a UDID, `run.sh` and `wake-check.sh` use the one iPhone attached by cable. With
two attached they stop and list them, and a phone that is only paired over the network is
never picked: give its UDID.

Needs: Tuist (`brew install tuist`), Xcode signed in to an account in the Sahha team, and
a phone with Developer Mode on, unlocked and trusted. The first signed build registers
the `ai.sahha.sdk.devicetests` app id with HealthKit.

**First run only:** the Health permission sheet appears on the phone. Tap
**Turn On All**, then **Allow**. The answer sticks for this app on that phone.

The live-API suites run only with app credentials. Put them in `DeviceTests/.env.local`,
which `run.sh` loads and git ignores, so they stay out of your shell history:

```bash
TEST_RUNNER_SAHHA_ENVIRONMENT=development   # or sandbox (the default); production is refused
TEST_RUNNER_SAHHA_APP_ID=…
TEST_RUNNER_SAHHA_APP_SECRET=…
```

Every setting is listed at the top of `run.sh`.

## What it covers

| Suite | Checks | Why a device |
|---|---|---|
| `FirstSyncDeviceTests` | A first sync pages through the 30-day window under a large step history without a page timing out (and under half the budget); records page times, and the first page without a date predicate for comparison | The first page scans every older sample, so its cost depends on the phone and the history. 1.4.0 field report; PR #108 |
| `KeychainSessionDeviceTests` | The session survives a fresh store, is readable by `isAuthenticated`, is stored as readable after first unlock, and clears | The simulator keychain has no data protection |
| `DataCollectionDeviceTests` | Collection end to end through the real coordinator: first sync of six sensors (sleep stages included), incremental sync, observer delivery with background delivery enabled, a burst of saves, deletions longer than a page, and every sensor queried at once. Needs two Health sheets answered on the first run | Real HealthKit on the OS under test |
| `LiveUploadDeviceTests` | What a first sync and an observed save collect is accepted by the live API through the SDK's real uploader (only with credentials) | The live API from the phone's network |
| `TokenRefreshDeviceTests` | A real refresh through the SDK's AuthManager, the new token authorising a request, a chained refresh, and a 400 keeping the session | The live API from the phone's network, not mocks |
| `SeedCleanupDeviceTests` | Deletes every sample this app wrote and confirms none remain. Runs only with `TEST_RUNNER_SAHHA_CLEANUP=1` | Recovery after a stopped run |
| `PermissionSheetDeviceTests` | Two permission requests back to back (weight, then height): the second shows its sheet and completes instead of timing out. Runs only with `TEST_RUNNER_SAHHA_PERMISSION_SHEETS=1`; you answer both sheets | HealthKit's real sheet. On iOS 27 a request made while the previous sheet dismissed was never shown |

The permission-sheet test works once per install, because each type is only ever asked
for once. Delete the host app to run it again. It also runs on a simulator, where the
host app is reset with `simctl`:

```bash
xcrun simctl uninstall <simulator id> ai.sahha.sdk.devicetests
TEST_RUNNER_SAHHA_PERMISSION_SHEETS=1 xcodebuild test \
  -workspace DeviceTests/SahhaDeviceTests.xcworkspace -scheme SahhaDeviceTests \
  -destination 'id=<simulator id>' -only-testing:SahhaDeviceTests/PermissionSheetDeviceTests
```

## History size and run time

The default seed is one year at one sample every five minutes (105,120 samples): about
15 seconds to seed and a minute to delete on an iPhone 14. Heavier histories are set with
`TEST_RUNNER_SAHHA_SEED_DAYS` and `TEST_RUNNER_SAHHA_SEED_PER_DAY`. Five years at Apple
Watch density (1825 days × 960 = 1.75M samples) takes about 5 minutes to seed and
12 minutes to delete, so set it only on purpose.

Deletes always go a month at a time. A single HealthKit delete of 1.75M samples ran for
over two hours without finishing, blocked every other HealthKit request from the app,
and was only undone by restarting the phone, which rolled it back.

To measure a **cold** first page, which the simulator found up to 70 times slower than a
warm one, keep a seed and measure it after a reboot:

```bash
TEST_RUNNER_SAHHA_KEEP_SEEDED=1 DeviceTests/run.sh <udid> FirstSyncDeviceTests
# restart the phone and unlock it, then:
TEST_RUNNER_SAHHA_REUSE_SEEDED=1 DeviceTests/run.sh <udid> FirstSyncDeviceTests
```

The second run measures the samples already on the phone, without reseeding, and deletes
them at the end.

## Your phone's own data

The first-sync suite writes step samples dated a day before the 30-day window and
deletes them when it finishes, a month at a time. The SDK ignores samples that old, so
other Sahha apps on the phone don't upload them. Counts and deletes only ever match
samples this app wrote; nothing from another source is touched. If a run stops before
its clean-up, the next first-sync run deletes the leftovers first, or run the clean-up on
its own:

```bash
TEST_RUNNER_SAHHA_CLEANUP=1 DeviceTests/run.sh <udid> SeedCleanupDeviceTests
```

## What XCTest can't drive

XCTest can't lock the phone, suspend the app, wait for iOS to deliver background updates,
or install an older SDK release. Those checks are in [MANUAL_CHECKLIST.md](MANUAL_CHECKLIST.md).

They use **Wake Check**, a second app in this project (`ai.sahha.sdk.wakecheck`) that
integrates the SDK as a customer's app does and logs a timeline of launches, HealthKit
deliveries and uploads:

```bash
DeviceTests/wake-check.sh install   # build, install, sign in with the .env.local credentials
DeviceTests/wake-check.sh log       # copy the timeline back and sum up what happened
```

It's separate from the test host on purpose: its own keychain, Health permissions and
profile (`sahha-ios-wake-check`), so the suites and the manual checks don't disturb each
other.

Every launch records the SDK the build links (`[WakeCheck] build: …`), whether the launch
left the app signed in (`session: signed in true`) and what `getSensorStatus` returned
(`sensor status (launch): enabled`).

### Upgrade from an older release

The background checks need a person. The upgrade check doesn't, once Wake Check is on the
phone with Health access to steps and heart rate allowed:

```bash
DeviceTests/upgrade-check.sh 1.4.0   # then again for each release customers are still on
```

A UDID can follow the tag. Without one the script uses the iPhone attached by cable, and
stops if there are none or several: it wipes an app's storage, so it never guesses.

The script:

1. Builds Wake Check twice from this checkout's `WakeCheck/` sources: against the SDK at
   the tag, extracted with `git archive` into `DeviceTests/build/upgrade-check/`, and
   against this checkout. The app is the same on both sides; only the SDK differs.
2. Installs the old build over the Wake Check on the phone and launches it once, with the
   credentials and two switches: wipe the app's storage to a fresh install's, and enable
   steps and heart rate without the button.
3. Waits until the timeline shows its first sync and its uploads are done.
4. Installs this checkout's build over it and launches it with an empty environment, so
   no credentials can reach it.
5. Copies the timeline to `DeviceTests/results/upgrade-check-<tag>-<time>/` and prints
   PASS or FAIL:

| Check | It fails when |
|---|---|
| Signed in at launch, with no new sign-in | the session didn't survive the upgrade |
| Sensor status enabled, no error | the stored sensors were lost or can't be read (the 1.3.9 sensor-store poisoning) |
| No initial sync again | a sensor that had an anchor started over from 30 days back |
| Every chunk uploaded once | a chunk was queued twice, sent twice, or not sent |
| No `[Sahha Error]` | the new build logged an SDK error |

A run takes a few minutes, mostly building. The phone has to stay unlocked, and a run
that stops half way leaves the old build on the phone (the script says so, and how to put
this checkout's back). Each run signs the Wake Check profile in afresh and sends it the
phone's last 30 days of steps and heart rate again.

What it doesn't cover:

- **Sensors other than steps and heart rate.** Enabling a type the app hasn't asked for
  before brings up the Health sheet, which needs a tap. Steps and heart rate are stored
  under the same names in 1.3.7, 1.4.0 and this checkout, so the sensors that 1.3.9
  renamed aren't exercised.
- **A retry queue that isn't empty at the upgrade.** The script waits for the old build to
  send everything first, so the new build never has to read the old one's queued files.
- **Background delivery after the upgrade.** That is checklist item 1.

The switches are environment variables of a launch (devicectl passes `DEVICECTL_CHILD_X`
to the app as `X`), and the timeline records each one's effect:

| Variable | Effect |
|---|---|
| `SAHHA_WAKECHECK_WIPE=1` | Before any SDK call: removes the app's user defaults, every keychain item it can see, and everything under `Library/Application Support`, `Library/Caches`, `tmp` and `Documents` except the timeline. Health permission is iOS's to keep, and stays |
| `SAHHA_WAKECHECK_AUTO_ENABLE=1` | Once signed in: calls `enableSensors` for steps and heart rate. No tap is needed when Health access is already allowed |

`UPGRADE_CHECK_BUILD_ONLY=1 DeviceTests/upgrade-check.sh <tag>` stops after the two builds
and leaves the phone's app alone. Run it after changing `WakeCheck/`, which has to compile
against the old tags too (so far 1.3.7 and 1.4.0): it may only use SDK API those releases
have.
