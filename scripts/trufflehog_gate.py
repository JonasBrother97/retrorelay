#!/usr/bin/env python3
"""Fail on TruffleHog findings without ever printing the matched secrets.

Reads the JSON lines TruffleHog wrote to stdout and reports only the detector
names and file paths, like the Prontarr gate does.
"""
import json
import sys

exit_code = int(sys.argv[1]) if len(sys.argv) > 1 else 0
findings = []
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        record = json.loads(line)
    except json.JSONDecodeError:
        continue
    detector = record.get("DetectorName") or record.get("DetectorType") or "unknown"
    path = (record.get("SourceMetadata", {}).get("Data", {}).get("Git", {}) or {}).get("file", "")
    findings.append((str(detector), str(path)))

if not findings:
    if exit_code != 0:
        print(f"TruffleHog exited with {exit_code} and reported no findings.", file=sys.stderr)
    print("TruffleHog: no findings.")
    sys.exit(1 if exit_code not in (0, 183) else 0)

print(f"TruffleHog: {len(findings)} finding(s). Values stay out of the log.")
for detector, path in findings:
    print(f"- {detector} in {path}")
sys.exit(1)
