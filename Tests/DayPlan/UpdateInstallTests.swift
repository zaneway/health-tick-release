import Foundation
import XCTest
@testable import HealthTick

final class UpdateInstallTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var source: URL { root.appendingPathComponent("Mounted/HealthTick.app") }
    private var installed: URL { root.appendingPathComponent("Applications/HealthTick Dev.app") }
    private let binary = "Contents/MacOS/HealthTick"

    private func makeApp(_ app: URL, content: String) throws {
        let file = app.appendingPathComponent(binary)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    // The actual replacement script runs on disposable bundles. Never launch a GUI.
    private func replace(_ setup: String = "") throws -> Int32 {
        try makeApp(installed, content: "original")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        let shell = """
        SOURCE_APP="$1"
        DEST_APP="$2"
        open() { return 0; }
        \(setup)
        \(UpdateChecker.replaceAppScript)
        """
        process.arguments = ["-c", shell, "test-update", source.path, installed.path]
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func testIncompleteBundleNeverReplacesInstalledCopy() throws {
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        XCTAssertNotEqual(try replace(), 0)
        XCTAssertEqual(try String(contentsOf: installed.appendingPathComponent(binary)), "original")
    }

    func testLaunchFailureRollsBackToInstalledCopy() throws {
        try makeApp(source, content: "replacement")
        XCTAssertNotEqual(try replace("open() { return 1; }"), 0)
        XCTAssertEqual(try String(contentsOf: installed.appendingPathComponent(binary)), "original")
    }

    func testFailedCopyLeavesOriginalInPlace() throws {
        try makeApp(source, content: "replacement")
        XCTAssertNotEqual(try replace("ditto() { return 1; }"), 0)
        XCTAssertEqual(try String(contentsOf: installed.appendingPathComponent(binary)), "original")
    }

    func testFailedSecondRenameRestoresBackup() throws {
        try makeApp(source, content: "replacement")
        let failure = """
        mv() {
            if [[ "$1" == */HealthTick.app && "$2" == "$DEST_APP" ]]; then return 1; fi
            command mv "$@"
        }
        """
        XCTAssertNotEqual(try replace(failure), 0)
        XCTAssertEqual(try String(contentsOf: installed.appendingPathComponent(binary)), "original")
    }

    func testFailedRollbackLeavesRecoverableBackup() throws {
        try makeApp(source, content: "replacement")
        // Allow moving the old copy aside, then reject both moves to the installation path.
        let failure = """
        mv() {
            if [[ "$2" == "$DEST_APP" ]]; then return 1; fi
            command mv "$@"
        }
        """
        XCTAssertNotEqual(try replace(failure), 0)
        let files = try FileManager.default.contentsOfDirectory(at: installed.deletingLastPathComponent(),
                                                                includingPropertiesForKeys: nil)
        let stage = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix(".HealthTick-update.") })
        let backup = stage.appendingPathComponent("previous.app").appendingPathComponent(binary)
        XCTAssertEqual(try String(contentsOf: backup), "original")
    }

    func testSuccessfulReplacementAtPathWithSpaces() throws {
        try makeApp(source, content: "replacement")
        XCTAssertEqual(try replace(), 0)
        XCTAssertEqual(try String(contentsOf: installed.appendingPathComponent(binary)), "replacement")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path),
                       [installed.lastPathComponent])
    }
}
