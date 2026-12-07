#!/usr/bin/env python3
"""Exercise the production controller against isolated, deterministic OS stand-ins.

The controller's decisions and async queue are unchanged. Only platform imports,
logging, defaults destination and visibility of its queue-drain handle are adapted.
This verifies orchestration, not ActivityKit delivery or lock-screen rendering.
"""
from pathlib import Path
import platform
import subprocess

root = Path(__file__).resolve().parents[1]
output = root / "BuildArtifacts/live-activity-controller-tests"
output.mkdir(parents=True, exist_ok=True)
controller = (root / "Net Speedtest/SpeedTestLiveActivityController.swift").read_text()
controller = "\n".join(
    line for line in controller.splitlines()
    if line not in {"import ActivityKit", "import OSLog", "import UIKit"}
    and "private let logger = Logger(" not in line and "logger.error(" not in line
)
controller = controller.replace("UserDefaults.standard", "testDefaults")
controller = controller.replace("private var pendingOperation:", "var pendingOperation:")
controller = controller.replace("private var isLiveUpdateEnqueued =", "var isLiveUpdateEnqueued =")
source = (root / "Shared/SpeedTestActivityAttributes.swift").read_text()
source += "\n" + (root / "Tests/LiveActivityControllerStubs.swift").read_text()
source += "\n" + controller
source += "\n" + (root / "Tests/LiveActivityControllerChecks.swift").read_text()
combined = output / "LiveActivityControllerChecks.swift"
combined.write_text(source)
executable = output / "live-activity-controller-checks"
subprocess.run([
    "xcrun", "swiftc", "-parse-as-library", "-O", "-target",
    f"{platform.machine()}-apple-macos14.0", str(combined), "-o", str(executable),
], check=True)
subprocess.run([str(executable)], check=True, timeout=30)
