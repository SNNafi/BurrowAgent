//
//  CommandProcessor.swift
//  BurrowAgent
//
//  Drains the mailbox and executes commands serially (SPEC §5.3). Every
//  command produces exactly one atomic result file; the command file is
//  removed after processing; a `done` Darwin notification signals the Mac.
//

import Foundation
import notify
#if canImport(BurrowAgentProtocol)
import BurrowAgentProtocol   // SPM: separate module; CocoaPods: same module, no import
#endif

final class CommandProcessor {
    let mailbox: Mailbox
    let validator: PathValidator
    let bundleID: String
    /// Injectable for tests; production posts via notify_post.
    var postDoneNotification: (String) -> Void
    var postChangedNotification: (String) -> Void

    /// The single directory watcher (latest `watch` wins). Only touched on
    /// the serial queue.
    private var watcher: DirectoryWatcher?

    private let queue = DispatchQueue(label: "dev.burrow.agent.commands", qos: .utility)

    init(
        mailbox: Mailbox,
        validator: PathValidator,
        bundleID: String,
        postDoneNotification: @escaping (String) -> Void = { name in notify_post(name) },
        postChangedNotification: @escaping (String) -> Void = { name in notify_post(name) }
    ) {
        self.mailbox = mailbox
        self.validator = validator
        self.bundleID = bundleID
        self.postDoneNotification = postDoneNotification
        self.postChangedNotification = postChangedNotification
    }

    /// Foreground hook: kqueue events were frozen while suspended, so a
    /// single `changed` post lets the Mac catch up (only when watching).
    func notifyForegroundIfWatching() {
        queue.async { [weak self] in
            guard let self, self.watcher != nil else { return }
            self.postChangedNotification(BurrowProtocol.changedNotificationName(bundleID: self.bundleID))
        }
    }

    /// Async drain used by the Darwin observer / poll timer / foreground hook.
    func drainAsync() {
        queue.async { self.drain() }
    }

    /// Processes every pending command, oldest first. Called on the serial
    /// queue in production; directly in tests.
    func drain(now: Date = Date()) {
        mailbox.ensureDirectories()
        let pending = mailbox.pendingCommandFiles()
        guard !pending.isEmpty else { return }

        for commandFile in pending {
            let result = process(commandFile: commandFile, now: now)
            if let result {
                mailbox.writeResult(result)
            }
            mailbox.removeCommandFile(commandFile)
        }
        postDoneNotification(BurrowProtocol.doneNotificationName(bundleID: bundleID))
    }

    // MARK: - Single command

    private func process(commandFile: URL, now: Date) -> AgentResult? {
        guard let command = readCommand(at: commandFile) else {
            // Unreadable after retries — could be a torn transfer that never
            // completed. No id to answer to; drop it.
            return nil
        }

        // TTL: never execute stale (possibly destructive) commands from a
        // dead session (SPEC §5.3). Compared in device time. `ping` is
        // exempt — it mutates nothing, and it's how the Mac LEARNS the clock
        // offset; TTL-rejecting it would make agent detection permanently
        // fail on devices whose clock is >60 s ahead (audited).
        let isPing = command.op == AgentOp.ping.rawValue
        guard isPing || now.timeIntervalSince(command.issuedAt) <= BurrowProtocol.commandTTL else {
            return .failure(id: command.id, code: .expired,
                            message: "Command issued at \(command.issuedAt) exceeded the \(Int(BurrowProtocol.commandTTL))s TTL.")
        }

        guard let op = AgentOp(rawValue: command.op) else {
            return .failure(id: command.id, code: .unsupported,
                            message: "Unknown op '\(command.op)' (agent protocol v\(BurrowProtocol.version)).")
        }

        switch op {
        case .ping:
            return .success(id: command.id, details: [
                "agentVersion": BurrowProtocol.agentVersion,
                "protocolVersion": String(BurrowProtocol.version),
                "bundleID": bundleID,
            ])
        case .delete:
            return performDelete(command)
        case .move:
            return performMove(command)
        case .mkdir:
            return performMkdir(command)
        case .watch:
            return performWatch(command)
        case .unwatch:
            return performUnwatch(command)
        }
    }

