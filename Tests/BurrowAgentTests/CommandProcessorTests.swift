//
//  CommandProcessorTests.swift
//  BurrowAgentTests
//
//  Full drain flow against a temp-directory container: command file in,
//  effect + atomic result out, command file removed, done doorbell posted.
//

import Foundation
import Testing
@testable import BurrowAgent
import BurrowAgentProtocol

/// A scratch app-container with a live mailbox and processor.
private struct TestContainer {
    let root: URL
    let mailbox: Mailbox
    let processor: CommandProcessor
    let donePosts: PostBox

    final class PostBox {
        var names: [String] = []
    }

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("burrow-test-\(UUID().uuidString)", isDirectory: true)
        for dir in ["Documents", "Library/Application Support", "SystemData", "tmp"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(dir), withIntermediateDirectories: true
            )
        }
        mailbox = Mailbox(root: root.appendingPathComponent("tmp/.burrow", isDirectory: true))
        mailbox.ensureDirectories()

        let box = PostBox()
        donePosts = box
        processor = CommandProcessor(
            mailbox: mailbox,
            validator: PathValidator(containerRoot: root),
            bundleID: "test.bundle",
            postDoneNotification: { box.names.append($0) }
        )
    }

    func write(_ command: AgentCommand) throws {
        let data = try BurrowProtocol.makeEncoder().encode(command)
        try data.write(to: mailbox.commandsDirectory.appendingPathComponent("\(command.id).json"))
    }

    func result(id: String) throws -> AgentResult {
        let url = mailbox.resultsDirectory.appendingPathComponent("\(id).json")
        return try BurrowProtocol.makeDecoder().decode(AgentResult.self, from: Data(contentsOf: url))
    }

    func createFile(_ relativePath: String, contents: String = "x") throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try contents.data(using: .utf8)!.write(to: url)
    }

    func exists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(relativePath).path)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}

private func command(
    id: String = UUID().uuidString,
    op: String,
    paths: [String],
    options: AgentCommand.Options? = nil,
    issuedAt: Date = Date()
) -> AgentCommand {
    AgentCommand(id: id, op: op, paths: paths, options: options, issuedAt: issuedAt)
}

struct CommandProcessorTests {

    @Test func pingRespondsWithAgentInfo() throws {
        let container = try TestContainer()
        defer { container.cleanup() }

        let ping = command(op: "ping", paths: [])
        try container.write(ping)
        container.processor.drain()

        let result = try container.result(id: ping.id)
        #expect(result.ok)
        #expect(result.details?["agentVersion"] == BurrowProtocol.agentVersion)
        #expect(container.donePosts.names == ["burrow.done.test.bundle"])
        #expect(container.mailbox.pendingCommandFiles().isEmpty)
    }

    @Test func deletesFileAndSQLiteSidecars() throws {
        let container = try TestContainer()
        defer { container.cleanup() }

        try container.createFile("Library/Application Support/db.sqlite")
        try container.createFile("Library/Application Support/db.sqlite-wal")
        try container.createFile("Library/Application Support/db.sqlite-shm")

        let delete = command(
            op: "delete",
            paths: ["Library/Application Support/db.sqlite"],
            options: .init(includeSQLiteSidecars: true, overwrite: nil)
        )
        try container.write(delete)
        container.processor.drain()

        let result = try container.result(id: delete.id)
        #expect(result.ok)
        #expect(!container.exists("Library/Application Support/db.sqlite"))
        #expect(!container.exists("Library/Application Support/db.sqlite-wal"))
        #expect(!container.exists("Library/Application Support/db.sqlite-shm"))
    }

    @Test func deleteDirectoryRecursively() throws {
        let container = try TestContainer()
        defer { container.cleanup() }

        try container.createFile("Documents/cache/deep/a.txt")
        try container.createFile("Documents/cache/b.txt")

        let delete = command(op: "delete", paths: ["Documents/cache"])
        try container.write(delete)
        container.processor.drain()

        #expect(try container.result(id: delete.id).ok)
        #expect(!container.exists("Documents/cache"))
    }

    @Test func deleteMissingFileReturnsNotFound() throws {
        let container = try TestContainer()
        defer { container.cleanup() }

        let delete = command(op: "delete", paths: ["Documents/ghost.txt"])
        try container.write(delete)
        container.processor.drain()

        let result = try container.result(id: delete.id)
        #expect(!result.ok)
        #expect(result.error?.code == .notFound)
    }

    @Test func rejectsEscapeAndProtectedPaths() throws {
        let container = try TestContainer()
        defer { container.cleanup() }

        let escape = command(op: "delete", paths: ["../outside.txt"])
        let protected = command(op: "delete", paths: ["Library"])
        try container.write(escape)
        try container.write(protected)
        container.processor.drain()

        #expect(try container.result(id: escape.id).error?.code == .invalidPath)
        #expect(try container.result(id: protected.id).error?.code == .protectedPath)
    }

