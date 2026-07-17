//
//  PathValidatorTests.swift
//  BurrowAgentTests
//

import Foundation
import Testing
@testable import BurrowAgent
import BurrowAgentProtocol

struct PathValidatorTests {
    let root = URL(fileURLWithPath: "/container", isDirectory: true)
    var validator: PathValidator { PathValidator(containerRoot: root) }

    @Test func acceptsNormalPaths() throws {
        let url = try validator.resolve("Library/Application Support/db.sqlite").get()
        #expect(url.path == "/container/Library/Application Support/db.sqlite")
    }

    @Test func acceptsUnicodeAndSpaces() throws {
        let url = try validator.resolve("Documents/notes/😀 ملف.txt").get()
        #expect(url.path.hasSuffix("/Documents/notes/😀 ملف.txt"))
    }

    @Test func normalizesDotSegments() throws {
        let url = try validator.resolve("Library/./Caches/../Preferences/x.plist").get()
        #expect(url.path == "/container/Library/Preferences/x.plist")
    }

    @Test(arguments: [
        "",                          // empty
        "/etc/passwd",               // absolute
        "..",                        // escape
        "../otherapp/file",          // escape
        "Library/../../escape",      // escape after normalization
    ])
    func rejectsInvalidPaths(_ path: String) {
        guard case .failure(.invalid) = validator.resolve(path) else {
            Issue.record("Expected .invalid for \(path)")
            return
        }
    }

    @Test(arguments: [
        "Documents", "Library", "SystemData", "tmp",   // top-level system dirs
        "tmp/.burrow",                                  // the mailbox itself
        "tmp/.burrow/commands/x.json",                  // mailbox internals
        "tmp/.burrow/staging/x",                        // staging w/o allowStaging
    ])
    func rejectsProtectedPaths(_ path: String) {
        guard case .failure(.protected) = validator.resolve(path) else {
            Issue.record("Expected .protected for \(path)")
            return
        }
    }

    @Test func allowsSubpathsOfSystemDirectories() throws {
        _ = try validator.resolve("Documents/file.txt").get()
        _ = try validator.resolve("tmp/scratch.bin").get()
        _ = try validator.resolve("Library/Caches").get()
    }

    @Test func allowsStagingWhenExplicitlyPermitted() throws {
        let url = try validator.resolve("tmp/.burrow/staging/abc123", allowStaging: true).get()
        #expect(url.path == "/container/tmp/.burrow/staging/abc123")
        // …but other mailbox paths stay protected even with the flag.
        guard case .failure(.protected) = validator.resolve("tmp/.burrow/agent.json", allowStaging: true) else {
            Issue.record("agent.json must remain protected")
            return
        }
    }
}
