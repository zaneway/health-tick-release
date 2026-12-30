#!/usr/bin/env swift
import Foundation

// Keep this entry point tied to the production timer and its SQLite snapshots.
let tests = Process()
tests.executableURL = URL(fileURLWithPath: "/usr/bin/env")
tests.currentDirectoryURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
tests.arguments = ["swift", "test", "--filter", "TimerTransitionTests/.*Snooze"]
try tests.run()
tests.waitUntilExit()
exit(tests.terminationStatus)