    @Test func pingIsExemptFromTTL() throws {
        // Detection must survive clock skew: a device clock >60 s ahead makes
        // Mac-stamped commands look stale, and ping is how the offset is
        // learned in the first place.
        let container = try TestContainer()
        defer { container.cleanup() }

        let skewedPing = command(
            op: "ping", paths: [],
            issuedAt: Date().addingTimeInterval(-(BurrowProtocol.commandTTL + 300))
        )
        try container.write(skewedPing)
        container.processor.drain()

        let result = try container.result(id: skewedPing.id)
        #expect(result.ok, "ping must answer even with a hopeless issuedAt")
    }

    @Test func staleCommandExpiresWithoutExecuting() throws {
        let container = try TestContainer()
        defer { container.cleanup() }

        try container.createFile("Documents/precious.txt")
        let stale = command(
            op: "delete",
            paths: ["Documents/precious.txt"],
            issuedAt: Date().addingTimeInterval(-(BurrowProtocol.commandTTL + 5))
        )
        try container.write(stale)
        container.processor.drain()

        let result = try container.result(id: stale.id)
        #expect(result.error?.code == .expired)
        #expect(container.exists("Documents/precious.txt"), "Stale delete must not execute")
    }

    @Test func unknownOpReturnsUnsupported() throws {
        let container = try TestContainer()
        defer { container.cleanup() }

        let future = command(op: "defragment", paths: [])
        try container.write(future)
        container.processor.drain()

        #expect(try container.result(id: future.id).error?.code == .unsupported)
    }

    @Test func moveActsAsAtomicReplaceFromStaging() throws {
        let container = try TestContainer()
        defer { container.cleanup() }

        try container.createFile("Library/Application Support/db.sqlite", contents: "old")
        try container.createFile("tmp/.burrow/staging/new-db", contents: "new")

        let move = command(
            op: "move",
            paths: ["tmp/.burrow/staging/new-db", "Library/Application Support/db.sqlite"],
            options: .init(includeSQLiteSidecars: nil, overwrite: true)
        )
        try container.write(move)
        container.processor.drain()

        #expect(try container.result(id: move.id).ok)
        let contents = try String(
            contentsOf: container.root.appendingPathComponent("Library/Application Support/db.sqlite"),
            encoding: .utf8
        )
        #expect(contents == "new")
        #expect(!container.exists("tmp/.burrow/staging/new-db"))
    }

    @Test func moveWithoutOverwriteRefusesExistingDestination() throws {
        let container = try TestContainer()
        defer { container.cleanup() }

        try container.createFile("Documents/a.txt", contents: "a")
        try container.createFile("Documents/b.txt", contents: "b")

        let move = command(op: "move", paths: ["Documents/a.txt", "Documents/b.txt"])
        try container.write(move)
        container.processor.drain()

        #expect(try container.result(id: move.id).ok == false)
        #expect(container.exists("Documents/a.txt"))
    }

    @Test func mkdirCreatesIntermediates() throws {
        let container = try TestContainer()
        defer { container.cleanup() }

        let mkdir = command(op: "mkdir", paths: ["Documents/new/deep/dir"])
        try container.write(mkdir)
        container.processor.drain()

        #expect(try container.result(id: mkdir.id).ok)
        #expect(container.exists("Documents/new/deep/dir"))
    }

    @Test func malformedCommandFileIsDroppedSilently() throws {
        let container = try TestContainer()
        defer { container.cleanup() }

        try "not json at all".data(using: .utf8)!.write(
            to: container.mailbox.commandsDirectory.appendingPathComponent("junk.json")
        )
        container.processor.drain()

        #expect(container.mailbox.pendingCommandFiles().isEmpty)
        let results = try FileManager.default.contentsOfDirectory(
            at: container.mailbox.resultsDirectory, includingPropertiesForKeys: nil
        )
        #expect(results.isEmpty)
    }

    @Test func drainsMultipleCommandsOldestFirstInOneDoorbell() throws {
        let container = try TestContainer()
        defer { container.cleanup() }

        try container.createFile("Documents/one.txt")
        try container.createFile("Documents/two.txt")

        let first = command(op: "delete", paths: ["Documents/one.txt"])
        let second = command(op: "delete", paths: ["Documents/two.txt"])
        try container.write(first)
        try container.write(second)
        container.processor.drain()

        #expect(try container.result(id: first.id).ok)
        #expect(try container.result(id: second.id).ok)
        // One done post per drain, not per command.
        #expect(container.donePosts.names.count == 1)
    }
}
