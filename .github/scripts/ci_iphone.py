"""Print an available iPhone UDID for the app's iOS 26+ deployment target."""

import json
import re
import sys

phones = []
for runtime, devices in json.load(sys.stdin)["devices"].items():
    # A runtime can include a device suffix, e.g. iOS-27-2-iPhone19-4.
    version = re.search(r"\.iOS-(\d+(?:-\d+)*)", runtime)
    if not version:
        continue
    release = tuple(int(part) for part in version[1].split("-"))
    if release[0] < 26:
        continue
    for device in devices:
        if device["name"].startswith("iPhone ") and device.get("isAvailable", True):
            phones.append((release, device["name"], device["udid"]))

if not phones:
    sys.exit("No available iPhone simulator running iOS 26 or later.")
print(max(phones)[2])
