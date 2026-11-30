#!/usr/bin/env python3
"""Reads a Wake Check timeline for upgrade-check.sh.

    upgrade-check-timeline.py old|new|verdict <timeline> --old NAME --new NAME [--skip N]

    old      Has the old build finished its first sync and its uploads?
    new      Has the new build finished the work its launch started?
             Both print one line and exit 0 (yes), 1 (not yet) or 2 (it can't; the line
             says why).
    verdict  Prints the evidence and PASS or FAIL. Exits 0 on PASS, 1 on FAIL.

NAME is a build's name as its "[WakeCheck] build:" line gives it. The first N lines of the
timeline were there before the run, and are ignored.

The run it looks for: the first launch of the old build after those lines, and the launch
of the new build that replaced it. Each build's lines, up to the launch of a different
build or the end of the file, are one hop.
"""
import argparse
import re
import sys
from collections import Counter
from datetime import datetime

# The sensors Wake Check enables (WakeCheckSession.sensors).
SENSORS = ("heart_rate", "steps")
# The uploader sends one priority per chunk: steps as critical, other HealthKit data as
# high, and device logs such as app lifecycle events (a few at every launch) as normal.
HEALTH_PRIORITIES = {"critical", "high"}

LAUNCH = "[WakeCheck] launch (pid"
BUILD = "[WakeCheck] build: "
CONFIGURED = re.compile(r"\[WakeCheck\] configured for (\S+), signed in: (true|false)")
SESSION = re.compile(r"\[WakeCheck\] session: signed in (true|false)")
SIGN_IN_FAILED = re.compile(r"\[WakeCheck\] sign-in failed: (.*)")
AUTO_ENABLE = re.compile(r"\[WakeCheck\] auto-enable: enable sensors: (.*)")
SENSOR_STATUS = re.compile(r"\[WakeCheck\] sensor status \(([^)]+)\): (.*)")
# A launch that can't go on: no environment, a refused one, or a sign-out that failed.
STOPPED = re.compile(r"\[WakeCheck\] (no environment set.*|refusing environment.*|sign-out failed.*|auto-enable: skipped.*)")
INITIAL_SYNC = re.compile(r"Initial sync for (\w+)\.")
QUERY = re.compile(r"Background observer query completed for (\w+): (\w+), samples: (\d+), logs: (\d+)")
# 1.3.7 counts "logs" where later releases count "items".
STORED = re.compile(r"Stored batch with (\d+) (?:items|logs) \([^,]*, priority: (\w+), attempts: (\d+)\)")
UPLOADED = re.compile(r"Successfully uploaded chunk with (\d+) (?:items|logs) \(priority: (\w+)\)")
# The uploader found IDs it had already sent in a chunk: the chunk, or part of it, was
# queued a second time.
SENT_BEFORE = re.compile(r"All \d+ (?:items|logs) in chunk already sent, skipping|Filtered out \d+ already-sent")
UPLOAD_FAILED = re.compile(r"Upload failed|Failed to persist batch")
SDK_ERROR = "[Sahha Error]"


def read(path, skip):
    with open(path, encoding="utf-8", errors="replace") as file:
        lines = file.readlines()
    # Fewer lines than before the run: the app moved a full log aside at launch and
    # started a new one, so all of it is from this run.
    if len(lines) < skip:
        skip = 0
    events = []
    for line in lines[skip:]:
        try:
            events.append((datetime.strptime(line[:23], "%Y-%m-%d %H:%M:%S.%f"), line[24:].rstrip("\n")))
        except ValueError:
            pass
    return events


def launches(events):
    """Every launch as (index, build name). The app records its build right after a launch."""
    found = []
    for i, (_, message) in enumerate(events):
        if message.startswith(LAUNCH):
            name = next((m[len(BUILD):] for _, m in events[i + 1:i + 4] if m.startswith(BUILD)), None)
            found.append((i, name))
    return found


