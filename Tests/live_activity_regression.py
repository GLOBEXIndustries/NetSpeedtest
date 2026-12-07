#!/usr/bin/env python3
"""Verify the production Live Activity payload without requiring a widget host."""
from pathlib import Path
import platform
import subprocess

root = Path(__file__).resolve().parents[1]
output = root / "BuildArtifacts/live-activity-tests"
output.mkdir(parents=True, exist_ok=True)
source = (root / "Shared/SpeedTestActivityAttributes.swift").read_text()
source += "\n" + (root / "Tests/LiveActivityChecks.swift").read_text()
combined = output / "LiveActivityChecks.swift"
combined.write_text(source)
executable = output / "live-activity-checks"
subprocess.run([
    "xcrun", "swiftc", "-parse-as-library", "-O", "-target",
    f"{platform.machine()}-apple-macos14.0", str(combined), "-o", str(executable),
], check=True)
subprocess.run([str(executable)], check=True)
