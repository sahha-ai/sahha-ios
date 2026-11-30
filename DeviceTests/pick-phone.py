#!/usr/bin/env python3
"""Prints the UDID of the one iPhone attached to this Mac by cable.

run.sh and wake-check.sh call this when they aren't given a UDID. They install apps and
write HealthKit samples, so they don't guess between phones: with no iPhone attached, or
more than one, this says so, lists the iPhones this Mac knows, and exits 1.
"""
import json
import os
import subprocess
import sys
import tempfile


def known_devices():
    with tempfile.TemporaryDirectory() as folder:
        path = os.path.join(folder, "devices.json")
        subprocess.run(
            ["xcrun", "devicectl", "list", "devices", "--json-output", path],
            check=True,
            stdout=subprocess.DEVNULL,
        )
        with open(path) as file:
            return json.load(file)["result"]["devices"]


def phones(devices):
    """(attached by cable, udid, name) for each real iPhone in devicectl's list."""
    found = []
    for device in devices:
        hardware = device.get("hardwareProperties", {})
        connection = device.get("connectionProperties", {})
        if hardware.get("reality") != "physical" or hardware.get("platform") != "iOS":
            continue
        # The cable is the test, not the tunnel. An attached phone that nothing has
        # talked to for a while reports "disconnected" and still answers every command,
        # and a paired phone that is only on the network reports "disconnected" too.
        attached = (
            connection.get("transportType") == "wired"
            and connection.get("tunnelState") in ("connected", "disconnected")
        )
        found.append((attached, hardware.get("udid", "?"), hardware.get("marketingName", "iPhone")))
    return found


def main():
    try:
        found = phones(known_devices())
    except (OSError, subprocess.CalledProcessError, KeyError, ValueError) as error:
        print(f"Couldn't list devices with devicectl: {error}", file=sys.stderr)
        return 1
    attached = [phone for phone in found if phone[0]]
    if len(attached) == 1:
        print(attached[0][1])
        return 0
    if attached:
        print("More than one iPhone is attached by cable.", file=sys.stderr)
    else:
        print(
            "No iPhone is attached by cable. Plug one in, unlock it and trust this Mac.",
            file=sys.stderr,
        )
    for is_attached, udid, name in found:
        print(f"  {udid}  {name}{'  (attached)' if is_attached else ''}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