class Hop:
    """What one build logged."""

    def __init__(self, events):
        self.launched = events[0][0]
        messages = [message for _, message in events]

        def first(pattern):
            return next((m for m in map(pattern.search, messages) if m), None)

        configured = first(CONFIGURED)
        self.configured_signed_in = configured and configured.group(2) == "true"
        session = first(SESSION)
        self.signed_in = session and session.group(1) == "true"
        self.signed_in_now = any("[WakeCheck] signed in as " in m for m in messages)
        self.sign_in_failed = first(SIGN_IN_FAILED)
        self.switches = next((m for m in messages if "[WakeCheck] launch switches: " in m), None)
        self.wiped = any("[WakeCheck] wipe: done" in m for m in messages)
        self.stopped = first(STOPPED)
        self.auto_enable = first(AUTO_ENABLE)
        status = first(SENSOR_STATUS)
        self.sensor_status = status and status.group(2)

        self.initial_syncs = {m.group(1) for m in map(INITIAL_SYNC.search, messages) if m}
        # Per sensor, its queries in order: (status, samples, logs).
        self.queries = {}
        for m in filter(None, map(QUERY.search, messages)):
            self.queries.setdefault(m.group(1), []).append((m.group(2), int(m.group(3)), int(m.group(4))))

        # Chunks as (items, priority). A chunk is stored once when it is queued
        # (attempts: 0); a failed upload stores it again with its attempts so far.
        self.stored = Counter(
            (int(m.group(1)), m.group(2)) for m in map(STORED.search, messages) if m and m.group(3) == "0"
        )
        self.uploaded = Counter((int(m.group(1)), m.group(2)) for m in map(UPLOADED.search, messages) if m)
        self.sent_before = [m for m in messages if SENT_BEFORE.search(m)]
        self.upload_failures = [m for m in messages if UPLOAD_FAILED.search(m)]
        self.errors = [m for m in messages if SDK_ERROR in m]

    def finished(self, sensor):
        """Whether a query for the sensor ran to its end."""
        return any(status != "failed" for status, _, _ in self.queries.get(sensor, []))

    def samples(self, sensor):
        return sum(samples for status, samples, _ in self.queries.get(sensor, []) if status != "failed")

    def health_logs_collected(self):
        return sum(logs for runs in self.queries.values() for status, _, logs in runs if status != "failed")

    def health_items_uploaded(self):
        return sum(items * count for (items, priority), count in self.uploaded.items() if priority in HEALTH_PRIORITIES)

    def waiting_chunks(self):
        """Chunks stored and not uploaded: (items, priority) counts."""
        return self.stored - self.uploaded


def split(events, old_name, new_name):
    """The old build's hop and the new build's, or None for one that hasn't started."""
    found = launches(events)
    old = next((n for n, (_, name) in enumerate(found) if name == old_name), None)
    if old is None:
        return None, None
    # The next launch of any other build ends the old build's hop. Only the new build
    # may follow it.
    new = next((n for n in range(old + 1, len(found)) if found[n][1] != old_name), None)
    if new is None:
        return Hop(events[found[old][0]:]), None
    if found[new][1] != new_name:
        return Hop(events[found[old][0]:found[new][0]]), None
    after = next((found[n][0] for n in range(new + 1, len(found)) if found[n][1] != new_name), len(events))
    return Hop(events[found[old][0]:found[new][0]]), Hop(events[found[new][0]:after])


def plural(count, noun):
    return f"{count} {noun}" if count == 1 else f"{count} {noun}s"


def old_progress(old):
    if old is None:
        return 1, "waiting for the old build to launch"
    if old.stopped:
        return 2, f"the old build stopped: {old.stopped.group(1)}"
    if old.sign_in_failed:
        return 2, f"the old build couldn't sign in: {old.sign_in_failed.group(1)}"
    if old.signed_in is None:
        return 1, "waiting for the old build to sign in"
    if not old.wiped or not old.signed_in_now:
        return 2, "the old build didn't start from a wiped store and a new sign-in, so this isn't a clean upgrade"
    if old.auto_enable is None:
        return 1, ("waiting for steps and heart rate to be enabled "
                   "(if the phone shows the Health sheet, allow both)")
    if old.auto_enable.group(1) != "enabled":
        return 2, (f"the old build couldn't enable the sensors: {old.auto_enable.group(1)}. Allow steps and "
                   "heart rate for Wake Check in the Health app, then run this again")
    unfinished = [sensor for sensor in SENSORS if not old.finished(sensor)]
    if unfinished:
        return 1, f"waiting for the first sync of {' and '.join(unfinished)}"
    collected, uploaded = old.health_logs_collected(), old.health_items_uploaded()
    if uploaded < collected:
        return 1, f"waiting for uploads: {uploaded} of {collected} health logs sent"
    # A release that queued a chunk twice sends it once and skips the copy.
    waiting = sum(old.waiting_chunks().values()) - len(old.sent_before)
    if waiting > 0:
        return 1, f"waiting for {plural(waiting, 'queued chunk')} to upload"
    return 0, f"the old build has synced and uploaded ({collected} health logs)"


def new_progress(old, new):
    if new is None:
        return 1, "waiting for the new build to launch"
    if new.stopped:
        return 0, f"the new build stopped: {new.stopped.group(1)}"
    if new.sensor_status is None:
        return 1, "waiting for the new build to start the SDK"
    if not new.signed_in or new.sensor_status != "enabled":
        # Nothing more will happen; the verdict says what went wrong.
        return 0, "the new build has started"
    unfinished = [sensor for sensor in SENSORS if not new.finished(sensor)]
    if unfinished:
        return 1, f"waiting for the new build to query {' and '.join(unfinished)}"
    waiting = sum((new.stored + old.waiting_chunks() - new.uploaded).values())
    if waiting > 0:
        return 1, f"waiting for {plural(waiting, 'queued chunk')} to upload"
    return 0, "the new build has queried both sensors and uploaded what it queued"


def chunk_list(chunks):
    return ", ".join(f"{count} x {items} {priority}" for (items, priority), count in sorted(chunks.items()))