    /// Command files arrive via `devicectl copy to`; the doorbell may catch a
    /// transfer mid-flight, so parsing retries briefly before giving up.
    private func readCommand(at url: URL) -> AgentCommand? {
        let decoder = BurrowProtocol.makeDecoder()
        for attempt in 0..<3 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.2) }
            if let data = try? Data(contentsOf: url),
               let command = try? decoder.decode(AgentCommand.self, from: data) {
                return command
            }
        }
        return nil
    }

    // MARK: - Ops

    private func performDelete(_ command: AgentCommand) -> AgentResult {
        let fm = FileManager.default
        var deleted: [String] = []

        for path in command.paths {
            switch validator.resolve(path) {
            case .failure(let validationError):
                return .failure(id: command.id, code: validationError.agentCode, message: validationError.message)
            case .success(let url):
                guard fm.fileExists(atPath: url.path) else {
                    return .failure(id: command.id, code: .notFound, message: "No such file: \(path)")
                }
                do {
                    try fm.removeItem(at: url)
                    deleted.append(path)
                } catch {
                    return .failure(id: command.id, code: .ioError,
                                    message: "Deleting \(path) failed: \(error.localizedDescription)")
                }

                if command.options?.includeSQLiteSidecars == true {
                    for suffix in ["-wal", "-shm"] {
                        let sidecar = URL(fileURLWithPath: url.path + suffix)
                        if fm.fileExists(atPath: sidecar.path) {
                            try? fm.removeItem(at: sidecar)
                            deleted.append(path + suffix)
                        }
                    }
                }
            }
        }
        return .success(id: command.id, details: ["deleted": deleted.joined(separator: "\n")])
    }

    private func performMove(_ command: AgentCommand) -> AgentResult {
        guard command.paths.count == 2 else {
            return .failure(id: command.id, code: .malformed, message: "move requires exactly [from, to] paths.")
        }
        let fm = FileManager.default

        // Sources may come from the staging area (atomic replace, SPEC §5.2).
        let sourceResolution = validator.resolve(command.paths[0], allowStaging: true)
        let destinationResolution = validator.resolve(command.paths[1])

        guard case .success(let source) = sourceResolution else {
            if case .failure(let error) = sourceResolution {
                return .failure(id: command.id, code: error.agentCode, message: error.message)
            }
            fatalError("unreachable")
        }
        guard case .success(let destination) = destinationResolution else {
            if case .failure(let error) = destinationResolution {
                return .failure(id: command.id, code: error.agentCode, message: error.message)
            }
            fatalError("unreachable")
        }
        guard fm.fileExists(atPath: source.path) else {
            return .failure(id: command.id, code: .notFound, message: "No such file: \(command.paths[0])")
        }

        do {
            if fm.fileExists(atPath: destination.path) {
                guard command.options?.overwrite == true else {
                    return .failure(id: command.id, code: .ioError,
                                    message: "Destination exists and overwrite is false: \(command.paths[1])")
                }
                // Atomic swap; also normalizes ownership to the app process.
                _ = try fm.replaceItemAt(destination, withItemAt: source)
            } else {
                try fm.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try fm.moveItem(at: source, to: destination)
            }
        } catch {
            return .failure(id: command.id, code: .ioError,
                            message: "Move failed: \(error.localizedDescription)")
        }
        return .success(id: command.id)
    }

    private func performWatch(_ command: AgentCommand) -> AgentResult {
        guard command.paths.count == 1 else {
            return .failure(id: command.id, code: .malformed, message: "watch requires exactly one path (\"\" = container root).")
        }
        switch validator.resolveForRead(command.paths[0]) {
        case .failure(let validationError):
            return .failure(id: command.id, code: validationError.agentCode, message: validationError.message)
        case .success(let url):
            watcher?.cancel()
            let name = BurrowProtocol.changedNotificationName(bundleID: bundleID)
            let post = postChangedNotification
            watcher = DirectoryWatcher(
                directoryURL: url,
                relativePath: command.paths[0],
                ttl: BurrowProtocol.watchTTL,
                queue: queue,
                onChange: { post(name) }
            )
            guard watcher != nil else {
                return .failure(id: command.id, code: .notFound, message: "Cannot watch \(command.paths[0]) — directory not found or unreadable.")
            }
            return .success(id: command.id, details: ["watching": command.paths[0]])
        }
    }

    private func performUnwatch(_ command: AgentCommand) -> AgentResult {
        watcher?.cancel()
        watcher = nil
        return .success(id: command.id)
    }

    private func performMkdir(_ command: AgentCommand) -> AgentResult {
        let fm = FileManager.default
        for path in command.paths {
            switch validator.resolve(path) {
            case .failure(let validationError):
                return .failure(id: command.id, code: validationError.agentCode, message: validationError.message)
            case .success(let url):
                do {
                    try fm.createDirectory(at: url, withIntermediateDirectories: true)
                } catch {
                    return .failure(id: command.id, code: .ioError,
                                    message: "mkdir \(path) failed: \(error.localizedDescription)")
                }
            }
        }
        return .success(id: command.id)
    }
}
