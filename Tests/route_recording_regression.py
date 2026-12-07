#!/usr/bin/env python3
"""Compile the production route models/map helpers and run deterministic regressions.

The project has no XCTest target. Source sections are compiled directly so these
checks exercise the shipped algorithms without maintaining test copies of them.
Requires Xcode's macOS SDK; run: python3 Tests/route_recording_regression.py
"""
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parents[1]
output = root / 'BuildArtifacts/location-cadence-tests'
output.mkdir(parents=True, exist_ok=True)
suite = (root / 'Net Speedtest/MeasurementSuite.swift').read_text()
views = (root / 'Net Speedtest/MeasurementViews.swift').read_text()
source = suite[:suite.index('struct TestProfile:')]
source += suite[suite.index('final class ActiveMeasurement {'):suite.index('struct GPSHistoryCleanupResult {')]
source += suite[suite.index('func percentile('):]
source += '\nimport MapKit\nimport SwiftUI\nimport AppKit\n'
source += (root / 'Net Speedtest/RouteMapRendering.swift').read_text()
source += (root / "Net Speedtest/GPSQualityCleanup.swift").read_text()
source += (root / 'Tests/RouteRecordingChecks.swift').read_text()
combined = output / 'RouteRecordingChecks.swift'
combined.write_text(source)
subprocess.run(['xcrun', 'swiftc', '-parse-as-library', '-O', '-target', 'arm64-apple-macos14.0', str(combined), '-o', str(output / 'route-checks')], check=True)
subprocess.run([str(output / 'route-checks')], check=True)
