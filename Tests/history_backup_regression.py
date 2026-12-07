#!/usr/bin/env python3
"""Exercise complete history backups using the production store and isolated files."""
from pathlib import Path
import platform
import subprocess

root = Path(__file__).resolve().parents[1]
output = root / "BuildArtifacts/history-backup-tests"
output.mkdir(parents=True, exist_ok=True)
suite = (root / "Net Speedtest/MeasurementSuite.swift").read_text()
source = suite[:suite.index("struct TestProfile:")]
source += suite[suite.index("final class ActiveMeasurement {"):suite.index("final class NetworkPathObserver:")]
source += suite[suite.index("func percentile("):]
source += (root / "Net Speedtest/GPSQualityCleanup.swift").read_text()
source += (root / "Tests/HistoryBackupChecks.swift").read_text()
combined = output / "HistoryBackupChecks.swift"
combined.write_text(source)
executable = output / "history-backup-checks"
subprocess.run([
    "xcrun", "swiftc", "-parse-as-library", "-O", "-target",
    f"{platform.machine()}-apple-macos14.0", str(combined), "-o", str(executable),
], check=True)
subprocess.run([str(executable)], check=True)
