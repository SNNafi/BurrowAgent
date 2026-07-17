//
//  Mailbox.swift
//  BurrowAgent
//
//  The file-based command channel at <container>/tmp/.burrow/ (SPEC §5.1).
//  Everything here is transient: iOS may purge tmp/ at any time, so
//  directories are recreated on demand and old entries pruned.
//

import Foundation
#if canImport(BurrowAgentProtocol)
import BurrowAgentProtocol   // SPM: separate module; CocoaPods: same module, no import
#endif

struct Mailbox {
    let root: URL

    var commandsDirectory: URL { root.appendingPathComponent("commands", isDirectory: true) }
    var resultsDirectory: URL { root.appendingPathComponent("results", isDirectory: true) }
    var stagingDirectory: URL { root.appendingPathComponent("staging", isDirectory: true) }
    var handshakeFile: URL { root.appendingPathComponent("agent.json") }

    /// The real mailbox inside the app's container tmp directory.
    static func standard() -> Mailbox {
        Mailbox(root: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(".burrow", isDirectory: true))
    }

    func ensureDirectories() {
        let fm = FileManager.default
        for dir in [commandsDirectory, resultsDirectory, stagingDirectory] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    /// Atomic write so the Mac never pulls a torn handshake.
    func writeHandshake(bundleID: String) {
        ensureDirectories()
        guard let data = try? BurrowProtocol.makeEncoder().encode(AgentHandshake.current(bundleID: bundleID)) else { return }
        try? data.write(to: handshakeFile, options: .atomic)
    }

    /// Pending command files, oldest first (drain order, SPEC §5.3).
    func pendingCommandFiles() -> [URL] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: commandsDirectory,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return urls
            .filter { $0.pathExtension == "json" }
            .sorted { creationDate($0) < creationDate($1) }
    }

    func writeResult(_ result: AgentResult) {
        ensureDirectories()
        guard let data = try? BurrowProtocol.makeEncoder().encode(result) else { return }
        let url = resultsDirectory.appendingPathComponent("\(result.id).json")
        // Atomic: the Mac polls for this file and must never read it torn.
        try? data.write(to: url, options: .atomic)
    }

    func removeCommandFile(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Drops results/staging/commands entries older than the prune age.
    /// Commands are included: a Mac pinging an app whose agent never drains
    /// would otherwise accumulate files until iOS purges tmp. Anything an
    /// hour old is far past the 60 s TTL and dead either way.
    func prune(now: Date = Date()) {
        let fm = FileManager.default
        for dir in [resultsDirectory, stagingDirectory, commandsDirectory] {
            guard let urls = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.creationDateKey]
            ) else { continue }
            for url in urls where now.timeIntervalSince(creationDate(url)) > BurrowProtocol.pruneAge {
                try? fm.removeItem(at: url)
            }
        }
    }

    private func creationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
    }
}
