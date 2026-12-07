#!/usr/bin/env python3
"""Compile the production engine against isolated defaults/history and fake tasks.

The project has no XCTest target. Access control and storage destinations are
adapted in the generated test module; algorithms and callbacks are production
implementations. An optional URL enables the gated upload path in this isolated
module only and runs a paced local PUT test.
"""
from pathlib import Path
import subprocess
import sys

root = Path(__file__).resolve().parents[1]
output = root / "BuildArtifacts/transfer-engine-tests"
output.mkdir(parents=True, exist_ok=True)
names = ["MeasurementSuite.swift", "GPSQualityCleanup.swift", "ThroughputEstimator.swift",
         "ThroughputFormatting.swift", "ThroughputViewModel.swift", "ShortcutCommandStore.swift",
         "FlamethrowerManager.swift"]
source = "\n".join((root / "Net Speedtest" / name).read_text() for name in names)
if len(sys.argv) > 1:
    # Exercise the hidden upload engine without enabling it in the shipped app.
    source = source.replace("static let uploadTestsEnabled = false", "static let uploadTestsEnabled = true")
source = source.replace("private(set) ", "").replace("private ", "")
source = source.replace("UserDefaults.standard", "testDefaults")
source = source.replace('let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!\n            .appendingPathComponent("NetSpeedtest", isDirectory: true)',
                        'let directory = testRoot')
source = '''import SwiftUI
let testSuite = "netspeedtest-regression-" + UUID().uuidString
let testDefaults = UserDefaults(suiteName: testSuite)!
let testRoot = FileManager.default.temporaryDirectory.appendingPathComponent(testSuite)
''' + source
intents = (root / "Net Speedtest/NetSpeedtestAppIntents.swift").read_text()
source += "\nimport AppIntents\n" + intents[intents.index("enum ShortcutMultipathOption:"):intents.index("struct StartNetSpeedtestIntent:")]
source += (root / "Tests/TransferEngineChecks.swift").read_text()
source += (root / "Tests/RunPersistenceChecks.swift").read_text()
source += "\n" + (root / "Tests/TransferResponseChecks.swift").read_text()
combined = output / "TransferEngineChecks.swift"
combined.write_text(source)
executable = output / "transfer-engine-checks"
subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-O", "-target",
                "arm64-apple-macos14.0", str(combined), "-o", str(executable)], check=True)
subprocess.run([str(executable), *sys.argv[1:]], check=True)
