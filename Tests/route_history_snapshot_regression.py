#!/usr/bin/env python3
"""Exercise immutable map-history sources using production storage code."""
from pathlib import Path
import platform
import subprocess

root = Path(__file__).resolve().parents[1]
output = root / "BuildArtifacts/route-history-snapshot-tests"
output.mkdir(parents=True, exist_ok=True)
suite = (root / "Net Speedtest/MeasurementSuite.swift").read_text()
source = suite[:suite.index("struct TestProfile:")]
source += suite[suite.index("final class ActiveMeasurement {"):suite.index("final class NetworkPathObserver:")]
source += suite[suite.index("func percentile("):]
source += (root / "Net Speedtest/GPSQualityCleanup.swift").read_text()
views = (root / "Net Speedtest/MeasurementViews.swift").read_text()
source += views[views.index("private struct SweepPoint:"):views.index("struct EndpointInspectorView:")]
source += views[views.index("struct MeasurementSessionDetailSummary:"):views.index("struct StoredMeasurementSessionDetailView:")]
source += (root / "Tests/RouteHistorySnapshotChecks.swift").read_text()
combined = output / "RouteHistorySnapshotChecks.swift"
combined.write_text(source)
executable = output / "route-history-snapshot-checks"
subprocess.run([
    "xcrun", "swiftc", "-parse-as-library", "-O", "-target",
    f"{platform.machine()}-apple-macos14.0", str(combined), "-o", str(executable),
], check=True)
subprocess.run([str(executable)], check=True)
