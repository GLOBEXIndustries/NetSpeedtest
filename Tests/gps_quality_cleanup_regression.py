#!/usr/bin/env python3
"""Compile production GPS cleanup and run synthetic checks; optionally profile a backup.

Usage: python3 Tests/gps_quality_cleanup_regression.py [backup_path]
The optional backup is read only. Output contains counts, never locations or URLs.
"""
from pathlib import Path
import platform
import subprocess
import sys

root = Path(__file__).resolve().parents[1]
output = root / "BuildArtifacts/gps-quality-tests"
output.mkdir(parents=True, exist_ok=True)
suite = (root / "Net Speedtest/MeasurementSuite.swift").read_text()
source = suite[:suite.index("struct TestProfile:")]
source += (root / "Net Speedtest/GPSQualityCleanup.swift").read_text()
source += (root / "Tests/GPSQualityCleanupChecks.swift").read_text()
combined = output / "GPSQualityCleanupChecks.swift"
combined.write_text(source)
executable = output / "gps-quality-checks"
subprocess.run([
    "xcrun", "swiftc", "-parse-as-library", "-O", "-target",
    f"{platform.machine()}-apple-macos14.0", str(combined), "-o", str(executable),
], check=True)
subprocess.run([str(executable), *sys.argv[1:]], check=True)
