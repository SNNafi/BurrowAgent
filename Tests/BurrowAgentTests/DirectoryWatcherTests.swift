//
//  DirectoryWatcherTests.swift
//  BurrowAgentTests
//
//  kqueue watcher behavior + watch/unwatch command handling + read-mode
//  path validation.
//

import Foundation
import Testing
@testable import BurrowAgent
import BurrowAgentProtocol

// MARK: - Read-mode validation

struct ReadValidationTests {
    let validator = PathValidator(containerRoot: URL(fileURLWithPath: "/container", isDirectory: true))

    @Test func allowsRootAndTopLevelDirs() throws {
        #expect(try validator.resolveForRead("").get().path == "/container")
        #expect(try validator.resolveForRead("Library").get().path == "/container/Library")
        #expect(try validator.resolveForRead("Documents/notes").get().path == "/container/Documents/notes")
        #expect(try validator.resolveForRead("tmp").get().path == "/container/tmp")
    }

    @Test(arguments: ["..", "../other", "/absolute", "Library/../../up"])
    func rejectsEscapes(_ path: String) {
        guard case .failure(.invalid) = validator.resolveForRead(path) else {
            Issue.record("Expected .invalid for \(path)")
            return
        }
    }

    @Test(arguments: ["tmp/.burrow", "tmp/.burrow/commands"])
    func rejectsMailbox(_ path: String) {
        guard case .failure(.protected) = validator.resolveForRead(path) else {
            Issue.record("Expected .protected for \(path)")
            return
        }
    }
}

// MARK: - Watcher behavior

private final class PostCounter {
    private let lock = NSLock()
    private var _count = 0
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return _count
    }
    func bump() {
        lock.lock()
        _count += 1
        lock.unlock()
    }
}

private func makeTempDir() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("burrow-watch-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.05)
    }
}

struct DirectoryWatcherTests {

    @Test func firesOnEntryAddAndDebounceCollapsesBursts() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let posts = PostCounter()
        let queue = DispatchQueue(label: "test.watcher")
        let watcher = try #require(DirectoryWatcher(
            directoryURL: dir, relativePath: "x", ttl: 60,
            debounceInterval: 0.3, queue: queue, onChange: { posts.bump() }
        ))
        defer { watcher.cancel() }

        // Burst of 5 writes inside one debounce window → exactly 1 post.
        for index in 0..<5 {
            try "x".write(to: dir.appendingPathComponent("f\(index).txt"), atomically: true, encoding: .utf8)
        }
        waitUntil { posts.count >= 1 }
        Thread.sleep(forTimeInterval: 0.5)
        #expect(posts.count == 1)

        // A later write fires again.
        try "y".write(to: dir.appendingPathComponent("later.txt"), atomically: true, encoding: .utf8)
        waitUntil { posts.count >= 2 }
        #expect(posts.count == 2)
    }

    @Test func firesOnEntryRemoval() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let victim = dir.appendingPathComponent("victim.txt")
        try "x".write(to: victim, atomically: true, encoding: .utf8)

        let posts = PostCounter()
        let watcher = try #require(DirectoryWatcher(
            directoryURL: dir, relativePath: "x", ttl: 60,
            debounceInterval: 0.1, queue: DispatchQueue(label: "test.watcher"),
            onChange: { posts.bump() }
        ))
        defer { watcher.cancel() }

        try FileManager.default.removeItem(at: victim)
        waitUntil { posts.count >= 1 }
        #expect(posts.count >= 1)
    }

    @Test func postsOnceWhenWatchedDirectoryDeleted() throws {
        let dir = try makeTempDir()
        let posts = PostCounter()
        let watcher = try #require(DirectoryWatcher(
            directoryURL: dir, relativePath: "x", ttl: 60,
            debounceInterval: 0.1, queue: DispatchQueue(label: "test.watcher"),
            onChange: { posts.bump() }
        ))
        defer { watcher.cancel() }

        try FileManager.default.removeItem(at: dir)
        waitUntil { posts.count >= 1 }
        #expect(posts.count >= 1)
    }

    @Test func ttlExpiryStopsEvents() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let posts = PostCounter()
        let watcher = try #require(DirectoryWatcher(
            directoryURL: dir, relativePath: "x", ttl: 0.3,
            debounceInterval: 0.05, queue: DispatchQueue(label: "test.watcher"),
            onChange: { posts.bump() }
        ))
        defer { watcher.cancel() }

        Thread.sleep(forTimeInterval: 0.6) // past TTL
        try "x".write(to: dir.appendingPathComponent("late.txt"), atomically: true, encoding: .utf8)
        Thread.sleep(forTimeInterval: 0.4)
        #expect(posts.count == 0, "Expired watcher must not fire")
    }

    @Test func initFailsForMissingDirectory() {
        let watcher = DirectoryWatcher(
            directoryURL: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)"),
            relativePath: "x", ttl: 60,
            queue: DispatchQueue(label: "test.watcher"), onChange: {}
        )
        #expect(watcher == nil)
    }
}

