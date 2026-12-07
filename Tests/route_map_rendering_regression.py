#!/usr/bin/env python3
"""Render synthetic routes with the production MapKit renderer and test pixels."""
from pathlib import Path
import platform
import subprocess

root = Path(__file__).resolve().parents[1]
output = root / "BuildArtifacts/route-map-rendering-tests"
output.mkdir(parents=True, exist_ok=True)
suite = (root / "Net Speedtest/MeasurementSuite.swift").read_text()
source = suite[:suite.index("struct TestProfile:")]
source += "\nimport AppKit\n"
source += (root / "Net Speedtest/GPSQualityCleanup.swift").read_text()
source += (root / "Net Speedtest/RouteMapRendering.swift").read_text()
source += (root / "Tests/RouteMapRenderingChecks.swift").read_text()
combined = output / "RouteMapRenderingChecks.swift"
combined.write_text(source)
executable = output / "route-map-rendering-checks"
subprocess.run([
    "xcrun", "swiftc", "-parse-as-library", "-O", "-target",
    f"{platform.machine()}-apple-macos14.0", str(combined), "-o", str(executable),
], check=True)
subprocess.run([str(executable)], check=True)