def verdict(old, new, old_name, new_name):
    print(f"Upgrade check: {old_name} -> {new_name}")
    print()
    if old is None:
        print("FAIL: the old build never launched.")
        return 1

    code, state = old_progress(old)
    print(f"Old build ({old_name}), launched {old.launched:%H:%M:%S}:")
    if code != 0:
        print(f"  {state}")
        print()
        print("FAIL: the old build never reached a synced state, so there was nothing to upgrade from.")
        return 1
    print("  storage wiped, signed in, steps and heart rate enabled")
    print("  first sync: " + ", ".join(f"{sensor} {plural(old.samples(sensor), 'sample')}" for sensor in SENSORS))
    print(f"  uploaded: {plural(sum(old.uploaded.values()), 'chunk')}, "
          f"{plural(sum(items * count for (items, _), count in old.uploaded.items()), 'item')}")
    if old.sent_before:
        print(f"  queued twice and skipped the second time: {plural(len(old.sent_before), 'chunk')} "
              "(the old release's behaviour, not judged)")
    if old.errors:
        print(f"  [Sahha Error] lines: {len(old.errors)} (the old release's, not judged)")
    print()

    if new is None:
        print("FAIL: the new build never launched.")
        return 1
    print(f"New build ({new_name}), launched {new.launched:%H:%M:%S} with no credentials:")
    results = []

    def judge(passed, text):
        results.append(passed)
        print(f"  {'PASS' if passed else 'FAIL'}  {text}")

    # 1. The session.
    if new.stopped:
        judge(False, f"signed in at launch: the build stopped ({new.stopped.group(1)})")
    elif new.switches or new.signed_in_now or new.sign_in_failed:
        judge(False, "signed in at launch: the launch signed in, or tried to, so it doesn't show the session "
                     "carried over")
    elif new.configured_signed_in and new.signed_in:
        judge(True, "signed in at launch, with no new sign-in")
    elif new.signed_in is None:
        judge(False, "signed in at launch: the build never reported its session")
    else:
        judge(False, "signed in at launch: the session did not carry over (signed in: false)")

    # 2. The sensors.
    if new.sensor_status == "enabled":
        judge(True, "sensor status: enabled, no error")
    else:
        judge(False, f"sensor status: {new.sensor_status or 'never reported'}")

    # 3. The anchors. A release keeps an anchor for a sensor only once a sync has
    # returned samples, so only those sensors can show one carried over.
    anchored = [sensor for sensor in SENSORS if old.samples(sensor) > 0]
    for sensor in SENSORS:
        if sensor not in anchored:
            print(f"  ----  {sensor}: the old build's first sync found no samples in the last 30 days, "
                  "so it left no anchor to keep (not judged)")
    if not anchored:
        judge(False, "no initial sync again: not shown, because no sensor had an anchor. Add steps or a "
                     "heart rate reading in the Health app and run this again")
    else:
        again = [sensor for sensor in anchored if sensor in new.initial_syncs]
        not_queried = [sensor for sensor in anchored if not new.finished(sensor)]
        if again:
            judge(False, f"no initial sync again: {' and '.join(again)} started over from 30 days back, "
                         "so the anchor was lost")
        elif not_queried:
            judge(False, f"no initial sync again: not shown, no query for {' and '.join(not_queried)} "
                         "finished after the upgrade")
        else:
            judge(True, f"no initial sync again: {' and '.join(anchored)} carried on from the old build's anchor")

    # 4. The uploads: each chunk the new build queued, and any the old build left
    # queued, uploaded exactly once.
    expected = new.stored + old.waiting_chunks()
    never, extra = expected - new.uploaded, new.uploaded - expected
    problems = []
    if never:
        problems.append(f"not uploaded: {chunk_list(never)}")
    if extra:
        problems.append(f"uploaded more often than queued: {chunk_list(extra)}")
    if new.sent_before:
        problems.append(f"{plural(len(new.sent_before), 'chunk')} queued a second time")
    if new.upload_failures:
        problems.append(f"{plural(len(new.upload_failures), 'upload failure')}")
    if not new.uploaded and not problems:
        problems.append("nothing was uploaded after the upgrade")
    if problems:
        judge(False, "every chunk uploaded once: " + "; ".join(problems))
    else:
        judge(True, f"every chunk uploaded once: {sum(expected.values())} queued, "
                    f"{sum(new.uploaded.values())} uploaded")

    # 5. Errors.
    if new.errors:
        judge(False, f"no [Sahha Error]: {len(new.errors)} logged, first: {new.errors[0][:140]}")
    else:
        judge(True, "no [Sahha Error]")

    print()
    if all(results):
        print(f"PASS: the session, the enabled sensors and the anchors carried over from {old_name}.")
        return 0
    print(f"FAIL: {plural(results.count(False), 'check')} failed. The timeline has the detail.")
    return 1


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("stage", choices=["old", "new", "verdict"])
    parser.add_argument("timeline")
    parser.add_argument("--old", required=True)
    parser.add_argument("--new", required=True)
    parser.add_argument("--skip", type=int, default=0)
    args = parser.parse_args()

    old, new = split(read(args.timeline, args.skip), args.old, args.new)
    if args.stage == "verdict":
        return verdict(old, new, args.old, args.new)
    code, state = old_progress(old) if args.stage == "old" else new_progress(old, new)
    print(state)
    return code


if __name__ == "__main__":
    sys.exit(main())