// MARK: - watch/unwatch through the command pipeline

struct WatchCommandTests {

    @Test func watchCommandWatchesAndChangedPostsFire() throws {
        let container = try TestContainerHarness()
        defer { container.cleanup() }

        let watch = AgentCommand(op: "watch", paths: ["Documents"])
        try container.write(watch)
        container.processor.drain()
        #expect(try container.result(id: watch.id).ok)

        try container.createFile("Documents/new-file.txt")
        waitUntil { container.changedPosts.count >= 1 }
        #expect(container.changedPosts.count >= 1)
        #expect(container.changedPosts.names.allSatisfy { $0 == "burrow.changed.test.bundle" })

        // unwatch stops events.
        let unwatch = AgentCommand(op: "unwatch", paths: [])
        try container.write(unwatch)
        container.processor.drain()
        #expect(try container.result(id: unwatch.id).ok)

        let before = container.changedPosts.count
        try container.createFile("Documents/after-unwatch.txt")
        Thread.sleep(forTimeInterval: 0.8)
        #expect(container.changedPosts.count == before, "No posts after unwatch")
    }

    @Test func watchRootAllowedMailboxRefused() throws {
        let container = try TestContainerHarness()
        defer { container.cleanup() }

        let root = AgentCommand(op: "watch", paths: [""])
        try container.write(root)
        container.processor.drain()
        #expect(try container.result(id: root.id).ok)

        let mailbox = AgentCommand(op: "watch", paths: ["tmp/.burrow"])
        try container.write(mailbox)
        container.processor.drain()
        #expect(try container.result(id: mailbox.id).error?.code == .protectedPath)
    }

    @Test func watchMissingDirectoryReturnsNotFound() throws {
        let container = try TestContainerHarness()
        defer { container.cleanup() }

        let watch = AgentCommand(op: "watch", paths: ["Documents/ghost-dir"])
        try container.write(watch)
        container.processor.drain()
        #expect(try container.result(id: watch.id).error?.code == .notFound)
    }
}

/// Like CommandProcessorTests' harness but with changed-post capture.
private struct TestContainerHarness {
    final class ChangedBox {
        private let lock = NSLock()
        private(set) var names: [String] = []
        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return names.count
        }
        func append(_ name: String) {
            lock.lock()
            names.append(name)
            lock.unlock()
        }
    }

    let root: URL
    let mailbox: Mailbox
    let processor: CommandProcessor
    let changedPosts: ChangedBox

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("burrow-watchcmd-\(UUID().uuidString)", isDirectory: true)
        for dir in ["Documents", "Library", "SystemData", "tmp"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(dir), withIntermediateDirectories: true
            )
        }
        mailbox = Mailbox(root: root.appendingPathComponent("tmp/.burrow", isDirectory: true))
        mailbox.ensureDirectories()

        let box = ChangedBox()
        changedPosts = box
        processor = CommandProcessor(
            mailbox: mailbox,
            validator: PathValidator(containerRoot: root),
            bundleID: "test.bundle",
            postDoneNotification: { _ in },
            postChangedNotification: { box.append($0) }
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

    func createFile(_ relativePath: String) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try "x".data(using: .utf8)!.write(to: url)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}
