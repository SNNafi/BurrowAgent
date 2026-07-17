//
//  BurrowAgent.swift
//  BurrowAgent
//
//  Public entry point. The entire implementation compiles away outside DEBUG
//  builds — the agent must never ship in a release/App Store binary.
//
//  Integration (one line, SPEC §7):
//
//      #if DEBUG
//      import BurrowAgent
//      #endif
//
//      // In your app/AppDelegate init:
//      #if DEBUG
//      BurrowAgent.start()
//      #endif
//

import Foundation
import notify
#if canImport(BurrowAgentProtocol)
import BurrowAgentProtocol   // SPM: separate module; CocoaPods: same module, no import
#endif
#if canImport(UIKit)
import UIKit
#endif

public enum BurrowAgent {

    /// Starts the agent: writes the handshake, registers the Darwin-notification
    /// doorbell, drains pending commands, and arms the polling fallback.
    /// Idempotent — safe to call from multiple entry points.
    public static func start() {
        #if DEBUG
        lock.lock()
        defer { lock.unlock() }
        guard runtime == nil else { return }
        runtime = AgentRuntime()
        runtime?.start()
        #endif
    }

    #if DEBUG
    private static let lock = NSLock()
    private static var runtime: AgentRuntime?
    #endif
}

#if DEBUG
final class AgentRuntime {
    private let bundleID: String
    private let mailbox: Mailbox
    private let processor: CommandProcessor
    private var notifyToken: Int32 = -1
    private var pollTimer: DispatchSourceTimer?

    /// Doorbell fallback (SPEC §5.3): the doorbell is a latency optimization,
    /// not a correctness requirement. Polling keeps the agent reachable even
    /// if Darwin delivery misbehaves. Cost while idle: one directory listing
    /// every 2 s.
    private let pollInterval: TimeInterval = 2

    init() {
        bundleID = Bundle.main.bundleIdentifier ?? "unknown"
        mailbox = .standard()
        processor = CommandProcessor(
            mailbox: mailbox,
            validator: PathValidator(containerRoot: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)),
            bundleID: bundleID
        )
    }

    func start() {
        mailbox.writeHandshake(bundleID: bundleID)
        mailbox.prune()
        processor.drainAsync()

        registerDoorbell()
        registerForegroundHook()
        startPolling()
    }

    private func registerDoorbell() {
        let name = BurrowProtocol.wakeNotificationName(bundleID: bundleID)
        let queue = DispatchQueue(label: "dev.burrow.agent.doorbell", qos: .utility)
        notify_register_dispatch(name, &notifyToken, queue) { [weak self] _ in
            self?.processor.drainAsync()
        }
    }

    private func registerForegroundHook() {
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            // Re-announce (tmp/ may have been purged), drain anything that
            // arrived while suspended, and let the Mac catch up on changes
            // the frozen watcher missed.
            self.mailbox.writeHandshake(bundleID: self.bundleID)
            self.processor.drainAsync()
            self.processor.notifyForegroundIfWatching()
        }
        #endif
    }

    private func startPolling() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dev.burrow.agent.poll", qos: .utility))
        timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if !self.mailbox.pendingCommandFiles().isEmpty {
                self.processor.drainAsync()
            }
        }
        timer.resume()
        pollTimer = timer
    }
}
#endif
