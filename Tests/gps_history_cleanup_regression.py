#!/usr/bin/env python3
"""Exercise GPS cleanup/undo with production code and isolated synthetic history.

An optional archive path is tested read-only through a temporary imported copy.
Personal recordings are never embedded in test sources or generated fixtures.
"""
from pathlib import Path
import platform
import subprocess
import sys

root = Path(__file__).resolve().parents[1]
output = root / "BuildArtifacts/gps-history-cleanup-tests"
output.mkdir(parents=True, exist_ok=True)
suite = (root / "Net Speedtest/MeasurementSuite.swift").read_text()
source = suite[:suite.index("struct TestProfile:")]
source += suite[suite.index("final class ActiveMeasurement {"):suite.index("final class NetworkPathObserver:")]
source += suite[suite.index("func percentile("):]
source += (root / "Net Speedtest/GPSQualityCleanup.swift").read_text()
source += (root / "Tests/GPSHistoryCleanupChecks.swift").read_text()
combined = output / "GPSHistoryCleanupChecks.swift"
combined.write_text(source)
executable = output / "gps-history-cleanup-checks"
subprocess.run([
    "xcrun", "swiftc", "-parse-as-library", "-O", "-target",
    f"{platform.machine()}-apple-macos14.0", str(combined), "-o", str(executable),
], check=True)
subprocess.run([str(executable), *sys.argv[1:]], check=True)
