// MARK: - TestSupport.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// The test runner: a few dozen lines standing in for XCTest, which the project has no
// target for. See Tests/run-tests.sh for how the app's sources are built for it.
//
// A test is a named async closure that records expectations on a `TestRun`. A failed
// expectation does not stop the test — every failure in a run is reported — but a thrown
// error does, and is itself a failure. The process exits non-zero if anything failed.

import AppKit
@testable import nvNotes

// MARK: - TestRun

@MainActor
final class TestRun {
    private(set) var failures: [String] = []
    private(set) var checks = 0
    var currentTest = ""

    func expect(_ condition: @autoclosure () -> Bool,
                _ message: @autoclosure () -> String,
                line: Int = #line) {
        checks += 1
        guard !condition() else { return }
        fail(message(), line: line)
    }

    func expectEqual<T: Equatable>(_ actual: T, _ expected: T,
                                   _ message: @autoclosure () -> String,
                                   line: Int = #line) {
        checks += 1
        guard actual != expected else { return }
        fail("\(message()) — expected \(expected), got \(actual)", line: line)
    }

    func fail(_ message: String, line: Int = #line) {
        failures.append("\(currentTest) (line \(line)): \(message)")
        print("    ✗ line \(line): \(message)")
    }
}

// MARK: - Scratch

/// The folder of generated files the tests run against: Tests/Scratch/ in the project.
struct Scratch {
    let root: URL

    /// A fresh, empty folder named `name`, replacing whatever a previous run left there.
    func folder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

extension URL {
    /// Writes `text` as UTF-8 to `name` inside this folder and returns the file's URL.
    @discardableResult
    func writing(_ name: String, _ text: String) throws -> URL {
        try writing(name, bytes: Data(text.utf8))
    }

    @discardableResult
    func writing(_ name: String, bytes: Data) throws -> URL {
        let url = appendingPathComponent(name, isDirectory: false)
        try bytes.write(to: url)
        return url
    }

    /// The names of the visible entries in this folder, sorted.
    var visibleEntryNames: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path(percentEncoded: false))) ?? [])
            .filter { !$0.hasPrefix(".") }
            .sorted()
    }
}

/// A small deterministic generator, so a failing randomized test fails the same way twice.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Runner

typealias TestBody = @MainActor (TestRun, Scratch) async throws -> Void
typealias TestCase = (name: String, body: TestBody)

@main
@MainActor
struct TestRunner {

    /// How long one test may run. The store reports failures with modal alerts, which in
    /// a process with no one to dismiss them would hang the run forever; a test that trips
    /// one is killed and reported instead.
    private static let perTestTimeout: TimeInterval = 120

    static func main() async {
        let arguments = CommandLine.arguments
        guard arguments.count >= 2 else {
            print("usage: nvNotesTests <scratch-folder> [name-filter]")
            exit(2)
        }
        let scratch = Scratch(root: URL(fileURLWithPath: arguments[1], isDirectory: true))
        let nameFilter = arguments.count >= 3 ? arguments[2] : nil

        try? FileManager.default.removeItem(at: scratch.root)
        try? FileManager.default.createDirectory(at: scratch.root, withIntermediateDirectories: true)

        // AppKit views are built by the editor tests; they need an application object,
        // though never a running one.
        _ = NSApplication.shared
        Preferences.ensureDefaultsRegistered()

        let cases = (fileStoreTests + filterTests + markdownTests + markdownReliabilityTests + markdownUndoTests + deletionUndoTests + piecewiseRenderingTests
                     + editorTests + storeTests)
            .filter { nameFilter == nil || $0.name.localizedCaseInsensitiveContains(nameFilter!) }

        let run = TestRun()
        let started = Date()
        for test in cases {
            run.currentTest = test.name
            let failuresBefore = run.failures.count
            print("• \(test.name)")

            let watchdog = DispatchWorkItem {
                print("    ✗ timed out after \(Int(perTestTimeout)) s — most likely a modal alert "
                      + "raised by a failure path. Aborting the run.")
                exit(3)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + perTestTimeout, execute: watchdog)
            do {
                try await test.body(run, scratch)
            } catch {
                run.fail("threw \(error)")
            }
            watchdog.cancel()
            if run.failures.count == failuresBefore { print("    ✓") }
        }

        // The store tests point the app's preferences at scratch folders. The defaults
        // domain is this binary's own, not the app's, and is removed so nothing is left.
        UserDefaults.standard.removePersistentDomain(forName: ProcessInfo.processInfo.processName)

        let elapsed = String(format: "%.1f", Date().timeIntervalSince(started))
        print("\n\(cases.count) tests, \(run.checks) checks, \(run.failures.count) failed, \(elapsed) s")
        if !run.failures.isEmpty {
            print("\nFailures:")
            for failure in run.failures { print("  \(failure)") }
        }
        exit(run.failures.isEmpty ? 0 : 1)
    }
}
