//
//  AgentProtocol.swift
//  BurrowAgentProtocol
//
//  Burrow Agent Protocol v1 — message types exchanged through the mailbox at
//  tmp/.burrow/ (SPEC §5). Shared verbatim by the in-app agent (iOS) and
//  Burrow.app (macOS). JSON with ISO8601 dates on both sides.
//

import Foundation

public enum BurrowProtocol {
    public static let version = 1
    public static let agentVersion = "1.0.0"
    /// Mailbox location relative to the app container root.
    public static let mailboxRelativePath = "tmp/.burrow"
    /// Commands older than this (device clock) are rejected as `expired` so a
    /// stale delete from a dead session can never fire on a later launch.
    public static let commandTTL: TimeInterval = 60
    /// Results/staging entries older than this are pruned by the agent at start.
    public static let pruneAge: TimeInterval = 3600

    public static func wakeNotificationName(bundleID: String) -> String { "burrow.wake.\(bundleID)" }
    public static func doneNotificationName(bundleID: String) -> String { "burrow.done.\(bundleID)" }
    /// Posted by the agent whenever the watched directory's entries change.
    public static func changedNotificationName(bundleID: String) -> String { "burrow.changed.\(bundleID)" }

    /// Agent-side watch lifetime; the Mac renews by re-sending `watch` on
    /// every observer cycle (~280 s), so an expired watch means the Mac died.
    public static let watchTTL: TimeInterval = 600

    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

public enum AgentOp: String, Sendable, CaseIterable {
    case ping
    case delete
    case move
    case mkdir
    /// paths[0] = container-relative directory to watch ("" = container root).
    /// One watcher per agent; latest wins. Capability-gated: old agents
    /// without "watch" in their handshake fall back to Mac-side polling.
    case watch
    case unwatch
}

public struct AgentCommand: Codable, Sendable {
    public struct Options: Codable, Sendable {
        public var includeSQLiteSidecars: Bool?
        public var overwrite: Bool?

        public init(includeSQLiteSidecars: Bool? = nil, overwrite: Bool? = nil) {
            self.includeSQLiteSidecars = includeSQLiteSidecars
            self.overwrite = overwrite
        }
    }

    public let id: String
    /// Raw string, not AgentOp — unknown ops must round-trip into an
    /// `unsupported` result instead of failing to decode.
    public let op: String
    public let paths: [String]
    public let options: Options?
    /// Stamped by the Mac in *device* time (clock offset learned via ping).
    public let issuedAt: Date

    public init(id: String = UUID().uuidString, op: String, paths: [String], options: Options? = nil, issuedAt: Date = Date()) {
        self.id = id
        self.op = op
        self.paths = paths
        self.options = options
        self.issuedAt = issuedAt
    }
}

public enum AgentErrorCode: String, Codable, Sendable {
    case notFound
    case invalidPath
    case protectedPath
    case expired
    case unsupported
    case malformed
    case ioError
}

public struct AgentResult: Codable, Sendable {
    public struct ResultError: Codable, Sendable {
        public let code: AgentErrorCode
        public let message: String

        public init(code: AgentErrorCode, message: String) {
            self.code = code
            self.message = message
        }
    }

    public let id: String
    public let ok: Bool
    public let error: ResultError?
    public let details: [String: String]?
    public let completedAt: Date
    /// Lets the Mac compute the Mac↔device clock offset.
    public let deviceTime: Date

    public init(id: String, ok: Bool, error: ResultError?, details: [String: String]?, completedAt: Date, deviceTime: Date) {
        self.id = id
        self.ok = ok
        self.error = error
        self.details = details
        self.completedAt = completedAt
        self.deviceTime = deviceTime
    }

    public static func success(id: String, details: [String: String]? = nil) -> AgentResult {
        AgentResult(id: id, ok: true, error: nil, details: details, completedAt: Date(), deviceTime: Date())
    }

    public static func failure(id: String, code: AgentErrorCode, message: String) -> AgentResult {
        AgentResult(
            id: id, ok: false,
            error: ResultError(code: code, message: message),
            details: nil, completedAt: Date(), deviceTime: Date()
        )
    }
}

public struct AgentHandshake: Codable, Sendable {
    public let protocolVersion: Int
    public let agentVersion: String
    public let bundleID: String
    public let capabilities: [String]
    public let writtenAt: Date

    public init(protocolVersion: Int, agentVersion: String, bundleID: String, capabilities: [String], writtenAt: Date) {
        self.protocolVersion = protocolVersion
        self.agentVersion = agentVersion
        self.bundleID = bundleID
        self.capabilities = capabilities
        self.writtenAt = writtenAt
    }

    public static func current(bundleID: String) -> AgentHandshake {
        AgentHandshake(
            protocolVersion: BurrowProtocol.version,
            agentVersion: BurrowProtocol.agentVersion,
            bundleID: bundleID,
            capabilities: AgentOp.allCases.map(\.rawValue),
            writtenAt: Date()
        )
    }
}
